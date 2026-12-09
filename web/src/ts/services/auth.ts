// Signing in, in the worker: atproto OAuth's client (`@atproto/oauth-client`) with what
// `BrowserOAuthClient` gives it, minus the window: WebCrypto for keys (the DPoP key is
// non-extractable), Web Locks so tabs don't refresh a token at once, and IndexedDB for the
// session. The page only goes to the sign-in page and comes back (`/oauth/callback`).

import { OAuthClient, type OAuthSession, WebcryptoKey } from '@atproto/oauth-client-browser'
import type { Handlers } from '../../../generated/ts/services.ts'
import { config } from '../config.ts'
import { clientMetadata } from '../oauthMetadata.ts'
import { forgetDevices, rememberDevices } from './device.ts'

// MARK: Storage

const DB_NAME = 'atdrive-auth'
const STORES = ['state', 'session', 'dpopNonce', 'account'] as const
type StoreName = (typeof STORES)[number]

let db: Promise<IDBDatabase> | undefined
function open(): Promise<IDBDatabase> {
  db ??= new Promise((resolve, reject) => {
    const request = indexedDB.open(DB_NAME, 1)
    request.onupgradeneeded = () => {
      for (const name of STORES) request.result.createObjectStore(name)
    }
    request.onsuccess = () => {
      // Signing out deletes the database: any connection still open closes itself rather than
      // block that.
      request.result.onversionchange = () => request.result.close()
      resolve(request.result)
    }
    request.onerror = () => reject(request.error)
  })
  return db
}

async function run<T>(store: StoreName, mode: IDBTransactionMode, f: (s: IDBObjectStore) => IDBRequest<T>): Promise<T> {
  const database = await open()
  return new Promise((resolve, reject) => {
    const request = f(database.transaction(store, mode).objectStore(store))
    request.onsuccess = () => resolve(request.result)
    request.onerror = () => reject(request.error)
  })
}

type Stored<T> = { value: T; expiresAt?: number }

/** A store of `T` in IndexedDB, through `encode`/`decode` (a key pair is stored as CryptoKeys,
 * which IndexedDB keeps as they are: non-extractable stays non-extractable). */
function store<T, E>(name: StoreName, encode: (v: T) => E, decode: (e: E) => T | Promise<T>, lifetime?: number) {
  return {
    async get(key: string): Promise<T | undefined> {
      const item = await run<Stored<E> | undefined>(name, 'readonly', (s) => s.get(key))
      if (!item) return undefined
      if (item.expiresAt !== undefined && item.expiresAt < Date.now()) {
        await run(name, 'readwrite', (s) => s.delete(key))
        return undefined
      }
      return decode(item.value)
    },
    async set(key: string, value: T): Promise<void> {
      const item: Stored<E> = { value: encode(value), ...(lifetime ? { expiresAt: Date.now() + lifetime } : {}) }
      await run(name, 'readwrite', (s) => s.put(item, key))
    },
    async del(key: string): Promise<void> {
      await run(name, 'readwrite', (s) => s.delete(key))
    },
  }
}

type WithKey = { dpopKey: WebcryptoKey }
const encodeKey = <T extends WithKey>({ dpopKey, ...rest }: T) => ({
  ...rest,
  dpopKey: { keyId: dpopKey.kid!, keyPair: dpopKey.cryptoKeyPair },
})
const decodeKey = async <T extends WithKey>({
  dpopKey,
  ...rest
}: Omit<T, 'dpopKey'> & { dpopKey: { keyId: string; keyPair: CryptoKeyPair } }) =>
  ({ ...rest, dpopKey: await WebcryptoKey.fromKeypair(dpopKey.keyPair, dpopKey.keyId) }) as unknown as T

// MARK: The client

