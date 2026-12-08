// Reading someone else's space (0016, "Credential flow"), as `SpaceCredentials` does in the
// Swift client, with the reference implementation's own code for what it signs and verifies
// (`@atproto/space`):
//
// 1. `authorizeSpaceSync` at the space's host trades a delegation token (none, signed out, which
//    only a public space lets through) for a credential bound to a fresh P-256 key.
// 2. Each read carries the credential and a signature over it and its audience (RFC 9421).
// 3. A whole repo comes as a STAR archive; its commit is checked with the MAC the host returns
//    (keyed through the owner's #atproto_kem key), and every record's CID against the commit.
//
// Nothing revokes a credential on the reference PDS: one keeps working until it expires. Elm
// decides when to ask again; here a credential is renewed when it's about to expire, or once
// when the host refuses it.

import { P256Keypair } from '@atproto/crypto'
import { lexToJson } from '@atproto/lex-json'
import {
  COMMIT_MAC_PROFILE,
  createSpaceSigHeaders,
  encapsulate,
  formatMacRequest,
  verifyRepoStarFull,
} from '@atproto/space'
import type { Handlers } from '../../../generated/ts/services.ts'
import { fromBase64, randomId } from '../util/bytes.ts'
import { isCredentialRefused, spaceError, xrpc, type Call } from './xrpc.ts'

type DidString = `did:${string}:${string}`

export type Session = {
  /** The space's `at://` address, and the form the PDS takes in parameters (`at:space/…`). */
  space: string
  wire: string
  authority: string
  /** The space's host: its authority's PDS. */
  host: string
  credential?: { token: string; keypair: P256Keypair; expires: number }
  renewing?: Promise<void>
}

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

async function authorize(s: Session): Promise<void> {
  // A new key for each credential (0016, "Credential key binding").
  const keypair = await P256Keypair.create()
  const response = await xrpc(s.host, 'com.atproto.space.authorizeSpaceSync', {
    body: { space: s.wire, credentialKey: keypair.did() },
  })
  const { credential } = (await response.json()) as { credential: string }
  s.credential = { token: credential, keypair, expires: expiry(credential) }
}

async function credential(s: Session, renew: boolean) {
  if (!renew && s.credential && s.credential.expires - Date.now() > 30_000) return s.credential
  s.renewing ??= authorize(s).finally(() => {
    s.renewing = undefined
  })
  await s.renewing
  return s.credential!
}

/**
 * A request to the space's host for `audience`'s repo, signed with the session's credential;
 * renewed once if the host refuses it.
 */
export async function signed(s: Session, audience: string, method: string, call: Call = {}): Promise<Response> {
  for (const renew of [false, true]) {
    const { token, keypair } = await credential(s, renew)
    const { headers } = await createSpaceSigHeaders({
      authorization: `Atproto-Space-Credential ${token}`,
      audience: audience as DidString,
      keypair,
    })
    try {
      return await xrpc(s.host, method, { ...call, headers: { ...call.headers, ...headers } })
    } catch (e) {
      if (renew || !isCredentialRefused(e)) throw e
    }
  }
  throw new Error('unreachable')
}

export const spaceHandlers: Pick<Handlers, 'space:connect' | 'space:readRepo' | 'space:disconnect'> = {
  'space:connect': async ({ space, pds }) => {
    try {
      const s: Session = { space, wire: wire(space), authority: space.slice(5).split('/')[0]!, host: pds }
      // The host's refusal (not shared, deleted, suspended) comes from here.
      await authorize(s)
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
      return {
        rev: commit.rev,
        records: records.map((r) => ({
          collection: r.collection,
          rkey: r.rkey,
          cid: r.cid.toString(),
          value: lexToJson(r.record as Parameters<typeof lexToJson>[0]),
        })),
      }
    } catch (e) {
      return { error: spaceError(e) }
    }
  },

  'space:disconnect': ({ session: id }) => {
    sessions.delete(id)
  },
}
