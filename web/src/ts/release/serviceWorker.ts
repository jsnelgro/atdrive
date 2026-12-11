/// <reference lib="webworker" />
// The installed release, in the service worker (PLAN.md, *Web client → Trust and updates*).
//
// The first visit trusts the host: the service worker downloads the release the host serves
// (`release.json` and every file it lists), checks each file's SHA-256 against it, and keeps
// them in Cache Storage. From then on it serves the page and its code only from there, whatever
// the host serves, until the person accepts an update: a newer `release.json` is downloaded and
// checked the same way, then offered ("ATDrive 0.8.0 is available"), and nothing changes until
// they say yes. So the host can't change the code under someone already using it, and a
// release's fingerprint (the SHA-256 of its `release.json`, manifest.ts) says exactly which
// code is running, to compare with the one published.
//
// What this can't stop: the browser itself fetches `/sw.js` and replaces this service worker
// when it changes (at least daily), with no say for this one. A host that changed `sw.js` could
// change everything. Keep `sw.js` free of anything per-release, so honest releases rarely change
// it, and anyone watching a host can see when it does (its SHA-256 is in every `release.json`).
// WAICT (https://github.com/waict-wg) is the browser feature that would close this.
//
// Cache Storage: `atdrive-release-<fingerprint>` holds a release's files, by path;
// `atdrive-releases` says which is installed and which is staged (downloaded, waiting for a yes).

import { contentSecurityPolicy } from '../csp.ts'
import { contentType, decodeRelease, isPerHost, type Release, type ReleaseInfo, releasePath, sha256Hex } from './manifest.ts'

declare const self: ServiceWorkerGlobalScope

/** What the service worker tells pages. */
export type ReleaseStatus = {
  /** False on the dev server, and until a release has been installed (the host serves none, or
   * it didn't check): the page then comes from the host, as any page does. */
  pinned: boolean
  installed: ReleaseInfo | null
  /** A release the host serves now, checked, waiting for the person's yes. */
  available: ReleaseInfo | null
}

/** What pages send it: `status` (and check for an update, unless it did lately), `check` now
 (the person asked), or `accept` the one offered. */
export type ReleaseRequest =
  | { type: 'atdrive-release'; op: 'status' | 'check' }
  | { type: 'atdrive-release'; op: 'accept'; fingerprint: string }

/** What it sends pages: the status, as an answer or whenever it changes; `reload` once another
 * release is installed (every tab reloads into it). */
export type ReleaseMessage = { type: 'atdrive-release'; status: ReleaseStatus; reload?: boolean }

const CACHE_PREFIX = 'atdrive-release-'
const STATE_CACHE = 'atdrive-releases'
/** At most one check of the host for an update in this long. */
const CHECK_EVERY = 10 * 60 * 1000

type Stored = { fingerprint: string; release: Release }

const stateUrl = (name: 'installed' | 'staged') => new URL(`/__atdrive/${name}`, self.location.origin).href
const fileUrl = (path: string) => new URL(path, self.location.origin).href

async function readState(name: 'installed' | 'staged'): Promise<Stored | null> {
  const response = await (await caches.open(STATE_CACHE)).match(stateUrl(name))
  return response ? ((await response.json()) as Stored) : null
}

async function writeState(name: 'installed' | 'staged', value: Stored | null): Promise<void> {
  const cache = await caches.open(STATE_CACHE)
  if (value) await cache.put(stateUrl(name), new Response(JSON.stringify(value), { headers: { 'content-type': 'application/json' } }))
  else await cache.delete(stateUrl(name))
}

const info = ({ fingerprint, release }: Stored): ReleaseInfo => ({ version: release.version, commit: release.commit, fingerprint })

// MARK: Downloading a release

/** Downloads the release the host serves now, checking every file; undefined if the host serves
 * none (the dev server) or it doesn't check out. Staged in its own cache, not yet installed. */
async function download(): Promise<Stored | undefined> {
  const response = await fetch(releasePath, { cache: 'no-store' })
  if (!response.ok) return undefined
  const bytes = await response.arrayBuffer()
  const release = decodeRelease(bytes)
  if (!release) return undefined
  const fingerprint = await sha256Hex(bytes)
  const name = CACHE_PREFIX + fingerprint
  if (await caches.has(name)) {
    const cache = await caches.open(name)
    const missing = await Promise.all(Object.keys(release.files).map(async (p) => !(await cache.match(fileUrl(p)))))
    if (!missing.includes(true)) return { fingerprint, release }
  }
  const files = await Promise.all(
    Object.entries(release.files).map(async ([path, hash]) => {
      const r = await fetch(path, { cache: 'no-store' })
      if (!r.ok) throw new Error(`${path}: ${r.status}`)
      const body = await r.arrayBuffer()
      if ((await sha256Hex(body)) !== hash) throw new Error(`${path} doesn't match release.json`)
      return [path, body] as const
    }),
  ).catch((e) => {
    console.warn('ATDrive: the release this host serves is incomplete or altered, so it was not installed:', e)
    return undefined
  })
  if (!files) return undefined
  const cache = await caches.open(name)
  for (const [path, body] of files) await cache.put(fileUrl(path), new Response(body))
  return { fingerprint, release }
}

