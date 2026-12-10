import { execSync } from 'node:child_process'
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

export default defineConfig({
  plugins: [elm(), oauthClient()],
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
    target: 'es2022',
    rollupOptions: {
      input: { main: 'index.html', sw: 'src/ts/sw.ts' },
      // The service worker at /sw.js, where its scope can be the whole site.
      output: { entryFileNames: (chunk) => (chunk.name === 'sw' ? 'sw.js' : 'assets/[name]-[hash].js') },
    },
  },
})
