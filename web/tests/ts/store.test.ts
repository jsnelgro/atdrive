import init from '@sqlite.org/sqlite-wasm'
import { beforeEach, describe, expect, it } from 'vitest'
import * as ops from '../../src/ts/store/ops.ts'
import type { Sql } from '../../src/ts/store/ops.ts'

// The same queries the worker runs on its database in OPFS, on one in memory.
const sqlite3 = await init()

function memory(): Sql {
  const db = new sqlite3.oo1.DB(':memory:', 'c')
  return {
    run: (s, bind) => void db.exec({ sql: s, bind: bind as never }),
    all: <T>(s: string, bind?: unknown[]) => db.selectObjects(s, bind as never) as T[],
    transaction: <T>(f: () => T) => db.transaction(() => f()) as T,
  }
}

const record = (rkey: string, cid: string, value: unknown = { name: rkey }) => ({ collection: 'app.atdrive.node', rkey, cid, value })
const MiB = 1024 * 1024

let sql: Sql
beforeEach(() => {
  sql = memory()
  ops.migrate(sql)
})

describe('the database', () => {
  it('migrates once', () => {
    expect(sql.all<{ user_version: number }>('PRAGMA user_version')[0]!.user_version).toBe(ops.VERSION)
    ops.migrate(sql)
    expect(sql.all<{ n: number }>('SELECT COUNT(*) AS n FROM outbox')[0]!.n).toBe(0)
  })

  it("is one account's, and wiped for another", () => {
    expect(ops.open(sql, 'did:plc:a')).toEqual({ wiped: true })
    ops.put(sql, 'identity:did:plc:a', { pds: 'https://pds.example' })
    ops.setPin(sql, 'n1', true)
    ops.chunkAdded(sql, 'c1', 10)
    expect(ops.open(sql, 'did:plc:a')).toEqual({ wiped: false })
    expect(ops.pins(sql)).toEqual(['n1'])
    expect(ops.open(sql, 'did:plc:b')).toEqual({ wiped: true })
    expect(ops.account(sql)).toBe('did:plc:b')
    expect(ops.pins(sql)).toEqual([])
    expect(ops.get(sql, 'identity:did:plc:a')).toBeNull()
    expect(ops.allChunks(sql)).toEqual([])
  })

  it('wipes what was written with no account (after signing out)', () => {
    ops.open(sql, 'did:plc:a')
    ops.wipe(sql)
    ops.setPin(sql, 'late', true)
    expect(ops.open(sql, 'did:plc:a')).toEqual({ wiped: true })
    expect(ops.pins(sql)).toEqual([])
  })
})

describe('spaces', () => {
  const base = { space: 'at://did:plc:a/space/app.atdrive.drive/self', repo: 'did:plc:a' }

  it('keep their records, revision and set hash', () => {
    ops.saveSpace(sql, { ...base, rev: 'r1', state: 's1', replace: true, put: [record('a', 'c1'), record('b', 'c2')], delete: [] }, 1000)
    expect(ops.spaces(sql)).toEqual([{ ...base, rev: 'r1', state: 's1', syncedAt: 1000, records: [record('a', 'c1'), record('b', 'c2')] }])
  })

  it('take changes in, or are replaced whole', () => {
    ops.saveSpace(sql, { ...base, rev: 'r1', state: 's1', replace: true, put: [record('a', 'c1'), record('b', 'c2')], delete: [] })
    ops.saveSpace(sql, {
      ...base,
      rev: 'r2',
      state: 's2',
      replace: false,
      put: [record('a', 'c3', { name: 'a2' }), record('c', 'c4')],
      delete: [{ collection: 'app.atdrive.node', rkey: 'b' }],
    })
    const [s] = ops.spaces(sql)
    expect(s!.rev).toBe('r2')
    expect(s!.records.map((r) => [r.rkey, r.cid])).toEqual([
      ['a', 'c3'],
      ['c', 'c4'],
    ])
    expect(s!.records[0]!.value).toEqual({ name: 'a2' })

    ops.saveSpace(sql, { ...base, rev: 'r3', state: 's3', replace: true, put: [record('z', 'c9')], delete: [] })
    expect(ops.spaces(sql)[0]!.records.map((r) => r.rkey)).toEqual(['z'])
  })

  it('are forgotten with their names', () => {
    ops.saveSpace(sql, { ...base, rev: 'r1', state: 's1', replace: true, put: [record('a', 'c1')], delete: [] })
    ops.indexNames(sql, base.space, [{ id: 'a', name: 'Report.pdf' }])
    ops.forgetSpace(sql, base.space)
    expect(ops.spaces(sql)).toEqual([])
    expect(ops.search(sql, 'report', 10)).toEqual([])
  })
})

