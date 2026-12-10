import { execSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { defineConfig, type Plugin } from 'vite'
import elm from 'vite-plugin-elm'
import { clientMetadata } from './src/ts/oauthMetadata.ts'

/** The commit this is built from (`+` if the tree has changes), for the page's footer. */
function commit(): string {
  try {
    const hash = execSync('git rev-parse --short HEAD', { encoding: 'utf8' }).trim()
    const dirty = execSync('git status --porcelain -- .', { encoding: 'utf8' }).trim() !== ''
    return hash + (dirty ? '+' : '')
  } catch {
    return 'unknown'
  }
}

/**
 * `client-metadata.json`, for the host the build is for (`ATDRIVE_WEB_ORIGIN`, such as
 * `https://my.atdrive.app`): its URL is the OAuth client ID. Without it, only localhost (a
 * loopback client) can sign in.
 */
function oauthClient(): Plugin {
  return {
    name: 'atdrive-oauth-client',
    generateBundle() {
      const origin = process.env.ATDRIVE_WEB_ORIGIN
      if (!origin) return
      this.emitFile({
        type: 'asset',
        fileName: 'client-metadata.json',
        source: JSON.stringify(clientMetadata(origin), null, 2) + '\n',
      })
    },
  }
}

/**
 * pdf.js's decoders for the image formats scans use (JPEG 2000, JBIG2), at `/pdfjs/`, where
 * `<pdf-view>` tells pdf.js to look (src/ts/elements/pdfView.ts). Only these two: its fonts and
 * CMaps would add 2.5 MB to every release, which the service worker keeps (system fonts stand
 * in for the standard ones).
 */
function pdfJsDecoders(): Plugin {
  const files = ['openjpeg.wasm', 'jbig2.wasm']
  const require = createRequire(import.meta.url)
  const path = (file: string) => require.resolve(`pdfjs-dist/wasm/${file}`)
  return {
    name: 'atdrive-pdfjs-decoders',
    configureServer(server) {
      server.middlewares.use((req, res, next) => {
        const file = req.url?.match(/^\/pdfjs\/([\w.]+)$/)?.[1]
        if (!file || !files.includes(file)) return next()
        res.setHeader('content-type', 'application/wasm')
        res.end(readFileSync(path(file)))
      })
    },
    generateBundle() {
      for (const file of files) this.emitFile({ type: 'asset', fileName: `pdfjs/${file}`, source: readFileSync(path(file)) })
    },
  }
}

export default defineConfig({
  plugins: [elm(), oauthClient(), pdfJsDecoders()],
  define: {
    __ATDRIVE_BUILT__: JSON.stringify(new Date().toISOString()),
    __ATDRIVE_COMMIT__: JSON.stringify(commit()),
  },
  worker: { format: 'es', plugins: () => [elm()] },
  // SQLite's wasm build finds its .wasm next to itself, which pre-bundling would break.
  optimizeDeps: { exclude: ['@sqlite.org/sqlite-wasm'] },
  // 127.0.0.1, where a loopback OAuth client is sent back to.
  server: { host: '127.0.0.1', headers: { 'Service-Worker-Allowed': '/' } },
  preview: { host: '127.0.0.1' },
  // Every route is the one page (an SPA): `/open#…` included.
  appType: 'spa',
  build: {
    // The code's own names in CPU profiles (`E2E_PROFILE=1`, e2e/profile.ts).
    minify: process.env.E2E_PROFILE ? false : undefined,
    target: 'es2022',
    rollupOptions: {
      input: { main: 'index.html', sw: 'src/ts/sw.ts' },
      // The service worker at /sw.js, where its scope can be the whole site.
      output: { entryFileNames: (chunk) => (chunk.name === 'sw' ? 'sw.js' : 'assets/[name]-[hash].js') },
    },
  },
})
