// The page: the Elm UI (Main.elm), the worker it talks to, and the service worker that serves
// files from the worker.

// @ts-expect-error: compiled by vite-plugin-elm
import { Elm } from '../elm/Main.elm'
import { definePdfView } from './elements/pdfView.ts'
import type { ClaimMessage, PortMessage, ReconnectMessage } from './fileProtocol.ts'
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
  uploading: { subscribe(f: (on: boolean) => void): void }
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

// Uploading: files chosen in an upload dialog, or dropped on a folder of the drive (Elm marks
// where they go with `data-upload-to`, a folder's ID), go to the worker, which holds them while
// it uploads them (`services/upload.ts`). Here because only a page sees the files, and only during
// the event can it read the folders dropped.
document.addEventListener(
  'change',
  (event) => {
    const input = event.target
    if (!(input instanceof HTMLInputElement) || input.type !== 'file') return
    const folder = input.dataset.uploadTo
    if (folder === undefined || !input.files?.length) return
    // A folder chosen gives each file's path in it; files chosen, their names.
    upload(
      folder,
      Array.from(input.files, (file) => ({ file, path: file.webkitRelativePath || file.name })),
    )
    input.value = ''
  },
  true,
)
document.addEventListener(
  'drop',
  (event) => {
    const zone = event.target instanceof Element ? event.target.closest<HTMLElement>('[data-upload-to]') : null
    const folder = zone?.dataset.uploadTo
    if (folder === undefined || !event.dataTransfer) return
    event.preventDefault()
    // Entries must be taken during the event; reading what's in a folder can wait.
    const entries = Array.from(event.dataTransfer.items, (item) => (item.kind === 'file' ? item.webkitGetAsEntry() : null))
    const files = Array.from(event.dataTransfer.files)
    if (entries.some((e) => e !== null)) void filesIn(entries).then((found) => upload(folder, found))
    else upload(folder, files.map((file) => ({ file, path: file.name })))
  },
  true,
)

function upload(folder: string, files: { file: File; path: string }[]) {
  if (files.length) worker.postMessage({ type: 'upload', folder, files })
}

/** Every file in what was dropped, with its path in it (`Photos/2024/beach.jpg`). */
async function filesIn(entries: (FileSystemEntry | null)[]): Promise<{ file: File; path: string }[]> {
  const found: { file: File; path: string }[] = []
  const visit = async (entry: FileSystemEntry): Promise<void> => {
    if (entry.isFile) {
      const file = await new Promise<File>((resolve, reject) => (entry as FileSystemFileEntry).file(resolve, reject)).catch(() => null)
      if (file) found.push({ file, path: entry.fullPath.replace(/^\/+/, '') })
    } else if (entry.isDirectory) {
      const reader = (entry as FileSystemDirectoryEntry).createReader()
      // A directory is read in batches, until one comes back empty.
      for (;;) {
        const batch = await new Promise<FileSystemEntry[]>((resolve, reject) => reader.readEntries(resolve, reject)).catch(() => [])
        if (!batch.length) break
        for (const child of batch) await visit(child)
      }
    }
  }
  for (const entry of entries) if (entry) await visit(entry)
  return found
}

// Closing the tab stops an upload: the browser asks first.
let uploading = false
app.ports.uploading.subscribe((on) => {
  uploading = on
})
window.addEventListener('beforeunload', (event) => {
  if (!uploading) return
  event.preventDefault()
  event.returnValue = ''
})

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
  // A hard reload (Shift+Reload) loads the page without its service worker, which then serves
  // none of its files: each waited for a port that never came, and failed. It's asked to take
  // the page back (`controllerchange` then connects).
  else
    void navigator.serviceWorker.getRegistration().then((registration) =>
      registration?.active?.postMessage({ type: 'atdrive-claim' } satisfies ClaimMessage),
    )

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
