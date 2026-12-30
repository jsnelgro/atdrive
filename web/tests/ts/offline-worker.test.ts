import * as ConcurrentTask from '@andrewmacmurray/elm-concurrent-task'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import type { Handlers } from '../../generated/ts/services.ts'
// @ts-expect-error: compiled by vite-plugin-elm
import { Elm } from '../../src/elm/Worker.elm'

const did = 'did:plc:alice'
const pds = 'https://alice.test'
const media = ['a', 'b', 'c', 'd', 'e']
const cids = media.map((id) => 'cid-' + id)
const record = (collection: string, rkey: string, fields: object) =>
  ({ collection, rkey, cid: 'record-' + rkey, value: { $type: collection, ...fields } })
const records = [
  record('app.atdrive.settings', 'self', { generation: 1, retentionDays: 30, name: 'Drive' }),
  record('app.atdrive.node', 'media', { kind: 'folder', name: 'Media' }),
  ...media.map((id) => record('app.atdrive.node', id, {
    kind: 'file', name: id, parent: 'media', size: 1,
    chunks: [{ $type: 'blob', ref: { $link: 'cid-' + id }, mimeType: 'text/plain', size: 1 }],
  })),
]

type Ports = ConcurrentTask.ElmPorts & {
  fromPage: { send(value: unknown): void }
  fromServices: { send(value: unknown): void }
  toPage: { subscribe(callback: (value: { type: string }) => void): void }
}

function pause() {
  let release!: () => void
  const pending = new Promise<void>((resolve) => { release = resolve })
  return { pending, release }
}

// Run Worker.elm through its real ports. Drain the Elm and ConcurrentTask message queues
// after each action. Nothing can complete a paused operation until the test releases it.
async function openDrive(leader = true) {
  const { ports } = Elm.Worker.init() as { ports: Ports }
  const messages: unknown[] = []
  const cached = new Set<string>()
  const usage = vi.fn<Handlers['cache:usage']>(() => ({ cached: cached.size, kept: 0, persisted: true }))
  const has = vi.fn<Handlers['cache:has']>(() => [...cached])
  const download = vi.fn<Handlers['cache:download']>(({ chunks }) => {
    for (const { cid } of chunks) cached.add(cid)
    return { fetched: chunks.length }
  })
  const downloads = () => download.mock.calls.flatMap(([args]) => args.chunks.map((chunk) => chunk.cid))
  const announce = vi.fn<Handlers['store:announce']>()
  const configured: string[][] = []
  const tasks = {
    'auth:restore': () => ({ did, pds, scope: '' }),
    'auth:signOut': () => {},
    'files:reset': () => {},
    'upload:reset': () => {},
    'identity:resolveDid': () => ({ did, pds, handleVerified: false }),
    'identity:profile': () => ({}),
    'device:trust': () => null,
    'store:open': () => {},
    'store:role': () => ({ leader }),
    'store:spaces': () => [{
      space: 'at://' + did + '/space/app.atdrive.drive/default',
      repo: did, rev: '1', state: '', syncedAt: 0, records,
    }],
    'store:pins': () => [],
    'store:get': () => null,
    'store:put': () => {},
    'store:indexNames': () => {},
    'store:setPin': () => {},
    'store:announce': announce,
    'store:wantSync': () => {},
    'space:openOwn': () => ({ session: 'own' }),
    // No background sync can rescue a dropped request.
    'space:changes': () => new Promise<never>(() => {}),
    'space:connect': () => ({ error: { kind: 'notShared' } }),
    'cache:usage': usage,
    'cache:configure': ({ keep }) => {
      configured.push([...keep].sort())
      return { evicted: 0 }
    },
    'cache:has': has,
    'cache:download': download,
  } satisfies Partial<Handlers>
  ConcurrentTask.register({ ports, tasks })
  ports.toPage.subscribe((message) => { if (message.type === 'offline') messages.push(message) })

  async function send(value: unknown) {
    ports.fromPage.send(value)
    await vi.runAllTimersAsync()
  }
  async function pin(id: string, on: boolean) {
    announce.mockClear()
    await send({ type: 'keepOffline', id, on })
    // Acknowledgement means the worker processed the pin while the other task was paused.
    expect(announce).toHaveBeenCalledWith({ event: { type: 'pins' } })
  }
  async function changed() {
    ports.fromServices.send({ type: 'cacheChanged' })
    await vi.runAllTimersAsync()
  }
  await send({ type: 'restore' })
  expect(has).toHaveBeenCalledTimes(1)
  expect(configured).toEqual(leader ? [[]] : [])
  return { usage, has, pin, changed, send, messages, configured, download, downloads, cached }
}

