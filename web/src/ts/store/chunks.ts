// The chunk cache's files: OPFS `chunks/<cid>`, each a chunk exactly as fetched (an encrypted
// chunk stays encrypted). Any tab's worker reads and writes them; the index (sizes, last use,
// what's kept) is in the database (`ops.ts`), and only the tab that owns it deletes files.
//
// Nothing read here is trusted: the reader checks every chunk (its CID, or its tag when it
// decrypts), so a file cut short by a crash, or changed, is a miss, not wrong bytes.

const DIRECTORY = 'chunks'

/** The folder, looked up each time rather than kept: a handle outlives its folder. The tab that
 * owns the database deletes the folder (signing out, or another account signing in), and a worker
 * still holding a handle to it then wrote into nothing, every chunk, for as long as it ran. */
async function dir(create = false): Promise<FileSystemDirectoryHandle> {
  return (await navigator.storage.getDirectory()).getDirectoryHandle(DIRECTORY, { create })
}

/** CIDs are base32 (`bafk…`), but a name from elsewhere is never used as a path. */
const safe = (cid: string) => /^[a-z0-9]+$/i.test(cid)

/** A cached chunk's bytes, or `undefined` (not cached, or not readable now). */
export async function read(cid: string): Promise<Uint8Array | undefined> {
  if (!safe(cid)) return undefined
  try {
    const file = await (await (await dir()).getFileHandle(cid)).getFile()
    return new Uint8Array(await file.arrayBuffer())
  } catch {
    return undefined
  }
}

/** Checks an unindexed hit without reading the whole file again. */
export async function fileSize(cid: string): Promise<number | undefined> {
  if (!safe(cid)) return undefined
  const handle = await (await dir()).getFileHandle(cid)
  return (await handle.getFile()).size
}

/** The browser refused a write for want of space. */
export function isQuotaError(e: unknown): boolean {
  return e instanceof DOMException && (e.name === 'QuotaExceededError' || e.code === 22)
}

/**
 * Writes a chunk. Throws the browser's error (a quota error is the caller's to handle: make room
 * and try again). A file half written is deleted.
 */
export async function write(cid: string, bytes: Uint8Array): Promise<void> {
  if (!safe(cid)) throw new Error(`not a CID: ${cid}`)
  const d = await dir(true)
  const handle = await d.getFileHandle(cid, { create: true })
  let access: FileSystemSyncAccessHandle | undefined
  try {
    // Sync access handles: workers only, and in every browser with OPFS (`createWritable` isn't).
    access = await handle.createSyncAccessHandle()
    access.truncate(0)
    let written = 0
    while (written < bytes.length) written += access.write(bytes.subarray(written), { at: written })
    access.flush()
  } catch (e) {
    access?.close()
    access = undefined
    await d.removeEntry(cid).catch(() => {})
    throw e
  } finally {
    access?.close()
  }
}

export async function remove(cid: string): Promise<void> {
  if (!safe(cid)) return
  await (await dir()).removeEntry(cid).catch(() => {})
}

/** Every chunk file there is. */
export async function list(): Promise<string[]> {
  const names: string[] = []
  const d = await dir(true)
  for await (const name of (d as unknown as { keys(): AsyncIterable<string> }).keys()) names.push(name)
  return names
}

/** Deletes every chunk file. */
export async function removeAll(): Promise<void> {
  const root = await navigator.storage.getDirectory()
  try {
    await root.removeEntry(DIRECTORY, { recursive: true })
  } catch (e) {
    if (!(e instanceof DOMException && e.name === 'NotFoundError')) throw e
  }
}
