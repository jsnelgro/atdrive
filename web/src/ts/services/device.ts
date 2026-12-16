// This browser as a device of an encrypted drive: its key pair (X25519, made here and kept in
// IndexedDB), its record in the drive, and what it trusts (decided in Elm, `Drive.Keys`; kept
// here). Per account: signing out deletes it all.
//
// The private key is kept as a non-extractable WebCrypto key where the browser can: where it has
// X25519 and reads the key back from IndexedDB. Where it can't (Safari before 18.4 has no X25519;
// Safari 26 stores one but reads it back as null, WebKit bug 328001), the key is raw bytes
// (`x25519.ts`), kept sealed with a non-extractable AES-GCM key beside it, as WebCrypto keeps its
// own keys in IndexedDB.

import type { DeviceIdentity, DeviceTrust, Handlers } from '../../../generated/ts/services.ts'
import { concat, fromBase64, toBase64, utf8 } from '../util/bytes.ts'
import { approvalCode, requestCode } from '../util/codes.ts'
import { sealAuth } from '../util/hpke.ts'
import { tid } from '../util/tid.ts'
import { generateX25519, generateX25519Bytes, nativeX25519, type X25519Private } from '../util/x25519.ts'
import { aesKey, keyIDOf, keyringInfo, recordAAD, takeRaw } from './crypto.ts'
import { ownCall, wire } from './space.ts'
import { XrpcError } from './xrpc.ts'

export const DEVICE_DB = 'atdrive-device'

/** This browser's device for an account. */
type Device = { id: string; name: string; publicKey: Uint8Array; privateKey: X25519Private }

/** The private key as kept: a WebCrypto key, or raw bytes sealed with one (AES-256-GCM). */
type Kept =
  | { privateKey: CryptoKey }
  | { sealedKey: { key: CryptoKey; nonce: Uint8Array; ciphertext: Uint8Array } }
type Stored = { id: string; name: string; publicKey: Uint8Array } & Kept

let db: Promise<IDBDatabase> | undefined
/** Forgotten (signed out) in this worker: nothing still running makes the database anew. */
let forgotten = false
function open(): Promise<IDBDatabase> {
  if (forgotten) return Promise.reject(new Error('signed out'))
  db ??= new Promise((resolve, reject) => {
    const request = indexedDB.open(DEVICE_DB, 1)
    request.onupgradeneeded = () => {
      request.result.createObjectStore('identity')
      request.result.createObjectStore('trust')
    }
    request.onsuccess = () => {
      request.result.onversionchange = () => {
        request.result.close()
        db = undefined
      }
      resolve(request.result)
    }
    request.onerror = () => reject(request.error)
  })
  return db
}

async function run<T>(store: string, mode: IDBTransactionMode, f: (s: IDBObjectStore) => IDBRequest<T>): Promise<T> {
  const database = await open()
  return new Promise((resolve, reject) => {
    const request = f(database.transaction(store, mode).objectStore(store))
    request.onsuccess = () => resolve(request.result)
    request.onerror = () => reject(request.error)
  })
}

/** "Chrome on a Mac": what this device is called while it waits to be approved. */
export function deviceName(): string {
  const ua = navigator.userAgent
  const browser = /Edg\//.test(ua) ? 'Edge' : /Firefox\//.test(ua) ? 'Firefox' : /Chrome\//.test(ua) ? 'Chrome' : /Safari\//.test(ua) ? 'Safari' : 'A browser'
  const os = /iPhone|iPad/.test(ua) ? 'an iPhone or iPad' : /Mac OS X/.test(ua) ? 'a Mac' : /Android/.test(ua) ? 'Android' : /Windows/.test(ua) ? 'Windows' : /Linux/.test(ua) ? 'Linux' : ''
  return os ? `${browser} on ${os}` : browser
}

/** What a sealed device key is bound to: its account and its public key. */
const sealedKeyAAD = (did: string, publicKey: Uint8Array) => concat(utf8(`atdrive device key ${did} `), publicKey)

/** The device as stored, its private key ready to use; none if it isn't there or its key can't be
 * read back. */
async function opened(did: string, stored: Stored | undefined): Promise<Device | undefined> {
  if (!stored || !(stored.publicKey instanceof Uint8Array)) return undefined
  const { id, name, publicKey } = stored
  if ('privateKey' in stored) return stored.privateKey instanceof CryptoKey ? { id, name, publicKey, privateKey: stored.privateKey } : undefined
  const sealed = stored.sealedKey
  if (!(sealed?.key instanceof CryptoKey)) return undefined
  const privateKey = new Uint8Array(
    await crypto.subtle.decrypt(
      { name: 'AES-GCM', iv: sealed.nonce as BufferSource, additionalData: sealedKeyAAD(did, publicKey) as BufferSource },
      sealed.key,
      sealed.ciphertext as BufferSource,
    ),
  )
  return { id, name, publicKey, privateKey }
}

const read = async (did: string) => opened(did, await run<Stored | undefined>('identity', 'readonly', (s) => s.get(did)))

/** This browser's device for `did`, made the first time. A device whose key can't be read back
 * (lost to the browser) is made anew: it asks to be approved again, as another device. */