/** Deletes every release's cache but these. */
async function prune(keep: (string | undefined)[]): Promise<void> {
  for (const name of await caches.keys()) {
    if (name.startsWith(CACHE_PREFIX) && !keep.includes(name.slice(CACHE_PREFIX.length))) await caches.delete(name)
  }
}

// MARK: Checking for updates

let installed: Promise<Stored | null> | undefined
const getInstalled = () => (installed ??= readState('installed'))
let lastCheck = 0
let checking: Promise<void> | undefined

async function status(): Promise<ReleaseStatus> {
  if (import.meta.env.DEV) return { pinned: false, installed: null, available: null }
  const [current, staged] = await Promise.all([getInstalled(), readState('staged')])
  return { pinned: current !== null, installed: current && info(current), available: staged && info(staged) }
}

async function broadcast(reload = false): Promise<void> {
  const message: ReleaseMessage = { type: 'atdrive-release', status: await status(), ...(reload ? { reload } : {}) }
  for (const client of await self.clients.matchAll({ type: 'window' })) client.postMessage(message)
}

/** Looks at the release the host serves now: installs it if none is (a first visit), stages it
 * if it's another one, and tells the pages. At most every CHECK_EVERY unless `force`d. */
function check(force = false): Promise<void> {
  if (import.meta.env.DEV) return Promise.resolve()
  if (checking) return checking
  if (!force && Date.now() - lastCheck < CHECK_EVERY) return Promise.resolve()
  lastCheck = Date.now()
  checking = (async () => {
    const found = await download().catch(() => undefined) // Offline, or the host is down.
    if (!found) return
    const current = await getInstalled()
    const staged = await readState('staged')
    if (!current) {
      await writeState('installed', found)
      installed = Promise.resolve(found)
    } else if (found.fingerprint === current.fingerprint) {
      if (staged) await writeState('staged', null)
    } else if (found.fingerprint !== staged?.fingerprint) {
      await writeState('staged', found)
    } else return
    const now = await getInstalled()
    const next = await readState('staged')
    await prune([now?.fingerprint, next?.fingerprint])
    await broadcast()
  })().finally(() => (checking = undefined))
  return checking
}

/** Installs the staged release, if it's the one the person said yes to; every tab reloads. */
async function accept(fingerprint: string): Promise<void> {
  const staged = await readState('staged')
  if (staged?.fingerprint !== fingerprint) return broadcast()
  await writeState('installed', staged)
  await writeState('staged', null)
  installed = Promise.resolve(staged)
  await prune([fingerprint])
  await broadcast(true)
}

// MARK: Serving

const pageHeaders = (path: string) => {
  const headers = new Headers({ 'content-type': contentType(path), 'x-content-type-options': 'nosniff' })
  if (path.endsWith('.html') || path.endsWith('.js') || path.endsWith('.mjs')) {
    // The page's policy, with what only a header can say (`frame-ancestors`); the workers' too.
    headers.set('content-security-policy', contentSecurityPolicy({ allowHttp: import.meta.env.VITE_ALLOW_HTTP === 'true', header: true }))
    headers.set('referrer-policy', 'no-referrer')
  }
  return headers
}

/** The installed release's response for this request, or undefined if it's not one of its files
 * (the host's own: `client-metadata.json`, `release.json`, …) or none is installed. */
async function fromRelease(request: Request): Promise<Response | undefined> {
  const current = await getInstalled()
  if (!current) return undefined
  const url = new URL(request.url)
  let path = url.pathname
  if (!(path in current.release.files)) {
    // Every other address is the one page (an SPA: `/open`, `/oauth/callback`, …), except a
    // file the host serves itself, which has an extension (`/client-metadata.json`).
    if (request.mode !== 'navigate' || isPerHost(path) || path === releasePath || /\.[^/]*$/.test(path)) return undefined
    path = '/index.html'
  }
  const cached = await (await caches.open(CACHE_PREFIX + current.fingerprint)).match(fileUrl(path))
  // Missing (the browser evicted part of it): from the host, until the next check reinstalls it.
  if (!cached) return undefined
  return new Response(cached.body, { status: 200, headers: pageHeaders(path) })
}

/** Whether the service worker answers this request from the installed release. */
export function handlesRequest(request: Request): boolean {
  if (import.meta.env.DEV || request.method !== 'GET') return false
  return new URL(request.url).origin === self.location.origin
}

export async function respond(request: Request): Promise<Response> {
  if (request.mode === 'navigate') void check()
  return (await fromRelease(request)) ?? fetch(request)
}

// MARK: Wiring

/** On install: a first visit installs the release the host serves (or tries to). */
export const onInstall = () => check(true)

export function onMessage(event: ExtendableMessageEvent): boolean {
  const data = event.data as ReleaseRequest | undefined
  if (data?.type !== 'atdrive-release') return false
  const reply = async () => {
    if (data.op === 'accept') return accept(data.fingerprint)
    if (data.op === 'check') return check(true).then(() => broadcast())
    const message: ReleaseMessage = { type: 'atdrive-release', status: await status() }
    event.source?.postMessage(message)
    await check()
  }
  event.waitUntil(reply())
  return true
}