describe('searching names', () => {
  it('finds words by prefix, accents and case aside', () => {
    ops.indexNames(sql, 's1', [
      { id: 'a', name: 'Café menu.pdf' },
      { id: 'b', name: 'Trip to Lisbon' },
    ])
    ops.indexNames(sql, 's2', [{ id: 'x/c', name: 'lisbon-map.png' }])
    expect(ops.search(sql, 'cafe', 10)).toEqual(['a'])
    expect(ops.search(sql, 'LIS', 10).sort()).toEqual(['b', 'x/c'])
    expect(ops.search(sql, 'trip lis', 10)).toEqual(['b'])
  })

  it('takes nothing typed as query syntax', () => {
    ops.indexNames(sql, 's1', [{ id: 'a', name: 'notes (draft) "v2"' }])
    expect(ops.ftsQuery('a OR b')).toBe('"a"* "OR"* "b"*')
    expect(ops.ftsQuery('*"()')).toBeUndefined()
    expect(ops.search(sql, '"draft*', 10)).toEqual(['a'])
    expect(ops.search(sql, ')(', 10)).toEqual([])
  })

  it('searches 50,000 names as you type', () => {
    const words = ['report', 'photo', 'invoice', 'notes', 'draft', 'trip', 'lisbon', 'budget', 'scan', 'music']
    const names = Array.from({ length: 50_000 }, (_, i) => ({
      id: `n${i}`,
      name: `${words[i % 10]} ${words[(i * 7) % 10]} ${i}.${i % 3 ? 'pdf' : 'jpg'}`,
    }))
    ops.indexNames(sql, 's1', names)
    // Each keystroke of "invoice 12", as the page asks.
    const typed = 'invoice 12'
    let slowest = 0
    for (let n = 1; n <= typed.length; n++) {
      const started = performance.now()
      const found = ops.search(sql, typed.slice(0, n), 5000)
      slowest = Math.max(slowest, performance.now() - started)
      expect(found.length).toBeGreaterThan(0)
    }
    expect(ops.search(sql, 'invoice 12', 5000)).toContain('n12')
    expect(ops.search(sql, 'invoice 12', 5000).every((id) => names[Number(id.slice(1))]!.name.includes(' 12'))).toBe(true)
    // Comfortably within a keystroke, even on a slow machine.
    expect(slowest).toBeLessThan(250)
    // Indexed again with one name changed: quick, as after each sync.
    const again = performance.now()
    ops.indexNames(sql, 's1', names.map((n) => (n.id === 'n7' ? { ...n, name: 'renamed' } : n)))
    expect(performance.now() - again).toBeLessThan(1000)
    expect(ops.search(sql, 'renamed', 10)).toEqual(['n7'])
  })

  it('replaces a space’s names when indexed again', () => {
    ops.indexNames(sql, 's1', [{ id: 'a', name: 'old' }])
    ops.indexNames(sql, 's1', [{ id: 'a', name: 'new' }])
    expect(ops.search(sql, 'old', 10)).toEqual([])
    expect(ops.search(sql, 'new', 10)).toEqual(['a'])
  })

  it('writes only what changed when indexed again, and leaves other spaces be', () => {
    ops.indexNames(sql, 's1', [
      { id: 'a', name: 'alpha' },
      { id: 'b', name: 'beta' },
      { id: 'c', name: 'gamma' },
    ])
    ops.indexNames(sql, 's2', [{ id: 'x/a', name: 'alpha two' }])
    const rowids = () => new Map(sql.all<{ rowid: number; id: string }>('SELECT rowid, id FROM names').map((r) => [r.id, r.rowid]))
    const before = rowids()
    ops.indexNames(sql, 's1', [
      { id: 'a', name: 'alpha' },
      { id: 'b', name: 'bravo' },
      { id: 'd', name: 'delta' },
    ])
    const after = rowids()
    expect(after.get('a')).toBe(before.get('a'))
    expect(after.get('x/a')).toBe(before.get('x/a'))
    expect(after.has('c')).toBe(false)
    expect(ops.search(sql, 'beta', 10)).toEqual([])
    expect(ops.search(sql, 'bravo', 10)).toEqual(['b'])
    expect(ops.search(sql, 'delta', 10)).toEqual(['d'])
    expect(ops.search(sql, 'alpha', 10).sort()).toEqual(['a', 'x/a'])
    expect(sql.all<{ n: number }>('SELECT COUNT(*) AS n FROM names')[0]!.n).toBe(4)
  })
})

