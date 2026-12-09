// The crypto against Tests/vectors/crypto_vectors.json: the same known answers the Swift client's
// CryptoVectorTests checks, computed independently by Tests/vectors/crypto_vectors.py.

import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'
import { cryptoHandlers, decryptChunk, driveKey } from '../../src/ts/services/crypto.ts'
import { fromBase64 } from '../../src/ts/util/bytes.ts'

type Vectors = { [K in 'space' | 'key' | 'secondKey' | 'keyID' | 'secondKeyID' | 'fingerprint' | 'sealing' | 'chunkID' | 'chunk' | 'linkKey' | 'link']: string } & {
  sealingRecord: { collection: string; rkey: string; payload: string }
}
const v = JSON.parse(readFileSync(new URL('../../../Tests/vectors/crypto_vectors.json', import.meta.url), 'utf8')) as Vectors

const hex = (s: string) => Uint8Array.from(s.match(/../g)!.map((b) => parseInt(b, 16)))

describe('drive keys', () => {
  it('derive their IDs and fingerprints', async () => {
    const key = await driveKey(fromBase64(v.key))
    expect(key.id).toBe(v.keyID)
    expect(key.fingerprint).toBe(v.fingerprint)
    expect((await driveKey(fromBase64(v.secondKey))).id).toBe(v.secondKeyID)
  })
})

describe('sealed records', () => {
  it('open with the key they name, for their space, collection and record key', async () => {
    const ring = await cryptoHandlers['crypto:importKeys']({ keys: [v.key, v.secondKey] })
    if ('error' in ring) throw new Error(ring.error)
    expect(ring.keys.map((k) => k.id)).toEqual([v.keyID, v.secondKeyID])
    const args = {
      keyring: ring.keyring,
      sealed: { keyID: v.keyID, sealed: v.sealing },
      space: v.space,
      collection: v.sealingRecord.collection,
      rkey: v.sealingRecord.rkey,
    }
    expect(await cryptoHandlers['crypto:unseal'](args)).toEqual({ value: JSON.parse(v.sealingRecord.payload) })
    // Moved to another record, it doesn't open.
    expect(await cryptoHandlers['crypto:unseal']({ ...args, rkey: '3jzfcijpj2z2b' })).toEqual({
      error: 'authenticationFailed',
    })
    expect(await cryptoHandlers['crypto:unseal']({ ...args, sealed: { ...args.sealed, keyID: '0000000000000000' } })).toEqual({
      error: 'unknownKey',
    })
  })
})

describe('chunks', () => {
  it('decrypt with their ID', async () => {
    const plain = await decryptChunk(fromBase64(v.chunkID), hex(v.chunk))
    expect(new TextDecoder().decode(plain)).toBe('hello world')
  })
  it('refuse a changed chunk', async () => {
    const changed = hex(v.chunk)
    changed[0]! ^= 1
    await expect(decryptChunk(fromBase64(v.chunkID), changed)).rejects.toThrow()
  })
})

describe('public links', () => {
  it('open the keyring with the link key', async () => {
    const linkKey = v.linkKey.replace(/\+/g, '-').replace(/\//g, '_')
    const ring = await cryptoHandlers['crypto:openLinkKeyring']({ space: v.space, linkKey, wrapped: v.link })
    if ('error' in ring) throw new Error(ring.error)
    expect(ring.keys.map((k) => k.id)).toEqual([v.keyID, v.secondKeyID])
  })
  it('refuse a wrong key, or the keyring of another space', async () => {
    const wrongKey = await cryptoHandlers['crypto:openLinkKeyring']({ space: v.space, linkKey: v.key, wrapped: v.link })
    expect(wrongKey).toEqual({ error: 'wrongKey' })
    const otherSpace = await cryptoHandlers['crypto:openLinkKeyring']({
      space: v.space.replace('default', 'other'),
      linkKey: v.linkKey,
      wrapped: v.link,
    })
    expect(otherSpace).toEqual({ error: 'wrongKey' })
  })
})
