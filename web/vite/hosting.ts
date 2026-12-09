// What the build adds for hosting (PLAN.md, *Web client → Trust and updates*; docs/SELF-HOSTING.md):
//
// - The CSP, in index.html, so it holds on any host (`../src/ts/csp.ts`).
// - `release.json`: every file of the release and its SHA-256 (`../src/ts/release/manifest.ts`).
//   Its SHA-256 is the release's fingerprint, which the service worker shows and the release
//   workflow publishes.
// - `client-metadata.template.json`: the OAuth client's metadata for a host still to be named;
//   `configure.sh` (`hosting/`) fills it in. Or, with `ATDRIVE_WEB_ORIGIN` set, the build writes
//   `client-metadata.json` for that host itself.
// - `_headers`: the headers for hosts that read that file (Netlify, Cloudflare Pages).
//
// A build is reproducible: the same commit builds the same files, so anyone can check a
// release's hashes by building it.

import { execSync } from 'node:child_process'
import { readFileSync, readdirSync, statSync, writeFileSync } from 'node:fs'
import { join, relative, sep } from 'node:path'
import type { Plugin, ResolvedConfig } from 'vite'
import { contentSecurityPolicy } from '../src/ts/csp.ts'
import { encodeRelease, isPerHost, releasePath, sha256Hex } from '../src/ts/release/manifest.ts'
import { clientMetadata } from '../src/ts/oauthMetadata.ts'

/** ATDrive's version, from where it's written down (`scripts/version.sh` reads it the same way). */
export function version(): string {
  const swift = readFileSync(new URL('../../Sources/ATDriveCore/Version.swift', import.meta.url), 'utf8')
  const m = /public static let current = "([^"]+)"/.exec(swift)
  if (!m) throw new Error("couldn't read the version from Sources/ATDriveCore/Version.swift")
  return m[1]!
}

const git = (args: string) => execSync(`git ${args}`, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim()

/** The commit this is built from (`+` if the web client's files have changes). */
export function commit(): string {
  try {
    return git('rev-parse --short=12 HEAD') + (git('status --porcelain -- .') !== '' ? '+' : '')
  } catch {
    return 'unknown'
  }
}

/** When it was built, for the footer: the commit's time, so the same commit builds the same
 * files (or `SOURCE_DATE_EPOCH`, as reproducible builds set it). */
export function built(): string {
  const epoch = process.env.SOURCE_DATE_EPOCH
  if (epoch) return new Date(Number(epoch) * 1000).toISOString()
  try {
    return new Date(git('log -1 --format=%cI')).toISOString()
  } catch {
    return new Date(0).toISOString()
  }
}

/** The host a template is written for, which `configure.sh` replaces with the real one. */
export const placeholderOrigin = 'https://atdrive-host.invalid'

function filesIn(dir: string): string[] {
  return readdirSync(dir).flatMap((name) => {
    const path = join(dir, name)
    return statSync(path).isDirectory() ? filesIn(path) : [path]
  })
}

export function hosting(): Plugin {
  let config: ResolvedConfig
  const allowHttp = () => config.env.VITE_ALLOW_HTTP === 'true'
  return {
    name: 'atdrive-hosting',
    apply: 'build',
    configResolved(resolved) {
      config = resolved
    },
    // Right after `<meta charset>`: before any script, so it covers them all.
    transformIndexHtml(html) {
      const meta = `<meta http-equiv="Content-Security-Policy" content="${contentSecurityPolicy({ allowHttp: allowHttp() })}" />`
      return html.replace(/(<meta charset="utf-8" \/>)/, `$1\n    ${meta}`)
    },
    generateBundle() {
      const origin = process.env.ATDRIVE_WEB_ORIGIN
      if (origin) {
        this.emitFile({
          type: 'asset',
          fileName: 'client-metadata.json',
          source: JSON.stringify(clientMetadata(origin), null, 2) + '\n',
        })
      }
      this.emitFile({
        type: 'asset',
        fileName: 'client-metadata.template.json',
        source: JSON.stringify(clientMetadata(placeholderOrigin), null, 2) + '\n',
      })
      const csp = contentSecurityPolicy({ allowHttp: allowHttp(), header: true })
      this.emitFile({ type: 'asset', fileName: '_headers', source: headers(csp) })
    },
    // Once everything's written, the worker's files and `public/` included: hash it all.
    writeBundle: { order: 'post', sequential: true, handler: writeRelease },
  }

  async function writeRelease() {
    {
      const outDir = config.build.outDir
      const files: Record<string, string> = {}
      for (const file of filesIn(outDir)) {
        const path = '/' + relative(outDir, file).split(sep).join('/')
        if (isPerHost(path) || path === releasePath) continue
        files[path] = await sha256Hex(readFileSync(file))
      }
      const bytes = encodeRelease({ app: 'atdrive-web', version: version(), commit: commit(), files })
      writeFileSync(join(outDir, releasePath), bytes)
      config.logger.info(`release.json: ${Object.keys(files).length} files, fingerprint ${await sha256Hex(bytes)}`)
    }
  }
}

/** `_headers` (Netlify's and Cloudflare Pages' format): the policy with `frame-ancestors`, and
 * caching (the hashed files forever, the rest checked every time). */
function headers(csp: string): string {
  return `# Headers for hosts that read this file (Netlify, Cloudflare Pages). Elsewhere, see
# docs/SELF-HOSTING.md. Not part of the release: every host may set its own.
/*
  Content-Security-Policy: ${csp}
  X-Content-Type-Options: nosniff
  Referrer-Policy: no-referrer
  Cross-Origin-Opener-Policy: same-origin
/assets/*
  Cache-Control: public, max-age=31536000, immutable
/index.html
  Cache-Control: no-cache
/sw.js
  Cache-Control: no-cache
/release.json
  Cache-Control: no-cache
/client-metadata.json
  Cache-Control: no-cache
`
}
