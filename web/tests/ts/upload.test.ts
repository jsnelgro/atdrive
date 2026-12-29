// Storing a file's contents (`services/upload.ts`), with the PDS replaced by a map of blobs: cut
// as the chunker says, hashed whole, encrypted on an encrypted drive, and only what the drive
// doesn't have uploaded, once.

import { createHash } from 'node:crypto'
import { cidForRawBytes } from '@atproto/lex-data'
import { readFileSync } from 'node:fs'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { chunkSealing, cryptoHandlers, decryptChunk } from '../../src/ts/services/crypto.ts'
import { choose, network, reportUploading, store, uploadCounts, uploadHandlers } from '../../src/ts/services/upload.ts'
import { fromBase64 } from '../../src/ts/util/bytes.ts'
import { Chunker, gearTable } from '../../src/ts/util/fastcdc.ts'

const owner = { did: 'did:plc:a', id: 'first' }
vi.mock('../../src/ts/services/auth.ts', () => ({
  activeLogin: () => owner,
  currentLogin: async () => owner,
}))

const v = JSON.parse(readFileSync(new URL('../../../Tests/vectors/crypto_vectors.json', import.meta.url), 'utf8')) as { key: string; keyID: string }

/** Bytes that don't repeat (a counter, hashed), so the chunker cuts them as it would a real file. */
function contents(size: number, seed = 0): Uint8Array {
  const out = new Uint8Array(size)
  for (let offset = 0, n = seed; offset < size; offset += 32, n++) {
    out.set(createHash('sha256').update(String(n)).digest().subarray(0, Math.min(32, size - offset)), offset)
  }
  return out
}

const sha256 = (bytes: Uint8Array) => createHash('sha256').update(bytes).digest('hex')
const file = (bytes: Uint8Array, name = 'f.bin') => new File([bytes.slice()], name, { lastModified: 1_700_000_000_000 })
const never = new AbortController().signal

let blobs: Map<string, Uint8Array>
let sent: number
beforeEach(async () => {
  await uploadHandlers['upload:reset']({})
  reportUploading(() => {})
  blobs = new Map()
  sent = 0
  network.uploadBlob = async (bytes) => {
    sent++
    const cid = (await cidForRawBytes(bytes)).toString()
    blobs.set(cid, bytes.slice())
    return { cid, size: bytes.length }
  }
})

async function selectFile(size = 3) {
  const [chosen] = choose([{ file: file(contents(size)), path: 'a.bin' }])
  const prepared = await uploadHandlers['upload:prepare']({ known: [] })
  if ('error' in prepared) throw new Error(prepared.error)
  return { upload: prepared.upload, file: chosen!.id }
}

