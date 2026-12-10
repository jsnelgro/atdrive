// Encrypted drives' cryptography (docs/FORMAT.md, "Cryptography"), on WebCrypto. Keys stay
// here, as non-extractable CryptoKeys: Elm holds a keyring's handle and its keys' IDs.

import type { CryptoSealedValue, CryptoUnsealed, Handlers } from '../../../generated/ts/services.ts'
import { buffer, concat, fromBase64, randomId, toHex, utf8 } from '../util/bytes.ts'
import { parseRecoveryKey, RecoveryKeyError } from '../util/codes.ts'
import { openAuth } from '../util/hpke.ts'
import { deviceKey } from './device.ts'

type DriveKey = { id: string; fingerprint: string; sealing: CryptoKey }
const keyrings = new Map<string, DriveKey[]>()
/** The raw keys of keyrings opened with the recovery key, kept only to wrap them for this
 * browser when it enrolls (`device:enroll`), then dropped. */
const raws = new Map<string, Uint8Array>()

/** A keyring's raw keys, if it's one kept for enrolling (and forgets them). */
export function takeRaw(handle: string): Uint8Array | undefined {
  const raw = raws.get(handle)
  raws.delete(handle)
  return raw
}

const hkdfParams = (info: string): HkdfParams => ({
  name: 'HKDF',
  hash: 'SHA-256',
  salt: new Uint8Array(0),
  info: utf8(info),
})

/** HKDF-SHA256 of `ikm` with no salt, `info`, `bits` long: a subkey's bytes. */
export async function hkdf(ikm: CryptoKey, info: string, bits = 256): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.deriveBits(hkdfParams(info), ikm, bits))
}

/** An AES-256-GCM key derived from `ikm` (raw bytes) with HKDF and `info`, non-extractable. */
export async function aesKey(ikm: Uint8Array, info: string, usages: KeyUsage[] = ['decrypt']): Promise<CryptoKey> {
  const base = await crypto.subtle.importKey('raw', buffer(ikm), 'HKDF', false, ['deriveKey'])
  return crypto.subtle.deriveKey(hkdfParams(info), base, { name: 'AES-GCM', length: 256 }, false, usages)
}

/** A drive key from its 32 raw bytes: its ID, fingerprint and record-sealing key. */
export async function driveKey(raw: Uint8Array): Promise<DriveKey> {
  if (raw.length !== 32) throw new Error('a drive key is 32 bytes')
  const base = await crypto.subtle.importKey('raw', buffer(raw), 'HKDF', false, ['deriveBits', 'deriveKey'])
  const [id, fingerprint, sealing] = await Promise.all([
    hkdf(base, 'atdrive key id v1', 64),
    hkdf(base, 'atdrive key fingerprint v1'),
    crypto.subtle.deriveKey(hkdfParams('atdrive record sealing v1'), base, { name: 'AES-GCM', length: 256 }, false, [
      'decrypt',
    ]),
  ])
  return { id: toHex(id), fingerprint: toHex(fingerprint), sealing }
}

/** A drive key's ID, from its raw bytes. */
export async function keyIDOf(raw: Uint8Array): Promise<string> {
  return (await driveKey(raw)).id
}

/** A keyring's raw form: its keys concatenated, oldest first. Duplicates (by ID) are dropped. */
export async function keyring(raw: Uint8Array, keep?: (copy: Uint8Array) => void): Promise<DriveKey[]> {
  if (raw.length === 0 || raw.length % 32 !== 0) throw new Error('a keyring is a whole number of 32-byte keys')
  const keys: DriveKey[] = []
  for (let i = 0; i < raw.length; i += 32) {
    const key = await driveKey(raw.subarray(i, i + 32))
    if (!keys.some((k) => k.id === key.id)) keys.push(key)
  }
  keep?.(raw.slice())
  raw.fill(0)
  return keys
}

function hold(keys: DriveKey[]) {
  const handle = randomId()
  keyrings.set(handle, keys)
  return { keyring: handle, keys: keys.map(({ id, fingerprint }) => ({ id, fingerprint })) }
}

/** `atdrive keyring v2`, the space, each followed by a zero byte: what a keyring is bound to. */
export const keyringInfo = (space: string) => concat(utf8('atdrive keyring v2\0'), utf8(space), new Uint8Array([0]))

/** `atdrive record v2`, the space, collection and record key, each followed by a zero byte. */
export const recordAAD = (space: string, collection: string, rkey: string) =>
  utf8(['atdrive record v2', space, collection, rkey].map((part) => part + '\0').join(''))

/** AES-256-GCM opening of nonce (12 bytes) ‖ ciphertext ‖ tag. */
export async function open(key: CryptoKey, sealed: Uint8Array, aad?: Uint8Array): Promise<Uint8Array> {
  if (sealed.length < 28) throw new Error('too short')
  return new Uint8Array(
    await crypto.subtle.decrypt(
      { name: 'AES-GCM', iv: sealed.slice(0, 12), ...(aad ? { additionalData: buffer(aad) } : {}) },
      key,
      buffer(sealed.subarray(12)),
    ),
  )
}

