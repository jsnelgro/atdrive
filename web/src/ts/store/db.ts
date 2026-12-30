// Who owns the database, and how the others reach it.
//
// SQLite's `opfs-sahpool` VFS holds its files with OPFS sync access handles, which one worker at
// a time can have, and only a dedicated worker. So a Web Lock elects one tab's worker: it opens
// the database and serves the others' calls over a BroadcastChannel. When it closes (its tab
// does), the lock goes to another tab's worker, which opens it and says so; calls still waiting
// are sent again. Every tab calls `call(op, args)` the same way, and doesn't need to know which
// it is. Sync is elected separately within a login. Even a signed-out tab can serve SQLite.

import type { StoreName } from '../../../generated/ts/services.ts'
import { duringLogin, type Login } from '../login.ts'
import { randomId } from '../util/bytes.ts'
import * as chunks from './chunks.ts'
import * as ops from './ops.ts'
import type { Limits, Sql } from './ops.ts'
import { sqlOf } from './sql.ts'

const LOCK = 'atdrive-database'
const CHANNEL = 'atdrive-database'
/** Where the VFS keeps its files in OPFS (signing out leaves them to `wipe`). */
export const DB_DIRECTORY = '.atdrive-db'
/** The pool's files at the least (the VFS's own default). */
const POOL_FILES = 6
/** How long a call waits for a tab to own the database. */
const TIMEOUT = 20_000

/** Events for this tab's Elm worker (its `fromServices` port). */
export type StoreEvent =
  | { type: 'leader' }
  | { type: 'event'; event: unknown }
  | { type: 'syncWanted'; account: string }
  | { type: 'cacheChanged' }

type Message =
  | { kind: 'call'; id: number; from: string; op: Op; args: unknown; session?: string }
  | { kind: 'invalidate'; session: string }
  | { kind: 'reply'; id: number; to: string; ok: true; result: unknown }
  | { kind: 'reply'; id: number; to: string; ok: false; message: string }
  | { kind: 'leader' }
  | { kind: 'event'; event: unknown }
  | { kind: 'wantSync'; account: string; session: string }
  | { kind: 'cacheChanged' }

/** The limits the cache keeps to until Elm sets them (`cache:configure`). */
let limits: Limits = { total: 512 * 1024 * 1024, recent: 256 * 1024 * 1024 }

/** What the owner does, by name: each runs on its database. */
const handlers = {
  open: (sql: Sql, a: { account: string; login?: string }) =>
    writing(async () => {
      // An open replayed after a leader change must not evict a later login.
      if (signedInLogin) {
        const live = await signedInLogin()
        if (!live || a.account !== live.did || a.login !== live.id) throw stale()
      }
      const previous = ops.session(sql)
      // If removing old files fails, keep the old owner so a retry must
      // repeat cleanup before it can enable the new account's cache.
      if (ops.account(sql) !== a.account) await chunks.removeAll()
      ops.open(sql, a.account, a.login)
      if (previous !== ops.session(sql)) invalidate(previous)
      return ops.session(sql)!
    }),
  spaces: (sql: Sql) => ops.spaces(sql),
  saveSpace: (sql: Sql, a: Parameters<typeof ops.saveSpace>[1]) => writeForSession(sql, () => ops.saveSpace(sql, a, Date.now(), pause)),
  forgetSpace: (sql: Sql, a: { space: string }) => writeForSession(sql, () => ops.forgetSpace(sql, a.space)),
  get: (sql: Sql, a: { key: string }) => ops.get(sql, a.key),
  put: (sql: Sql, a: { key: string; value: unknown }) => ops.put(sql, a.key, a.value),
  pins: (sql: Sql) => ops.pins(sql),
  setPin: (sql: Sql, a: { id: string; on: boolean }) => ops.setPin(sql, a.id, a.on),
  indexNames: (sql: Sql, a: { space: string; names: readonly StoreName[] }) =>
    writeForSession(sql, async () => {
      indexing++
      try {
        await ops.indexNames(sql, a.space, a.names, pause)
      } finally {
        indexing--
      }
    }),
  // While names are being indexed, the index is partly old: nothing found, so the worker searches
  // its tree instead.
  search: (sql: Sql, a: { query: string; limit: number }) => (indexing ? [] : ops.search(sql, a.query, a.limit)),
  cachedAmong: (sql: Sql, a: { cids: readonly string[] }) => ops.cachedAmong(sql, a.cids),
  totals: (sql: Sql) => ops.totals(sql),
  chunksUsed: (sql: Sql, a: { used: { cid: string; size: number }[] }) =>
    writeForSession(sql, async () => {
      // Eviction removes the row before it removes the file. Stay on the writer queue
      // until both have finished before deciding whether a missing row needs repair.
      let repaired = false
      for (const { cid, size } of ops.chunksUsed(sql, a.used)) {
        try {
          if (await chunks.fileSize(cid) !== size) continue
        } catch {
          continue  // gone or unreadable
        }
        ops.chunkAdded(sql, cid, size)
        repaired = true
      }
      if (repaired) await evict(sql, 0)
    }),
  chunkAdded: (sql: Sql, a: { cid: string; size: number }) =>
    writeForSession(sql, async () => {
      ops.chunkAdded(sql, a.cid, a.size)
      await evict(sql, 0)
    }),
  makeRoom: (sql: Sql, a: { bytes: number }) => writeForSession(sql, () => evict(sql, a.bytes)),
  configure: (sql: Sql, a: { keep: readonly string[]; total: number; recent: number }) =>
    writeForSession(sql, async () => {
      limits = { total: a.total, recent: a.recent }
      ops.keep(sql, a.keep)
      return { evicted: await evict(sql, 0) }
    }),
  // An open tab must present its session, just as it would for any other write.
  wipe: (sql: Sql, a: { account: string }) => writeForSession(sql, () => wipe(sql, a.account)),
  // A tab still opening the database has no session yet. Only the sign-out which
  // already removed the login may request cleanup that way.
  wipeBeforeOpen: (sql: Sql, a: { account: string | null }) =>
    writing(async () => {
      if (signedInLogin && (await signedInLogin())) throw stale()
      return wipe(sql, a.account)
    }),
}

