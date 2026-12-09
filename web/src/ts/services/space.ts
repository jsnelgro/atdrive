// Reading spaces, two ways:
//
// - Someone else's (0016, "Credential flow"), as `SpaceCredentials` does in the Swift client,
//   with the reference implementation's own code for what it signs and verifies
//   (`@atproto/space`): `authorizeSpaceSync` at the space's host trades a delegation token (from
//   the signed-in account's own PDS; none signed out, which only a public space lets through) for
//   a credential bound to a fresh P-256 key. Each read carries the credential and a signature over
//   it and its audience (RFC 9421). A whole repo comes as a STAR archive, its commit checked with
//   the MAC the host returns (keyed through the owner's #atproto_kem key), and every record's CID
//   against the commit.
// - The signed-in account's own, through its own PDS with its OAuth session. There's no MAC
//   there (it's your own server): records are still checked against the commit.
//
// Nothing revokes a credential on the reference PDS: one keeps working until it expires. Here a
// credential is renewed when it's about to expire, or once when the host refuses it.

import { P256Keypair } from '@atproto/crypto'
import { lexToJson } from '@atproto/lex-json'
import {
  COMMIT_MAC_PROFILE,
  createSpaceSigHeaders,
  encapsulate,
  formatMacRequest,
  readRepoStar,
  verifyRepoStarFull,
} from '@atproto/space'
import type { Handlers, SpaceStoredRecord } from '../../../generated/ts/services.ts'
import { fromBase64, randomId } from '../util/bytes.ts'
import { signedIn } from './auth.ts'
import { type Call, isCredentialRefused, spaceError, xrpc, XrpcError } from './xrpc.ts'

type DidString = `did:${string}:${string}`

type Common = {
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
    })
  | (Common & { kind: 'own' })

const sessions = new Map<string, Session>()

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

/** A request to the signed-in account's own PDS, authenticated with its OAuth session. */
export async function ownCall(method: string, { params, body }: Call = {}): Promise<Response> {
  const s = await signedIn()
  const url = new URL(`/xrpc/${method}`, 'http://pds')
  for (const [k, v] of Object.entries(params ?? {})) url.searchParams.set(k, v)
  const response = await s.fetchHandler(url.pathname + url.search, {
    method: body === undefined ? 'GET' : 'POST',
    headers: body === undefined ? {} : { 'content-type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
  })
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

type CredentialSession = Extract<Session, { kind: 'credential' }>

async function authorize(s: CredentialSession): Promise<void> {
  // A new key for each credential (0016, "Credential key binding"), and a new delegation token:
  // each is good once, for a minute.
  const keypair = await P256Keypair.create()
  const delegationToken = s.delegated
    ? ((await (await ownCall('com.atproto.space.getDelegationToken', { params: { space: s.wire } })).json()) as {
        token: string
      }).token
    : undefined
  const response = await xrpc(s.host, 'com.atproto.space.authorizeSpaceSync', {
    body: { space: s.wire, credentialKey: keypair.did(), ...(delegationToken ? { delegationToken } : {}) },
  })
  const { credential } = (await response.json()) as { credential: string }
  s.credential = { token: credential, keypair, expires: expiry(credential) }
}

async function credential(s: CredentialSession, renew: boolean) {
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
  if (s.kind === 'own') return ownCall(method, call)
  for (const renew of [false, true]) {
    const { token, keypair } = await credential(s, renew)
    const { headers } = await createSpaceSigHeaders({
      authorization: `Atproto-Space-Credential ${token}`,
      audience: audience as DidString,
      keypair,
    })
    try {
      return await xrpc(host ?? s.host, method, { ...call, headers: { ...call.headers, ...headers } })
    } catch (e) {
      if (renew || !isCredentialRefused(e)) throw e
    }
  }
  throw new Error('unreachable')
}

const common = (space: string): Common => ({ space, wire: wire(space), authority: space.slice(5).split('/')[0]! })

const toJson = (r: { collection: string; rkey: string; cid: { toString(): string }; record: unknown }): SpaceStoredRecord => ({
  collection: r.collection,
  rkey: r.rkey,
  cid: r.cid.toString(),
  value: lexToJson(r.record as Parameters<typeof lexToJson>[0]),
})

export const spaceHandlers: Pick<
  Handlers,
  'space:connect' | 'space:openOwn' | 'space:readRepo' | 'space:listWriters' | 'space:listRecords' | 'space:disconnect'
> = {
  'space:connect': async ({ space, pds, delegated }) => {
    try {
      const s: CredentialSession = { kind: 'credential', ...common(space), host: pds, delegated: delegated ?? false }
      // The host's refusal (not shared, deleted, suspended) comes from here.
      await authorize(s)
      const id = randomId()
      sessions.set(id, s)
      return { session: id }
    } catch (e) {
      return { error: spaceError(e) }
    }
  },

  'space:openOwn': async ({ space }) => {
    try {
      const s: Session = { kind: 'own', ...common(space) }
      await signedIn()
      const id = randomId()
      sessions.set(id, s)
      return { session: id }
    } catch (e) {
      return { error: spaceError(e) }
    }
  },

  'space:readRepo': async ({ session: id, repo, kemKey }) => {
    try {
      const s = session(id)
      if (s.kind === 'own') {
        const response = await ownCall('com.atproto.space.getRepo', { params: { space: s.wire, repo } })
        const read = await readRepoStar([new Uint8Array(await response.arrayBuffer())])
        if (read.commit.repo !== repo || read.commit.space !== s.wire) {
          await read[Symbol.asyncDispose]()
          return { error: { kind: 'unverified', message: 'the commit is for another repo or space' } }
        }
        const records: SpaceStoredRecord[] = []
        // Draining them all is what checks them against the commit.
        for await (const r of read.records) records.push(toJson(r))
        return { rev: read.commit.rev, records }
      }
      if (!kemKey) return { error: { kind: 'unverified', message: 'no key to check the commit with' } }
      const { keyShare, sharedSecret } = await encapsulate(kemKey as DidString)
      const response = await signed(s, repo, 'com.atproto.space.getRepo', {
        params: { space: s.wire, repo },
        headers: { 'accept-signature': formatMacRequest(COMMIT_MAC_PROFILE, keyShare) },
      })
      const star = new Uint8Array(await response.arrayBuffer())
      const { commit, records } = await verifyRepoStarFull([star], {
        headers: response.headers,
        keyShare,
        sharedSecret,
        space: s.wire as Parameters<typeof verifyRepoStarFull>[1]['space'],
        repo: repo as DidString,
      })
      return { rev: commit.rev, records: records.map(toJson) }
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
}
