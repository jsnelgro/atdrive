// Serving files: Elm registers a plan (chunks, sizes, digest), and the service worker asks for
// its bytes over a port (see fileProtocol.ts). Each chunk is fetched with the session's
// credential, checked (a plain chunk against its CID; an encrypted one by decrypting it), and
// sliced to the range asked for. A whole file is also checked against its SHA-256: if it doesn't
// match, the stream fails, so a download never completes with the wrong bytes.

import { isCidForBytes, parseCid } from '@atproto/lex-data'
import { sha256 } from '@noble/hashes/sha2.js'
import type { FilesRegisterArgs, Handlers } from '../../../generated/ts/services.ts'
import type { ToServiceWorker, ToWorker } from '../fileProtocol.ts'
import { fromBase64, randomId, toHex } from '../util/bytes.ts'
import { decryptChunk } from './crypto.ts'
import { session, signed } from './space.ts'

type Plan = FilesRegisterArgs & { starts: number[] }

const plans = new Map<string, Plan>()
/** This tab's worker, as file URLs name it. */
const tab = randomId()

export const filesHandlers: Pick<Handlers, 'files:register'> = {
  'files:register': (args) => {
    const token = randomId()
    const starts: number[] = []
    let offset = 0
    for (const chunk of args.chunks) {
      starts.push(offset)
      offset += plainSize(chunk)
    }
    plans.set(token, { ...args, starts })
    const url = `/file/${tab}.${token}/${encodeURIComponent(args.name)}`
    return { url, downloadUrl: `${url}?download=1` }
  },
}

const plainSize = (chunk: FilesRegisterArgs['chunks'][number]) => (chunk.id ? chunk.size - 16 : chunk.size)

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

/** The bytes of `plan` from `start` to `end` (inclusive), chunk by chunk, one fetched ahead. */
async function* stream(plan: Plan, start: number, end: number): AsyncGenerator<Uint8Array> {
  const s = session(plan.session)
  const whole = start === 0 && end === plan.size - 1 && plan.sha256 !== undefined
  const hash = whole ? sha256.create() : undefined
  const wanted = plan.chunks.map((_, i) => i).filter((i) => {
    const from = plan.starts[i]!
    const to = from + plainSize(plan.chunks[i]!) - 1
    return to >= start && from <= end
  })
  const fetchChunk = async (i: number): Promise<Uint8Array> => {
    const chunk = plan.chunks[i]!
    const response = await signed(s, plan.repo, 'com.atproto.space.getBlob', {
      params: { space: s.wire, repo: plan.repo, cid: chunk.cid },
    })
    const bytes = new Uint8Array(await response.arrayBuffer())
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
  let next = wanted.length ? fetchChunk(wanted[0]!) : undefined
  for (let n = 0; n < wanted.length; n++) {
    const i = wanted[n]!
    const plain = await next!
    next = n + 1 < wanted.length ? fetchChunk(wanted[n + 1]!) : undefined
    next?.catch(() => {}) // surfaces when awaited
    hash?.update(plain)
    const from = plan.starts[i]!
    yield plain.subarray(Math.max(0, start - from), Math.min(plain.length, end - from + 1))
  }
  if (hash && toHex(hash.digest()) !== plan.sha256!.toLowerCase())
    throw new Error('the file doesn\'t match its SHA-256: it was changed on the server')
}

/** Serves files to the service worker over `port`. */
export function servePort(port: MessagePort) {
  const open = new Map<number, AsyncGenerator<Uint8Array>>()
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
        open.set(message.req, stream(plan, range.start, range.end))
        post({ type: 'head', req: message.req, status: range.partial ? 206 : 200, headers: h })
        return
      }
      case 'pull': {
        const generator = open.get(message.req)
        if (!generator) return
        try {
          const { value, done } = await generator.next()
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
        void open.get(message.req)?.return(undefined)
        open.delete(message.req)
        return
      }
    }
  }
  post({ type: 'hello', tab })
}
