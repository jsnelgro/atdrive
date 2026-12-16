// The crypto against Tests/vectors/crypto_vectors.json: the same known answers the Swift client's
// CryptoVectorTests checks, computed independently by Tests/vectors/crypto_vectors.py.

import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'
import { chunkSealing, cryptoHandlers, decryptChunk, driveKey } from '../../src/ts/services/crypto.ts'
import { fromBase64, toBase64, toHex } from '../../src/ts/util/bytes.ts'

type Vectors = { [K in 'space' | 'key' | 'secondKey' | 'keyID' | 'secondKeyID' | 'fingerprint' | 'chunkerSeed' | 'sealing' | 'chunkID' | 'chunk' | 'linkKey' | 'link']: string } & {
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

describe('sealing', () => {
  it("seals with the key it's asked for, and what it seals opens there only", async () => {
    const ring = await cryptoHandlers['crypto:importKeys']({ keys: [v.key, v.secondKey] })
    if ('error' in ring) throw new Error(ring.error)
    const value = JSON.parse(v.sealingRecord.payload) as unknown
    const at = { collection: v.sealingRecord.collection, rkey: v.sealingRecord.rkey }
    const result = await cryptoHandlers['crypto:sealMany']({
      space: v.space,
      records: [{ keyring: ring.keyring, keyID: v.secondKeyID, value, ...at }],
    })
    if ('error' in result) throw new Error(result.error)
    const [sealed] = result.sealed
    expect(sealed!.keyID).toBe(v.secondKeyID)
    // A fresh nonce each time: the same value seals differently.
    const again = await cryptoHandlers['crypto:sealMany']({ space: v.space, records: [{ keyring: ring.keyring, keyID: v.secondKeyID, value, ...at }] })
    if ('error' in again) throw new Error(again.error)
    expect(again.sealed[0]!.sealed).not.toBe(sealed!.sealed)
    const opened = await cryptoHandlers['crypto:unseal']({ keyring: ring.keyring, sealed: sealed!, space: v.space, ...at })
    expect(opened).toEqual({ value })
    expect(await cryptoHandlers['crypto:unseal']({ keyring: ring.keyring, sealed: sealed!, space: v.space, ...at, rkey: 'other' })).toEqual({
      error: 'authenticationFailed',
    })
  })

  it('refuses a key the keyring does not hold', async () => {
    const ring = await cryptoHandlers['crypto:importKeys']({ keys: [v.key] })
    if ('error' in ring) throw new Error(ring.error)
    expect(
      await cryptoHandlers['crypto:sealMany']({
        space: v.space,
        records: [{ keyring: ring.keyring, keyID: v.secondKeyID, collection: 'app.atdrive.node', rkey: 'x', value: {} }],
      }),
    ).toEqual({ error: 'unknownKey' })
  })
})

describe('chunks', () => {
  it('are named and encrypted as the vectors say, and the chunker seeded with the key', async () => {
    const ring = await cryptoHandlers['crypto:importKeys']({ keys: [v.key, v.secondKey] })
    if ('error' in ring) throw new Error(ring.error)
    const sealing = chunkSealing(ring.keyring, v.keyID)!
    expect(toHex(sealing.chunkerSeed)).toBe(v.chunkerSeed)
    const { id, ciphertext } = await sealing.encrypt(new TextEncoder().encode('hello world'))
    expect(toBase64(id)).toBe(v.chunkID)
    expect(toHex(ciphertext)).toBe(v.chunk)
    expect(chunkSealing(ring.keyring, '0000000000000000')).toBeUndefined()
  })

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
