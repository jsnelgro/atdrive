// What the local database holds, and every query on it. Pure SQL over `Sql`, so the tests run it
// on an in-memory database and the worker on the one in OPFS (`db.ts`), with the same code.
//
// The database is the signed-in account's: its spaces as last synced (records as fetched, sealed
// ones still sealed), what's kept offline, an index of names, the chunk cache's index (the chunks
// themselves are files, `chunks.ts`), and the outbox (empty until changing files, #106). Signing
// out deletes everything (`wipe`).

import type {
  StoreKey as Key,
  StoreName as Name,
  StoreRecord as Record_,
  StoreSaveSpaceArgs,
  StoreSpace as Space,
} from '../../../generated/ts/services.ts'

/** The few things the queries need of a database. */
export interface Sql {
  run(sql: string, bind?: unknown[]): void
  all<T>(sql: string, bind?: unknown[]): T[]
  /** Runs one statement for each of `rows` (prepared once). */
  each(sql: string, rows: Iterable<unknown[]>): void
  transaction<T>(f: () => T): T
}

/** `PRAGMA user_version`: bump it with a migration below. */
export const VERSION = 2

export function migrate(sql: Sql): void {
  const [{ user_version: version } = { user_version: 0 }] = sql.all<{ user_version: number }>('PRAGMA user_version')
  if (version >= VERSION) return
  sql.transaction(() => {
    sql.run(`CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID`)
    // Each space's repo as last synced: its place in the change feed and the set hash of the
    // records below, which the next writes are applied to and checked against the next commit.
    sql.run(`CREATE TABLE IF NOT EXISTS spaces (
      space TEXT NOT NULL, repo TEXT NOT NULL, rev TEXT NOT NULL, state TEXT NOT NULL,
      synced_at INTEGER NOT NULL, PRIMARY KEY (space, repo)) WITHOUT ROWID`)
    sql.run(`CREATE TABLE IF NOT EXISTS records (
      space TEXT NOT NULL, repo TEXT NOT NULL, collection TEXT NOT NULL, rkey TEXT NOT NULL,
      cid TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY (space, repo, collection, rkey)) WITHOUT ROWID`)
    // Names in plaintext, as the Mac keeps file names on disk (PLAN.md, "Offline").
    sql.run(`CREATE VIRTUAL TABLE IF NOT EXISTS names USING fts5(
      id UNINDEXED, space UNINDEXED, name, tokenize = 'unicode61 remove_diacritics 2')`)
    sql.run(`CREATE TABLE IF NOT EXISTS pins (id TEXT PRIMARY KEY) WITHOUT ROWID`)
    // The chunk cache: every chunk file, its size and when it was last used.
    sql.run(`CREATE TABLE IF NOT EXISTS chunks (cid TEXT PRIMARY KEY, size INTEGER NOT NULL, used INTEGER NOT NULL) WITHOUT ROWID`)
    // The chunks of what's kept offline, never evicted.
    sql.run(`CREATE TABLE IF NOT EXISTS kept (cid TEXT PRIMARY KEY) WITHOUT ROWID`)
    sql.run(`CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID`)
    // Writes made here, waiting to go to the PDS: empty until changing files (#106), made now so
    // that needs no migration.
    sql.run(`CREATE TABLE IF NOT EXISTS outbox (
      id INTEGER PRIMARY KEY AUTOINCREMENT, created_at INTEGER NOT NULL, space TEXT NOT NULL,
      repo TEXT NOT NULL, writes TEXT NOT NULL, blobs TEXT, attempts INTEGER NOT NULL DEFAULT 0, error TEXT)`)
    // v2: backfill once. The partial index skips even a long run of the
    // oldest chunks kept offline. A pin may predate the chunk it protects.
    sql.run(`ALTER TABLE chunks ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0`)
    sql.run(`UPDATE chunks SET pinned = 1 WHERE cid IN (SELECT cid FROM kept)`)
    sql.run(`DROP INDEX IF EXISTS chunks_used`)
    sql.run(`CREATE INDEX recent_chunks ON chunks (used, cid) WHERE pinned = 0`)
    sql.run(`CREATE TABLE chunk_totals (cached INTEGER NOT NULL, kept INTEGER NOT NULL)`)
    sql.run(`INSERT INTO chunk_totals SELECT COALESCE(SUM(size), 0), COALESCE(SUM(size * pinned), 0) FROM chunks`)
    // Keep accounting in the same transaction as the index, including repairs,
    // eviction and wipe. A hit that only updates "used" skips these triggers.
    sql.run(`CREATE TRIGGER chunks_insert AFTER INSERT ON chunks BEGIN
      UPDATE chunk_totals SET cached = cached + NEW.size, kept = kept + NEW.size * NEW.pinned;
    END`)
    sql.run(`CREATE TRIGGER chunks_change AFTER UPDATE OF size, pinned ON chunks BEGIN
      UPDATE chunk_totals SET cached = cached + NEW.size - OLD.size,
        kept = kept + NEW.size * NEW.pinned - OLD.size * OLD.pinned;
    END`)
    sql.run(`CREATE TRIGGER chunks_remove AFTER DELETE ON chunks BEGIN
      UPDATE chunk_totals SET cached = cached - OLD.size, kept = kept - OLD.size * OLD.pinned;
    END`)
    sql.run(`CREATE TRIGGER kept_insert AFTER INSERT ON kept BEGIN
      UPDATE chunks SET pinned = 1 WHERE cid = NEW.cid;
    END`)
    sql.run(`CREATE TRIGGER kept_remove AFTER DELETE ON kept BEGIN
      UPDATE chunks SET pinned = 0 WHERE cid = OLD.cid;
    END`)
    sql.run(`PRAGMA user_version = ${VERSION}`)
  })
}

