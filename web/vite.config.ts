import { defineConfig } from 'vite'
import elm from 'vite-plugin-elm'

export default defineConfig({
  plugins: [elm()],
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
