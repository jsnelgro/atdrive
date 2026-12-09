// This client's OAuth metadata (atproto OAuth, "Clients"). On a real host it's published at
// `/client-metadata.json` (written at build time from ATDRIVE_WEB_ORIGIN, see vite.config.ts), and
// its URL is the client ID. On localhost it's a loopback client, which needs nothing published.
// Shared by the build and the worker, so the two can't disagree.

/** What the web client asks for: reading spaces, any type, anyone's (your drive, what's shared
 * with you, your inbox); and writing one kind of record, in your own spaces only (`self`, the
 * default authority): `app.atdrive.device`, this browser's record in an encrypted drive (asking to
 * be approved, or enrolling with the recovery key). It writes nothing else yet (#106).
 *
 * Spaces of any type (`space:*`), as the Swift client asks until ATDrive's lexicons are published
 * (`OAuth.lexiconsPublished`): a scope naming a space type makes the PDS look up that type's
 * lexicon, and refuses to sign in if it can't ("Unable to retrieve space declarations"). */
export const scope =
  'atproto space:*?authority=*&action=read space:*?collection=app.atdrive.device&action=create&action=update'

export const callbackPath = '/oauth/callback'

export const isLoopback = (hostname: string) => ['localhost', '127.0.0.1', '[::1]'].includes(hostname)

/** The metadata of the client served at `origin` (`https://my.atdrive.app`). */
export function clientMetadata(origin: string) {
  const url = new URL(origin)
  if (isLoopback(url.hostname)) {
    // A loopback client: the ID itself carries its redirect and scope. The redirect has to be
    // 127.0.0.1 (main.ts moves a page on localhost there first, so state and callback share an
    // origin).
    const redirect = `http://127.0.0.1${url.port ? `:${url.port}` : ''}${callbackPath}`
    const clientId = `http://localhost?redirect_uri=${encodeURIComponent(redirect)}&scope=${encodeURIComponent(scope)}`
    return {
      client_id: clientId,
      redirect_uris: [redirect] as [string],
      scope,
      response_types: ['code'] as ['code'],
      grant_types: ['authorization_code', 'refresh_token'] as ['authorization_code', 'refresh_token'],
      token_endpoint_auth_method: 'none' as const,
      application_type: 'native' as const,
      dpop_bound_access_tokens: true,
    }
  }
  return {
    client_id: `${url.origin}/client-metadata.json`,
    client_name: 'ATDrive',
    client_uri: url.origin,
    redirect_uris: [`${url.origin}${callbackPath}`] as [string],
    scope,
    response_types: ['code'] as ['code'],
    grant_types: ['authorization_code', 'refresh_token'] as ['authorization_code', 'refresh_token'],
    token_endpoint_auth_method: 'none' as const,
    application_type: 'web' as const,
    dpop_bound_access_tokens: true,
  }
}
