// Reading spaces, two ways:
//
// - Someone else's (0016, "Credential flow"), as `SpaceCredentials` does in the Swift client,
//   with the reference implementation's own code for what it signs and verifies
//   (`@atproto/space`): `authorizeSpaceSync` at the space's host trades a delegation token (from
//   the signed-in account's own PDS; none signed out, which only a public space lets through) for
//   a credential bound to a fresh P-256 key. Each read carries the credential and a signature over
//   it and its audience (RFC 9421). A whole repo comes as a STAR archive, its commit checked with
//   the MAC the host returns (keyed through the owner's #atproto_kem key), and every record's CID
//   against the commit (`util/repoArchive.ts`, as it downloads, with the set hash computed once).
// - The signed-in account's own, through its own PDS with its OAuth session. There's no MAC
//   there (it's your own server): records are still checked against the commit.
//
// Nothing revokes a credential on the reference PDS: one keeps working until it expires. Here a
// credential is renewed when it's about to expire, or once when the host refuses it.

import { P256Keypair } from '@atproto/crypto'
import { jsonToLex, lexToJson } from '@atproto/lex-json'
import {
  COMMIT_MAC_PROFILE,
  createSpaceSigHeaders,
  encapsulate,
  formatMacRequest,
  RepoCommit,
  serializeRecord,
  type SpaceCommit,
  SpaceRepoVerificationError,
  verifyCommit,
} from '@atproto/space'
import type { Handlers, SpaceOp, SpaceStoredRecord } from '../../../generated/ts/services.ts'
import { fromBase64, randomId, toBase64 } from '../util/bytes.ts'
import { SetHash } from '../util/lthash.ts'
import { bodyChunks, readRepoArchive } from '../util/repoArchive.ts'
import type { Login } from '../login.ts'
import { signedIn } from './auth.ts'
import { uploadOwner } from './upload.ts'
import { type Call, isCredentialRefused, NetworkError, spaceError, xrpc, XrpcError } from './xrpc.ts'

type DidString = `did:${string}:${string}`

type Common = {
  generation: number
  /** The space's `at://` address, and the form the PDS takes in parameters (`at:space/…`). */
  space: string
  wire: string
  authority: string
}

export type Session =
  | (Common & {
      kind: 'credential'
      /** The space's host: its authority's PDS. */
      host: string
      /** Whether credentials are traded for the signed-in account's delegation tokens. */
      delegated: boolean
      credential?: { token: string; keypair: P256Keypair; expires: number }
      renewing?: Promise<void>
      /** Where reads go, if not to the host: a writer's own PDS, where their repo is (`via`). */
      reader?: string
      /** Whose credential this uses (`via`): it's asked for, and renewed, there. */
      base?: CredentialSession
    })
  | (Common & { kind: 'own' })

const sessions = new Map<string, Session>()
let generation = 0

/** Invalidate cached credentials as well as delayed authorizations and readers. */
export function forgetSessions() {
  generation++
  sessions.clear()
}

function checkSession(s: Session) {
  if (s.generation !== generation) throw new Error('This space belongs to a previous session')
}

/** How often reading a whole repo says how far it's got (ms). */
const READING_EVERY = 250
let reading: (event: { type: 'reading'; space: string; items: number; bytes: number }) => void = () => {}

/** Where to say how far reading a whole repo has got (the worker's `fromServices`). */
export function reportReading(to: typeof reading) {
  reading = to
}

export function session(id: string): Session {
  const found = sessions.get(id)
  if (!found) throw new Error('no such session (the page was reloaded?)')
  return found
}

/** `at://<did>/space/<type>/<key>` → `at:space/<did>/<type>/<key>`. */
export function wire(space: string): string {
  const m = /^at:\/\/([^/]+)\/space\/([^/]+)\/([^/]+)$/.exec(space)
  if (!m) throw new Error(`not a space address: ${space}`)
  return `at:space/${m[1]}/${m[2]}/${m[3]}`
}

/** `at:space/<did>/<type>/<key>` (as the PDS writes it) or `at://…` → `at://<did>/space/<type>/<key>`;
 * `undefined` if it's neither. */
export function local(space: string): string | undefined {
  const wireForm = /^at:space\/([^/]+)\/([^/]+)\/([^/]+)$/.exec(space)
  if (wireForm) return `at://${wireForm[1]}/space/${wireForm[2]}/${wireForm[3]}`
  return /^at:\/\/[^/]+\/space\/[^/]+\/[^/]+$/.test(space) ? space : undefined
}

