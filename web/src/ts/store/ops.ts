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
  transaction<T>(f: () => T): T
}

/** `PRAGMA user_version`: bump it with a migration below. */
export const VERSION = 1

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
    sql.run(`CREATE INDEX IF NOT EXISTS chunks_used ON chunks (used)`)
    // The chunks of what's kept offline, never evicted.
    sql.run(`CREATE TABLE IF NOT EXISTS kept (cid TEXT PRIMARY KEY) WITHOUT ROWID`)
    sql.run(`CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID`)
    // Writes made here, waiting to go to the PDS: empty until changing files (#106), made now so
    // that needs no migration.
    sql.run(`CREATE TABLE IF NOT EXISTS outbox (
      id INTEGER PRIMARY KEY AUTOINCREMENT, created_at INTEGER NOT NULL, space TEXT NOT NULL,
      repo TEXT NOT NULL, writes TEXT NOT NULL, blobs TEXT, attempts INTEGER NOT NULL DEFAULT 0, error TEXT)`)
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
export function open(sql: Sql, account: string): { wiped: boolean } {
  const [row] = sql.all<{ value: string }>(`SELECT value FROM meta WHERE key = 'account'`)
  if (row?.value === account) return { wiped: false }
  wipe(sql)
  sql.run(`INSERT OR REPLACE INTO meta (key, value) VALUES ('account', ?)`, [account])
  return { wiped: true }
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

export function saveSpace(sql: Sql, a: StoreSaveSpaceArgs, now = Date.now()): { syncedAt: number } {
  sql.transaction(() => {
    if (a.replace) sql.run(`DELETE FROM records WHERE space = ? AND repo = ?`, [a.space, a.repo])
    for (const k of a.delete)
      sql.run(`DELETE FROM records WHERE space = ? AND repo = ? AND collection = ? AND rkey = ?`, [a.space, a.repo, k.collection, k.rkey])
    for (const r of a.put)
      sql.run(`INSERT OR REPLACE INTO records (space, repo, collection, rkey, cid, value) VALUES (?, ?, ?, ?, ?, ?)`, [
        a.space,
        a.repo,
        r.collection,
        r.rkey,
        r.cid,
        JSON.stringify(r.value),
      ])
    sql.run(`INSERT OR REPLACE INTO spaces (space, repo, rev, state, synced_at) VALUES (?, ?, ?, ?, ?)`, [
      a.space,
      a.repo,
      a.rev,
      a.state,
      now,
    ])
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
 * database, and a search, for a second or more).
 */
export function indexNames(sql: Sql, space: string, names: readonly Name[]): void {
  const indexed = new Map<string, { rowid: number; name: string }>()
  for (const row of sql.all<{ rowid: number; id: string; name: string }>(`SELECT rowid, id, name FROM names WHERE space = ?`, [space])) {
    // A name indexed twice (it can't be, but the table doesn't prevent it) goes, and comes back once.
    const twice = indexed.get(row.id)
    if (twice) sql.run(`DELETE FROM names WHERE rowid = ?`, [twice.rowid])
    indexed.set(row.id, { rowid: row.rowid, name: row.name })
  }
  sql.transaction(() => {
    for (const n of names) {
      const was = indexed.get(n.id)
      indexed.delete(n.id)
      if (was?.name === n.name) continue
      if (was) sql.run(`DELETE FROM names WHERE rowid = ?`, [was.rowid])
      sql.run(`INSERT INTO names (id, space, name) VALUES (?, ?, ?)`, [n.id, space, n.name])
    }
    for (const gone of indexed.values()) sql.run(`DELETE FROM names WHERE rowid = ?`, [gone.rowid])
  })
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
  sql.run(`INSERT OR REPLACE INTO chunks (cid, size, used) VALUES (?, ?, ?)`, [cid, size, now])
}

/** Marks chunks used now (one read from the cache, say). One the index lost is added back. */
export function chunksUsed(sql: Sql, used: { cid: string; size: number }[], now = Date.now()): void {
  sql.transaction(() => {
    for (const { cid, size } of used)
      sql.run(`INSERT INTO chunks (cid, size, used) VALUES (?, ?, ?) ON CONFLICT (cid) DO UPDATE SET used = excluded.used`, [
        cid,
        size,
        now,
      ])
  })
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
  const [row] = sql.all<{ cached: number | null; kept: number | null }>(
    `SELECT SUM(size) AS cached, SUM(CASE WHEN cid IN (SELECT cid FROM kept) THEN size ELSE 0 END) AS kept FROM chunks`,
  )
  return { cached: row?.cached ?? 0, kept: row?.kept ?? 0 }
}

export function keep(sql: Sql, cids: readonly string[]): void {
  sql.transaction(() => {
    sql.run(`DELETE FROM kept`)
    sql.run(`INSERT OR IGNORE INTO kept (cid) SELECT value FROM json_each(?)`, [JSON.stringify(cids)])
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
    const candidates = sql.all<{ cid: string; size: number }>(
      `SELECT cid, size FROM chunks WHERE cid NOT IN (SELECT cid FROM kept) ORDER BY used ASC, cid ASC`,
    )
    for (const c of candidates) {
      if (!needed()) break
      sql.run(`DELETE FROM chunks WHERE cid = ?`, [c.cid])
      evicted.push(c.cid)
      total -= c.size
      recent -= c.size
      freed += c.size
    }
  })
  return evicted
}
