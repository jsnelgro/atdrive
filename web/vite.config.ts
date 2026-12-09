import { defineConfig } from 'vite'
import elm from 'vite-plugin-elm'
import { built, commit, hosting, version } from './vite/hosting.ts'

export default defineConfig({
  // `hosting`: the CSP, release.json, the OAuth client's metadata and `_headers` (vite/hosting.ts).
  plugins: [elm(), hosting()],
  define: {
    __ATDRIVE_VERSION__: JSON.stringify(version()),
    __ATDRIVE_BUILT__: JSON.stringify(built()),
    __ATDRIVE_COMMIT__: JSON.stringify(commit()),
  },
  worker: { format: 'es', plugins: () => [elm()] },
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
