// HPKE, pairing codes and the recovery key against Tests/vectors/crypto_vectors.json, computed
// independently (Python) and checked by the Swift client's CryptoVectorTests.

import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'
import { driveKey, keyringInfo, open, aesKey } from '../../src/ts/services/crypto.ts'
import { fromBase64 } from '../../src/ts/util/bytes.ts'
import { approvalCode, parseRecoveryKey, requestCode } from '../../src/ts/util/codes.ts'
import { importX25519Private, openAuth, publicOf, sealAuth } from '../../src/ts/util/hpke.ts'

type V = Record<'space' | 'key' | 'secondKey' | 'keyID' | 'secondKeyID' | 'devicePrivateKey' | 'sender' | 'enc' | 'ct' | 'request' | 'approval' | 'recovery' | 'recoveryKey' | 'recoveryKeyText', string>
const v = JSON.parse(readFileSync(new URL('../../../Tests/vectors/crypto_vectors.json', import.meta.url), 'utf8')) as V

describe('a keyring wrapped for a device (HPKE auth mode)', () => {
  it('opens with the device key, from the sender', async () => {
    const device = await importX25519Private(fromBase64(v.devicePrivateKey), true)
    const raw = await openAuth(
      device,
      await publicOf(device),
      { sender: fromBase64(v.sender), encapsulatedKey: fromBase64(v.enc), ciphertext: fromBase64(v.ct) },
      keyringInfo(v.space),
    )
    expect((await driveKey(raw.subarray(0, 32))).id).toBe(v.keyID)
    expect((await driveKey(raw.subarray(32))).id).toBe(v.secondKeyID)
  })

  it("doesn't open as another sender's, or another space's", async () => {
    const device = await importX25519Private(fromBase64(v.devicePrivateKey), true)
    const wrapped = { sender: fromBase64(v.sender), encapsulatedKey: fromBase64(v.enc), ciphertext: fromBase64(v.ct) }
    const pub = await publicOf(device)
    await expect(openAuth(device, pub, { ...wrapped, sender: pub }, keyringInfo(v.space))).rejects.toThrow()
    await expect(openAuth(device, pub, wrapped, keyringInfo(v.space + 'x'))).rejects.toThrow()
  })

  it('refuses a low-order sender', async () => {
    const device = await importX25519Private(fromBase64(v.devicePrivateKey), true)
    const zero = new Uint8Array(32) // the identity: every result all zeros
    await expect(
      openAuth(device, await publicOf(device), { sender: zero, encapsulatedKey: fromBase64(v.enc), ciphertext: fromBase64(v.ct) }, keyringInfo(v.space)),
    ).rejects.toThrow()
  })

  it('round-trips: sealed by one device for another', async () => {
    const a = (await crypto.subtle.generateKey({ name: 'X25519' }, true, ['deriveBits'])) as CryptoKeyPair
    const b = (await crypto.subtle.generateKey({ name: 'X25519' }, false, ['deriveBits'])) as CryptoKeyPair
    const aPub = new Uint8Array(await crypto.subtle.exportKey('raw', a.publicKey))
    const bPub = new Uint8Array(await crypto.subtle.exportKey('raw', b.publicKey))
    const wrapped = await sealAuth(a.privateKey, aPub, bPub, new Uint8Array([1, 2, 3]), keyringInfo(v.space))
    expect(Array.from(await openAuth(b.privateKey, bPub, wrapped, keyringInfo(v.space)))).toEqual([1, 2, 3])
  })
})

describe('pairing codes', () => {
  it('are the request and approval codes', async () => {
    const device = await publicOf(await importX25519Private(fromBase64(v.devicePrivateKey), true))
    expect(await requestCode(v.space, device)).toBe(v.request)
    expect(await approvalCode(v.space, fromBase64(v.sender), device)).toBe(v.approval)
  })
})

describe('the recovery key', () => {
  it('reads as typed, with or without dashes, I/L/O read as 1/1/0', async () => {
    expect(Array.from(await parseRecoveryKey(v.recoveryKeyText))).toEqual(Array.from(fromBase64(v.recoveryKey)))
    const sloppy = v.recoveryKeyText.replace(/-/g, ' ').toLowerCase().replace(/1/g, 'l').replace(/0/g, 'o')
    expect(Array.from(await parseRecoveryKey(sloppy))).toEqual(Array.from(fromBase64(v.recoveryKey)))
  })
  it('catches a typo', async () => {
    const typo = (v.recoveryKeyText[0] === '4' ? '5' : '4') + v.recoveryKeyText.slice(1)
    await expect(parseRecoveryKey(typo)).rejects.toThrow('typo')
  })
  it('opens the recovery record', async () => {
    const raw = await parseRecoveryKey(v.recoveryKeyText)
    const keys = await open(await aesKey(raw, 'atdrive recovery wrap v1'), fromBase64(v.recovery), keyringInfo(v.space))
    expect((await driveKey(keys.subarray(0, 32))).id).toBe(v.keyID)
  })
})