async function identity(did: string): Promise<Device> {
  const found = await read(did)
  if (found) return found
  const id = tid()
  const name = deviceName()
  if (await nativeX25519()) {
    const { privateKey, publicKey } = await generateX25519()
    if (privateKey instanceof CryptoKey) await run('identity', 'readwrite', (s) => s.put({ id, name, publicKey, privateKey } satisfies Stored, did))
    const back = await read(did)
    if (back?.id === id) return back
  }
  // Raw bytes, sealed with a WebCrypto key this browser does keep.
  const pair = generateX25519Bytes()
  const key = await crypto.subtle.generateKey({ name: 'AES-GCM', length: 256 }, false, ['encrypt', 'decrypt'])
  const nonce = crypto.getRandomValues(new Uint8Array(12))
  const ciphertext = new Uint8Array(
    await crypto.subtle.encrypt(
      { name: 'AES-GCM', iv: nonce as BufferSource, additionalData: sealedKeyAAD(did, pair.publicKey) as BufferSource },
      key,
      pair.privateKey as BufferSource,
    ),
  )
  await run('identity', 'readwrite', (s) => s.put({ id, name, publicKey: pair.publicKey, sealedKey: { key, nonce, ciphertext } } satisfies Stored, did))
  const back = await read(did)
  if (back?.id !== id) throw new Error("this browser can't keep a device key")
  return back
}

/** The device key for `did`, for unwrapping (crypto:unwrapKeyring); none if never made. */
export async function deviceKey(did: string): Promise<{ privateKey: X25519Private; publicKey: Uint8Array } | undefined> {
  return read(did)
}

/** Signed in again, in this worker. */
export function rememberDevices(): void {
  forgotten = false
}

/** Forgets every device of this browser (signing out). */
export async function forgetDevices(): Promise<void> {
  forgotten = true
  ;(await db)?.close()
  db = undefined
  await new Promise<void>((resolve) => {
    const request = indexedDB.deleteDatabase(DEVICE_DB)
    request.onsuccess = request.onerror = () => resolve()
  })
}

const view = (d: Device): DeviceIdentity => ({ id: d.id, publicKey: toBase64(d.publicKey), name: d.name })

function deviceError(e: unknown) {
  const message = e instanceof Error ? e.message : String(e)
  if (e instanceof XrpcError && (e.status === 401 || e.status === 403 || /scope|permission|InsufficientScope/i.test(message)))
    return { kind: 'notAllowed' as const, message }
  return { kind: 'failed' as const, message }
}

async function putDevice(did: string, space: string, id: string, record: Record<string, unknown>) {
  await ownCall('com.atproto.space.putRecord', {
    body: { space: wire(space), repo: did, collection: 'app.atdrive.device', rkey: id, record, validate: false },
  })
}

export const deviceHandlers: Pick<
  Handlers,
  'device:identity' | 'device:trust' | 'device:saveTrust' | 'device:codes' | 'device:request' | 'device:enroll'
> = {
  'device:identity': async ({ did }) => view(await identity(did)),

  'device:trust': async ({ did, space }) =>
    (await run<DeviceTrust | undefined>('trust', 'readonly', (s) => s.get(`${did} ${space}`))) ?? null,

  'device:saveTrust': async ({ did, space, trust }) => {
    await run('trust', 'readwrite', (s) => s.put(trust, `${did} ${space}`))
  },

  'device:codes': async ({ space, device, approver }) => ({
    request: await requestCode(space, fromBase64(device)),
    ...(approver ? { approval: await approvalCode(space, fromBase64(approver), fromBase64(device)) } : {}),
  }),

  'device:request': async ({ did, space }) => {
    try {
      const me = await identity(did)
      await putDevice(did, space, me.id, {
        $type: 'app.atdrive.device',
        name: me.name,
        publicKey: { $bytes: toBase64(me.publicKey) },
        createdAt: new Date().toISOString(),
      })
      // What it trusted there starts over: a new request is a new device as far as the drive goes.
      await run('trust', 'readwrite', (s) => s.delete(`${did} ${space}`))
    } catch (e) {
      return { error: deviceError(e) }
    }
  },

  'device:enroll': async ({ did, space, keyring }) => {
    const raw = takeRaw(keyring)
    if (!raw) return { error: { kind: 'failed', message: "that keyring wasn't opened with the recovery key" } }
    try {
      const me = await identity(did)
      // Wrapped by this device for itself, as the Swift client does after the recovery key.
      const wrapped = await sealAuth(me.privateKey, me.publicKey, me.publicKey, raw, keyringInfo(space))
      // Its membership, sealed with the current (newest) key for this record (the roster).
      const current = raw.subarray(raw.length - 32)
      const keyID = await keyIDOf(current)
      const sealing = await aesKey(current, 'atdrive record sealing v1', ['encrypt'])
      const nonce = crypto.getRandomValues(new Uint8Array(12))
      const member = JSON.stringify({ id: me.id, name: me.name, publicKey: { $bytes: toBase64(me.publicKey) } })
      const sealed = new Uint8Array(
        await crypto.subtle.encrypt(
          { name: 'AES-GCM', iv: nonce, additionalData: recordAAD(space, 'app.atdrive.device', me.id) as BufferSource },
          sealing,
          utf8(member) as BufferSource,
        ),
      )
      await putDevice(did, space, me.id, {
        $type: 'app.atdrive.device',
        publicKey: { $bytes: toBase64(me.publicKey) },
        keyring: {
          sender: { $bytes: toBase64(wrapped.sender) },
          encapsulatedKey: { $bytes: toBase64(wrapped.encapsulatedKey) },
          ciphertext: { $bytes: toBase64(wrapped.ciphertext) },
        },
        member: { keyID, sealed: { $bytes: toBase64(concat(nonce, sealed)) } },
        createdAt: new Date().toISOString(),
      })
      await run('trust', 'readwrite', (s) => s.delete(`${did} ${space}`))
    } catch (e) {
      return { error: deviceError(e) }
    } finally {
      raw.fill(0)
    }
  },
}
