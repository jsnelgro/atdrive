import { afterEach, expect, it, vi } from 'vitest'
import { authHandlers } from '../../src/ts/services/auth.ts'
import * as chunks from '../../src/ts/store/chunks.ts'
import { call, execute, start, writeChunk } from '../../src/ts/store/db.ts'
import * as ops from '../../src/ts/store/ops.ts'
import { sqlOf } from '../../src/ts/store/sql.ts'
import init from '@sqlite.org/sqlite-wasm'

vi.mock('../../src/ts/store/chunks.ts', () => ({
  removeAll: vi.fn(async () => {}),
  write: vi.fn(async () => {}),
}))

const sqlite3 = await init()
const alice = { did: 'did:plc:a', id: 'first' }
const second = { ...alice, id: 'second' }
function storage() {
  const sql = sqlOf(new sqlite3.oo1.DB(':memory:', 'c') as never)
  ops.migrate(sql)
  ops.open(sql, alice.did, second.id)
  ops.setPin(sql, 'keep', true)
  return sql
}

// Let this worker call a simulated database owner. The login lock can be held
// until another tab finishes signing in.
function worker(login: () => Promise<typeof alice | undefined>, wait = Promise.resolve()) {
  vi.stubGlobal('navigator', {
    locks: {
      request: (name: string, _options: unknown, action: () => Promise<unknown>) =>
        name === 'atdrive-login' ? wait.then(action) : undefined,
    },
  })
  vi.stubGlobal('BroadcastChannel', class {
    onmessage?: (e: { data: unknown }) => void
    postMessage({ kind, id, from }: { kind: string; id: number; from: string }) {
      if (kind === 'call') this.onmessage?.({ data: { kind: 'reply', id, to: from, ok: true, result: alice.id } })
    }
  })
  start(() => {}, login, () => {})
}
afterEach(() => {
  vi.unstubAllGlobals()
  vi.clearAllMocks()
})

it('rejects a replayed pre-open wipe after the same account signed back in', async () => {
  const sql = storage()
  worker(async () => second)
  await expect(execute(sql, 'wipeBeforeOpen', { account: alice.did })).rejects.toThrow(/session changed/)
  await expect(execute(sql, 'wipeBeforeOpen', { account: null })).rejects.toThrow(/session changed/)
  await expect(execute(sql, 'open', { account: alice.did, login: alice.id })).rejects.toThrow(/session changed/)
  expect(ops.pins(sql)).toEqual(['keep'])
  expect(chunks.removeAll).not.toHaveBeenCalled()
})

it('does not authorize any wipe after an account read failure', async () => {
  const sql = storage()
  worker(async () => { throw new Error('unavailable') })
  const deleteDatabase = vi.fn()
  vi.stubGlobal('indexedDB', {
    databases: async () => [{ name: 'atdrive-auth' }],
    open: () => { throw new Error('unavailable') },
    deleteDatabase,
  })
  await expect(authHandlers['auth:signOut']({})).rejects.toThrow('unavailable')
  await expect(execute(sql, 'wipeBeforeOpen', { account: null })).rejects.toThrow('unavailable')
  expect(ops.pins(sql)).toEqual(['keep'])
  expect(chunks.removeAll).not.toHaveBeenCalled()
  expect(deleteDatabase).not.toHaveBeenCalled()
})

it('rechecks the login before a delayed write can recreate a wiped plaintext chunk', async () => {
  let release!: () => void
  let live = alice
  worker(async () => live, new Promise((resolve) => { release = resolve }))
  await call('open', { account: alice.did, login: alice.id })
  const delayed = writeChunk('bafk', new Uint8Array([1]))
  live = second
  release()
  await expect(delayed).rejects.toThrow(/session changed/)
  expect(chunks.write).not.toHaveBeenCalled()
})