describe('offline refresh in the drive worker', () => {
  beforeEach(() => { vi.useFakeTimers({ now: 60_000 }) })
  afterEach(() => { vi.useRealTimers() })

  it('downloads just the missing files of a folder pinned when idle', async () => {
    const w = await openDrive()
    w.cached.add('cid-c')
    await w.pin('media', true)
    expect(w.configured.at(-1)).toEqual(cids)
    expect(w.downloads().sort()).toEqual(cids.filter((cid) => cid !== 'cid-c'))
  })

  it('fetches every file pinned while an older snapshot is still being checked', async () => {
    const w = await openDrive()
    const scan = pause()
    w.has.mockImplementationOnce(() => scan.pending.then(() => []))
    await w.changed()
    expect(w.has).toHaveBeenCalledTimes(2)
    await w.pin('media', true)
    expect(w.configured).toEqual([[], []])
    scan.release()
    await vi.runAllTimersAsync()
    // Check downloads before any cache notification could kick off another scan.
    expect(w.configured).toEqual([[], [], cids])
    expect(w.downloads().sort()).toEqual(cids)
    await w.changed()
    expect(w.messages.at(-1)).toMatchObject({ pinned: ['media'], available: media, fetching: 0 })
    expect(w.downloads()).toHaveLength(5)
  })

  it.each(['succeeds', 'fails'])('uses only the latest pins when an obsolete scan %s', async (result) => {
    const w = await openDrive()
    const scan = pause()
    w.has.mockImplementationOnce(async () => {
      await scan.pending
      if (result === 'fails') throw new Error('interrupted')
      return []
    })
    await w.pin('media', true)
    await w.pin('media', false)
    await w.pin('b', true)
    await w.changed()
    expect(w.downloads()).toEqual([])
    scan.release()
    await vi.runAllTimersAsync()
    expect(w.configured).toEqual([[], cids, ['cid-b']])
    expect(w.downloads()).toEqual(['cid-b'])
  })

  it('replaces the remaining queue when the pins change during a download', async () => {
    const w = await openDrive()
    const file = pause()
    w.download.mockImplementationOnce(async () => {
      await file.pending
      w.cached.add('cid-a')
      return { fetched: 1 }
    })
    await w.pin('media', true)
    expect(w.downloads()).toEqual(['cid-a'])
    await w.pin('media', false)
    await w.pin('e', true)
    file.release()
    await vi.runAllTimersAsync()
    expect(w.downloads()).toEqual(['cid-a', 'cid-e'])
    expect(w.configured).toEqual([[], cids, ['cid-e']])
  })

  it('remembers a cache notification that precedes the last download reply', async () => {
    const w = await openDrive()
    const file = pause()
    w.download.mockImplementationOnce(async () => {
      w.cached.add('cid-d')
      await file.pending
      return { fetched: 1 }
    })
    await w.pin('d', true)
    await w.changed()
    file.release()
    await vi.runAllTimersAsync()
    expect(w.messages.at(-1)).toMatchObject({ available: ['d'], fetching: 0 })
    expect(w.downloads()).toEqual(['cid-d'])
  })

  it.each(['full', 'network'] as const)('keeps a newer pin when a download fails (%s)', async (kind) => {
    const w = await openDrive()
    const file = pause()
    w.download.mockImplementationOnce(async () => {
      await file.pending
      return { error: { kind, message: 'interrupted' } }
    })
    await w.pin('a', true)
    await w.pin('e', true)
    file.release()
    await vi.runAllTimersAsync()
    expect(w.configured.at(-1)).toEqual(['cid-a', 'cid-e'])
    expect(w.downloads()).toEqual(['cid-a', 'cid-e'])
    expect(w.messages.at(-1)).toMatchObject({ fetching: 0 })
    await w.changed()
    expect(w.messages.at(-1)).toMatchObject({ fetching: 0, available: ['e'] })
    expect(w.downloads()).toEqual(['cid-a', 'cid-e'])
  })

  it('stops on a full cache without retrying the batch', async () => {
    const w = await openDrive()
    w.download.mockReturnValue({ error: { kind: 'full', message: 'full' } })
    await w.pin('media', true)
    expect(w.downloads()).toEqual(['cid-a'])
    expect(w.messages.at(-1)).toMatchObject({ fetching: 0, problem: expect.stringContaining('no more room') })
  })

  it('never configures the cache or downloads in a follower tab', async () => {
    const w = await openDrive(false)
    await w.pin('media', true)
    w.cached.add('cid-b')
    await w.changed()
    expect(w.messages.at(-1)).toMatchObject({ pinned: ['media'], available: ['b'], fetching: 0 })
    expect(w.configured).toEqual([])
    expect(w.downloads()).toEqual([])
  })

  it('ignores an outstanding scan after signing out and back in to the same account', async () => {
    const w = await openDrive()
    const scan = pause()
    w.has.mockImplementationOnce(() => scan.pending.then(() => []))
    await w.pin('media', true)
    await w.send({ type: 'signOut' })
    const fresh = pause()
    w.has.mockImplementationOnce(() => fresh.pending.then(() => ['cid-b']))
    await w.send({ type: 'restore' })
    expect(w.has).toHaveBeenCalledTimes(3)
    scan.release()
    await vi.runAllTimersAsync()
    expect(w.downloads()).toEqual([])
    fresh.release()
    await vi.runAllTimersAsync()
    expect(w.messages.at(-1)).toMatchObject({ pinned: [], available: ['b'] })
  })

  it('does not apply an old keep list if sign-out interrupted the quota lookup', async () => {
    const w = await openDrive()
    const quota = pause()
    w.usage.mockImplementationOnce(async () => {
      await quota.pending
      return { cached: 0, kept: 0, persisted: true }
    })
    await w.pin('media', true)
    expect(w.configured).toEqual([[]])
    await w.send({ type: 'signOut' })
    await w.send({ type: 'restore' })
    expect(w.configured).toEqual([[], []])
    quota.release()
    await vi.runAllTimersAsync()
    expect(w.configured).toEqual([[], []])
    expect(w.downloads()).toEqual([])
  })
})
