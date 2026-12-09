// The page: the Elm UI (Main.elm), the worker it talks to, and the service worker that serves
// files from the worker.

// @ts-expect-error: compiled by vite-plugin-elm
import { Elm } from '../elm/Main.elm'
import type { PortMessage } from './fileProtocol.ts'
import type { ReleaseMessage, ReleaseRequest } from './release/serviceWorker.ts'
import { installTrustedTypesPolicy } from './trustedTypes.ts'
import Worker from './worker.ts?worker'

type Ports = {
  toWorker: { subscribe(f: (value: unknown) => void): void }
  fromWorker: { send(value: unknown): void }
  releaseStatus: { send(value: unknown): void }
  toServiceWorker: { subscribe(f: (request: Omit<ReleaseRequest, 'type'>) => void): void }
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

const worker = new Worker()
const app = Elm.Main.init({
  flags: { origin: location.origin, version: __ATDRIVE_VERSION__, built: __ATDRIVE_BUILT__, commit: __ATDRIVE_COMMIT__ },
}) as { ports: Ports }

app.ports.toWorker.subscribe((value) => worker.postMessage({ type: 'elm', value }))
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

  // Updates on consent: the page shows what the service worker says, and says yes for the person.
  navigator.serviceWorker.addEventListener('message', (event: MessageEvent<ReleaseMessage>) => {
    if (event.data?.type !== 'atdrive-release') return
    if (event.data.reload) location.reload()
    else app.ports.releaseStatus.send(event.data.status)
  })
  app.ports.toServiceWorker.subscribe((request) =>
    navigator.serviceWorker.controller?.postMessage({ ...request, type: 'atdrive-release' } as ReleaseRequest),
  )
  askForRelease()
  setInterval(askForRelease, 60 * 60 * 1000)
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible') askForRelease()
  })
}
