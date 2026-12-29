// The worker: the Elm program that decides (Worker.elm), and the services it calls.

import * as ConcurrentTask from '@andrewmacmurray/elm-concurrent-task'
import type { Handlers } from '../../generated/ts/services.ts'
// @ts-expect-error: compiled by vite-plugin-elm
import { Elm } from '../elm/Worker.elm'
import { acceptAnnouncement, authHandlers, currentLogin } from './services/auth.ts'
import { cacheHandlers, enableCache } from './services/cache.ts'
import { cryptoHandlers } from './services/crypto.ts'
import { deviceHandlers } from './services/device.ts'
import { filesHandlers, servePort } from './services/files.ts'
import { identityHandlers } from './services/identity.ts'
import { reportReading, spaceHandlers } from './services/space.ts'
import { storeHandlers } from './services/store.ts'
import { type Chosen, choose, reportUploading, uploadHandlers } from './services/upload.ts'
import { start as startStore } from './store/db.ts'

/** Every service: `tsc` fails here if one is missing or doesn't match its schema. */
const handlers: Handlers = {
  ...authHandlers,
  ...cacheHandlers,
  ...cryptoHandlers,
  ...deviceHandlers,
  ...filesHandlers,
  ...identityHandlers,
  ...spaceHandlers,
  ...storeHandlers,
  ...uploadHandlers,
}

type Ports = {
  fromPage: { send(value: unknown): void }
  toPage: { subscribe(f: (value: unknown) => void): void }
  fromServices: { send(value: unknown): void }
  send: ConcurrentTask.ElmPorts['send']
  receive: ConcurrentTask.ElmPorts['receive']
}

const app = Elm.Worker.init() as { ports: Ports }

ConcurrentTask.register({
  tasks: handlers as unknown as ConcurrentTask.Tasks,
  ports: { send: app.ports.send, receive: app.ports.receive },
})

app.ports.toPage.subscribe((value) => self.postMessage({ type: 'elm', value }))

// What happens on its own, for Worker.elm: this tab now owns the local database (and syncs),
// another tab's news, a sync asked for, chunks cached, the network back, how far reading a whole
// repo has got, files chosen to upload, and how far storing one has got.
startStore((event) => {
  if (event.type === 'event' && !acceptAnnouncement(event.event)) return
  if (event.type === 'event' && (event.event as { type?: string } | null)?.type === 'signedOut') enableCache(false)
  app.ports.fromServices.send(event)
}, currentLogin, () => enableCache(false))
self.addEventListener('online', () => app.ports.fromServices.send({ type: 'online' }))
reportReading((event) => app.ports.fromServices.send(event))
reportUploading((event) => app.ports.fromServices.send(event))

type FromPage =
  | { type: 'elm'; value: unknown }
  | { type: 'port'; port: MessagePort }
  // Files the person chose to upload into a folder of the drive (src/ts/main.ts): held by the
  // upload service, and only what Elm needs to know of them passed on.
  | { type: 'upload'; folder: string; files: Chosen[] }

self.onmessage = (event: MessageEvent<FromPage>) => {
  const message = event.data
  if (message.type === 'elm') app.ports.fromPage.send(message.value)
  else if (message.type === 'port') servePort(message.port)
  else if (message.type === 'upload') app.ports.fromServices.send({ type: 'chosen', folder: message.folder, files: choose(message.files) })
}