async function wipe(sql: Sql, account: string | null) {
  const owner = ops.account(sql)
  if (account !== null && owner !== undefined && owner !== account) throw stale()
  const previous = ops.session(sql)
  ops.wipe(sql)
  invalidate(previous)
  await chunks.removeAll()
}

/**
 * Long writes (a whole repo saved, its names indexed) are written in parts, letting other calls
 * in between (`ops.PART`), so a search typed meanwhile isn't kept waiting seconds; writes still go
 * one at a time, in the order they came.
 */
let writes: Promise<unknown> = Promise.resolve()
function writing<T>(f: () => T | Promise<T>): Promise<T> {
  const done = writes.then(f)
  writes = done.catch(() => {})
  return done
}

const stale = () => new Error('The local database session changed. Reopen the drive.')

/** A switch may already be queued ahead of this writer. Check again at the front. */
function writeForSession<T>(sql: Sql, f: () => T | Promise<T>): Promise<T> {
  const session = ops.session(sql)
  return writing(() => {
    if (!session || ops.session(sql) !== session) throw stale()
    return f()
  })
}

/** Lets other calls (and the worker's Elm) run, between parts of a long write. */
const pause = () => new Promise<void>((resolve) => setTimeout(resolve, 0))

/** How many `indexNames` are under way. */
let indexing = 0

export type Op = keyof typeof handlers
type SessionOp = 'open' | 'wipe' | 'wipeBeforeOpen'
const isSessionOp = (op: Op): op is SessionOp => op === 'open' || op === 'wipe' || op === 'wipeBeforeOpen'
type Args<O extends Op> = Parameters<(typeof handlers)[O]>[1]
type Result<O extends Op> = Awaited<ReturnType<(typeof handlers)[O]>>

/** Evicts what's over the limits (and `room` bytes more): out of the index, then the files. */
async function evict(sql: Sql, room: number): Promise<number> {
  const gone = ops.evict(sql, limits, room)
  for (const cid of gone) await chunks.remove(cid)
  return gone.length
}

// MARK: Owning it

const tab = randomId()
let channel: BroadcastChannel | undefined
let emit: (event: StoreEvent) => void = () => {}
let database: Sql | undefined
let failure: Error | undefined
let leader = false
let signedInLogin: (() => Promise<Login | undefined>) | undefined
let onInvalidated: () => void = () => {}
// This tab's view, separate from the account whose database we may own for other tabs.
let current: string | undefined
let generation = 0

