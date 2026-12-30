// Serving files: Elm registers a plan (chunks, sizes, digest), and the service worker asks for
// its bytes over a port (see fileProtocol.ts). Each chunk comes from the cache, or is fetched
// with the session's credential and cached (`cache.ts`); either way it's checked (a plain chunk
// against its CID; an encrypted one by decrypting it), and sliced to the range asked for. Several
// are fetched at once (`fetchedAhead`). A whole file is also checked against its SHA-256: if it
// doesn't match, the stream fails, so a download never completes with the wrong bytes.

import { sha256 } from '@noble/hashes/sha2.js'
import type { FilesRegisterArgs, Handlers } from '../../../generated/ts/services.ts'
import type { ToServiceWorker, ToWorker } from '../fileProtocol.ts'
import { randomId, toHex } from '../util/bytes.ts'
import { getChunk, plainSize } from './cache.ts'
import { forgetSessions } from './space.ts'

type Plan = FilesRegisterArgs & { starts: number[]; bytes?: Uint8Array }

const plans = new Map<string, Plan>()
let generation = 0
// A download click closes its menu before the service worker can open the URL.
// After this grace period only already-open streams retain the plan.
const retiring = new Map<string, ReturnType<typeof setTimeout>>()
const grace = 5000
/** This tab's worker, as file URLs name it. */
const tab = randomId()

/** Resolves once a service worker has this worker's port (`servePort`). On a first visit the page
 * loads before its service worker is installed (which fetches and checks the whole release), and
 * a `/file/…` URL asked for until then goes to the host, not here: so a URL is handed out only
 * once one can be served, or after `portWait` anyway. */
let gotPort = () => {}
const portArrived = new Promise<void>((resolve) => (gotPort = resolve))
const portWait = 15_000

export const filesHandlers: Pick<Handlers, 'files:register' | 'files:release' | 'files:reset'> = {
  'files:release': ({ url }) => {
    const token = url.split('/')[2]?.split('.')[1]
    if (!token || !plans.has(token) || retiring.has(token)) return
    retiring.set(token, setTimeout(() => {
      plans.delete(token)
      retiring.delete(token)
    }, grace))
  },
  'files:reset': ({ generation: next }) => {
    if (next <= generation) return
    generation = next
    forgetSessions()
    plans.clear()
    for (const timer of retiring.values()) clearTimeout(timer)
    retiring.clear()
  },
  'files:register': async (args) => {
    await Promise.race([portArrived, new Promise((r) => setTimeout(r, portWait))])
    if (args.generation !== generation) throw new Error('This preview belongs to a previous session')
    const token = randomId()
    const starts: number[] = []
    let offset = 0
    for (const chunk of args.chunks) {
      starts.push(offset)
      offset += plainSize(chunk)
    }
    // A file held here as text (a record, as JSON): its bytes, and their length.
    const bytes = args.text === undefined ? undefined : new TextEncoder().encode(args.text)
    const { text: _, ...metadata } = args
    plans.set(token, { ...metadata, starts, ...(bytes ? { bytes, size: bytes.length } : {}) })
    const url = `/file/${tab}.${token}/${encodeURIComponent(args.name)}`
    return { url, downloadUrl: `${url}?download=1` }
  },
}

// MARK: Headers

/** Types the page may show inline. Anything else (HTML, SVG, scripts) is only ever downloaded:
 * served from this origin, it would run with the page's access. */
const inlineTypes = /^(image\/(png|jpeg|gif|webp|avif|bmp)|video\/[\w.+-]+|audio\/[\w.+-]+|application\/pdf)$/

function headers(plan: Plan, download: boolean): Record<string, string> {
  let type = plan.mimeType
  let disposition = download ? 'attachment' : 'inline'
  if (type.startsWith('text/') || type === 'application/json') type = 'text/plain; charset=utf-8'
  else if (!inlineTypes.test(type)) {
    type = 'application/octet-stream'
    disposition = 'attachment'
  }
  const h: Record<string, string> = {
    'content-type': type,
    'content-disposition': `${disposition}; filename*=UTF-8''${encodeURIComponent(plan.name)}`,
    'x-content-type-options': 'nosniff',
    'cache-control': 'no-store',
    'accept-ranges': 'bytes',
  }
  // Nothing served here may run script or load anything else. (Chrome's PDF viewer won't show
  // a sandboxed document, so PDFs get no sandbox; they run no script of this origin's anyway.)
  if (type !== 'application/pdf')
    h['content-security-policy'] = "default-src 'none'; img-src 'self'; media-src 'self'; style-src 'unsafe-inline'; sandbox"
  return h
}

/** `bytes=a-b`, `bytes=a-`, `bytes=-n` → an inclusive range within `size`; `null` if unsatisfiable. */
export function parseRange(header: string | null, size: number): { start: number; end: number; partial: boolean } | null {
  if (!header || size === 0) return { start: 0, end: size - 1, partial: false }
  const m = /^bytes=(\d*)-(\d*)$/.exec(header.trim())
  if (!m || (m[1] === '' && m[2] === '')) return { start: 0, end: size - 1, partial: false }
  let start: number
  let end: number
  if (m[1] === '') {
    start = Math.max(0, size - Number(m[2]))
    end = size - 1
  } else {
    start = Number(m[1])
    end = m[2] === '' ? size - 1 : Math.min(Number(m[2]), size - 1)
  }
  if (start >= size || start > end) return null
  return { start, end, partial: true }
}