let client: OAuthClient | undefined
function oauth(): OAuthClient {
  client ??= new OAuthClient({
    clientMetadata: clientMetadata(self.location.origin),
    responseMode: 'fragment',
    handleResolver: config.handleResolver,
    plcDirectoryUrl: config.plcUrl,
    allowHttp: config.allowHttp,
    runtimeImplementation: {
      createKey: (algs) => WebcryptoKey.generate(algs),
      getRandomValues: (n) => crypto.getRandomValues(new Uint8Array(n)),
      digest: async (data, { name }) =>
        new Uint8Array(await crypto.subtle.digest(`SHA-${name.slice(3)}`, data as BufferSource)),
      requestLock: (name, f) => navigator.locks.request(name, { mode: 'exclusive' }, async () => f()),
    },
    // The library's types for these stores are richer than what it reads back; the shapes match.
    stateStore: store<WithKey, ReturnType<typeof encodeKey>>('state', encodeKey, decodeKey, 10 * 60_000) as never,
    sessionStore: store<WithKey, ReturnType<typeof encodeKey>>('session', encodeKey, decodeKey) as never,
    dpopNonceCache: store('dpopNonce', (v: string) => v, (v) => v, 10 * 60_000),
  })
  return client
}

const accounts = store('account', (did: string) => did, (did) => did)

let current: OAuthSession | undefined

/** The signed-in session, for the other services: requests to the account's PDS through it are
 * authenticated (DPoP-bound access token, refreshed as needed). */
/** Signed out in this worker: what's still running fails, rather than opening the account
 * database again (which would make it anew, empty, after signing out deleted it). */
let signedOut = false

export async function signedIn(): Promise<OAuthSession> {
  if (signedOut) throw new Error('not signed in')
  if (current) return current
  const did = await accounts.get('current')
  if (!did) throw new Error('not signed in')
  current = await oauth().restore(did)
  return current
}

const account = async (session: OAuthSession) => ({
  did: session.did,
  pds: (await session.getTokenInfo()).aud,
})

function authError(e: unknown) {
  const message = e instanceof Error ? e.message : String(e)
  if (/resolve|not found|unknown|invalid handle/i.test(message)) return { kind: 'notFound' as const, message }
  if (/access_denied|denied|rejected/i.test(message)) return { kind: 'refused' as const, message }
  return { kind: 'failed' as const, message }
}

export const authHandlers: Pick<Handlers, 'auth:signIn' | 'auth:callback' | 'auth:restore' | 'auth:signOut'> = {
  'auth:signIn': async ({ input, returnTo }) => {
    try {
      // `state` is the library's app state: kept with the sign-in's own state in this origin's
      // IndexedDB, never sent (the authorization server gets a random one).
      const url = await oauth().authorize(input.trim().replace(/^@/, ''), {
        scope: clientMetadata(self.location.origin).scope,
        state: returnTo,
      })
      return { url: url.href }
    } catch (e) {
      return { error: authError(e) }
    }
  },

  'auth:callback': async ({ params }) => {
    try {
      signedOut = false
      rememberDevices()
      const { session, state } = await oauth().callback(new URLSearchParams(params))
      await accounts.set('current', session.did)
      current = session
      return { account: await account(session), returnTo: state ?? null }
    } catch (e) {
      return { error: authError(e) }
    }
  },

  'auth:restore': async () => {
    try {
      const did = await accounts.get('current')
      if (!did) return null
      return await account(await signedIn())
    } catch (e) {
      // A session that can't be restored (revoked, expired) is no session.
      current = undefined
      await accounts.del('current').catch(() => {})
      return e instanceof Error && /network|fetch/i.test(e.message)
        ? { error: { kind: 'unavailable', message: e.message } }
        : null
    }
  },

  'auth:signOut': async () => {
    try {
      const did = await accounts.get('current')
      if (did) await oauth().revoke(did)
    } catch {
      // Revoking is a courtesy: what matters is that nothing stays here.
    }
    signedOut = true
    current = undefined
    client = undefined
    const closing = db
    db = undefined
    ;(await closing)?.close()
    // Deleted, not just asked to be: wait until it is (a connection elsewhere closes itself on
    // `versionchange`).
    await new Promise<void>((resolve) => {
      const request = indexedDB.deleteDatabase(DB_NAME)
      request.onsuccess = request.onerror = () => resolve()
    })
    // This browser's devices (and what they trusted): signing out forgets them, so signing in
    // again means approving this browser again.
    await forgetDevices()
    // Everything else this origin keeps (OPFS, caches), as signing out promises.
    try {
      const root = await navigator.storage.getDirectory()
      for await (const name of (root as unknown as { keys(): AsyncIterable<string> }).keys())
        await root.removeEntry(name, { recursive: true })
    } catch {
      // No OPFS, or nothing in it.
    }
  },
}
