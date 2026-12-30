// Storing files' contents in a drive, as the Swift client's `Drive.store` does: each file read
// once, start to end, cut where FastCDC says (seeded by the drive's first key on an encrypted
// drive, so chunk sizes don't fingerprint files), hashed whole (SHA-256), each chunk encrypted on
// an encrypted drive, and uploaded as a blob unless the drive already has it (its CID is known
// before anything is sent: encryption is deterministic). A few chunks go up at once, so memory
// stays at a few chunks whatever the file's size.
//
// The files are the ones the person chose on the page (`choose`, from src/ts/worker.ts): held
// here by ID, so their bytes never go through Elm. Which records name the chunks, and where, is
// Elm's (`Drive.Upload`).

import { sha256 } from '@noble/hashes/sha2.js'
import { cidForRawBytes } from '@atproto/lex-data'
import type { Handlers, UploadError, UploadStoredChunk } from '../../../generated/ts/services.ts'
import { sameLogin, type Login } from '../login.ts'
import { randomId, toBase64, toHex } from '../util/bytes.ts'
import { Chunker, type Gear, gearTable } from '../util/fastcdc.ts'
import { tid } from '../util/tid.ts'
import { activeLogin, currentLogin } from './auth.ts'
import { type ChunkSealing, chunkSealing } from './crypto.ts'
import { deviceName } from './device.ts'
import { isNetworkFailure, ownCall } from './space.ts'
import { XrpcError } from './xrpc.ts'

/** The blobs' type: a piece of a file, or ciphertext. */
const CHUNK_TYPE = 'application/octet-stream'
/** How many chunks are uploaded at once (`TransferOptions.parallel`). */
const PARALLEL = 4
/** How often a file being stored says how far it's got (ms). */
const PROGRESS_EVERY = 250

/** A file the person chose, and where in what they chose it is (`Photos/beach.jpg` for a file in
 * a folder they chose; its name, otherwise). */
export type Chosen = { file: File; path: string }

// Cancellation belongs to the chosen file, across store, record preparation and any retry.
const files = new Map<string, { owner: Login; file: File; controller: AbortController; committing: boolean }>()
let generation = 0
const prepared = new Map<string, { owner: Login; known: Set<string>; sealing?: ChunkSealing; gear: Promise<Gear> }>()

type Progress = { type: 'uploading'; file: string; done: number; committing?: boolean }
let report: (event: Progress) => void = () => {}

/** Where to say how far storing a file has got (the worker's `fromServices`). */
export function reportUploading(to: typeof report) {
  report = to
}

/** Holds files the person chose; returns what Elm needs to know of each, under a new ID. */
export function choose(chosen: Chosen[]): { id: string; path: string; size: number; modified: number }[] {
  const owner = activeLogin()
  if (!owner) return []
  return chosen.map(({ file, path }) => {
    const id = randomId()
    files.set(id, { owner, file, controller: new AbortController(), committing: false })
    return { id, path, size: file.size, modified: file.lastModified }
  })
}

class Stopped extends Error {
  constructor(readonly reason: UploadError) {
    super(reason.kind)
  }
}

/** Uploads one blob to the account's PDS. Returns its CID and size as the PDS stored it. */
export async function uploadBlob(bytes: Uint8Array, signal: AbortSignal, owner: Login): Promise<{ cid: string; size: number }> {
  const response = await ownCall('com.atproto.repo.uploadBlob', { body: bytes, headers: { 'content-type': CHUNK_TYPE }, signal, owner })
  const { blob } = (await response.json()) as { blob?: { ref?: { $link?: string }; size?: number } }
  const cid = blob?.ref?.$link
  if (!cid || typeof blob?.size !== 'number') throw new Error('com.atproto.repo.uploadBlob answered something unexpected')
  return { cid, size: blob.size }
}

/** How the upload service reaches the PDS: replaced in tests. */
export const network = { uploadBlob }