/** Decrypts a chunk with its ID: the key is HKDF of the ID, the nonce 12 zero bytes. */
export async function decryptChunk(id: Uint8Array, ciphertext: Uint8Array): Promise<Uint8Array> {
  if (id.length !== 32) throw new Error('a chunk ID is 32 bytes')
  const key = await aesKey(id, 'atdrive chunk key v1')
  return new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-GCM', iv: new Uint8Array(12) }, key, buffer(ciphertext)))
}

/** Opens a sealed record with the keyring's key it names (`crypto:unseal`). */
async function unseal(
  handle: string,
  sealed: CryptoSealedValue,
  space: string,
  collection: string,
  rkey: string,
): Promise<CryptoUnsealed> {
  // The newest key with that ID, as the Swift client's `Keyring.key(id:)`.
  const key = keyrings
    .get(handle)
    ?.filter((k) => k.id === sealed.keyID)
    .pop()
  if (!key) return { kind: 'failed', error: 'unknownKey' }
  let plaintext: Uint8Array
  try {
    plaintext = await open(key.sealing, fromBase64(sealed.sealed), recordAAD(space, collection, rkey))
  } catch {
    return { kind: 'failed', error: 'authenticationFailed' }
  }
  try {
    return { kind: 'opened', value: JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(plaintext)) as unknown }
  } catch {
    return { kind: 'failed', error: 'malformed' }
  }
}

export const cryptoHandlers: Pick<
  Handlers,
  | 'crypto:openLinkKeyring'
  | 'crypto:importKeys'
  | 'crypto:unseal'
  | 'crypto:unsealMany'
  | 'crypto:forget'
  | 'crypto:unwrapKeyring'
  | 'crypto:openRecovery'
  | 'crypto:fingerprints'
> = {
  'crypto:fingerprints': ({ keyring: handle }) => (keyrings.get(handle) ?? []).map((k) => k.fingerprint),

  'crypto:unwrapKeyring': async ({ did, space, wrapped }) => {
    const device = await deviceKey(did)
    if (!device) return { error: 'wrongKey' }
    let raw: Uint8Array
    try {
      raw = await openAuth(
        device.privateKey,
        device.publicKey,
        {
          sender: fromBase64(wrapped.sender),
          encapsulatedKey: fromBase64(wrapped.encapsulatedKey),
          ciphertext: fromBase64(wrapped.ciphertext),
        },
        keyringInfo(space),
      )
    } catch {
      return { error: 'wrongKey' }
    }
    try {
      return hold(await keyring(raw))
    } catch {
      return { error: 'invalidKey' }
    }
  },

  'crypto:openRecovery': async ({ space, recoveryKey, wrapped }) => {
    let raw: Uint8Array
    try {
      const key = await aesKey(await parseRecoveryKey(recoveryKey), 'atdrive recovery wrap v1')
      raw = await open(key, fromBase64(wrapped), keyringInfo(space))
    } catch (e) {
      return { error: e instanceof RecoveryKeyError ? (e.kind === 'typo' ? 'typo' : 'notARecoveryKey') : 'notThisDrive' }
    }
    try {
      let kept: Uint8Array | undefined
      const held = hold(await keyring(raw, (copy) => (kept = copy)))
      raws.set(held.keyring, kept!)
      return held
    } catch {
      return { error: 'notThisDrive' }
    }
  },

  'crypto:openLinkKeyring': async ({ space, linkKey, wrapped }) => {
    let raw: Uint8Array
    try {
      const key = await aesKey(fromBase64(linkKey), 'atdrive link key v1')
      raw = await open(key, fromBase64(wrapped), keyringInfo(space))
    } catch {
      return { error: 'wrongKey' }
    }
    try {
      return hold(await keyring(raw))
    } catch {
      return { error: 'invalidKey' }
    }
  },

  'crypto:importKeys': async ({ keys }) => {
    try {
      return hold(await keyring(concat(...keys.map(fromBase64))))
    } catch {
      return { error: 'invalidKey' }
    }
  },

  'crypto:unseal': async ({ keyring, sealed, space, collection, rkey }) => {
    const r = await unseal(keyring, sealed, space, collection, rkey)
    return r.kind === 'opened' ? { value: r.value } : { error: r.error }
  },

  'crypto:unsealMany': ({ space, records }) =>
    Promise.all(records.map((r) => unseal(r.keyring, r.sealed, space, r.collection, r.rkey))),

  'crypto:forget': ({ keyring: handle }) => {
    keyrings.delete(handle)
    raws.get(handle)?.fill(0)
    raws.delete(handle)
  },
}
