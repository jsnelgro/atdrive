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

/**
 * `.well-known/apple-app-site-association`, if the build names the Mac app
 * (`ATDRIVE_APPLE_APP_ID`, `<Team ID>.<bundle ID>`, such as `ABCDE12345.app.atdrive`): links to
 * shares (`/open#…`) then open the app where it's installed (Universal Links), and this page
 * elsewhere. The host must serve it as `application/json`, without a redirect.
 */
function appleAppSiteAssociation(): Plugin {
  return {
    name: 'atdrive-apple-app-site-association',
    generateBundle() {
      const appID = process.env.ATDRIVE_APPLE_APP_ID
      if (!appID) return
      if (!/^[A-Z0-9]{10}\.[A-Za-z0-9.-]+$/.test(appID)) {
        throw new Error(`ATDRIVE_APPLE_APP_ID must be <Team ID>.<bundle ID>, not ${appID}`)
      }
      const association = {
        applinks: {
          details: [{ appIDs: [appID], components: [{ '/': '/open', comment: 'Links to shares' }] }],
        },
      }
      this.emitFile({
        type: 'asset',
        fileName: '.well-known/apple-app-site-association',
        source: JSON.stringify(association, null, 2) + '\n',
      })
    },
  }
}

export default defineConfig({
  plugins: [elm(), oauthClient(), appleAppSiteAssociation()],
  define: {
    __ATDRIVE_BUILT__: JSON.stringify(new Date().toISOString()),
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