/** Stores one file's contents: see the module's comment. */
export async function store(
  file: File,
  how: { owner: Login; known: Set<string>; sealing?: ChunkSealing; gear: Gear },
  signal: AbortSignal,
  progress: (done: number) => void,
): Promise<{ chunks: UploadStoredChunk[]; size: number; sha256: string; reused: string[]; uploaded: string[] }> {
  const chunker = new Chunker(how.gear)
  const hasher = sha256.create()
  const refs: UploadStoredChunk[] = []
  const reused = new Set<string>()
  const uploaded = new Set<string>()
  // A chunk that comes up twice in one file is uploaded once.
  const claimed = new Map<string, Promise<void>>()
  const inFlight = new Set<Promise<void>>()
  let failure: unknown
  let done = 0

  const checkActive = () => {
    if (signal.aborted) throw new Stopped({ kind: 'cancelled' })
  }

  const upload = async (plaintext: Uint8Array, index: number) => {
    const encrypted = how.sealing ? await how.sealing.encrypt(plaintext) : undefined
    const bytes = encrypted ? encrypted.ciphertext : plaintext
    const cid = (await cidForRawBytes(bytes)).toString()
    refs[index] = { cid, size: bytes.length, mimeType: CHUNK_TYPE, ...(encrypted ? { id: toBase64(encrypted.id) } : {}) }
    if (how.known.has(cid)) reused.add(cid)
    else if (claimed.has(cid)) await claimed.get(cid)
    else {
      const sending = (async () => {
        checkActive()
        const stored = await network.uploadBlob(bytes, signal, how.owner)
        if (stored.cid !== cid || stored.size !== bytes.length)
          throw new Error(`the server stored a chunk as ${stored.cid}, not ${cid}`)
        uploaded.add(cid)
      })()
      claimed.set(cid, sending)
      await sending
    }
    checkActive()
    done += plaintext.length
    progress(done)
  }

  const schedule = async (plaintext: Uint8Array) => {
    while (inFlight.size >= PARALLEL) await Promise.race(inFlight)
    if (failure) throw failure
    checkActive()
    const index = refs.length
    refs.push(undefined as unknown as UploadStoredChunk)
    const task: Promise<void> = upload(plaintext, index)
      .catch((e) => {
        failure ??= e
      })
      .finally(() => inFlight.delete(task))
    inFlight.add(task)
  }

  const reader = file.stream().getReader()
  try {
    for (;;) {
      checkActive()
      let read: ReadableStreamReadResult<Uint8Array>
      try {
        read = await reader.read()
      } catch {
        // Deleted, or changed, since it was chosen: browsers refuse to read it then.
        throw new Stopped({ kind: 'gone' })
      }
      if (read.done) break
      hasher.update(read.value)
      for (const chunk of chunker.update(read.value)) await schedule(chunk)
    }
    const last = chunker.finish()
    if (last) await schedule(last)
  } finally {
    reader.releaseLock()
    await Promise.allSettled(inFlight)
    // A transport can finish despite cancellation or reject with its own abort error.
    checkActive()
  }
  if (failure) throw failure
  if (done !== file.size) throw new Stopped({ kind: 'gone' })
  return { chunks: refs, size: done, sha256: toHex(hasher.digest()), reused: [...reused], uploaded: [...uploaded] }
}

/** Why a file wasn't stored, as the schema says. */
function uploadError(e: unknown): UploadError {
  if (e instanceof Stopped) return e.reason
  if (e instanceof XrpcError)
    return { kind: 'refused', message: e.message, status: e.status, ...(e.error ? { error: e.error } : {}) }
  if (isNetworkFailure(e)) return { kind: 'network', message: e instanceof Error ? e.message : String(e) }
  return { kind: 'failed', message: e instanceof Error ? e.message : String(e) }
}

/** Counts only, for checking ownership without exposing any File or key material. */
export const uploadCounts = () => ({ files: files.size, batches: prepared.size })

function release(id: string) {
  files.get(id)?.controller.abort()
  files.delete(id)
}