// MARK: Streaming

/** How many chunks are fetched at once at most. Each one fetched after another paid a whole round
 * trip to the PDS (about 5 MiB/s with 150 ms of latency), and a few at once hide it. `cache.ts`
 * keeps the chunks being read in memory (`RECENT_CHUNKS`): it holds more than this. */
export const CHUNKS_AHEAD = 6

/**
 * `fetch` of each of `items`, in order, with up to `most` fetched at once. It starts with one, so
 * the first arrives as soon as it would alone (a preview's first bytes don't share the line with
 * the rest), and widens as they arrive. Once the reader stops, nothing more is started (those
 * already started finish).
 */
export async function* fetchedAhead<I, T>(items: readonly I[], fetch: (item: I) => Promise<T>, most = CHUNKS_AHEAD): AsyncGenerator<T> {
  const fetching: Promise<T>[] = []
  let started = 0
  let arrived = 0
  const fill = () => {
    while (started < items.length && fetching.length < Math.min(most, 1 + 2 * arrived)) {
      const p = fetch(items[started++]!)
      p.catch(() => {}) // surfaces when awaited
      fetching.push(p)
    }
  }
  while (arrived < items.length) {
    fill()
    const item = await fetching.shift()!
    arrived++
    fill()
    yield item
  }
}

/** The bytes of `plan` from `start` to `end` (inclusive), chunk by chunk, several fetched ahead. */
async function* stream(plan: Plan, start: number, end: number): AsyncGenerator<Uint8Array> {
  if (plan.bytes) {
    yield plan.bytes.slice(start, end + 1)
    return
  }
  const whole = start === 0 && end === plan.size - 1 && plan.sha256 !== undefined
  const hash = whole ? sha256.create() : undefined
  const wanted = plan.chunks.map((_, i) => i).filter((i) => {
    const from = plan.starts[i]!
    const to = from + plainSize(plan.chunks[i]!) - 1
    return to >= start && from <= end
  })
  // From the cache when it's there; otherwise fetched, checked and cached (`cache.ts`).
  const chunks = fetchedAhead(wanted, async (i) => {
    if (generation !== plan.generation) throw new Error('Signed out')
    return getChunk(plan.session, plan.repo, plan.chunks[i]!)
  })
  let n = 0
  for await (const plain of chunks) {
    const i = wanted[n++]!
    hash?.update(plain)
    const from = plan.starts[i]!
    yield plain.subarray(Math.max(0, start - from), Math.min(plain.length, end - from + 1))
  }
  if (hash && toHex(hash.digest()) !== plan.sha256!.toLowerCase())
    throw new Error('the file doesn\'t match its SHA-256: it was changed on the server')
}

/** Serves files to the service worker over `port`. */
export function servePort(port: MessagePort) {
  const open = new Map<number, { reader: AsyncGenerator<Uint8Array>; generation: number }>()
  const post = (message: ToServiceWorker, transfer: Transferable[] = []) => port.postMessage(message, transfer)
  port.onmessage = async (event: MessageEvent<ToWorker>) => {
    const message = event.data
    switch (message.type) {
      case 'open': {
        const plan = plans.get(message.token)
        if (!plan) {
          post({ type: 'head', req: message.req, status: 404, headers: { 'content-type': 'text/plain' } })
          return
        }
        const range = parseRange(message.range, plan.size)
        if (!range) {
          post({ type: 'head', req: message.req, status: 416, headers: { 'content-range': `bytes */${plan.size}` } })
          return
        }
        const h = headers(plan, message.download)
        h['content-length'] = String(range.end - range.start + 1)
        if (range.partial) h['content-range'] = `bytes ${range.start}-${range.end}/${plan.size}`
        open.set(message.req, { reader: stream(plan, range.start, range.end), generation })
        post({ type: 'head', req: message.req, status: range.partial ? 206 : 200, headers: h })
        return
      }
      case 'pull': {
        const request = open.get(message.req)
        if (!request) return
        try {
          if (request.generation !== generation) throw new Error('Signed out')
          const { value, done } = await request.reader.next()
          if (open.get(message.req) !== request) return
          if (request.generation !== generation) throw new Error('Signed out')
          if (done) {
            open.delete(message.req)
            post({ type: 'end', req: message.req })
          } else {
            const bytes = value.slice().buffer as ArrayBuffer
            post({ type: 'data', req: message.req, bytes }, [bytes])
          }
        } catch (e) {
          open.delete(message.req)
          post({ type: 'error', req: message.req, message: e instanceof Error ? e.message : String(e) })
        }
        return
      }
      case 'cancel': {
        void open.get(message.req)?.reader.return(undefined)
        open.delete(message.req)
        return
      }
    }
  }
  post({ type: 'hello', tab })
  gotPort()
}