/** When a credential (a JWT) expires: its `exp`, or 10 minutes from now if it doesn't say. */
function expiry(token: string): number {
  try {
    const payload = JSON.parse(new TextDecoder().decode(fromBase64(token.split('.')[1] ?? ''))) as { exp?: number }
    if (typeof payload.exp === 'number') return payload.exp * 1000
  } catch {
    // Not a JWT we can read: assume the default lifetime.
  }
  return Date.now() + 10 * 60 * 1000
}

/** A request to the signed-in account's own PDS, authenticated with its OAuth session. A body
 * of bytes is sent as it is (with the `content-type` in `headers`); any other, as JSON. */
export async function ownCall(method: string, { params, body, headers, signal, owner }: Call & { signal?: AbortSignal; owner?: Login } = {}): Promise<Response> {
  const url = new URL(`/xrpc/${method}`, 'http://pds')
  for (const [k, v] of Object.entries(params ?? {})) url.searchParams.set(k, v)
  let response: Response
  try {
    const s = await signedIn(owner)
    const raw = body instanceof Uint8Array
    response = await s.fetchHandler(url.pathname + url.search, {
      signal,
      method: body === undefined ? 'GET' : 'POST',
      headers: { ...(body === undefined || raw ? {} : { 'content-type': 'application/json' }), ...headers },
      body: body === undefined ? undefined : raw ? (body.slice().buffer as ArrayBuffer) : JSON.stringify(body),
    })
  } catch (e) {
    // Offline (or the PDS unreachable), here or refreshing the session: the network's doing,
    // which says nothing about the space.
    if (isNetworkFailure(e)) throw new NetworkError(`couldn't reach your PDS: ${e instanceof Error ? e.message : e}`)
    throw e
  }
  if (!response.ok) {
    let error: string | undefined
    let message = `${method} answered ${response.status}`
    try {
      const json = (await response.json()) as { error?: string; message?: string }
      error = json.error
      message = json.message ?? json.error ?? message
    } catch {
      // Not JSON.
    }
    throw new XrpcError(response.status, error, message)
  }
  return response
}

/** A request that got no answer: `fetch`'s TypeError ("Failed to fetch", "Load failed",
 * "NetworkError when attempting to fetch resource"), in whichever browser. */
export function isNetworkFailure(e: unknown): boolean {
  return e instanceof NetworkError || e instanceof TypeError || (e instanceof Error && /network|failed to fetch|load failed/i.test(e.message))
}

type CredentialSession = Extract<Session, { kind: 'credential' }>

async function authorize(s: CredentialSession): Promise<void> {
  // A new key for each credential (0016, "Credential key binding"), and a new delegation token:
  // each is good once, for a minute.
  const keypair = await P256Keypair.create()
  checkSession(s)
  const delegationToken = s.delegated
    ? ((await (await ownCall('com.atproto.space.getDelegationToken', { params: { space: s.wire } })).json()) as {
        token: string
      }).token
    : undefined
  checkSession(s)
  const response = await xrpc(s.host, 'com.atproto.space.authorizeSpaceSync', {
    body: { space: s.wire, credentialKey: keypair.did(), ...(delegationToken ? { delegationToken } : {}) },
  })
  const { credential } = (await response.json()) as { credential: string }
  checkSession(s)
  s.credential = { token: credential, keypair, expires: expiry(credential) }
}

async function credential(via: CredentialSession, renew: boolean) {
  const s = via.base ?? via
  if (!renew && s.credential && s.credential.expires - Date.now() > 30_000) return s.credential
  s.renewing ??= authorize(s).finally(() => {
    s.renewing = undefined
  })
  await s.renewing
  return s.credential!
}

/**
 * A request for `audience`'s repo in the session's space: through the account's own PDS for its
 * own space; otherwise to the space's host with the session's credential, renewed once if the
 * host refuses it.
 */