const TABLES = ['meta', 'spaces', 'records', 'names', 'pins', 'chunks', 'kept', 'kv', 'outbox']

/** Deletes everything (the chunk files are the caller's). */
export function wipe(sql: Sql): void {
  sql.transaction(() => {
    for (const table of TABLES) sql.run(`DELETE FROM ${table}`)
  })
  // Deleted rows can linger in free pages until the file is rewritten.
  sql.run('VACUUM')
}

/**
 * Makes the database `account`'s. Anything else in it is wiped first: another account's, or
 * whatever was written after a sign-out wiped it (a sync still under way then), which belongs
 * to no one. Says whether it wiped.
 */
export function open(sql: Sql, did: string, login?: string): { wiped: boolean } {
  const wiped = account(sql) !== did
  if (wiped) {
    wipe(sql)
    sql.run("INSERT INTO meta (key, value) VALUES ('account', ?)", [did])
  }
  // Preserve this account's offline data during reauthorization, but reject work
  // from its previous login. Tabs sharing the same login share the same session.
  if (login) sql.run("INSERT OR REPLACE INTO meta (key, value) VALUES ('session', ?)", [login])
  else sql.run("INSERT OR IGNORE INTO meta (key, value) VALUES ('session', ?)", [crypto.randomUUID()])
  return { wiped }
}

export function session(sql: Sql): string | undefined {
  return sql.all<{ value: string }>("SELECT value FROM meta WHERE key = 'session'")[0]?.value
}

export function account(sql: Sql): string | undefined {
  return sql.all<{ value: string }>(`SELECT value FROM meta WHERE key = 'account'`)[0]?.value
}

// MARK: Spaces

type SpaceRow = { space: string; repo: string; rev: string; state: string; synced_at: number }
type RecordRow = { space: string; repo: string; collection: string; rkey: string; cid: string; value: string }

export function spaces(sql: Sql): Space[] {
  const rows = sql.all<SpaceRow>(`SELECT space, repo, rev, state, synced_at FROM spaces`)
  const records = new Map<string, Record_[]>()
  for (const r of sql.all<RecordRow>(`SELECT space, repo, collection, rkey, cid, value FROM records`)) {
    const key = `${r.space} ${r.repo}`
    let list = records.get(key)
    if (!list) records.set(key, (list = []))
    list.push({ collection: r.collection, rkey: r.rkey, cid: r.cid, value: JSON.parse(r.value) as unknown })
  }
  return rows.map((s) => ({
    space: s.space,
    repo: s.repo,
    rev: s.rev,
    state: s.state,
    syncedAt: s.synced_at,
    records: records.get(`${s.space} ${s.repo}`) ?? [],
  }))
}

/** How many rows a long write takes at a time, before letting other calls in (`pause`). */
export const PART = 2000

/** What a long write waits on between parts: nothing (the tests), or the event loop (db.ts). */
export type Pause = () => Promise<void>

const noPause: Pause = () => Promise.resolve()

/**
 * Saves what a sync took in. A small one is one transaction. A whole repo read again
 * (`replace`, thousands of records) is written in parts, letting other calls (a search) in
 * between: the space's row goes first, and comes back, with its revision and set hash, only
 * once every record is written. Cut short (the tab closed), the space isn't kept, and the next
 * sync reads it again; records without their space's row aren't read (`spaces`).
 */
