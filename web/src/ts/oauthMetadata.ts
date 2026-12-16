// This client's OAuth metadata (atproto OAuth, "Clients"). On a real host it's published at
// `/client-metadata.json` (written at build time from ATDRIVE_WEB_ORIGIN, see vite.config.ts), and
// its URL is the client ID. On localhost it's a loopback client, which needs nothing published.
// Shared by the build and the worker, so the two can't disagree.

/** What uploading needs (#106): creating `node`, `version` and `chunks` records in your own drive
 * spaces, and uploading blobs of the one type file contents are stored as. Creating only: nothing
 * already in the drive can be changed or deleted from here, so a page whose host changed it could
 * add to your drive, but not take anything from it or its history. Elm's
 * `Drive.Upload.grantsUpload` reads a session's scope for it. */
export const writeScope =
  'space:app.atdrive.drive?collection=app.atdrive.chunks&collection=app.atdrive.node&collection=app.atdrive.version' +
  '&action=create blob:application/octet-stream'

/** What the web client asks for: reading ATDrive's drive spaces, anyone's (your drive, and what's
 * shared with you), and your own inbox; and writing, in your own drive spaces only (`self`, the
 * default authority): this browser's `device` record in an encrypted drive (asking to be
 * approved, or enrolling with the recovery key), and what an upload adds (`writeScope`).
 *
 * Naming the space types makes the PDS look up their published lexicons (docs/LEXICONS.md) for
 * the consent screen, and refuse to sign in if it can't ("Unable to retrieve space
 * declarations"). The same as the Swift client's `OAuthLogin.narrowScope`, less what this client
 * doesn't do yet. */
export const scope =
  'atproto space:app.atdrive.drive?authority=*&action=read space:app.atdrive.inbox?action=read ' +
  `space:app.atdrive.drive?collection=app.atdrive.device&action=create&action=update ${writeScope}`

/** Added to `scope` when the Spaces folder is switched on: reading every space the account is in,
 * of any app and anyone's (the Swift client's `OAuthLogin.spacesScope`). The consent screen calls
 * it access to every space, and asks to be trusted with it, so it's asked for only then. Elm's
 * `Worker.spacesScope` is the same string: change the two together. */
export const spacesScope = 'space:*?authority=*&action=read'

/** The scope for a sign-in, with the Spaces folder or without. */
export const scopeFor = (spaces: boolean) => (spaces ? `${scope} ${spacesScope}` : scope)

export const callbackPath = '/oauth/callback'

export const isLoopback = (hostname: string) => ['localhost', '127.0.0.1', '[::1]'].includes(hostname)

/** The metadata of the client served at `origin` (`https://my.atdrive.app`). */
export function clientMetadata(origin: string) {
  const url = new URL(origin)
  // Every scope a sign-in may ask for: the PDS refuses one that isn't declared here.
  const declared = scopeFor(true)
  if (isLoopback(url.hostname)) {
    // A loopback client: the ID itself carries its redirect and scope. The redirect has to be
    // 127.0.0.1 (main.ts moves a page on localhost there first, so state and callback share an
    // origin).
    const redirect = `http://127.0.0.1${url.port ? `:${url.port}` : ''}${callbackPath}`
    const clientId = `http://localhost?redirect_uri=${encodeURIComponent(redirect)}&scope=${encodeURIComponent(declared)}`
    return {
      client_id: clientId,
      redirect_uris: [redirect] as [string],
      scope: declared,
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
    scope: declared,
    response_types: ['code'] as ['code'],
    grant_types: ['authorization_code', 'refresh_token'] as ['authorization_code', 'refresh_token'],
    token_endpoint_auth_method: 'none' as const,
    application_type: 'web' as const,
    dpop_bound_access_tokens: true,
  }
}