export async function signed(
  s: Session,
  audience: string,
  method: string,
  call: Call = {},
  host?: string,
): Promise<Response> {
  checkSession(s)
  if (s.kind === 'own') return ownCall(method, call)
  for (const renew of [false, true]) {
    const { token, keypair } = await credential(s, renew)
    const { headers } = await createSpaceSigHeaders({
      authorization: `Atproto-Space-Credential ${token}`,
      audience: audience as DidString,
      keypair,
    })
    try {
      checkSession(s)
      const response = await xrpc(host ?? s.reader ?? s.host, method, { ...call, headers: { ...call.headers, ...headers } })
      checkSession(s)
      return response
    } catch (e) {
      if (renew || !isCredentialRefused(e)) throw e
    }
  }
  throw new Error('unreachable')
}

const common = (space: string): Common => ({ generation, space, wire: wire(space), authority: space.slice(5).split('/')[0]! })

type OpsPage = {
  ops: { rev: string; collection: string; rkey: string; cid?: string | null; prev?: string | null; value?: unknown }[]
  commit?: unknown
  cursor?: string
}

/**
 * Every page of `repo`'s change feed after `since`, and the commit it's at (none: no repo). With a
 * credential, each page asks for a MAC on its commit and is checked against it (a fresh secret
 * for each request), as `getRepo` is.
 */
async function changes(s: Session, repo: string, since: string, kemKey?: string) {
  const ops: OpsPage['ops'] = []
  let commit: SpaceCommit | null = null
  let cursor: string | undefined
  for (;;) {
    const params: Record<string, string> = { space: s.wire, repo, since, limit: '1000', ...(cursor ? { cursor } : {}) }
    let page: OpsPage
    if (s.kind === 'own') {
      try {
        page = (await (await ownCall('com.atproto.space.listRepoOps', { params })).json()) as OpsPage
      } catch (e) {
        if (e instanceof XrpcError && (e.error === 'RepoNotFound' || e.error === 'SpaceNotFound')) return { ops: [], commit: null }
        throw e
      }
      commit = page.commit ? (jsonToLex(page.commit) as SpaceCommit) : null
    } else {
      if (!kemKey) throw new Error('no key to check the commit with')
      const { keyShare, sharedSecret } = await encapsulate(kemKey as DidString)
      let response: Response
      try {
        response = await signed(s, repo, 'com.atproto.space.listRepoOps', {
          params,
          headers: { 'accept-signature': formatMacRequest(COMMIT_MAC_PROFILE, keyShare) },
        })
      } catch (e) {
        if (e instanceof XrpcError && e.error === 'RepoNotFound') return { ops: [], commit: null }
        throw e
      }
      page = (await response.json()) as OpsPage
      commit = page.commit ? (jsonToLex(page.commit) as SpaceCommit) : null
      if (commit)
        verifyCommit(commit, {
          headers: response.headers,
          keyShare,
          sharedSecret,
          space: s.wire as Parameters<typeof verifyCommit>[1]['space'],
          repo: repo as DidString,
        })
    }
    if (commit && (commit.repo !== repo || commit.space !== s.wire))
      throw Object.assign(new Error('the commit is for another repo or space'), { name: 'SpaceRepoVerificationError' })
    ops.push(...page.ops)
    // The feed ends at the page with no cursor; a full page may not be the last.
    if (!page.cursor || !page.ops.length) return { ops, commit }
    cursor = page.cursor
  }
}

/** An op from the feed, its value checked against its CID. */
async function checkedOp(op: OpsPage['ops'][number]): Promise<SpaceOp> {
  const out: { -readonly [K in keyof SpaceOp]: SpaceOp[K] } = { rev: op.rev, collection: op.collection, rkey: op.rkey }
  if (op.cid) out.cid = op.cid
  if (op.prev) out.prev = op.prev
  if (op.cid && op.value !== undefined && op.value !== null) {
    const { cid } = await serializeRecord(
      op.collection as Parameters<typeof serializeRecord>[0],
      op.rkey as Parameters<typeof serializeRecord>[1],
      jsonToLex(op.value) as Parameters<typeof serializeRecord>[2],
    )
    if (cid.toString() !== op.cid)
      throw Object.assign(new Error(`${op.collection}/${op.rkey} isn't the record its CID says`), {
        name: 'SpaceRepoVerificationError',
      })
    out.value = op.value
  }
  return out
}

export const spaceHandlers: Pick<
  Handlers,
  | 'space:connect'
  | 'space:openOwn'
  | 'space:prepare'
  | 'space:confirm'
  | 'space:readRepo'
  | 'space:changes'
  | 'space:listWriters'
  | 'space:listRecords'
  | 'space:via'
  | 'space:listSpaces'
  | 'space:typeTitle'
  | 'space:disconnect'
  | 'space:applyWrites'
