// The page: the Elm UI (Main.elm), the worker it talks to, and the service worker that serves
// files from the worker.

// @ts-expect-error: compiled by vite-plugin-elm
import { Elm } from '../elm/Main.elm'
import { definePdfView } from './elements/pdfView.ts'
import type { PortMessage, ReconnectMessage } from './fileProtocol.ts'
import Worker from './worker.ts?worker'

type Ports = {
  toWorker: { subscribe(f: (value: unknown) => void): void }
  fromWorker: { send(value: unknown): void }
  windowFocused?: { send(value: unknown): void }
}

declare const __ATDRIVE_BUILT__: string
declare const __ATDRIVE_COMMIT__: string

// Signing in on localhost uses a loopback client, whose sign-in page sends you back to
// 127.0.0.1 (atproto OAuth). Storage is per origin, so start there too.
if (location.hostname === 'localhost') {
  location.replace(`${location.protocol}//127.0.0.1${location.port ? `:${location.port}` : ''}${location.pathname}${location.search}${location.hash}`)
}

definePdfView()

const worker = new Worker()
const app = Elm.Main.init({ flags: { origin: location.origin, built: __ATDRIVE_BUILT__, commit: __ATDRIVE_COMMIT__ } }) as { ports: Ports }

app.ports.toWorker.subscribe((value) => {
  // Keeping something offline asks for persistent storage, so the browser doesn't clear it under
  // pressure. Asked here, when it's chosen: only a page can ask, and some browsers ask the person.
  const message = value as { type?: string; on?: boolean }
  if (message.type === 'keepOffline' && message.on) void navigator.storage?.persist?.().catch(() => {})
  worker.postMessage({ type: 'elm', value })
})
window.addEventListener('focus', () => app.ports.windowFocused?.send(null))

// `/` searches (the search box is Elm's, `#search`), from anywhere but a field being typed in.
// Here because only a listener on the document sees a key pressed with nothing focused, and
// only it can keep the browser from taking it (Firefox's quick find).
document.addEventListener('keydown', (event) => {
  if (event.key !== '/' || event.ctrlKey || event.metaKey || event.altKey || event.defaultPrevented) return
  const target = event.target as HTMLElement | null
  if (target?.closest('input, textarea, select, [contenteditable=""], [contenteditable="true"]')) return
  const search = document.getElementById('search')
  if (!search) return
  event.preventDefault()
  search.focus()
})
worker.onmessage = (event: MessageEvent<{ type: string; value: unknown }>) => {
  if (event.data.type === 'elm') app.ports.fromWorker.send(event.data.value)
}

/** Gives the service worker a port to this tab's worker, which serves `/file/…` URLs. */
function connect(serviceWorker: ServiceWorker) {
  const channel = new MessageChannel()
  worker.postMessage({ type: 'port', port: channel.port1 }, [channel.port1])
  serviceWorker.postMessage({ type: 'atdrive-port' } satisfies PortMessage, [channel.port2])
}

if ('serviceWorker' in navigator) {
  const url = import.meta.env.DEV ? '/src/ts/sw.ts' : '/sw.js'
  navigator.serviceWorker
    .register(url, { type: import.meta.env.DEV ? 'module' : 'classic', scope: '/' })
    .catch((e) => console.error('the service worker failed to register:', e))
  // A new service worker (the first, or an update) controls the page once it's claimed it.
  navigator.serviceWorker.addEventListener('controllerchange', () => {
    if (navigator.serviceWorker.controller) connect(navigator.serviceWorker.controller)
  })
  if (navigator.serviceWorker.controller) connect(navigator.serviceWorker.controller)
  // The browser stopped the service worker while it was idle, and the one serving a file now
  // doesn't have this tab's port.
  navigator.serviceWorker.addEventListener('message', (event: MessageEvent<ReconnectMessage>) => {
    if (event.data?.type === 'atdrive-reconnect' && navigator.serviceWorker.controller) connect(navigator.serviceWorker.controller)
  })
  navigator.serviceWorker.startMessages()
}
