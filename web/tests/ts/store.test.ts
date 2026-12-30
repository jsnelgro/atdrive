import init from '@sqlite.org/sqlite-wasm'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { execute } from '../../src/ts/store/db.ts'
import * as chunks from '../../src/ts/store/chunks.ts'
import * as ops from '../../src/ts/store/ops.ts'
import type { Sql } from '../../src/ts/store/ops.ts'
import { sqlOf } from '../../src/ts/store/sql.ts'

vi.mock('../../src/ts/store/chunks.ts', () => ({
  removeAll: async () => {},
  remove: vi.fn(async () => {}),
  fileSize: vi.fn(),
}))

// The same queries the worker runs on its database in OPFS, on one in memory.
const sqlite3 = await init()

function memory(): Sql {
  return sqlOf(new sqlite3.oo1.DB(':memory:', 'c') as never)
}

const record = (rkey: string, cid: string, value: unknown = { name: rkey }) => ({ collection: 'app.atdrive.node', rkey, cid, value })
const MiB = 1024 * 1024

let sql: Sql
beforeEach(() => {
  sql = memory()
  ops.migrate(sql)
})

describe('the database', () => {
  it('migrates once', async () => {
    expect(sql.all<{ user_version: number }>('PRAGMA user_version')[0]!.user_version).toBe(ops.VERSION)
    ops.migrate(sql)
    expect(sql.all<{ n: number }>('SELECT COUNT(*) AS n FROM outbox')[0]!.n).toBe(0)
  })

  it("is one account's, and wiped for another", async () => {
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

  it('wipes what was written with no account (after signing out)', async () => {
    ops.open(sql, 'did:plc:a')
    ops.wipe(sql)
    ops.setPin(sql, 'late', true)
    expect(ops.open(sql, 'did:plc:a')).toEqual({ wiped: true })
    expect(ops.pins(sql)).toEqual([])
  })
})

describe('store ownership', () => {
  const alice = { account: 'did:plc:a' }
  const bob = { account: 'did:plc:b' }
  const space = 'at://did:plc:a/space/app.atdrive.drive/self'
  const many = Array.from({ length: ops.PART + 1 }, (_, i) => record('document' + i, 'c' + i))
  const save = { space, repo: alice.account, rev: 'r1', state: 's1', replace: true, put: many, delete: [] }

  it.each(['save', 'index'])('serializes opening B during A’s multi-part %s', async (op) => {
    const a = await execute(sql, 'open', alice)
    const work = op === 'save'
      ? execute(sql, 'saveSpace', save, a)
      : execute(sql, 'indexNames', { space, names: many.map(({ rkey }) => ({ id: rkey, name: rkey })) }, a)
    // Let the writer reach its first pause.
    await Promise.resolve()
    const [, b] = await Promise.all([work, execute(sql, 'open', bob)])
    expect(ops.account(sql)).toBe(bob.account)
    expect(await execute(sql, 'spaces', undefined, b)).toEqual([])
    expect(await execute(sql, 'search', { query: 'document', limit: 50 }, b)).toEqual([])
  })

  it('checks ownership when a queued writer starts and when another tab replays a request', async () => {
    const a = await execute(sql, 'open', alice)
    const switching = execute(sql, 'open', bob)
    const queued = execute(sql, 'saveSpace', save, a)
    const b = await switching
    await expect(queued).rejects.toThrow(/session changed/)
    await expect(execute(sql, 'setPin', { id: 'late', on: true }, a)).rejects.toThrow(/session changed/)
    await expect(execute(sql, 'spaces', undefined, a)).rejects.toThrow(/session changed/)
    await expect(execute(sql, 'wipe', alice, a)).rejects.toThrow(/session changed/)
    expect(await execute(sql, 'pins', undefined, b)).toEqual([])
    expect(await execute(sql, 'spaces', undefined, b)).toEqual([])
  })

  describe('signing out', () => {
    const pin = { id: 'secret plans', on: true }
    const pinned = async (account: { account: string }) => execute(sql, 'setPin', pin, await execute(sql, 'open', account))

    it('wipes the account’s data from a tab that has no session yet', async () => {
      await pinned(alice)
      await execute(sql, 'wipeBeforeOpen', alice)
      expect(ops.pins(sql)).toEqual([])
      expect(ops.account(sql)).toBeUndefined()
    })

    it('wipes after an open that was already on its way', async () => {
      await pinned(alice)
      const opening = execute(sql, 'open', alice).catch(() => 'refused')
      await execute(sql, 'wipeBeforeOpen', alice)
      await opening
      expect(ops.pins(sql)).toEqual([])
      expect(ops.session(sql)).toBeUndefined()
    })

    it('wipes whatever is here when no one is signed in', async () => {
      await pinned(alice)
      await execute(sql, 'wipeBeforeOpen', { account: null })
      expect(ops.pins(sql)).toEqual([])
    })

    it('leaves the data of someone who signed in since', async () => {
      await pinned(bob)
      await expect(execute(sql, 'wipeBeforeOpen', alice)).rejects.toThrow(/session changed/)
      expect(ops.pins(sql)).toEqual([pin.id])
    })
  })

  it('keeps a session across leadership changes and rotates it on sign-out', async () => {
    const first = await execute(sql, 'open', alice)
    expect(await execute(sql, 'open', alice)).toBe(first)
    await execute(sql, 'wipe', alice, first)
    const second = await execute(sql, 'open', alice)
    expect(second).not.toBe(first)
    await expect(execute(sql, 'put', { key: 'old', value: 1 }, first)).rejects.toThrow(/session changed/)
    expect(await execute(sql, 'get', { key: 'old' }, second)).toBeNull()
  })
})

describe('spaces', () => {
  const base = { space: 'at://did:plc:a/space/app.atdrive.drive/self', repo: 'did:plc:a' }

  it('keep their records, revision and set hash', async () => {
    await ops.saveSpace(sql, { ...base, rev: 'r1', state: 's1', replace: true, put: [record('a', 'c1'), record('b', 'c2')], delete: [] }, 1000)
    expect(ops.spaces(sql)).toEqual([{ ...base, rev: 'r1', state: 's1', syncedAt: 1000, records: [record('a', 'c1'), record('b', 'c2')] }])
  })

  it('take changes in, or are replaced whole', async () => {
    await ops.saveSpace(sql, { ...base, rev: 'r1', state: 's1', replace: true, put: [record('a', 'c1'), record('b', 'c2')], delete: [] })
    await ops.saveSpace(sql, {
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

    await ops.saveSpace(sql, { ...base, rev: 'r3', state: 's3', replace: true, put: [record('z', 'c9')], delete: [] })
    expect(ops.spaces(sql)[0]!.records.map((r) => r.rkey)).toEqual(['z'])
  })

  it('read again whole are saved in parts, and kept only once every part is', async () => {
    await ops.saveSpace(sql, { ...base, rev: 'r1', state: 's1', replace: true, put: [record('old', 'c0')], delete: [] })
    const many = Array.from({ length: ops.PART * 2 + 10 }, (_, i) => record(`n${String(i).padStart(5, '0')}`, `c${i}`))
    const seen: number[] = []
    await ops.saveSpace(sql, { ...base, rev: 'r2', state: 's2', replace: true, put: many, delete: [] }, 2000, async () => {
      // Between parts: a search can run, and the space isn't kept, so nothing reads it half written.
      seen.push(ops.spaces(sql).length)
    })
    expect(seen).toEqual([0, 0, 0])
    const [s] = ops.spaces(sql)
    expect(s!.rev).toBe('r2')
    expect(s!.records.map((r) => r.rkey)).toEqual(many.map((r) => r.rkey))

    // Cut short (the tab closed): not kept, so the next sync reads it again.
    let parts = 0
    await expect(
      ops.saveSpace(sql, { ...base, rev: 'r3', state: 's3', replace: true, put: many, delete: [] }, 3000, async () => {
        if (++parts === 2) throw new Error('closed')
      }),
    ).rejects.toThrow('closed')
    expect(ops.spaces(sql)).toEqual([])
  })

  it('have their names indexed in parts', async () => {
    const names = Array.from({ length: ops.PART * 2 + 10 }, (_, i) => ({ id: `n${i}`, name: `photo ${i}` }))
    let pauses = 0
    await ops.indexNames(sql, base.space, names, async () => {
      pauses++
    })
    expect(pauses).toBe(2)
    expect(ops.search(sql, 'photo', 10_000).length).toBe(names.length)
  })

  it('are forgotten with their names', async () => {
    await ops.saveSpace(sql, { ...base, rev: 'r1', state: 's1', replace: true, put: [record('a', 'c1')], delete: [] })
    await ops.indexNames(sql, base.space, [{ id: 'a', name: 'Report.pdf' }])
    ops.forgetSpace(sql, base.space)
    expect(ops.spaces(sql)).toEqual([])
    expect(ops.search(sql, 'report', 10)).toEqual([])
  })
})

describe('searching names', () => {
  it('finds words by prefix, accents and case aside', async () => {
    await ops.indexNames(sql, 's1', [
      { id: 'a', name: 'Café menu.pdf' },
      { id: 'b', name: 'Trip to Lisbon' },
    ])
    await ops.indexNames(sql, 's2', [{ id: 'x/c', name: 'lisbon-map.png' }])
    expect(ops.search(sql, 'cafe', 10)).toEqual(['a'])
    expect(ops.search(sql, 'LIS', 10).sort()).toEqual(['b', 'x/c'])
    expect(ops.search(sql, 'trip lis', 10)).toEqual(['b'])
  })

  it('takes nothing typed as query syntax', async () => {
    await ops.indexNames(sql, 's1', [{ id: 'a', name: 'notes (draft) "v2"' }])
    expect(ops.ftsQuery('a OR b')).toBe('"a"* "OR"* "b"*')
    expect(ops.ftsQuery('*"()')).toBeUndefined()
    expect(ops.search(sql, '"draft*', 10)).toEqual(['a'])
    expect(ops.search(sql, ')(', 10)).toEqual([])
  })

  it('searches 50,000 names as you type', async () => {
    const words = ['report', 'photo', 'invoice', 'notes', 'draft', 'trip', 'lisbon', 'budget', 'scan', 'music']
    const names = Array.from({ length: 50_000 }, (_, i) => ({
      id: `n${i}`,
      name: `${words[i % 10]} ${words[(i * 7) % 10]} ${i}.${i % 3 ? 'pdf' : 'jpg'}`,
    }))
    await ops.indexNames(sql, 's1', names)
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
    await ops.indexNames(sql, 's1', names.map((n) => (n.id === 'n7' ? { ...n, name: 'renamed' } : n)))
    expect(performance.now() - again).toBeLessThan(1000)
    expect(ops.search(sql, 'renamed', 10)).toEqual(['n7'])
  })

  it('replaces a space’s names when indexed again', async () => {
    await ops.indexNames(sql, 's1', [{ id: 'a', name: 'old' }])
    await ops.indexNames(sql, 's1', [{ id: 'a', name: 'new' }])
    expect(ops.search(sql, 'old', 10)).toEqual([])
    expect(ops.search(sql, 'new', 10)).toEqual(['a'])
  })

  it('writes only what changed when indexed again, and leaves other spaces be', async () => {
    await ops.indexNames(sql, 's1', [
      { id: 'a', name: 'alpha' },
      { id: 'b', name: 'beta' },
      { id: 'c', name: 'gamma' },
    ])
    await ops.indexNames(sql, 's2', [{ id: 'x/a', name: 'alpha two' }])
    const rowids = () => new Map(sql.all<{ rowid: number; id: string }>('SELECT rowid, id FROM names').map((r) => [r.id, r.rowid]))
    const before = rowids()
    await ops.indexNames(sql, 's1', [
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
  function checkTotals() {
    const [sum] = sql.all(`SELECT COALESCE(SUM(size), 0) AS cached,
      COALESCE(SUM(CASE WHEN cid IN (SELECT cid FROM kept) THEN size ELSE 0 END), 0) AS kept FROM chunks`)
    expect(ops.totals(sql)).toEqual(sum)
  }

  it('backfills an existing v1 index and tracks replacements, pin changes, repairs and wipe', () => {
    sql = memory()
    sql.run('CREATE TABLE chunks (cid TEXT PRIMARY KEY, size INTEGER NOT NULL, used INTEGER NOT NULL) WITHOUT ROWID')
    sql.run('CREATE TABLE kept (cid TEXT PRIMARY KEY) WITHOUT ROWID')
    sql.run("INSERT INTO chunks VALUES ('a', 4, 1), ('b', 8, 2)")
    sql.run("INSERT INTO kept VALUES ('b'), ('c')")
    sql.run('PRAGMA user_version = 1')
    ops.migrate(sql)
    checkTotals()
    ops.chunkAdded(sql, 'b', 13, 3)
    ops.chunkAdded(sql, 'a', 1, 4)
    ops.chunkAdded(sql, 'c', 2, 5)
    checkTotals()
    ops.keep(sql, ['a', 'a', 'missing'])
    checkTotals()
    ops.chunksUsed(sql, [{ cid: 'b', size: 13 }], 7)
    ops.chunkRemoved(sql, 'a')
    ops.chunkRemoved(sql, 'a')
    checkTotals()
    ops.chunkAdded(sql, 'a', 7)
    expect(ops.evict(sql, { total: 10, recent: 10 })).toEqual(['c', 'b'])
    checkTotals()
    ops.wipe(sql)
    checkTotals()
    expect(ops.totals(sql)).toEqual({ cached: 0, kept: 0 })
  })

  it('reads just one candidate for a small eviction and pages across timestamp ties', () => {
    const ids = Array.from({ length: 300 }, (_, i) => 'c' + String(i).padStart(3, '0'))
    for (const cid of [...ids].reverse()) ops.chunkAdded(sql, cid, 2, 1)
    const pinned = ids.filter((_, i) => i % 5 === 0)
    const available = ids.filter((id) => !pinned.includes(id))
    ops.keep(sql, pinned)
    const pages: number[] = []
    const measured = { ...sql, all<T>(query: string, bind?: unknown[]) {
      const rows = sql.all<T>(query, bind)
      if (query.includes('ORDER BY used')) pages.push(rows.length)
      return rows
    } }
    const limits = { total: 600, recent: 480 }
    expect(ops.evict(measured, limits, 1)).toEqual(available.slice(0, 1))
    expect(pages).toEqual([1])
    expect(ops.evict(measured, limits, 259)).toEqual(available.slice(1, 131))
    expect(Math.max(...pages)).toBeLessThanOrEqual(64)
    checkTotals()
    expect(ops.evict(measured, { total: 0, recent: 0 })).toEqual(available.slice(131))
    expect(ops.allChunks(sql).sort()).toEqual(pinned)
    checkTotals()
  })


  it('says what it has, and how much is kept', async () => {
    ops.chunkAdded(sql, 'c1', 3 * MiB)
    ops.chunkAdded(sql, 'c2', 2 * MiB)
    ops.keep(sql, ['c2', 'c9'])
    expect(ops.cachedAmong(sql, ['c9', 'c2', 'c1'])).toEqual(['c2', 'c1'])
    expect(ops.cachedAmong(sql, [])).toEqual([])
    expect(ops.totals(sql)).toEqual({ cached: 5 * MiB, kept: 2 * MiB })
  })

  it('evicts the least recently used first, never what is kept', async () => {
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

  it('makes room when a write was refused, within its limits or not', async () => {
    ops.chunkAdded(sql, 'a', MiB, 1)
    ops.chunkAdded(sql, 'b', MiB, 2)
    ops.chunkAdded(sql, 'c', MiB, 3)
    const limits = { total: 100 * MiB, recent: 100 * MiB }
    expect(ops.evict(sql, limits)).toEqual([])
    expect(ops.evict(sql, limits, MiB + 1)).toEqual(['a', 'b'])
  })

  it('repairs a lost row only when the backing file still has the expected size', async () => {
    const session = await execute(sql, 'open', { account: 'did:plc:a' })
    const used = [{ cid: 'lost', size: 7 }, { cid: 'short', size: 10 }, { cid: 'gone', size: 1 }]
    vi.mocked(chunks.fileSize).mockResolvedValueOnce(7).mockResolvedValueOnce(3).mockRejectedValueOnce(new Error('missing'))
    await execute(sql, 'chunksUsed', { used }, session)
    ops.chunksUsed(sql, [{ cid: 'lost', size: 7 }], 20)
    expect(sql.all('SELECT cid, size, used FROM chunks')).toEqual([{ cid: 'lost', size: 7, used: 20 }])
    checkTotals()
    ops.chunkRemoved(sql, 'lost')
    checkTotals()
    expect(ops.allChunks(sql)).toEqual([])
  })

  it('finishes eviction before checking a delayed hit and ignores a previous account’s hits', async () => {
    const a = await execute(sql, 'open', { account: 'did:plc:a' })
    const chunk = { cid: 'old', size: 1024 }
    ops.chunkAdded(sql, chunk.cid, chunk.size)
    let present = true
    vi.mocked(chunks.remove).mockImplementationOnce(async () => {
      await Promise.resolve()
      present = false
    })
    vi.mocked(chunks.fileSize).mockImplementationOnce(async () => present ? chunk.size : undefined)
    const eviction = execute(sql, 'makeRoom', { bytes: 1 }, a)
    const hit = execute(sql, 'chunksUsed', { used: [chunk] }, a)
    await Promise.all([eviction, hit])
    expect(ops.cachedAmong(sql, [chunk.cid])).toEqual([])
    expect(ops.totals(sql)).toEqual({ cached: 0, kept: 0 })
    await execute(sql, 'open', { account: 'did:plc:b' })
    await expect(execute(sql, 'chunksUsed', { used: [chunk] }, a)).rejects.toThrow(/session changed/)
    expect(ops.allChunks(sql)).toEqual([])
  })
})

it('preserves a new login when the previous sign-out is replayed for the same DID', async () => {
  const alice = { account: 'did:plc:a' }
  const first = await execute(sql, 'open', alice)
  await execute(sql, 'wipe', alice, first)
  const second = await execute(sql, 'open', alice)
  expect(second).not.toBe(first)
  await execute(sql, 'setPin', { id: 'new-login-pin', on: true }, second)

  // A worker can resend an unanswered request when the database leader changes.
  await execute(sql, 'wipe', alice, first).catch((error: Error) => {
    expect(error.message).toMatch(/session changed/)
  })
  expect(ops.pins(sql)).toEqual(['new-login-pin'])
  expect(ops.session(sql)).toBe(second)
})

it('rotates sessions on reauthorization and refuses a wipe queued under the old session', async () => {
  const alice = { account: 'did:plc:a' }
  const first = await execute(sql, 'open', { ...alice, login: 'first' })
  await execute(sql, 'setPin', { id: 'keep', on: true }, first)
  const opening = execute(sql, 'open', { ...alice, login: 'second' })
  const stale = execute(sql, 'wipe', alice, first)
  expect(await opening).toBe('second')
  await expect(stale).rejects.toThrow(/session changed/)
  await expect(execute(sql, 'wipe', alice)).rejects.toThrow(/session changed/)
  expect(ops.pins(sql)).toEqual(['keep'])
})