export async function saveSpace(sql: Sql, a: StoreSaveSpaceArgs, now = Date.now(), pause = noPause): Promise<{ syncedAt: number }> {
  const insert = `INSERT OR REPLACE INTO records (space, repo, collection, rkey, cid, value) VALUES (?, ?, ?, ?, ?, ?)`
  const row = (r: Record_) => [a.space, a.repo, r.collection, r.rkey, r.cid, JSON.stringify(r.value)]
  const finish = () =>
    sql.run(`INSERT OR REPLACE INTO spaces (space, repo, rev, state, synced_at) VALUES (?, ?, ?, ?, ?)`, [
      a.space,
      a.repo,
      a.rev,
      a.state,
      now,
    ])
  if (a.replace && a.put.length > PART) {
    sql.transaction(() => {
      sql.run(`DELETE FROM spaces WHERE space = ? AND repo = ?`, [a.space, a.repo])
      sql.run(`DELETE FROM records WHERE space = ? AND repo = ?`, [a.space, a.repo])
    })
    for (let i = 0; i < a.put.length; i += PART) {
      await pause()
      sql.transaction(() => sql.each(insert, a.put.slice(i, i + PART).map(row)))
    }
    finish()
    return { syncedAt: now }
  }
  sql.transaction(() => {
    if (a.replace) sql.run(`DELETE FROM records WHERE space = ? AND repo = ?`, [a.space, a.repo])
    sql.each(
      `DELETE FROM records WHERE space = ? AND repo = ? AND collection = ? AND rkey = ?`,
      a.delete.map((k) => [a.space, a.repo, k.collection, k.rkey]),
    )
    sql.each(insert, a.put.map(row))
    finish()
  })
  return { syncedAt: now }
}

export function forgetSpace(sql: Sql, space: string): void {
  sql.transaction(() => {
    sql.run(`DELETE FROM records WHERE space = ?`, [space])
    sql.run(`DELETE FROM spaces WHERE space = ?`, [space])
    sql.run(`DELETE FROM names WHERE space = ?`, [space])
  })
}

// MARK: Values, pins, names

export function get(sql: Sql, key: string): unknown {
  const [row] = sql.all<{ value: string }>(`SELECT value FROM kv WHERE key = ?`, [key])
  return row ? (JSON.parse(row.value) as unknown) : null
}

export function put(sql: Sql, key: string, value: unknown): void {
  sql.run(`INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)`, [key, JSON.stringify(value)])
}

export function pins(sql: Sql): string[] {
  return sql.all<{ id: string }>(`SELECT id FROM pins ORDER BY id`).map((r) => r.id)
}

export function setPin(sql: Sql, id: string, on: boolean): void {
  if (on) sql.run(`INSERT OR IGNORE INTO pins (id) VALUES (?)`, [id])
  else sql.run(`DELETE FROM pins WHERE id = ?`, [id])
}

/**
 * Makes the index's names for `space` these: only what changed is written (a drive of 50,000
 * files is indexed again after every change that comes in, and rewriting it all would hold the
 * database, and a search, for a second or more). Many changes (the first time) are written in
 * parts, with `pause` between; what's indexed meanwhile is partly old (`db.ts` doesn't search it
 * then), and the next time finishes it if this is cut short.
 */
export async function indexNames(sql: Sql, space: string, names: readonly Name[], pause = noPause): Promise<void> {
  const indexed = new Map<string, { rowid: number; name: string }>()
  for (const row of sql.all<{ rowid: number; id: string; name: string }>(`SELECT rowid, id, name FROM names WHERE space = ?`, [space])) {
    // A name indexed twice (it can't be, but the table doesn't prevent it) goes, and comes back once.
    const twice = indexed.get(row.id)
    if (twice) sql.run(`DELETE FROM names WHERE rowid = ?`, [twice.rowid])
    indexed.set(row.id, { rowid: row.rowid, name: row.name })
  }
  const added: unknown[][] = []
  const removed: unknown[][] = []
  for (const n of names) {
    const was = indexed.get(n.id)
    indexed.delete(n.id)
    if (was?.name === n.name) continue
    if (was) removed.push([was.rowid])
    added.push([n.id, space, n.name])
  }
  for (const gone of indexed.values()) removed.push([gone.rowid])
  if (removed.length) sql.transaction(() => sql.each(`DELETE FROM names WHERE rowid = ?`, removed))
  for (let i = 0; i < added.length; i += PART) {
    if (i > 0) await pause()
    sql.transaction(() => sql.each(`INSERT INTO names (id, space, name) VALUES (?, ?, ?)`, added.slice(i, i + PART)))
  }
}

