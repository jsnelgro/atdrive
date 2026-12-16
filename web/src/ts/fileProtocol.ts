// How the service worker asks the worker for a file's bytes, over a MessagePort the page hands
// them. Types only, so the service worker's bundle imports nothing at run time.
//
//   worker → sw   hello  { tab }                                  when the port arrives
//   sw → worker   open   { req, token, range, download }
//   worker → sw   head   { req, status, headers }                 then, if the status is 200/206:
//   sw → worker   pull   { req }                                  each time the stream wants more
//   worker → sw   data   { req, bytes }  |  end { req }  |  error { req, message }
//   sw → worker   cancel { req }                                  the page stopped reading
//
// A service worker the browser stopped (it does when it's idle) loses the ports: the next one
// asks every page for a new one (`ReconnectMessage`) before it answers a request.
//
// File URLs are `/file/<tab>.<token>/<name>`: `tab` says which worker (one per tab) holds the
// file, `token` which file. `?download=1` serves it as an attachment.

export type ToWorker =
  | { type: 'open'; req: number; token: string; range: string | null; download: boolean }
  | { type: 'pull'; req: number }
  | { type: 'cancel'; req: number }

export type ToServiceWorker =
  | { type: 'hello'; tab: string }
  | { type: 'head'; req: number; status: number; headers: Record<string, string> }
  | { type: 'data'; req: number; bytes: ArrayBuffer }
  | { type: 'end'; req: number }
  | { type: 'error'; req: number; message: string }

/** From the page to the service worker: a port to a tab's worker. */
export type PortMessage = { type: 'atdrive-port' }

/** From a page the service worker doesn't control (a hard reload, Shift+Reload, skips it) to the
 * service worker: control it, so it can serve the page's files. */
export type ClaimMessage = { type: 'atdrive-claim' }

/** From the service worker to the pages: it was stopped (the browser does that when it's idle)
 * and has lost their ports, so each page sends a new one. */
export type ReconnectMessage = { type: 'atdrive-reconnect' }