describe('the lifetime of a chosen file', () => {
  it.each(['success', 'failure', 'cancel', 'sign out'])('releases queued and running handles after %s', async (action) => {
    const running = await selectFile()
    const queued = await selectFile()
    expect(uploadCounts()).toEqual({ files: 2, batches: 2 })
    if (action === 'failure') network.uploadBlob = async () => { throw new Error('offline') }
    if (action === 'cancel') await uploadHandlers['upload:cancel'](running)
    if (action === 'sign out') {
      await uploadHandlers['upload:reset']({})
    } else {
      const result = await uploadHandlers['upload:store'](running)
      expect('error' in result).toBe(action !== 'success')
      for (const args of [running, queued]) {
        await uploadHandlers['upload:release']({ files: [args.file] })
        await uploadHandlers['upload:finish'](args)
      }
    }
    expect(uploadCounts()).toEqual({ files: 0, batches: 0 })
  })

  const cancelled = { error: { kind: 'cancelled' } }
  const gone = { error: { kind: 'gone' } }

  it.each(['cancel', 'sign out'])('stops during the last blob even if the transport completes after %s', async (action) => {
    const args = await selectFile()
    const send = network.uploadBlob
    let unblock!: () => void
    const blocked = new Promise<void>((resolve) => { unblock = resolve })
    let started!: (signal: AbortSignal | undefined) => void
    const request = new Promise<AbortSignal | undefined>((resolve) => { started = resolve })
    network.uploadBlob = async (bytes, signal) => {
      started(signal)
      await blocked
      return send(bytes, signal, owner)
    }
    const pending = uploadHandlers['upload:store'](args)
    const signal = await request
    if (action === 'cancel') await uploadHandlers['upload:cancel'](args)
    else await uploadHandlers['upload:reset']({})
    unblock()
    expect(await pending).toEqual(cancelled)
    expect(signal?.aborted).toBe(true)
    expect(await uploadHandlers['upload:beforeWrite']({ ...args, final: true })).toEqual(action === 'cancel' ? cancelled : gone)
    if (action === 'sign out') {
      const other = await selectFile()
      expect(await uploadHandlers['upload:store']({ ...args, file: other.file })).toEqual(gone)
    }
  })

  it('keeps a queued cancellation through an empty store and retry', async () => {
    const args = await selectFile(0)
    await uploadHandlers['upload:cancel'](args)
    expect(await uploadHandlers['upload:store'](args)).toEqual(cancelled)
    expect(await uploadHandlers['upload:store']({ ...args, forget: ['missing'] })).toEqual(cancelled)
    expect(sent).toBe(0)
  })

  it('can stop after storing or writing continuations, before publishing the file', async () => {
    const args = await selectFile()
    expect(await uploadHandlers['upload:store'](args)).toMatchObject({ size: 3 })
    expect(await uploadHandlers['upload:beforeWrite']({ ...args, final: false })).toBeUndefined()
    await uploadHandlers['upload:cancel'](args)
    expect(await uploadHandlers['upload:beforeWrite']({ ...args, final: true })).toEqual(cancelled)
    await uploadHandlers['upload:release']({ files: [args.file] })
    expect(await uploadHandlers['upload:beforeWrite']({ ...args, final: true })).toEqual(gone)
  })

  it('hands off to the final write, then allows cancellation again on a missing-blob retry', async () => {
    const args = await selectFile()
    const events: unknown[] = []
    reportUploading((event) => events.push(event))
    expect(await uploadHandlers['upload:store'](args)).toMatchObject({ size: 3 })
    expect(await uploadHandlers['upload:beforeWrite']({ ...args, final: true })).toBeUndefined()
    expect(events.at(-1)).toMatchObject({ file: args.file, committing: true })
    await uploadHandlers['upload:cancel'](args)
    expect(await uploadHandlers['upload:store']({ ...args, forget: ['missing'] })).toMatchObject({ size: 3 })
    await uploadHandlers['upload:cancel'](args)
    expect(await uploadHandlers['upload:beforeWrite']({ ...args, final: true })).toEqual(cancelled)
  })
})