function forget(session: string) {
  if (session === current) {
    stopSync()
    current = undefined
    generation++
    onInvalidated()
  }
}

function invalidate(session: string | undefined) {
  if (!session) return
  forget(session)
  channel?.postMessage({ kind: 'invalidate', session } satisfies Message)
}

/** Opens the database in OPFS. */
async function openDatabase(): Promise<Sql> {
  const { default: init } = await import('@sqlite.org/sqlite-wasm')
  const sqlite3 = await init()
  const pool = await sqlite3.installOpfsSAHPoolVfs({ name: 'atdrive-sahpool', directory: DB_DIRECTORY })
  // Each file the database uses (itself, its journal) takes one of the pool's. The pool makes
  // them only when it has none, so a worker stopped while making them (its tab reloaded or closed
  // on its first load) left it with too few, and no database opened in this browser again.
  await pool.reserveMinimumCapacity(POOL_FILES)
  const db = new pool.OpfsSAHPoolDb('/atdrive.sqlite3')
  const sql = sqlOf(db as never)
  // Pages of 16 KiB (a new database's; one already made keeps its own), and room for 32 MiB of
  // them in memory: saving a repo of 50,000 records (about 30 MB) with SQLite's defaults (4 KiB,
  // 2 MiB) spilled pages to the file and wrote them again and again, which took seconds.
  sql.run('PRAGMA page_size = 16384')
  sql.run('PRAGMA cache_size = -32768')
  ops.migrate(sql)
  return sql
}

/** Index and files agree: a file the index lost goes, and so does an entry for a missing file. */
async function reconcile(sql: Sql) {
  const files = new Set(await chunks.list())
  const indexed = new Set(ops.allChunks(sql))
  for (const cid of files) if (!indexed.has(cid)) await chunks.remove(cid)
  for (const cid of indexed) if (!files.has(cid)) ops.chunkRemoved(sql, cid)
}

async function becomeLeader() {
  try {
    database = await openDatabase()
    await reconcile(database).catch(() => {})
  } catch (e) {
    // No OPFS (a private window in some browsers): nothing works offline; the rest does.
    failure = e instanceof Error ? e : new Error(String(e))
    console.warn('no local database:', failure.message)
  }
  leader = true
  channel?.postMessage({ kind: 'leader' } satisfies Message)
  // Calls this tab was waiting on go to itself now.
  for (const [id, p] of pending) {
    pending.delete(id)
    clearTimeout(p.timer)
    run(p.op, p.args as never, p.session).then(p.resolve as (v: unknown) => void, p.reject)
  }
}

async function run<O extends Op>(op: O, args: Args<O>, session?: string): Promise<Result<O>> {
  if (failure) throw failure
  if (!database) throw new Error('the database isn\'t open')
  return execute(database, op, args, session)
}

/** The same checks apply locally, across tabs and on replay after a leader change. */
export async function execute<O extends Op>(sql: Sql, op: O, args: Args<O>, session?: string): Promise<Result<O>> {
  if (op !== 'open' && op !== 'wipeBeforeOpen' && (!session || ops.session(sql) !== session)) throw stale()
  const result = await (handlers[op] as (sql: Sql, a: Args<O>) => unknown)(sql, args)
  if (op !== 'wipe' && op !== 'wipeBeforeOpen' && ops.session(sql) !== (op === 'open' ? result : session)) throw stale()
  return result as Result<O>
}

// MARK: Reaching it

type Pending = { session?: string; op: Op; args: unknown; resolve: (v: never) => void; reject: (e: Error) => void; timer: ReturnType<typeof setTimeout> }
const pending = new Map<number, Pending>()
let nextId = 1

function send(id: number, p: Pending) {
  channel?.postMessage({ kind: 'call', id, from: tab, op: p.op, args: p.args, session: p.session } satisfies Message)
}

/** No account lookup failure can authorize deleting someone else's data. */
export function clearForLogout(account: string | null) {
  if (current && account) return call('wipe', { account })
  return call('wipeBeforeOpen', { account })
}

/** Serialize each OPFS write with login changes, including those in other tabs.
 * A writer queued behind logout or another login must never recreate a wiped file.
 * Do not queue a database operation while holding this lock. */
