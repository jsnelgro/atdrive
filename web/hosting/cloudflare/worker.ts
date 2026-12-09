// ATDrive's web client on Cloudflare (wrangler.toml, docs/CLOUDFLARE.md). The site is the
// release's static files, served as they are. This runs only for the two files a host writes
// itself (`run_worker_first`):
//
// - `/client-metadata.json`, the OAuth client's metadata. Its URL is the client ID, so it has to
//   name the host it's fetched from: this writes the release's `client-metadata.template.json`
//   for the host asked, as `configure.sh` does for one host. One deployment then signs in on
//   my.atdrive.app, on workers.dev, and on every Preview's own URL (`pr-123-atdrive-web.…`), with
//   nothing built per host. Cloudflare routes only this Worker's own hosts here, so a request
//   can't make it claim another one.
// - `/.well-known/apple-app-site-association`, if the build wrote one (`ATDRIVE_APPLE_APP_ID`):
//   Apple wants it as `application/json`, and the file has no extension to say so.

interface Env {
  ASSETS: { fetch(input: Request | string): Promise<Response> }
}

/** The host a template is written for (`placeholderOrigin` in web/vite/hosting.ts). */
const placeholderOrigin = 'https://atdrive-host.invalid'

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url)
    if (request.method !== 'GET' && request.method !== 'HEAD') {
      return new Response(null, { status: 405, headers: { Allow: 'GET, HEAD' } })
    }
    if (url.pathname === '/client-metadata.json') {
      const template = await env.ASSETS.fetch(new URL('/client-metadata.template.json', url).href)
      if (!template.ok) return new Response('This deployment has no client-metadata.template.json.\n', { status: 500 })
      // Always https: the client ID is, whichever way this request came.
      const metadata = (await template.text()).replaceAll(placeholderOrigin, `https://${url.host}`)
      return json(request, metadata)
    }
    const response = await env.ASSETS.fetch(request)
    if (url.pathname === '/.well-known/apple-app-site-association' && response.ok) {
      return json(request, await response.text())
    }
    return response
  },
}

function json(request: Request, body: string): Response {
  return new Response(request.method === 'HEAD' ? null : body, {
    headers: {
      'Content-Type': 'application/json',
      'Cache-Control': 'no-cache',
      'X-Content-Type-Options': 'nosniff',
    },
  })
}
