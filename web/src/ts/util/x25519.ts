// X25519 on WebCrypto where the browser has it, and in JavaScript (@noble/curves) where it
// doesn't. Safari has X25519 in WebCrypto only from 18.4 (iOS 18.4), and before that refuses it
// with a bare NotSupportedError; an iPhone that hasn't updated can't otherwise be a device of an
// encrypted drive at all.
//
// A private key is a WebCrypto key (non-extractable, where it can be) or, in the fallback, its 32
// raw bytes. Only this file and `hpke.ts` look at which.

import { x25519 } from '@noble/curves/ed25519.js'
import { buffer, concat } from './bytes.ts'

export type X25519Private = CryptoKey | Uint8Array

export type X25519Pair = { privateKey: X25519Private; publicKey: Uint8Array }

let native: Promise<boolean> | undefined

/** Whether this browser's WebCrypto does X25519: makes a key, exports its public half and agrees
 * with itself, as every use here does. Asked once. */
export function nativeX25519(): Promise<boolean> {
  native ??= (async () => {
    try {
      const pair = await webcryptoPair(false)
      await webcryptoDH(pair.privateKey as CryptoKey, pair.publicKey)
      return true
    } catch {
      return false
    }
  })()
  return native
}

/** For tests: as if WebCrypto had (or didn't have) X25519. */
export function assumeNativeX25519(has: boolean | undefined): void {
  native = has === undefined ? undefined : Promise.resolve(has)
}

async function webcryptoPair(extractable: boolean): Promise<X25519Pair> {
  const pair = (await crypto.subtle.generateKey({ name: 'X25519' }, extractable, ['deriveBits'])) as CryptoKeyPair
  return { privateKey: pair.privateKey, publicKey: new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey)) }
}

async function webcryptoDH(privateKey: CryptoKey, publicKey: Uint8Array): Promise<Uint8Array> {
  const pub = await crypto.subtle.importKey('raw', buffer(publicKey), { name: 'X25519' }, true, [])
  return new Uint8Array(await crypto.subtle.deriveBits({ name: 'X25519', public: pub }, privateKey, 256))
}

/** A new key pair: a WebCrypto key (non-extractable unless asked) where the browser has X25519,
 * raw bytes where it doesn't. */
export async function generateX25519(extractable = false): Promise<X25519Pair> {
  if (await nativeX25519()) return webcryptoPair(extractable)
  const secretKey = x25519.utils.randomSecretKey()
  return { privateKey: secretKey, publicKey: x25519.getPublicKey(secretKey) }
}

/** A new key pair in raw bytes, whatever the browser has: for storing where a WebCrypto X25519
 * key can't be (`device.ts`). */
export function generateX25519Bytes(): { privateKey: Uint8Array; publicKey: Uint8Array } {
  const secretKey = x25519.utils.randomSecretKey()
  return { privateKey: secretKey, publicKey: x25519.getPublicKey(secretKey) }
}

/** The raw shared secret. Doesn't check for an all-zero result: `hpke.ts` does. */
export async function x25519Shared(privateKey: X25519Private, publicKey: Uint8Array): Promise<Uint8Array> {
  if (privateKey instanceof Uint8Array) return x25519.getSharedSecret(privateKey, publicKey)
  return webcryptoDH(privateKey, publicKey)
}

/** An X25519 private key from its 32 raw bytes: a WebCrypto key (PKCS #8, which is what
 * WebCrypto imports) where the browser has X25519, a copy of the bytes where it doesn't. */
export async function importX25519Private(raw: Uint8Array, extractable = false): Promise<X25519Private> {
  if (!(await nativeX25519())) return raw.slice()
  const prefix = new Uint8Array([0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x6e, 0x04, 0x22, 0x04, 0x20])
  return crypto.subtle.importKey('pkcs8', buffer(concat(prefix, raw)), { name: 'X25519' }, extractable, ['deriveBits'])
}

/** Its raw public key, from a private key that's bytes or was made extractable just for that
 * (tests). */
export async function publicOf(privateKey: X25519Private): Promise<Uint8Array> {
  if (privateKey instanceof Uint8Array) return x25519.getPublicKey(privateKey)
  const jwk = await crypto.subtle.exportKey('jwk', privateKey)
  const x = jwk.x!.replace(/-/g, '+').replace(/_/g, '/')
  return Uint8Array.from(atob(x + '='.repeat((4 - (x.length % 4)) % 4)), (c) => c.charCodeAt(0))
}