export function writeChunk(cid: string, bytes: Uint8Array) {
  const owner = current
  return duringLogin(async () => {
    if (!owner || owner !== (await signedInLogin?.())?.id || current !== owner) throw stale()
    await chunks.write(cid, bytes)
  })
}

/** Runs `op` on the database, wherever it is. */
export async function call<O extends Op>(op: O, args: Args<O>): Promise<Result<O>> {
  const session = current
  if (isSessionOp(op)) {
    stopSync()
    current = undefined
    generation++
  }
  const started = generation
  const result = await request(op, args, session)
  if (started !== generation) throw stale()
  if (op === 'open') {
    current = result as string
    electSync(current, started)
  }
  return result
}

function request<O extends Op>(op: O, args: Args<O>, session?: string): Promise<Result<O>> {
  if (leader) return run(op, args, session)
  return new Promise((resolve, reject) => {
    const id = nextId++
    const p: Pending = {
      session,
      op,
      args,
      resolve: resolve as (v: never) => void,
      reject,
      timer: setTimeout(() => {
        pending.delete(id)
        reject(new Error('the local database isn\'t answering'))
      }, TIMEOUT),
    }
    pending.set(id, p)
    send(id, p)
  })
}

// A tab which owns SQLite may have no login, or a different login. A sync
// request must never sign it in. Elect a worker already using the correct
// session instead, with automatic handover if that tab closes.
let releaseSync: (() => void) | undefined

function stopSync() {
  releaseSync?.()
  releaseSync = undefined
}

function electSync(session: string, started: number) {
  void navigator.locks.request('atdrive-sync/' + session, async () => {
    if (generation !== started || current !== session) return
    await new Promise<void>((resolve) => {
      releaseSync = resolve
      emit({ type: 'leader' })
    })
  })
}

export const isLeader = () => releaseSync !== undefined

/** Tells the other tabs' workers `event`. */
export function announce(event: unknown) {
  channel?.postMessage({ kind: 'event', event } satisfies Message)
}

/** Asks the tab that syncs to sync `account`'s drive. */
export function wantSync(account: string) {
  if (!current) return
  if (isLeader()) emit({ type: 'syncWanted', account })
  else channel?.postMessage({ kind: 'wantSync', account, session: current } satisfies Message)
}

/** Says, here and in the other tabs, that chunks were cached. */
export function cacheChanged() {
  emit({ type: 'cacheChanged' })
  channel?.postMessage({ kind: 'cacheChanged' } satisfies Message)
}

/** Starts: asks for the lock (granted at once if no other tab has it), and listens. */
export function start(onEvent: (event: StoreEvent) => void, login: () => Promise<Login | undefined>, invalidateCache: () => void) {
  emit = onEvent
  signedInLogin = login
  onInvalidated = invalidateCache
  channel = new BroadcastChannel(CHANNEL)
  channel.onmessage = (e: MessageEvent<Message>) => {
    const m = e.data
    switch (m.kind) {
      case 'invalidate':
        forget(m.session)
        return
      case 'call':
        if (!leader) return
        run(m.op, m.args as never, m.session).then(
          (result) => channel?.postMessage({ kind: 'reply', id: m.id, to: m.from, ok: true, result } satisfies Message),
          (error: unknown) =>
            channel?.postMessage({
              kind: 'reply',
              id: m.id,
              to: m.from,
              ok: false,
              message: error instanceof Error ? error.message : String(error),
            } satisfies Message),
        )
        return
      case 'reply': {
        if (m.to !== tab) return
        const p = pending.get(m.id)
        if (!p) return
        pending.delete(m.id)
        clearTimeout(p.timer)
        if (m.ok) p.resolve(m.result as never)
        else p.reject(new Error(m.message))
        return
      }
      case 'leader':
        // A new owner: what was sent to the old one may never be answered.
        for (const [id, p] of pending) send(id, p)
        return
      case 'event':
        emit({ type: 'event', event: m.event })
        return
      case 'wantSync':
        if (isLeader() && m.session === current) emit({ type: 'syncWanted', account: m.account })
        return
      case 'cacheChanged':
        emit({ type: 'cacheChanged' })
        return
    }
  }
  if (!('locks' in navigator)) {
    void becomeLeader()
    return
  }
  // Held until this worker goes: the promise never settles.
  void navigator.locks.request(LOCK, () => new Promise<never>(() => void becomeLeader()))
}
