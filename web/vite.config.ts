import { execSync } from 'node:child_process'
import { defineConfig } from 'vite'
import elm from 'vite-plugin-elm'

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

export default defineConfig({
  plugins: [elm()],
  define: {
    __ATDRIVE_BUILT__: JSON.stringify(new Date().toISOString()),
    __ATDRIVE_COMMIT__: JSON.stringify(commit()),
  },
  worker: { format: 'es', plugins: () => [elm()] },
  server: { headers: { 'Service-Worker-Allowed': '/' } },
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
