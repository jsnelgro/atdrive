// Real service boundaries, with only OAuth transport and IndexedDB simulated.
import { cidForRawBytes } from '@atproto/lex-data'
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { acceptAnnouncement, activeLogin, signedIn } from '../../src/ts/services/auth.ts'
import { enableCache } from '../../src/ts/services/cache.ts'
import { spaceHandlers } from '../../src/ts/services/space.ts'
import { choose, uploadCounts, uploadHandlers } from '../../src/ts/services/upload.ts'

const state = vi.hoisted(() => ({
  current: 'did:plc:alice',
  login: 'first',
  commits: [] as string[],
  sent: [] as { did: string; size: number; end: string }[],
  firstBlob: () => {},
}))

vi.mock('@atproto/oauth-client-browser', () => ({
  OAuthClient: class {
    async restore(did: string) {
      return {
        did,
        async fetchHandler(url: string, init: { body: ArrayBuffer }) {
          if (url === '/xrpc/com.atproto.space.applyWrites') {
            state.commits.push(did)
            return Response.json({ results: [] })
          }
          if (url !== '/xrpc/com.atproto.repo.uploadBlob') throw new Error('Unexpected request')
          const bytes = new Uint8Array(init.body)
          const size = bytes.length
          const cid = String(await cidForRawBytes(bytes))
          state.sent.push({ did, size, end: new TextDecoder().decode(bytes.slice(-4)) })
          state.firstBlob()
          return Response.json({ blob: { ref: { $link: cid }, size } })
        },
      }
    }
  },
}))

function pending<T>(result: T) {
  const request = { result, onsuccess: () => {} }
  queueMicrotask(() => request.onsuccess())
  return request
}

const alice = 'did:plc:alice'
const bob = 'did:plc:bob'

beforeEach(async () => {
  state.current = alice
  state.login = 'first'
  state.sent = []
  state.commits = []
  vi.stubGlobal('fetch', () => { throw new Error('Network disabled') })
  vi.stubGlobal('self', { location: { origin: 'https://local.invalid' } })
  // Only the asynchronous "account/current" IndexedDB read is used.
  vi.stubGlobal('indexedDB', {
    databases: async () => [{ name: 'atdrive-auth' }],
    open: () => pending({
      transaction: () => ({
        objectStore: () => ({
          get: () => pending({ value: state.current, login: state.login }),
        }),
      }),
    }),
  })
  expect((await signedIn()).did).toBe(alice)
})

afterEach(async () => {
  await uploadHandlers['upload:reset']({})
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
})

it.each([bob, alice])('does not send the rest of a plain file to the next login (%s)', async (next) => {
  const sent = new Promise<void>((resolve) => { state.firstBlob = resolve })
  const first = new Uint8Array(4 << 20)
  const tail = new TextEncoder().encode('TAIL')
  const file = new File([first, tail], 'chosen-by-alice.bin')
  // Simulate a slow local read. The first 4 MiB force a real FastCDC boundary.
  vi.spyOn(file, 'stream').mockImplementation(() => new ReadableStream({
    async start(controller) {
      controller.enqueue(first)
      await sent
      // A second tab completed OAuth and changed account/current. The cache
      // callback is the production behavior of the worker's invalidate event.
      state.current = next
      state.login = 'second'
      enableCache(false)
      controller.enqueue(tail)
      controller.close()
    },
  }))
  const [chosen] = choose([{ file, path: file.name }])
  const prepared = await uploadHandlers['upload:prepare']({ known: [] })
  if ('error' in prepared) throw new Error(prepared.error)
  const result = await uploadHandlers['upload:store']({ upload: prepared.upload, file: chosen!.id })
  expect(result).toEqual({ error: { kind: 'cancelled' } })
  expect(state.sent).toHaveLength(1)
  expect(state.sent[0]).toMatchObject({ did: alice, size: first.length })
  expect(uploadCounts()).toEqual({ files: 0, batches: 0 })
})

it('cannot recreate a batch if logout runs while preparation checks ownership', async () => {
  choose([{ file: new File([], 'empty'), path: 'empty' }])
  const pending = uploadHandlers['upload:prepare']({ known: [] })
  await uploadHandlers['upload:reset']({})
  expect(await pending).toEqual({ error: 'staleLogin' })
  expect(uploadCounts()).toEqual({ files: 0, batches: 0 })
})

it('refuses preparation and drops the queue when a new login is already active', async () => {
  choose([{ file: new File([], 'empty'), path: 'empty' }])
  state.login = 'second'
  expect(await uploadHandlers['upload:prepare']({ known: [] })).toEqual({ error: 'staleLogin' })
  expect(uploadCounts()).toEqual({ files: 0, batches: 0 })
})

it('checks the owner again at the record transaction, even after the final preflight', async () => {
  const [chosen] = choose([{ file: new File([], 'empty'), path: 'empty' }])
  const prepared = await uploadHandlers['upload:prepare']({ known: [] })
  if ('error' in prepared) throw new Error(prepared.error)
  const args = { ...prepared, file: chosen!.id }
  expect(await uploadHandlers['upload:store'](args)).toMatchObject({ size: 0 })
  expect(await uploadHandlers['upload:beforeWrite']({ ...args, final: true })).toBeUndefined()
  const transaction = { ...prepared, space: 'at://did:plc:alice/space/app.atdrive.drive/default', writes: [] }
  expect(await spaceHandlers['space:applyWrites'](transaction)).toEqual({ cids: [] })
  state.login = 'second'
  expect(await spaceHandlers['space:applyWrites'](transaction)).toHaveProperty('error')
  expect(state.commits).toEqual([alice])
})

it('ignores a delayed logout broadcast from a previous login for this DID', () => {
  expect(acceptAnnouncement({ type: 'signedOut', login: 'old' })).toBe(false)
  expect(activeLogin()).toEqual({ did: alice, id: 'first' })
})