/** `query`'s words as an FTS5 query: each a quoted prefix, so nothing typed is FTS syntax. */
export function ftsQuery(query: string): string | undefined {
  const words = query.match(/[\p{L}\p{N}]+/gu)
  return words?.length ? words.map((w) => `"${w}"*`).join(' ') : undefined
}

export function search(sql: Sql, query: string, limit: number): string[] {
  const match = ftsQuery(query)
  if (!match) return []
  return sql
    .all<{ id: string }>(`SELECT id FROM names WHERE names MATCH ? ORDER BY rank LIMIT ?`, [match, limit])
    .map((r) => r.id)
}

// MARK: The chunk cache's index

export type Limits = { total: number; recent: number }

export function chunkAdded(sql: Sql, cid: string, size: number, now = Date.now()): void {
  // REPLACE can suppress the delete trigger. Resize the existing row instead.
  sql.run(`INSERT INTO chunks (cid, size, used, pinned) VALUES (?, ?, ?, ? IN (SELECT cid FROM kept))
    ON CONFLICT(cid) DO UPDATE SET size = excluded.size, used = excluded.used`, [cid, size, now, cid])
}

/** A delayed hit only updates existing entries. Return missing ones for an OPFS check. */
export function chunksUsed(sql: Sql, used: { cid: string; size: number }[], now = Date.now()) {
  if (!used.length) return []
  const touched = sql.all<{ cid: string }>(
    'UPDATE chunks SET used = ? WHERE cid IN (SELECT value FROM json_each(?)) RETURNING cid',
    [now, JSON.stringify(used.map((c) => c.cid))],
  )
  const present = new Set(touched.map((c) => c.cid))
  return used.filter((c) => !present.has(c.cid))
}

export function chunkRemoved(sql: Sql, cid: string): void {
  sql.run(`DELETE FROM chunks WHERE cid = ?`, [cid])
}

export function cachedAmong(sql: Sql, cids: readonly string[]): string[] {
  if (!cids.length) return []
  return sql
    .all<{ value: string }>(`SELECT value FROM json_each(?) WHERE value IN (SELECT cid FROM chunks)`, [JSON.stringify(cids)])
    .map((r) => r.value)
}

export function allChunks(sql: Sql): string[] {
  return sql.all<{ cid: string }>(`SELECT cid FROM chunks`).map((r) => r.cid)
}

export function totals(sql: Sql): { cached: number; kept: number } {
  return sql.all<{ cached: number; kept: number }>(`SELECT cached, kept FROM chunk_totals`)[0]!
}

export function keep(sql: Sql, cids: readonly string[]): void {
  sql.transaction(() => {
    // Fire pin triggers only for changes, even if the same list is sent after every sync.
    const wanted = JSON.stringify(cids)
    sql.run(`DELETE FROM kept WHERE cid NOT IN (SELECT value FROM json_each(?))`, [wanted])
    sql.run(`INSERT OR IGNORE INTO kept (cid) SELECT value FROM json_each(?)`, [wanted])
  })
}

/**
 * Takes out of the index what has to go for the cache to be within `limits`, and with `room`
 * that many bytes besides (a write the browser refused for want of space), least recently used
 * first, never what's kept. Returns the chunks taken out, whose files the caller deletes.
 */
export function evict(sql: Sql, limits: Limits, room = 0): string[] {
  const { cached, kept } = totals(sql)
  let total = cached
  let recent = cached - kept
  let freed = 0
  const needed = () => total > limits.total || recent > limits.recent || freed < room
  const evicted: string[] = []
  if (!needed()) return evicted
  sql.transaction(() => {
    // Every full page is deleted before the next lookup. Its successor
    // starts at the head of the same index, without an offset or a cursor.
    let pageSize = 1
    while (needed()) {
      const page = sql.all<{ cid: string; size: number }>(
        `SELECT cid, size FROM chunks WHERE pinned = 0 ORDER BY used, cid LIMIT ?`, [pageSize],
      )
      for (const c of page) {
        if (!needed()) break
        chunkRemoved(sql, c.cid)
        evicted.push(c.cid)
        total -= c.size
        recent -= c.size
        freed += c.size
      }
      if (page.length < pageSize) break
      pageSize = 64
    }
  })
  return evicted
}
