// This browser as a device of an encrypted drive: its key pair (X25519, the private key
// non-extractable, made here and kept in IndexedDB), its record in the drive, and what it trusts
// (decided in Elm, `Drive.Keys`; kept here). Per account: signing out deletes it all.

import type { DeviceIdentity, DeviceTrust, Handlers } from '../../../generated/ts/services.ts'
import { concat, fromBase64, toBase64, utf8 } from '../util/bytes.ts'
import { approvalCode, requestCode } from '../util/codes.ts'
import { sealAuth } from '../util/hpke.ts'
import { aesKey, keyIDOf, keyringInfo, recordAAD, takeRaw } from './crypto.ts'
import { ownCall, wire } from './space.ts'
import { XrpcError } from './xrpc.ts'

export const DEVICE_DB = 'atdrive-device'

type Stored = { id: string; name: string; publicKey: Uint8Array; privateKey: CryptoKey }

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

/** A TID (the atproto timestamp ID): microseconds and 10 random bits, in base32-sortable. */
function tid(): string {
  const alphabet = '234567abcdefghijklmnopqrstuvwxyz'
  let n = (BigInt(Date.now()) * 1000n) << 10n | BigInt(crypto.getRandomValues(new Uint16Array(1))[0]! & 0x3ff)
  let out = ''
  for (let i = 0; i < 13; i++) {
    out = alphabet[Number(n & 31n)]! + out
    n >>= 5n
  }
  return out
}

/** "Chrome on a Mac": what this device is called while it waits to be approved. */
function deviceName(): string {
  const ua = navigator.userAgent
  const browser = /Edg\//.test(ua) ? 'Edge' : /Firefox\//.test(ua) ? 'Firefox' : /Chrome\//.test(ua) ? 'Chrome' : /Safari\//.test(ua) ? 'Safari' : 'A browser'
  const os = /iPhone|iPad/.test(ua) ? 'an iPhone or iPad' : /Mac OS X/.test(ua) ? 'a Mac' : /Android/.test(ua) ? 'Android' : /Windows/.test(ua) ? 'Windows' : /Linux/.test(ua) ? 'Linux' : ''
  return os ? `${browser} on ${os}` : browser
}

/** This browser's device for `did`, made the first time. */
async function identity(did: string): Promise<Stored> {
  const found = await run<Stored | undefined>('identity', 'readonly', (s) => s.get(did))
  if (found) return found
  const pair = (await crypto.subtle.generateKey({ name: 'X25519' }, false, ['deriveBits'])) as CryptoKeyPair
  const made: Stored = {
    id: tid(),
    name: deviceName(),
    publicKey: new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey)),
    privateKey: pair.privateKey,
  }
  await run('identity', 'readwrite', (s) => s.put(made, did))
  return made
}

/** The device key for `did`, for unwrapping (crypto:unwrapKeyring); none if never made. */
export async function deviceKey(did: string): Promise<{ privateKey: CryptoKey; publicKey: Uint8Array } | undefined> {
  return run<Stored | undefined>('identity', 'readonly', (s) => s.get(did))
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

const view = (d: Stored): DeviceIdentity => ({ id: d.id, publicKey: toBase64(d.publicKey), name: d.name })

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
