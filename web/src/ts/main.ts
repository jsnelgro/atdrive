// The page: the Elm UI (Main.elm), the worker it talks to, and the service worker that serves
// files from the worker.

// @ts-expect-error: compiled by vite-plugin-elm
import { Elm } from '../elm/Main.elm'
import { definePdfView } from './elements/pdfView.ts'
import type { PortMessage, ReconnectMessage } from './fileProtocol.ts'
import type { ReleaseMessage, ReleaseRequest } from './release/serviceWorker.ts'
import { installTrustedTypesPolicy } from './trustedTypes.ts'
import Worker from './worker.ts?worker'

type Ports = {
  toWorker: { subscribe(f: (value: unknown) => void): void }
  fromWorker: { send(value: unknown): void }
  windowFocused?: { send(value: unknown): void }
  releaseStatus: { send(value: unknown): void }
  toServiceWorker: { subscribe(f: (request: Omit<ReleaseRequest, 'type'>) => void): void }
  rememberColumns: { subscribe(f: (on: boolean) => void): void }
}

declare const __ATDRIVE_VERSION__: string
declare const __ATDRIVE_BUILT__: string
declare const __ATDRIVE_COMMIT__: string

installTrustedTypesPolicy()

// Signing in on localhost uses a loopback client, whose sign-in page sends you back to
// 127.0.0.1 (atproto OAuth). Storage is per origin, so start there too.
if (location.hostname === 'localhost') {
  location.replace(`${location.protocol}//127.0.0.1${location.port ? `:${location.port}` : ''}${location.pathname}${location.search}${location.hash}`)
}

definePdfView()

const worker = new Worker()
// Whether the drive is shown in columns: this browser's choice, kept here (storage can refuse).
const columnsKey = 'atdrive.columns'
const columns = (() => {
  try {
    return localStorage.getItem(columnsKey) === '1'
  } catch {
    return false
  }
})()

const app = Elm.Main.init({
  flags: { origin: location.origin, version: __ATDRIVE_VERSION__, built: __ATDRIVE_BUILT__, commit: __ATDRIVE_COMMIT__, columns },
}) as { ports: Ports }
app.ports.rememberColumns.subscribe((on) => {
  try {
    localStorage.setItem(columnsKey, on ? '1' : '0')
  } catch {}
})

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

// With nothing focused (after a click on the page, or when it opens), the list's keys work the
// list (Elm's, `#rows`; `keyDecoder` in Main.elm decides what they do): the key goes to the row
// the keyboard was last on, or to the list if that row isn't drawn, and the keyboard with it.
// Here for the same reasons as `/`. A focused field, button or preview keeps its keys.
document.addEventListener('keydown', (event) => {
  if (event.defaultPrevented || event.isComposing || event.target !== document.body) return
  const list = document.getElementById('rows')
  if (!list) return
  const row = list.querySelector<HTMLElement>('.row[tabindex="0"]')
  const { key, altKey, ctrlKey, metaKey, shiftKey } = event
  const handed = new KeyboardEvent('keydown', { key, altKey, ctrlKey, metaKey, shiftKey, bubbles: true, cancelable: true })
  if ((row ?? list).dispatchEvent(handed)) return
  event.preventDefault()
  row?.focus({ preventScroll: true })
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

/** Asks the service worker which release is installed, and whether another is waiting; it checks
 * the host for one too (at most every few minutes), and answers again if it finds one. */
function askForRelease() {
  navigator.serviceWorker.controller?.postMessage({ type: 'atdrive-release', op: 'status' } satisfies ReleaseRequest)
}

if ('serviceWorker' in navigator) {
  const url = import.meta.env.DEV ? '/src/ts/sw.ts' : '/sw.js'
  navigator.serviceWorker
    .register(url, { type: import.meta.env.DEV ? 'module' : 'classic', scope: '/', updateViaCache: 'none' })
    .catch((e) => console.error('the service worker failed to register:', e))
  // A new service worker (the first, or an update) controls the page once it's claimed it.
  navigator.serviceWorker.addEventListener('controllerchange', () => {
    if (navigator.serviceWorker.controller) connect(navigator.serviceWorker.controller)
    askForRelease()
  })
  if (navigator.serviceWorker.controller) connect(navigator.serviceWorker.controller)

  navigator.serviceWorker.addEventListener('message', (event: MessageEvent<ReleaseMessage | ReconnectMessage>) => {
    // The browser stopped the service worker while it was idle, and the one serving a file now
    // doesn't have this tab's port.
    if (event.data?.type === 'atdrive-reconnect') {
      if (navigator.serviceWorker.controller) connect(navigator.serviceWorker.controller)
      return
    }
    // Updates on consent: the page shows what the service worker says, and says yes for the person.
    if (event.data?.type !== 'atdrive-release') return
    if (event.data.reload) location.reload()
    else app.ports.releaseStatus.send(event.data.status)
  })
  navigator.serviceWorker.startMessages()
  app.ports.toServiceWorker.subscribe((request) =>
    navigator.serviceWorker.controller?.postMessage({ ...request, type: 'atdrive-release' } as ReleaseRequest),
  )
  askForRelease()
  setInterval(askForRelease, 60 * 60 * 1000)
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible') askForRelease()
  })
}
