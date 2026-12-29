// Chunks, cached: every chunk a file is read from goes through `getChunk`, which takes it from
// the cache (OPFS, `store/chunks.ts`) when it's there and checks out, and otherwise fetches it
// and caches it as fetched (an encrypted chunk stays encrypted). Nothing is fetched ahead of
// being read, except what's kept offline (`cache:download`, which Elm asks for). Only while
// signed in: `store:open` turns it on, signing out off.
//
// Room: the cache keeps within the limits Elm sets (`cache:configure`, from what the browser
// says it may use), evicting least recently used chunks that aren't kept offline. A write the
// browser refuses for want of space makes room and tries once more; if that fails too, the chunk
// still serves the file, uncached.

import { isCidForBytes, parseCid } from '@atproto/lex-data'
import type { CacheError, Handlers } from '../../../generated/ts/services.ts'
import * as chunks from '../store/chunks.ts'
import { cacheChanged, call, writeChunk } from '../store/db.ts'
import { fromBase64 } from '../util/bytes.ts'
import { decryptChunk } from './crypto.ts'
import { session, signed } from './space.ts'
import { NetworkError } from './xrpc.ts'

export type Chunk = { readonly cid: string; readonly size: number; readonly id?: string }

let enabled = false
let generation = 0

/** Caching on (signed in, the database open) or off (signed out). */
export function enableCache(on: boolean) {
  enabled = on
  generation++
  clearTimeout(flushing)
  clearTimeout(announcing)
  flushing = announcing = undefined
  uses.clear()
  recent.clear()
}

/** The last chunks read, in memory (least recently read first), and those being read: a video
 * or a PDF asks for a file a range at a time, and ranges near each other, often at once, share a
 * chunk (1 MiB on average). Without this, each fetched it again: signed out (no cache), and
 * signed in until the first was cached. It holds more than a file fetches at once (`CHUNKS_AHEAD`
 * in `files.ts`), so a chunk still on its way isn't forgotten. */
const recent = new Map<string, Promise<Uint8Array>>()
const RECENT_CHUNKS = 8

/** A chunk's plaintext size: an encrypted chunk carries a 16-byte tag (docs/FORMAT.md, "Chunks"). */
export const plainSize = (chunk: Chunk) => (chunk.id ? chunk.size - 16 : chunk.size)

/** A chunk's plaintext from its bytes as stored: decrypted (which checks its tag), or checked
 * against its CID. Throws if it doesn't check out. */
export async function openChunk(chunk: Chunk, bytes: Uint8Array): Promise<Uint8Array> {
  let plain: Uint8Array
  if (chunk.id) {
    try {
      plain = await decryptChunk(fromBase64(chunk.id), bytes)
    } catch {
      throw new Error('a chunk doesn\'t decrypt: it was changed on the server')
    }
  } else {
    if (!(await isCidForBytes(parseCid(chunk.cid), bytes))) throw new Error('a chunk doesn\'t match its CID')
    plain = bytes
  }
  if (plain.length !== plainSize(chunk)) throw new Error('a chunk isn\'t the size its record says')
  return plain
}

/** The chunk's bytes as stored, fetched from `repo`'s blobs in the session's space. */
async function fetchChunk(sessionId: string, repo: string, chunk: Chunk): Promise<Uint8Array> {
  const s = session(sessionId)
  const response = await signed(s, repo, 'com.atproto.space.getBlob', {
    params: { space: s.wire, repo, cid: chunk.cid },
  })
  return new Uint8Array(await response.arrayBuffer())
}

/** A cached chunk's plaintext, if it's cached and checks out. */
async function cached(chunk: Chunk): Promise<Uint8Array | undefined> {
  if (!enabled) return undefined
  const started = generation
  const bytes = await chunks.read(chunk.cid)
  if (!bytes) return undefined
  try {
    const plain = await openChunk(chunk, bytes)
    if (!enabled || generation !== started) return undefined
    used(chunk.cid, bytes.length)
    return plain
  } catch {
    // Cut short or changed: fetched again, and written over.
    return undefined
  }
}