describe('storing a file', () => {
  it('cuts it where the chunker does, uploads each chunk and hashes the whole', async () => {
    const bytes = contents(3 << 20)
    const gear = await gearTable()
    const stored = await store(file(bytes), { owner, known: new Set(), gear }, never, () => {})
    const chunker = new Chunker(gear)
    const expected = [...chunker.update(bytes), chunker.finish()!]
    expect(stored.chunks.map((c) => c.size)).toEqual(expected.map((c) => c.length))
    expect(stored.size).toBe(bytes.length)
    expect(stored.sha256).toBe(sha256(bytes))
    expect(stored.chunks.every((c) => c.mimeType === 'application/octet-stream' && c.id === undefined)).toBe(true)
    // Put back together from what was uploaded, it's the file.
    const back = Buffer.concat(stored.chunks.map((c) => blobs.get(c.cid)!))
    expect(sha256(back)).toBe(sha256(bytes))
    expect(stored.uploaded.sort()).toEqual(stored.chunks.map((c) => c.cid).sort())
    expect(stored.reused).toEqual([])
  })

  it("doesn't upload what the drive has, or a chunk twice", async () => {
    const gear = await gearTable()
    const part = contents(1 << 20, 7)
    const first = await store(file(part), { owner, known: new Set(), gear }, never, () => {})
    // Zeros cut into the same chunk again and again: each different one is uploaded once.
    sent = 0
    const zeros = await store(file(new Uint8Array(12 << 20)), { owner, known: new Set(), gear }, never, () => {})
    const different = new Set(zeros.chunks.map((c) => c.cid)).size
    expect(different).toBeLessThan(zeros.chunks.length)
    expect(sent).toBe(different)
    const known = new Set(first.chunks.map((c) => c.cid))
    sent = 0
    const again = await store(file(part), { owner, known, gear }, never, () => {})
    expect(sent).toBe(0)
    expect(again.reused).toEqual(first.chunks.map((c) => c.cid))
    expect(again.chunks).toEqual(first.chunks)
  })

  it('stores an empty file as no chunks', async () => {
    const stored = await store(file(new Uint8Array(0)), { owner, known: new Set(), gear: await gearTable() }, never, () => {})
    expect(stored).toEqual({
      chunks: [],
      size: 0,
      sha256: sha256(new Uint8Array(0)),
      reused: [],
      uploaded: [],
    })
  })

  it('encrypts each chunk on an encrypted drive, cut where its key says, and the ID decrypts it', async () => {
    const ring = await cryptoHandlers['crypto:importKeys']({ keys: [v.key] })
    if ('error' in ring) throw new Error(ring.error)
    const sealing = chunkSealing(ring.keyring, v.keyID)!
    const bytes = contents(2 << 20, 3)
    const gear = await gearTable(sealing.chunkerSeed)
    const stored = await store(file(bytes), { owner, known: new Set(), sealing, gear }, never, () => {})
    const chunker = new Chunker(gear)
    expect(stored.chunks.map((c) => c.size - 16)).toEqual([...chunker.update(bytes), chunker.finish()!].map((c) => c.length))
    const plain = await Promise.all(stored.chunks.map((c) => decryptChunk(fromBase64(c.id!), blobs.get(c.cid)!)))
    expect(sha256(Buffer.concat(plain))).toBe(sha256(bytes))
    expect(stored.sha256).toBe(sha256(bytes))
    // Encrypted the same way again, it's the same blobs: nothing to upload.
    sent = 0
    const again = await store(file(bytes), { owner, known: new Set(stored.chunks.map((c) => c.cid)), sealing, gear }, never, () => {})
    expect(sent).toBe(0)
    expect(again.chunks).toEqual(stored.chunks)
  })

  it('says how far it has got, and stops when cancelled', async () => {
    const gear = await gearTable()
    const bytes = contents(4 << 20, 9)
    const told: number[] = []
    await store(file(bytes), { owner, known: new Set(), gear }, never, (done) => told.push(done))
    expect(told.at(-1)).toBe(bytes.length)
    expect([...told].sort((a, b) => a - b)).toEqual(told)
    const controller = new AbortController()
    controller.abort()
    await expect(store(file(bytes), { owner, known: new Set(), gear }, controller.signal, () => {})).rejects.toMatchObject({ reason: { kind: 'cancelled' } })
  })

  it('reports a refusal from the PDS', async () => {
    const [chosen] = choose([{ file: file(contents(1000)), path: 'a.bin' }])
    const prepared = await uploadHandlers['upload:prepare']({ known: [] })
    if ('error' in prepared) throw new Error(prepared.error)
    const { XrpcError } = await import('../../src/ts/services/xrpc.ts')
    network.uploadBlob = async () => {
      throw new XrpcError(429, 'RateLimitExceeded', 'Rate Limit Exceeded')
    }
    expect(await uploadHandlers['upload:store']({ upload: prepared.upload, file: chosen!.id })).toEqual({
      error: { kind: 'refused', message: 'Rate Limit Exceeded', status: 429, error: 'RateLimitExceeded' },
    })
    expect(await uploadHandlers['upload:store']({ upload: prepared.upload, file: 'nothing' })).toEqual({ error: { kind: 'gone' } })
  })

  it('gives later TIDs each time', async () => {
    const { tids } = await uploadHandlers['upload:stamp']({ count: 50 })
    expect(tids).toHaveLength(50)
    expect([...tids].sort()).toEqual(tids)
    expect(new Set(tids).size).toBe(50)
    expect(tids.every((t: string) => /^[234567a-z]{13}$/.test(t))).toBe(true)
  })
})
