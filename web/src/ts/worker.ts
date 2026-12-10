// The worker: the Elm program that decides (Worker.elm), and the services it calls.

import * as ConcurrentTask from '@andrewmacmurray/elm-concurrent-task'
import type { Handlers } from '../../generated/ts/services.ts'
// @ts-expect-error: compiled by vite-plugin-elm
import { Elm } from '../elm/Worker.elm'
import { authHandlers } from './services/auth.ts'
import { cacheHandlers } from './services/cache.ts'
import { cryptoHandlers } from './services/crypto.ts'
import { deviceHandlers } from './services/device.ts'
import { filesHandlers, servePort } from './services/files.ts'
import { identityHandlers } from './services/identity.ts'
import { reportReading, spaceHandlers } from './services/space.ts'
import { storeHandlers } from './services/store.ts'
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
// repo has got.
startStore((event) => app.ports.fromServices.send(event))
self.addEventListener('online', () => app.ports.fromServices.send({ type: 'online' }))
reportReading((event) => app.ports.fromServices.send(event))

self.onmessage = (event: MessageEvent<{ type: string; value?: unknown; port?: MessagePort }>) => {
  if (event.data.type === 'elm') app.ports.fromPage.send(event.data.value)
  else if (event.data.type === 'port' && event.data.port) servePort(event.data.port)
}
