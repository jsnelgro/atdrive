// HPKE, pairing codes and the recovery key against Tests/vectors/crypto_vectors.json, computed
// independently (Python) and checked by the Swift client's CryptoVectorTests.

import { readFileSync } from 'node:fs'
import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { driveKey, keyringInfo, open, aesKey } from '../../src/ts/services/crypto.ts'
import { fromBase64 } from '../../src/ts/util/bytes.ts'
import { approvalCode, parseRecoveryKey, requestCode } from '../../src/ts/util/codes.ts'
import { importX25519Private, openAuth, publicOf, sealAuth } from '../../src/ts/util/hpke.ts'
import { assumeNativeX25519, generateX25519, nativeX25519 } from '../../src/ts/util/x25519.ts'

type V = Record<'space' | 'key' | 'secondKey' | 'keyID' | 'secondKeyID' | 'devicePrivateKey' | 'sender' | 'enc' | 'ct' | 'request' | 'approval' | 'recovery' | 'recoveryKey' | 'recoveryKeyText', string>
const v = JSON.parse(readFileSync(new URL('../../../Tests/vectors/crypto_vectors.json', import.meta.url), 'utf8')) as V

// Where the browser has X25519 in WebCrypto, and where it doesn't (Safari before 18.4): the
// fallback in JavaScript has to read and write the same wraps.
describe.each([
  ['in WebCrypto', true],
  ['in JavaScript', false],
])('a keyring wrapped for a device (HPKE auth mode), X25519 %s', (_, native) => {
  beforeAll(() => assumeNativeX25519(native))
  afterAll(() => assumeNativeX25519(undefined))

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
    const a = await generateX25519()
    const b = await generateX25519()
    expect(a.privateKey instanceof Uint8Array).toBe(!native)
    const wrapped = await sealAuth(a.privateKey, a.publicKey, b.publicKey, new Uint8Array([1, 2, 3]), keyringInfo(v.space))
    expect(Array.from(await openAuth(b.privateKey, b.publicKey, wrapped, keyringInfo(v.space)))).toEqual([1, 2, 3])
  })
})

describe('X25519 in WebCrypto and in JavaScript', () => {
  afterAll(() => assumeNativeX25519(undefined))

  it('is in WebCrypto here (Node)', async () => {
    assumeNativeX25519(undefined)
    expect(await nativeX25519()).toBe(true)
  })

  it('agree: sealed by one, opened by the other', async () => {
    assumeNativeX25519(true)
    const web = await generateX25519()
    assumeNativeX25519(false)
    const js = await generateX25519()
    const info = keyringInfo(v.space)
    expect(Array.from(await openAuth(js.privateKey, js.publicKey, await sealAuth(web.privateKey, web.publicKey, js.publicKey, new Uint8Array([4]), info), info))).toEqual([4])
    assumeNativeX25519(true)
    expect(Array.from(await openAuth(web.privateKey, web.publicKey, await sealAuth(js.privateKey, js.publicKey, web.publicKey, new Uint8Array([5]), info), info))).toEqual([5])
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
