/// <reference lib="webworker" />
// The service worker: serves `/file/<tab>.<token>/<name>` from the tab's worker, which fetches,
// checks and decrypts the chunks (see fileProtocol.ts); and the page and its code from the
// installed release, which changes only when the person accepts an update (release/serviceWorker.ts).
//
// Nothing per-release belongs here (no version, no file list): a release that doesn't change
// this file's code leaves `sw.js` byte for byte the same, and the browser keeps this one.

import type { ClaimMessage, PortMessage, ReconnectMessage, ToServiceWorker, ToWorker } from './fileProtocol.ts'
import * as release from './release/serviceWorker.ts'

declare const self: ServiceWorkerGlobalScope

/** Each tab's worker, by the tab ID its file URLs carry. Kept only while this service worker
 * runs: the browser stops it when it's idle (within a minute, sooner on phones), and the one it
 * starts for the next request asks the pages for their ports again (`reconnect`). */
const tabs = new Map<string, MessagePort>()
/** Says a tab's port arrived (an event named by the tab). */
const arrived = new EventTarget()
let nextRequest = 1
const waiting = new Map<number, (message: ToServiceWorker) => void>()

self.addEventListener('install', (event) => {
  void self.skipWaiting()
  event.waitUntil(release.onInstall().catch((e) => console.warn('ATDrive: installing the release failed:', e)))
})
self.addEventListener('activate', (event) => event.waitUntil(self.clients.claim()))

self.addEventListener('message', (event) => {
  if (release.onMessage(event)) return
  const data = event.data as PortMessage | ClaimMessage
  // The page's `controllerchange` follows, and it sends its port then.
  if (data?.type === 'atdrive-claim') return event.waitUntil(self.clients.claim())
  const port = event.ports[0]
  if (data?.type !== 'atdrive-port' || !port) return
  port.onmessage = (e: MessageEvent<ToServiceWorker>) => {
    const message = e.data
    if (message.type === 'hello') {
      tabs.set(message.tab, port)
      arrived.dispatchEvent(new Event(message.tab))
    } else waiting.get(message.req)?.(message)
  }
})

self.addEventListener('fetch', (event) => {
  const url = new URL(event.request.url)
  const m = url.origin === self.location.origin ? /^\/file\/([\w-]+)\.([\w-]+)\//.exec(url.pathname) : null
  if (!m) {
    if (release.handlesRequest(event.request)) event.respondWith(release.respond(event.request))
    return
  }
  event.respondWith(serve(m[1]!, m[2]!, url.searchParams.get('download') === '1', event.request.headers.get('range')))
})

/** The port to `tab`'s worker: asked of the pages again if this service worker was stopped since
 * they gave it (each sends a new one, `main.ts`). `undefined` if no page answers for that tab:
 * it was closed. */
async function reconnect(tab: string): Promise<MessagePort | undefined> {
  const known = tabs.get(tab)
  if (known) return known
  let heard = () => {}
  const here = new Promise<void>((resolve) => {
    heard = resolve
    arrived.addEventListener(tab, heard, { once: true })
  })
  for (const client of await self.clients.matchAll({ type: 'window' })) client.postMessage({ type: 'atdrive-reconnect' } satisfies ReconnectMessage)
  await Promise.race([here, new Promise((r) => setTimeout(r, 5_000))])
  arrived.removeEventListener(tab, heard)
  return tabs.get(tab)
}

async function serve(tab: string, token: string, download: boolean, range: string | null): Promise<Response> {
  const port = await reconnect(tab)
  if (!port) return gone()
  const req = nextRequest++
  const post = (message: ToWorker) => port.postMessage(message)
  // Messages for this request, in order: the head, then the stream's pieces as they're pulled.
  const queue: ToServiceWorker[] = []
  let wake: (() => void) | undefined
  waiting.set(req, (message) => {
    queue.push(message)
    wake?.()
  })
  const next = async (): Promise<ToServiceWorker> => {
    while (!queue.length) await new Promise<void>((resolve) => (wake = resolve))
    return queue.shift()!
  }
  post({ type: 'open', req, token, range, download })
  const head = await Promise.race([next(), new Promise<null>((r) => setTimeout(() => r(null), 30_000))])
  if (!head || head.type !== 'head') {
    waiting.delete(req)
    return gone()
  }
  if (head.status !== 200 && head.status !== 206) {
    waiting.delete(req)
    return new Response(head.status === 404 ? 'This file is no longer available here: open the link again.' : null, {
      status: head.status,
      headers: head.headers,
    })
  }
  const body = new ReadableStream<Uint8Array>({
    async pull(controller) {
      post({ type: 'pull', req })
      const message = await next()
      if (message.type === 'data') controller.enqueue(new Uint8Array(message.bytes))
      else if (message.type === 'end') {
        waiting.delete(req)
        controller.close()
      } else if (message.type === 'error') {
        waiting.delete(req)
        controller.error(new Error(message.message))
      }
    },
    cancel() {
      waiting.delete(req)
      post({ type: 'cancel', req })
    },
  })
  return new Response(body, { status: head.status, headers: head.headers })
}

const gone = () =>
  new Response('The page this file came from was closed: open the link again.', {
    status: 410,
    headers: { 'content-type': 'text/plain; charset=utf-8' },
  })
