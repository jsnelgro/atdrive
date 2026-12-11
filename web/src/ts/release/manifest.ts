// A release of the web client: `release.json`, which the build writes next to the files it lists.
// It names every file of the release and its SHA-256, so its own SHA-256, the release's
// *fingerprint*, stands for all of them: two copies of the page with the same fingerprint run the
// same code. The release workflow publishes it with the CLI and the apps; the service worker
// installs a release only if every file matches it, and shows its fingerprint.
// Shared by the build (Node) and the service worker: both have WebCrypto.

export type Release = {
  app: 'atdrive-web'
  /** ATDrive's version (Sources/ATDriveCore/Version.swift). */
  version: string
  /** The commit it was built from (`+` if the tree had changes). */
  commit: string
  /** Every file, by its path from the site's root (`/index.html`), to its SHA-256 (hex). */
  files: Record<string, string>
}

/** What the page shows of a release. */
export type ReleaseInfo = { version: string; commit: string; fingerprint: string }

/** The files every host serves differently, so they're not part of a release: the OAuth client's
 * metadata names the host (and its template is for writing it), the others are the host's own
 * settings. */
export const perHostFiles = ['/client-metadata.json', '/client-metadata.template.json', '/_headers', '/_redirects']
export const isPerHost = (path: string) => perHostFiles.includes(path) || path.startsWith('/.well-known/')

export const releasePath = '/release.json'

export async function sha256Hex(bytes: BufferSource): Promise<string> {
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes))
  return Array.from(digest, (b) => b.toString(16).padStart(2, '0')).join('')
}

/** `release.json`'s bytes: keys in a fixed order and files sorted, so a build is reproducible. */
export function encodeRelease(release: Release): Uint8Array<ArrayBuffer> {
  const files = Object.fromEntries(Object.entries(release.files).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)))
  const json = JSON.stringify({ app: release.app, version: release.version, commit: release.commit, files }, null, 2)
  return new TextEncoder().encode(json + '\n')
}

/** Reads `release.json`; undefined if it isn't one. */
export function decodeRelease(bytes: BufferSource): Release | undefined {
  try {
    const value = JSON.parse(new TextDecoder().decode(bytes)) as Partial<Release>
    if (value.app !== 'atdrive-web' || typeof value.version !== 'string' || typeof value.commit !== 'string') return undefined
    if (typeof value.files !== 'object' || value.files === null) return undefined
    for (const [path, hash] of Object.entries(value.files)) {
      if (!path.startsWith('/') || path.includes('..') || isPerHost(path) || path === releasePath) return undefined
      if (typeof hash !== 'string' || !/^[0-9a-f]{64}$/.test(hash)) return undefined
    }
    if (!value.files['/index.html']) return undefined
    return value as Release
  } catch {
    return undefined
  }
}

/** The fingerprint as people compare it: the first 32 hex digits of the SHA-256, in groups of 4. */
export const shortFingerprint = (fingerprint: string) => fingerprint.slice(0, 32).replace(/(.{4})(?=.)/g, '$1 ')

const types: Record<string, string> = {
  html: 'text/html; charset=utf-8',
  js: 'text/javascript; charset=utf-8',
  // pdf.js's worker is a module (`pdf.worker.min-….mjs`): a module script served as anything
  // but JavaScript is refused.
  mjs: 'text/javascript; charset=utf-8',
  css: 'text/css; charset=utf-8',
  json: 'application/json',
  webmanifest: 'application/manifest+json',
  png: 'image/png',
  svg: 'image/svg+xml',
  ico: 'image/x-icon',
  txt: 'text/plain; charset=utf-8',
  wasm: 'application/wasm',
}

/** The Content-Type a release's file is served with, by its extension. */
export const contentType = (path: string) => types[path.split('.').pop()?.toLowerCase() ?? ''] ?? 'application/octet-stream'
