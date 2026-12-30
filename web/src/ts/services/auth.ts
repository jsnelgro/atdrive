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
import { changingLogin, sameLogin, type Login } from '../login.ts'
import { announce, DB_DIRECTORY } from '../store/db.ts'
import { forgetDevices, rememberDevices } from './device.ts'
import { wipeStore } from './store.ts'

// MARK: Storage

const DB_NAME = 'atdrive-auth'
const STORES = ['state', 'session', 'dpopNonce', 'account'] as const
type StoreName = (typeof STORES)[number]

const missing = new Error('No account database')
let db: Promise<IDBDatabase> | undefined
/** The database; made only if `create` (signing in). An open that waited behind signing out's
 * delete would otherwise make it anew, empty: it's refused instead (`AbortError`). */
function open(create: boolean): Promise<IDBDatabase> {
  db ??= new Promise((resolve, reject) => {
    const request = indexedDB.open(DB_NAME, 1)
    request.onupgradeneeded = () => {
      if (!create) {
        // Only our deliberate abort means the database is absent. A browser
        // abort on an existing database must not authorize a wildcard wipe.
        reject(missing)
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
    if (store !== 'state' && e === missing) return undefined as T
    throw e
  }
  return new Promise((resolve, reject) => {
    const transaction = database.transaction(store, mode)
    const request = f(transaction.objectStore(store))
    // Don't release the login lock on a write until its transaction commits.
    if (mode === 'readwrite') transaction.oncomplete = () => resolve(request.result)
    else request.onsuccess = () => resolve(request.result)
    transaction.onabort = () => reject(transaction.error)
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

// Older installations stored only the DID. They retain a stable identity until
// the next OAuth callback, which always installs a fresh, unpredictable ID.
export async function currentLogin(): Promise<Login | undefined> {
  const row = await run<Stored<string> & { login?: string } | undefined>('account', 'readonly', (s) => s.get('current'))
  if (row === undefined) return undefined
  if (!row || typeof row.value !== 'string' || !row.value ||
      (row.login !== undefined && (typeof row.login !== 'string' || !row.login))) {
    throw new Error('Invalid stored login')
  }
  return { did: row.value, id: row.login ?? 'legacy/' + row.value }
}

// Keep this tab bound to one login. A background task never follows another tab
// into a different account, or a later login for the same account.
let bound: Login | undefined
let current: OAuthSession | undefined
let signedOut = false

export const activeLogin = () => bound

function forgetLogin() {
  signedOut = true
  bound = undefined
  current = undefined
  client = undefined
}

/** Ignore late sign-out announcements for a login this tab doesn't use. */
export function acceptAnnouncement(event: unknown): boolean {
  if (!event || typeof event !== 'object' || !('type' in event) || event.type !== 'signedOut') return true
  if (!bound || !('login' in event) || event.login !== bound.id) return false
  forgetLogin()
  return true
}

export async function signedIn(expected = bound): Promise<OAuthSession> {
  const live = await currentLogin()
  if (!live || signedOut || (expected && !sameLogin(expected, live)) || (bound && !sameLogin(bound, live))) {
    throw new Error('not signed in to this login')
  }
  bound ??= live
  if (current?.did === live.did) return current
  const restored = await oauth().restore(live.did)
  if (restored.did !== live.did || !sameLogin(live, await currentLogin()) || !sameLogin(live, bound)) {
    throw new Error('not signed in to this login')
  }
  current = restored
  return restored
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

  'auth:callback': ({ params }) => changingLogin(async () => {
    try {
      const previous = await currentLogin()
      const { session, state } = await oauth().callback(new URLSearchParams(params))
      const owner = { did: session.did, id: crypto.randomUUID() }
      const signedInAccount = await account(session)
      await accounts.set('pds', signedInAccount.pds)
      await accounts.set('scope', signedInAccount.scope)
      await run('account', 'readwrite', (s) => s.put({ value: owner.did, login: owner.id }, 'current'))
      signedOut = false
      rememberDevices()
      bound = owner
      current = session
      if (previous) announce({ type: 'signedOut', login: previous.id })
      return { account: signedInAccount, returnTo: state ?? null }
    } catch (e) {
      return { error: authError(e) }
    }
  }),

  'auth:restore': () => changingLogin(async () => {
    const owner = await currentLogin()
    if (!owner || signedOut) return null
    const { did } = owner
    if (bound && !sameLogin(bound, owner)) return null
    bound = owner
    try {
      const restored = await account(await signedIn())
      await accounts.set('pds', restored.pds)
      await accounts.set('scope', restored.scope)
      return restored
    } catch (e) {
      if (sessionGone(e)) {
        // Revoked, or expired for good: no session.
        forgetLogin()
        await accounts.del('current')
        announce({ type: 'signedOut', login: owner.id })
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
  }),

  'auth:signOut': () => {
    const departing = bound
    return changingLogin(async () => {
      // Never turn a failed identity lookup into permission to wipe everything.
      const live = await currentLogin()
      if (live && (!departing || !sameLogin(departing, live))) {
        if (bound === departing) forgetLogin()
        return
      }
      const did = live?.did
      // Revoke local access first. A slow network revocation must not let
      // another tab continue a delegated preview or an upload meanwhile.
      await accounts.del('current')
      const revoking = client
      forgetLogin()
      if (live) announce({ type: 'signedOut', login: live.id })
      try {
        if (did) await revoking?.revoke(did)
      } catch {
        // Revoking is a courtesy: what matters is that nothing stays here.
      }
      // The local database and the chunk cache (wherever the database is open: another tab's
      // worker may own it).
      const wiped = await wipeStore(did ?? null).then(() => true, () => false)
      const closing = db
      db = undefined
      ;(await closing)?.close()
      // Deleted, not just asked to be: wait until it is (a connection elsewhere closes itself on
      // `versionchange`).
      await new Promise<void>((resolve, reject) => {
        const request = indexedDB.deleteDatabase(DB_NAME)
        request.onsuccess = () => resolve()
        request.onerror = () => reject(request.error)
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
      if (!wiped) throw new Error('Could not confirm the local drive was cleared. Clear site data before sharing this browser.')
    })
  },
}
