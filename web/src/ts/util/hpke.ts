// HPKE (RFC 9180) in auth mode, on WebCrypto: DHKEM(X25519, HKDF-SHA256), HKDF-SHA256,
// AES-256-GCM, single-shot, no associated data. What a device's keyring is wrapped with
// (docs/FORMAT.md, "Device keys and the keyring"; `KeyWrapping` in the Swift client). The
// recipient's private key is a WebCrypto key, and can be non-extractable.
//
// Low-order keys are refused (RFC 9180 7.1.4): an all-zero Diffie-Hellman result would make
// every secret in the wrap known to whoever made it.

import { buffer, concat, utf8 } from './bytes.ts'

const KEM_ID = 0x0020
const KDF_ID = 0x0001
const AEAD_ID = 0x0002
const u16 = (n: number) => new Uint8Array([n >> 8, n & 0xff])
const kemSuite = concat(utf8('KEM'), u16(KEM_ID))
const hpkeSuite = concat(utf8('HPKE'), u16(KEM_ID), u16(KDF_ID), u16(AEAD_ID))
const MODE_AUTH = 0x02

async function hmac(key: Uint8Array, data: Uint8Array): Promise<Uint8Array> {
  // An empty salt is HMAC with a zero key of the hash's length (RFC 5869), which is what HMAC
  // with an empty key is anyway; WebCrypto just won't take an empty one.
  const k = await crypto.subtle.importKey(
    'raw',
    buffer(key.length ? key : new Uint8Array(32)),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  )
  return new Uint8Array(await crypto.subtle.sign('HMAC', k, buffer(data)))
}

const extract = (salt: Uint8Array, ikm: Uint8Array) => hmac(salt, ikm)

async function expand(prk: Uint8Array, info: Uint8Array, length: number): Promise<Uint8Array> {
  let out: Uint8Array = new Uint8Array(0)
  let previous: Uint8Array = new Uint8Array(0)
  for (let i = 1; out.length < length; i++) {
    previous = await hmac(prk, concat(previous, info, new Uint8Array([i])))
    out = concat(out, previous)
  }
  return out.slice(0, length)
}

const labeledExtract = (suite: Uint8Array, salt: Uint8Array, label: string, ikm: Uint8Array) =>
  extract(salt, concat(utf8('HPKE-v1'), suite, utf8(label), ikm))

const labeledExpand = (suite: Uint8Array, prk: Uint8Array, label: string, info: Uint8Array, length: number) =>
  expand(prk, concat(u16(length), utf8('HPKE-v1'), suite, utf8(label), info), length)

/** X25519, refusing a low-order public key (an all-zero result). */
async function dh(privateKey: CryptoKey, publicKey: Uint8Array): Promise<Uint8Array> {
  let shared: Uint8Array
  try {
    const pub = await crypto.subtle.importKey('raw', buffer(publicKey), { name: 'X25519' }, true, [])
    shared = new Uint8Array(await crypto.subtle.deriveBits({ name: 'X25519', public: pub }, privateKey, 256))
  } catch {
    throw new Error('not a usable X25519 key')
  }
  if (shared.every((b) => b === 0)) throw new Error('a low-order X25519 key')
  return shared
}

async function keySchedule(sharedSecret: Uint8Array, info: Uint8Array) {
  const empty = new Uint8Array(0)
  const context = concat(
    new Uint8Array([MODE_AUTH]),
    await labeledExtract(hpkeSuite, empty, 'psk_id_hash', empty),
    await labeledExtract(hpkeSuite, empty, 'info_hash', info),
  )
  const secret = await labeledExtract(hpkeSuite, sharedSecret, 'secret', empty)
  return {
    key: await labeledExpand(hpkeSuite, secret, 'key', context, 32),
    nonce: await labeledExpand(hpkeSuite, secret, 'base_nonce', context, 12),
  }
}

async function sharedSecret(dhs: Uint8Array, kemContext: Uint8Array): Promise<Uint8Array> {
  const prk = await labeledExtract(kemSuite, new Uint8Array(0), 'eae_prk', dhs)
  return labeledExpand(kemSuite, prk, 'shared_secret', kemContext, 32)
}

export type Wrapped = { sender: Uint8Array; encapsulatedKey: Uint8Array; ciphertext: Uint8Array }

/** Opens what `sender` sealed for the holder of `recipient` (its public key `recipientPublic`). */
export async function openAuth(
  recipient: CryptoKey,
  recipientPublic: Uint8Array,
  wrapped: Wrapped,
  info: Uint8Array,
): Promise<Uint8Array> {
  const dhs = concat(await dh(recipient, wrapped.encapsulatedKey), await dh(recipient, wrapped.sender))
  const secret = await sharedSecret(dhs, concat(wrapped.encapsulatedKey, recipientPublic, wrapped.sender))
  const { key, nonce } = await keySchedule(secret, info)
  const aes = await crypto.subtle.importKey('raw', buffer(key), 'AES-GCM', false, ['decrypt'])
  return new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-GCM', iv: buffer(nonce) }, aes, buffer(wrapped.ciphertext)))
}

/** Seals `plaintext` for `recipientPublic`, authenticated as the holder of `sender`. */
export async function sealAuth(
  sender: CryptoKey,
  senderPublic: Uint8Array,
  recipientPublic: Uint8Array,
  plaintext: Uint8Array,
  info: Uint8Array,
): Promise<Wrapped> {
  const ephemeral = (await crypto.subtle.generateKey({ name: 'X25519' }, true, ['deriveBits'])) as CryptoKeyPair
  const enc = new Uint8Array(await crypto.subtle.exportKey('raw', ephemeral.publicKey))
  const dhs = concat(await dh(ephemeral.privateKey, recipientPublic), await dh(sender, recipientPublic))
  const secret = await sharedSecret(dhs, concat(enc, recipientPublic, senderPublic))
  const { key, nonce } = await keySchedule(secret, info)
  const aes = await crypto.subtle.importKey('raw', buffer(key), 'AES-GCM', false, ['encrypt'])
  const ciphertext = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv: buffer(nonce) }, aes, buffer(plaintext)))
  return { sender: senderPublic, encapsulatedKey: enc, ciphertext }
}

/** An X25519 private key from its 32 raw bytes (PKCS #8, which is what WebCrypto imports). */
export async function importX25519Private(raw: Uint8Array, extractable = false): Promise<CryptoKey> {
  const prefix = new Uint8Array([0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x6e, 0x04, 0x22, 0x04, 0x20])
  return crypto.subtle.importKey('pkcs8', buffer(concat(prefix, raw)), { name: 'X25519' }, extractable, ['deriveBits'])
}

/** Its raw public key, from a private key made extractable just for that (tests). */
export async function publicOf(privateKey: CryptoKey): Promise<Uint8Array> {
  const jwk = await crypto.subtle.exportKey('jwk', privateKey)
  const x = jwk.x!.replace(/-/g, '+').replace(/_/g, '/')
  return Uint8Array.from(atob(x + '='.repeat((4 - (x.length % 4)) % 4)), (c) => c.charCodeAt(0))
}
