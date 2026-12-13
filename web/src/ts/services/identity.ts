// Resolving DIDs: their PDS, handle and #atproto_kem key, from the PLC directory or did:web; and
// an account's profile (its display name and avatar), from its PDS.

import { isCidForBytes, parseCid } from '@atproto/lex-data'
import type { Handlers } from '../../../generated/ts/services.ts'
import { config } from '../config.ts'
import { toBase64 } from '../util/bytes.ts'
import { XrpcError, xrpc } from './xrpc.ts'

type DidDocument = {
  id?: string
  alsoKnownAs?: string[]
  verificationMethod?: { id: string; type?: string; publicKeyMultibase?: string }[]
  service?: { id: string; type?: string; serviceEndpoint?: string }[]
}

function documentUrl(did: string): string | undefined {
  if (/^did:plc:[a-z2-7]{24}$/.test(did)) return `${config.plcUrl}/${did}`
  const web = /^did:web:([A-Za-z0-9.\-%]+)$/.exec(did)
  if (web) return `https://${decodeURIComponent(web[1]!)}/.well-known/did.json`
  return undefined
}

/** Whether `id` (`#atproto_pds`, or the full `did#atproto_pds`) names `fragment`. */
const named = (id: string, did: string, fragment: string) => id === `#${fragment}` || id === `${did}#${fragment}`

export const identityHandlers: Pick<Handlers, 'identity:resolveDid' | 'identity:profile'> = {
  'identity:resolveDid': async ({ did }) => {
    const url = documentUrl(did)
    if (!url) return { error: { kind: 'invalid', message: `${did} isn't a DID this can resolve` } }
    let response: Response
    try {
      response = await fetch(url)
    } catch {
      return { error: { kind: 'network', message: `couldn't reach ${new URL(url).host}` } }
    }
    if (response.status === 404 || response.status === 410) return { error: { kind: 'notFound' } }
    if (!response.ok) return { error: { kind: 'network', message: `${new URL(url).host} answered ${response.status}` } }
    let doc: DidDocument
    try {
      doc = (await response.json()) as DidDocument
    } catch {
      return { error: { kind: 'invalid', message: 'its DID document isn\'t JSON' } }
    }
    if (doc.id !== did) return { error: { kind: 'invalid', message: 'its DID document is for another DID' } }
    const pds = doc.service?.find((s) => named(s.id, did, 'atproto_pds'))?.serviceEndpoint
    if (!pds || !/^https?:\/\//.test(pds)) return { error: { kind: 'invalid', message: 'it names no PDS' } }
    const kem = doc.verificationMethod?.find((m) => named(m.id, did, 'atproto_kem'))?.publicKeyMultibase
    const handle = doc.alsoKnownAs?.find((a) => a.startsWith('at://'))?.slice(5)
    // A handle is the account's only if it resolves back to the DID: asked of the account's own
    // PDS, which resolves any handle (DNS or HTTPS), so no third party is involved.
    // Unverified (unreachable, or another account's): the DID is shown instead.
    let handleVerified = false
    if (handle) {
      try {
        const answer = await xrpc(pds, 'com.atproto.identity.resolveHandle', { params: { handle } })
        handleVerified = ((await answer.json()) as { did?: string }).did === did
      } catch {
        handleVerified = false
      }
    }
    return {
      did,
      pds,
      handleVerified,
      ...(handle ? { handle } : {}),
      ...(kem ? { kemKey: `did:key:${kem}` } : {}),
    }
  },
  'identity:profile': async ({ did, pds }) => {
    let record: ProfileRecord | undefined
    try {
      const answer = await xrpc(pds, 'com.atproto.repo.getRecord', {
        params: { repo: did, collection: 'app.bsky.actor.profile', rkey: 'self' },
      })
      record = ((await answer.json()) as { value?: ProfileRecord }).value
    } catch (e) {
      // No profile (the PDS answers RecordNotFound): nothing to show, which isn't a problem.
      if (e instanceof XrpcError && e.status < 500) return {}
      return { error: { kind: 'network', message: e instanceof Error ? e.message : String(e) } }
    }
    const name = typeof record?.displayName === 'string' ? record.displayName.trim() : ''
    const avatar = await avatarOf(did, pds, record?.avatar).catch(() => undefined)
    return { ...(name ? { displayName: name } : {}), ...(avatar ? { avatar } : {}) }
  },
}

type Blob = { $type?: string; ref?: { $link?: string }; mimeType?: string; size?: number }
type ProfileRecord = { displayName?: unknown; avatar?: Blob }

/** Image types an avatar may be: shown in an `<img>`, so nothing that could run (no SVG). */
const avatarTypes = new Set(['image/jpeg', 'image/png', 'image/webp'])
const avatarLimit = 1_000_000

/** An avatar blob, from the account's own PDS (no CDN: that would tell another host who's
 * reading), checked against its CID, as a `data:` URL (the CSP's `img-src` takes those). */
async function avatarOf(did: string, pds: string, blob: Blob | undefined): Promise<string | undefined> {
  const cid = blob?.ref?.$link
  const type = blob?.mimeType
  if (!cid || !type || !avatarTypes.has(type) || (blob.size ?? 0) > avatarLimit) return undefined
  const answer = await xrpc(pds, 'com.atproto.sync.getBlob', { params: { did, cid } })
  const bytes = new Uint8Array(await answer.arrayBuffer())
  if (bytes.length > avatarLimit || !(await isCidForBytes(parseCid(cid), bytes))) return undefined
  const base64 = toBase64(bytes)
  return `data:${type};base64,${base64}${'='.repeat((4 - (base64.length % 4)) % 4)}`
}