describe('the chunk cache', () => {
  it('says what it has, and how much is kept', () => {
    ops.chunkAdded(sql, 'c1', 3 * MiB)
    ops.chunkAdded(sql, 'c2', 2 * MiB)
    ops.keep(sql, ['c2', 'c9'])
    expect(ops.cachedAmong(sql, ['c9', 'c2', 'c1'])).toEqual(['c2', 'c1'])
    expect(ops.cachedAmong(sql, [])).toEqual([])
    expect(ops.totals(sql)).toEqual({ cached: 5 * MiB, kept: 2 * MiB })
  })

  it('evicts the least recently used first, never what is kept', () => {
    ops.chunkAdded(sql, 'old', MiB, 1)
    ops.chunkAdded(sql, 'kept', MiB, 2)
    ops.chunkAdded(sql, 'mid', MiB, 3)
    ops.chunkAdded(sql, 'new', MiB, 4)
    ops.keep(sql, ['kept'])
    ops.chunksUsed(sql, [{ cid: 'old', size: MiB }], 5)
    // 4 MiB, 3 of it not kept: within the total, over the recent limit by 1 MiB.
    expect(ops.evict(sql, { total: 10 * MiB, recent: 2 * MiB })).toEqual(['mid'])
    expect(ops.allChunks(sql).sort()).toEqual(['kept', 'new', 'old'])
    // Over the total: what's kept stays even if that's not enough.
    expect(ops.evict(sql, { total: MiB / 2, recent: 10 * MiB })).toEqual(['new', 'old'])
    expect(ops.allChunks(sql)).toEqual(['kept'])
  })

  it('makes room when a write was refused, within its limits or not', () => {
    ops.chunkAdded(sql, 'a', MiB, 1)
    ops.chunkAdded(sql, 'b', MiB, 2)
    ops.chunkAdded(sql, 'c', MiB, 3)
    const limits = { total: 100 * MiB, recent: 100 * MiB }
    expect(ops.evict(sql, limits)).toEqual([])
    expect(ops.evict(sql, limits, MiB + 1)).toEqual(['a', 'b'])
  })

  it('adds back a chunk the index lost when it is used', () => {
    ops.chunksUsed(sql, [{ cid: 'lost', size: 7 }], 10)
    ops.chunksUsed(sql, [{ cid: 'lost', size: 7 }], 20)
    expect(sql.all('SELECT cid, size, used FROM chunks')).toEqual([{ cid: 'lost', size: 7, used: 20 }])
    ops.chunkRemoved(sql, 'lost')
    expect(ops.allChunks(sql)).toEqual([])
  })
})