> = {
  'space:connect': async ({ space, pds, delegated }) => {
    try {
      const s: CredentialSession = { kind: 'credential', ...common(space), host: pds, delegated: delegated ?? false }
      // The host's refusal (not shared, deleted, suspended) comes from here.
      await authorize(s)
      checkSession(s)
      const id = randomId()
      sessions.set(id, s)
      return { session: id }
    } catch (e) {
      return { error: spaceError(e) }
    }
  },

  'space:openOwn': ({ space }) => {
    try {
      // Signed in or not is found out when it's used: this works offline.
      const s: Session = { kind: 'own', ...common(space) }
      const id = randomId()
      sessions.set(id, s)
      return { session: id }
    } catch (e) {
      return { error: spaceError(e) }
    }
  },

  'space:prepare': ({ space, pds, delegated }) => {
    const s: CredentialSession = { kind: 'credential', ...common(space), host: pds, delegated }
    const id = randomId()
    sessions.set(id, s)
    return { session: id }
  },

  'space:via': ({ session: id, pds }) => {
    const s = session(id)
    const via: Session = s.kind === 'credential' ? { ...s, credential: undefined, renewing: undefined, reader: pds, base: s.base ?? s } : s
    const made = randomId()
    sessions.set(made, via)
    return { session: made }
  },

  'space:listSpaces': async () => {
    try {
      const spaces: { space: string; repoRev?: string }[] = []
      let cursor: string | undefined
      do {
        const page = (await (
          await ownCall('com.atproto.space.listSpaces', { params: { limit: '100', ...(cursor ? { cursor } : {}) } })
        ).json()) as { spaces: { space: string; repoRev?: string }[]; cursor?: string }
        for (const listed of page.spaces) {
          const at = local(listed.space)
          if (at) spaces.push({ space: at, ...(listed.repoRev ? { repoRev: listed.repoRev } : {}) })
        }
        cursor = page.spaces.length ? page.cursor : undefined
      } while (cursor)
      return { spaces }
    } catch (e) {
      return { error: spaceError(e) }
    }
  },

  'space:typeTitle': async ({ nsid }) => {
    try {
      const response = await ownCall('com.atproto.lexicon.resolveLexicon', { params: { nsid } })
      const { schema } = (await response.json()) as { schema?: { defs?: { main?: { type?: string; title?: unknown } } } }
      const main = schema?.defs?.main
      return main?.type === 'space' && typeof main.title === 'string' && main.title.trim() ? { title: main.title.trim() } : {}
    } catch (e) {
      // Not a lexicon anyone published (or no such method): it has no title.
      if (e instanceof XrpcError && e.status !== 401 && (e.status < 500 || e.status === 501)) return {}
      return { error: spaceError(e) }
    }
  },

  'space:confirm': async ({ session: id }) => {
    try {
      const s = session(id)
      if (s.kind === 'credential') await credential(s, true)
    } catch (e) {
      return { error: spaceError(e) }
    }
  },

  'space:changes': async ({ session: id, repo, since, state, kemKey }) => {
    try {
      const s = session(id)
      const { ops, commit } = await changes(s, repo, since, kemKey)
      const checked: SpaceOp[] = []
      for (const op of ops) checked.push(await checkedOp(op))
      const hash = new SetHash(fromBase64(state))
      for (const op of checked) {
        if (op.prev) hash.remove(`${op.collection}/${op.rkey}/${op.prev}`)
        if (op.cid) hash.add(`${op.collection}/${op.rkey}/${op.cid}`)
      }
      const after = hash.state()
      return {
        ops: checked,
        commit: commit ? { rev: commit.rev, data: toBase64(commit.data) } : null,
        state: toBase64(after),
        matches: commit ? RepoCommit.fromState(after).matches(commit) : false,
      }
    } catch (e) {
      return { error: spaceError(e) }
    }
  },

  'space:readRepo': async ({ session: id, repo, kemKey }) => {
    try {
      const s = session(id)
      const space = s.wire as SpaceCommit['space']
      let response: Response
      let check: (commit: SpaceCommit) => void
      if (s.kind === 'own') {
        // Your own PDS: there's no MAC (it's your own server), so the commit is only checked to
        // be this repo's; the records are checked against it all the same.
        response = await ownCall('com.atproto.space.getRepo', { params: { space: s.wire, repo } })
        check = (commit) => {
          if (commit.repo !== repo || commit.space !== s.wire)
            throw new SpaceRepoVerificationError('the commit is for another repo or space')
        }
      } else {
        if (!kemKey) return { error: { kind: 'unverified', message: 'no key to check the commit with' } }
        const { keyShare, sharedSecret } = await encapsulate(kemKey as DidString)
        response = await signed(s, repo, 'com.atproto.space.getRepo', {
          params: { space: s.wire, repo },
          headers: { 'accept-signature': formatMacRequest(COMMIT_MAC_PROFILE, keyShare) },
        })
        check = (commit) => verifyCommit(commit, { headers: response.headers, keyShare, sharedSecret, space, repo: repo as DidString })
      }
      // Read as it downloads, and hashed once (`readRepoArchive`), saying how far it's got.
      let bytes = 0
      let told = performance.now()
      const read = await readRepoArchive(
        bodyChunks(response, (n) => (bytes = n)),
        check,
        (items) => {
          const now = performance.now()
          if (now - told < READING_EVERY) return
          told = now
          reading({ type: 'reading', space: s.space, items, bytes })
        },
      )
      return {
        rev: read.commit.rev,
        records: read.records.map((r) => ({ collection: r.collection, rkey: r.rkey, cid: r.cid, value: lexToJson(r.record as Parameters<typeof lexToJson>[0]) })),
        state: toBase64(read.state),
      }
    } catch (e) {
      return { error: spaceError(e) }
    }
  },

  'space:listWriters': async ({ session: id }) => {
    try {
      const s = session(id)
      const writers = new Map<string, string>()
      let cursor: string | undefined
      do {
        const page = (await (
          await signed(s, s.authority, 'com.atproto.space.listWriters', {
            params: { space: s.wire, limit: '1000', ...(cursor ? { cursor } : {}) },
          })
        ).json()) as { repos: { $type?: string; repo: string; repoRev?: string }[]; cursor?: string }
        for (const r of page.repos) {
          if (r.repoRev) writers.set(r.repo, r.repoRev)
          else writers.delete(r.repo) // removed from the writer set
        }
        cursor = page.repos.length ? page.cursor : undefined
      } while (cursor)
      return { writers: [...writers].map(([did, rev]) => ({ did, rev })) }
    } catch (e) {
      return { error: spaceError(e) }
    }
  },

  'space:listRecords': async ({ session: id, repo, collection, pds }) => {
    try {
      const s = session(id)
      const records: SpaceStoredRecord[] = []
      let cursor: string | undefined
      do {
        const page = (await (
          await signed(
            s,
            repo,
            'com.atproto.space.listRecords',
            { params: { space: s.wire, repo, collection, limit: '100', ...(cursor ? { cursor } : {}) } },
            pds,
          )
        ).json()) as { records: SpaceStoredRecord[]; cursor?: string }
        records.push(...page.records)
        cursor = page.records.length ? page.cursor : undefined
      } while (cursor)
      return { records }
    } catch (e) {
      return { error: spaceError(e) }
    }
  },

  'space:disconnect': ({ session: id }) => {
    sessions.delete(id)
  },

  // Writes to one of the signed-in account's own spaces, in its own repo there, as one
  // transaction (`applySpaceWrites` in the Swift client): all of them, or none.
  'space:applyWrites': async ({ space, writes, upload }) => {
    try {
      const owner = await uploadOwner(upload)
      const { did } = owner
      if (common(space).authority !== did) throw new Error("only your own spaces are written from here")
      const response = await ownCall('com.atproto.space.applyWrites', {
        owner,
        body: {
          space: wire(space),
          repo: did,
          validate: false,
          writes: writes.map((w) => ({
            $type: `com.atproto.space.applyWrites#${w.action}`,
            collection: w.collection,
            rkey: w.rkey,
            ...(w.action === 'delete' ? {} : { value: w.value }),
          })),
        },
      })
      const { results } = (await response.json()) as { results?: { cid?: string }[] }
      if (!results || results.length !== writes.length) throw new Error('com.atproto.space.applyWrites answered something unexpected')
      return { cids: results.map((r) => r.cid ?? null) }
    } catch (e) {
      return { error: spaceError(e) }
    }
  },
}