/** A chunk's plaintext: from memory, the cache, or fetched, checked and cached. */
export function getChunk(sessionId: string, repo: string, chunk: Chunk): Promise<Uint8Array> {
  const key = `${sessionId} ${repo} ${chunk.cid} ${chunk.id ?? ''}`
  let plain = recent.get(key)
  if (plain) recent.delete(key)
  else {
    plain = readChunk(sessionId, repo, chunk)
    // A chunk that failed is tried again next time.
    plain.catch(() => {
      if (recent.get(key) === plain) recent.delete(key)
    })
  }
  recent.set(key, plain)
  for (const old of recent.keys()) {
    if (recent.size <= RECENT_CHUNKS) break
    recent.delete(old)
  }
  return plain
}

async function readChunk(sessionId: string, repo: string, chunk: Chunk): Promise<Uint8Array> {
  const started = generation
  const hit = await cached(chunk)
  if (started !== generation) throw new Error('The cache session changed')
  if (hit) return hit
  const bytes = await fetchChunk(sessionId, repo, chunk)
  const plain = await openChunk(chunk, bytes)
  if (started !== generation) throw new Error('The cache session changed')
  if (enabled) void keepChunk(chunk.cid, bytes, started).catch(() => {})
  return plain
}

/** Caches a chunk, making room once if the browser says there's none. */
async function keepChunk(cid: string, bytes: Uint8Array, started: number): Promise<void> {
  function checkSession() {
    if (!enabled || generation !== started) throw new Error('The cache session changed')
  }
  checkSession()
  try {
    await writeChunk(cid, bytes)
  } catch (e) {
    if (!chunks.isQuotaError(e)) throw e
    checkSession()
    await call('makeRoom', { bytes: bytes.length * 4 + 1024 * 1024 })
    checkSession()
    await writeChunk(cid, bytes)
  }
  checkSession()
  await call('chunkAdded', { cid, size: bytes.length })
  if (generation === started) changed()
}

// Uses are noted in batches, and "something was cached" said once things settle.
let uses = new Map<string, number>()
let flushing: ReturnType<typeof setTimeout> | undefined
function used(cid: string, size: number) {
  uses.set(cid, size)
  flushing ??= setTimeout(() => {
    const batch = [...uses].map(([c, s]) => ({ cid: c, size: s }))
    uses = new Map()
    flushing = undefined
    void call('chunksUsed', { used: batch }).catch(() => {})
  }, 2000)
}

let announcing: ReturnType<typeof setTimeout> | undefined
function changed() {
  clearTimeout(announcing)
  announcing = setTimeout(cacheChanged, 1500)
}

function cacheError(e: unknown): CacheError {
  const message = e instanceof Error ? e.message : String(e)
  if (chunks.isQuotaError(e)) return { kind: 'full', message: 'this browser has no more room for it' }
  if (e instanceof NetworkError) return { kind: 'network', message }
  return { kind: 'failed', message }
}

export const cacheHandlers: Pick<Handlers, 'cache:usage' | 'cache:configure' | 'cache:has' | 'cache:download'> = {
  'cache:usage': async () => {
    let totals: { cached: number; kept: number }
    try {
      totals = await call('totals', undefined)
    } catch (e) {
      return { error: cacheError(e) }
    }
    const { cached: bytes, kept } = totals
    let estimate: StorageEstimate = {}
    let persisted = false
    try {
      estimate = await navigator.storage.estimate()
      persisted = await navigator.storage.persisted()
    } catch {
      // Not said: Elm assumes little.
    }
    return {
      cached: bytes,
      kept,
      persisted,
      ...(estimate.quota !== undefined ? { quota: estimate.quota } : {}),
      ...(estimate.usage !== undefined ? { usage: estimate.usage } : {}),
    }
  },

  'cache:configure': (args) => call('configure', args).catch((e: unknown) => ({ error: cacheError(e) })),

  'cache:has': ({ cids }) => call('cachedAmong', { cids }).catch((e: unknown) => ({ error: cacheError(e) })),

  'cache:download': async ({ session: sessionId, repo, chunks: wanted }) => {
    try {
      if (!enabled) throw new Error('not signed in')
      const started = generation
      const present = new Set(await call('cachedAmong', { cids: wanted.map((c) => c.cid) }))
      let fetched = 0
      for (const chunk of wanted) {
        if (started !== generation) throw new Error('The cache session changed')
        if (present.has(chunk.cid) && (await cached(chunk))) continue
        const bytes = await fetchChunk(sessionId, repo, chunk)
        await openChunk(chunk, bytes)
        await keepChunk(chunk.cid, bytes, started)
        fetched += bytes.length
      }
      return { fetched }
    } catch (e) {
      return { error: cacheError(e) }
    }
  },
}
