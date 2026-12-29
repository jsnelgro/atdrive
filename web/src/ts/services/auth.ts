// Signing in, in the worker: atproto OAuth's client (`@atproto/oauth-client`) with what
// `BrowserOAuthClient` gives it, minus the window: WebCrypto for keys (the DPoP key is
// non-extractable), Web Locks so tabs don't refresh a token at once, and IndexedDB for the
// session. The page only goes to the sign-in page and comes back (`/oauth/callback`).

import {
  AuthMethodUnsatisfiableError,
  OAuthClient,
  type OAuthSession,
  TokenInvalidError,
  TokenRefreshError,
  TokenRevokedError,
  WebcryptoKey,
} from '@atproto/oauth-client-browser'
import type { Handlers } from '../../../generated/ts/services.ts'
import { config } from '../config.ts'
import { clientMetadata, scopeFor } from '../oauthMetadata.ts'
import { DB_DIRECTORY } from '../store/db.ts'
import { forgetDevices, rememberDevices } from './device.ts'
import { wipeStore } from './store.ts'

// MARK: Storage

const DB_NAME = 'atdrive-auth'
const STORES = ['state', 'session', 'dpopNonce', 'account'] as const
type StoreName = (typeof STORES)[number]

let db: Promise<IDBDatabase> | undefined
/** The database; made only if `create` (signing in). An open that waited behind signing out's
 * delete would otherwise make it anew, empty: it's refused instead (`AbortError`). */
function open(create: boolean): Promise<IDBDatabase> {
  db ??= new Promise((resolve, reject) => {
    const request = indexedDB.open(DB_NAME, 1)
    request.onupgradeneeded = () => {
      if (!create) {
        request.transaction?.abort()
        return
      }
      for (const name of STORES) request.result.createObjectStore(name)
    }
    request.onsuccess = () => {
      // Signing out deletes the database: any connection still open closes itself rather than
      // block that (and is opened again when it's next needed: signed in again, in another tab).
      request.result.onversionchange = () => {
        request.result.close()
        db = undefined
      }
      resolve(request.result)
    }
    request.onerror = () => {
      db = undefined
      reject(request.error)
    }
  })
  return db
}

/** Whether the database is there (signing out deletes it). Browsers that can't say: assumed. */
async function exists(): Promise<boolean> {
  if (db) return true
  try {
    return (await indexedDB.databases()).some((d) => d.name === DB_NAME)
  } catch {
    return true
  }
}

async function run<T>(store: StoreName, mode: IDBTransactionMode, f: (s: IDBObjectStore) => IDBRequest<T>): Promise<T> {
  // Only signing in makes the database (its first write is the sign-in's `state`): after
  // signing out (in any tab), nothing is there, and a read, or a write that was under way (a
  // DPoP nonce from a request still in flight), mustn't bring one back.
  if (store !== 'state' && !(await exists())) return undefined as T
  let database: IDBDatabase
  try {
    database = await open(store === 'state')
  } catch (e) {
    if (store !== 'state' && e instanceof DOMException && e.name === 'AbortError') return undefined as T
    throw e
  }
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

/** Read afresh, since another tab may have signed in or out. */
export const currentAccount = () => accounts.get('current')

let current: OAuthSession | undefined

/** The signed-in session, for the other services: requests to the account's PDS through it are
 * authenticated (DPoP-bound access token, refreshed as needed). */
/** Signed out in this worker: what's still running fails, rather than opening the account
 * database again (which would make it anew, empty, after signing out deleted it). */
let signedOut = false

export async function signedIn(): Promise<OAuthSession> {
  if (signedOut) {
    // Signed out here: not signed in again unless another tab has since.
    if (!(await exists())) throw new Error('not signed in')
    signedOut = false
  }
  // Who's signed in is asked each time: another tab may have signed out, or in as someone else.
  const did = await accounts.get('current')
  if (!did) throw new Error('not signed in')
  if (current?.did === did) return current
  current = await oauth().restore(did)
  return current
}

/** The session is gone for good (refreshing it was refused, or it was revoked), not just out of
 * reach for now. */
const sessionGone = (e: unknown) =>
  e instanceof TokenRefreshError ||
  e instanceof TokenRevokedError ||
  e instanceof TokenInvalidError ||
  e instanceof AuthMethodUnsatisfiableError ||
  (e instanceof Error && /not signed in/.test(e.message))

const account = async (session: OAuthSession) => {
  const info = await session.getTokenInfo()
  return { did: session.did, pds: info.aud, scope: info.scope ?? '' }
}

function authError(e: unknown) {
  const message = e instanceof Error ? e.message : String(e)
  if (/resolve|not found|unknown|invalid handle/i.test(message)) return { kind: 'notFound' as const, message }
  if (/access_denied|denied|rejected/i.test(message)) return { kind: 'refused' as const, message }
  return { kind: 'failed' as const, message }
}

export const authHandlers: Pick<Handlers, 'auth:signIn' | 'auth:callback' | 'auth:restore' | 'auth:signOut'> = {
  'auth:signIn': async ({ input, returnTo, spaces }) => {
    try {
      // `state` is the library's app state: kept with the sign-in's own state in this origin's
      // IndexedDB, never sent (the authorization server gets a random one).
      const url = await oauth().authorize(input.trim().replace(/^@/, ''), {
        scope: scopeFor(spaces),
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
      const signedInAccount = await account(session)
      await accounts.set('pds', signedInAccount.pds)
      await accounts.set('scope', signedInAccount.scope)
      return { account: signedInAccount, returnTo: state ?? null }
    } catch (e) {
      return { error: authError(e) }
    }
  },

  'auth:restore': async () => {
    const did = await accounts.get('current')
    if (!did) return null
    try {
      const restored = await account(await signedIn())
      await accounts.set('pds', restored.pds)
      await accounts.set('scope', restored.scope)
      return restored
    } catch (e) {
      if (sessionGone(e)) {
        // Revoked, or expired for good: no session.
        current = undefined
        await accounts.del('current').catch(() => {})
        return null
      }
      // Offline, or the PDS unreachable: still signed in as far as anyone can tell, so the drive
      // opens from what's kept here. The session is restored when it's next used.
      current = undefined
      const pds = await accounts.get('pds').catch(() => undefined)
      const scope = (await accounts.get('scope').catch(() => undefined)) ?? ''
      if (pds) return { did, pds, scope }
      return { error: { kind: 'unavailable', message: e instanceof Error ? e.message : String(e) } }
    }
  },

  'auth:signOut': async () => {
    const did = await accounts.get('current').catch(() => undefined)
    try {
      if (did) await oauth().revoke(did)
    } catch {
      // Revoking is a courtesy: what matters is that nothing stays here.
    }
    // No longer signed in, before anything is wiped: a tab that's still opening the local
    // database is refused from here on, rather than filling it again.
    await accounts.del('current').catch(() => {})
    signedOut = true
    current = undefined
    client = undefined
    // The local database and the chunk cache (wherever the database is open: another tab's
    // worker may own it).
    await wipeStore(did ?? null).catch((e: unknown) => console.warn('the local database wasn\'t wiped:', e))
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
    // Everything else this origin keeps (OPFS, caches), as signing out promises. The database's
    // own files stay open in the worker that owns it: wiped above, not deleted.
    try {
      const root = await navigator.storage.getDirectory()
      for await (const name of (root as unknown as { keys(): AsyncIterable<string> }).keys())
        if (name !== DB_DIRECTORY) await root.removeEntry(name, { recursive: true }).catch(() => {})
    } catch {
      // No OPFS, or nothing in it.
    }
  },
}
