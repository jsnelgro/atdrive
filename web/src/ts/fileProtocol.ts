// How the service worker asks the worker for a file's bytes, over a MessagePort the page hands
// them. Types only, so the service worker's bundle imports nothing at run time.
//
//   worker → sw   hello  { tab }                                  once, when the port arrives
//   sw → worker   open   { req, token, range, download }
//   worker → sw   head   { req, status, headers }                 then, if the status is 200/206:
//   sw → worker   pull   { req }                                  each time the stream wants more
//   worker → sw   data   { req, bytes }  |  end { req }  |  error { req, message }
//   sw → worker   cancel { req }                                  the page stopped reading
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