/** Cancel every job for a displaced login, even if its broadcast is delayed. */
async function stillOwns(owner: Login): Promise<boolean> {
  const current = await currentLogin().catch(() => undefined)
  if (sameLogin(owner, current) && sameLogin(owner, activeLogin())) return true
  for (const [id, file] of files) if (sameLogin(owner, file.owner)) release(id)
  for (const [id, batch] of prepared) if (sameLogin(owner, batch.owner)) prepared.delete(id)
  return false
}

/** The transaction must use the same login that prepared the batch. */
export async function uploadOwner(upload: string): Promise<Login> {
  const batch = prepared.get(upload)
  if (!batch || !(await stillOwns(batch.owner)) || !prepared.has(upload)) throw new Error('This upload has ended')
  return batch.owner
}

export const uploadHandlers: Pick<
  Handlers,
  'upload:prepare' | 'upload:store' | 'upload:beforeWrite' | 'upload:cancel' | 'upload:release' | 'upload:finish' | 'upload:reset' | 'upload:stamp'
> = {
  'upload:prepare': async ({ known, encryption }) => {
    const owner = activeLogin()
    const started = generation
    if (!owner || !(await stillOwns(owner)) || started !== generation) return { error: 'staleLogin' }
    const sealing = encryption ? chunkSealing(encryption.keyring, encryption.keyID) : undefined
    if (encryption && !sealing) return { error: 'unknownKey' }
    const id = randomId()
    prepared.set(id, { owner, known: new Set(known), ...(sealing ? { sealing } : {}), gear: gearTable(sealing?.chunkerSeed) })
    return { upload: id }
  },

  'upload:store': async ({ upload, file: fileID, forget }) => {
    const how = prepared.get(upload)
    const chosen = files.get(fileID)
    if (!how || !chosen) return { error: { kind: 'gone' } }
    const { owner, file, controller } = chosen
    if (!sameLogin(owner, how.owner) || !(await stillOwns(owner)) || controller.signal.aborted) return { error: { kind: 'cancelled' } }
    if (chosen.committing) {
      // The PDS refused a missing blob. The retry can be cancelled again.
      chosen.committing = false
      report({ type: 'uploading', file: fileID, done: 0 })
    }
    let told = 0
    try {
      const known = forget?.length ? new Set([...how.known].filter((cid) => !forget.includes(cid))) : how.known
      const result = await store(file, { owner, known, ...(how.sealing ? { sealing: how.sealing } : {}), gear: await how.gear }, controller.signal, (done) => {
        const now = performance.now()
        if (now - told < PROGRESS_EVERY && done < file.size) return
        told = now
        report({ type: 'uploading', file: fileID, done })
      })
      if (!(await stillOwns(owner)) || controller.signal.aborted) return { error: { kind: 'cancelled' } }
      return result
    } catch (e) {
      if (!(await stillOwns(owner))) return { error: { kind: 'cancelled' } }
      return { error: uploadError(e) }
    }
  },

  'upload:beforeWrite': async ({ upload, file, final }) => {
    const chosen = files.get(file)
    const batch = prepared.get(upload)
    if (!chosen || !batch) return { error: { kind: 'gone' } }
    if (!sameLogin(chosen.owner, batch.owner) || !(await stillOwns(chosen.owner)) || chosen.controller.signal.aborted) return { error: { kind: 'cancelled' } }
    if (final) {
      chosen.committing = true
      report({ type: 'uploading', file, done: chosen.file.size, committing: true })
    }
  },

  'upload:cancel': ({ file }) => {
    const chosen = files.get(file)
    if (chosen && !chosen.committing) chosen.controller.abort()
  },

  'upload:release': ({ files: ids }) => {
    for (const id of ids) release(id)
  },

  'upload:finish': ({ upload }) => {
    prepared.delete(upload)
  },

  'upload:reset': () => {
    generation++
    for (const id of files.keys()) release(id)
    prepared.clear()
  },

  'upload:stamp': ({ count }) => ({
    tids: Array.from({ length: Math.max(0, count) }, tid),
    now: new Date().toISOString(),
    device: deviceName(),
  }),
}
