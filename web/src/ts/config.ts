// Settings fixed at build time.
// - `VITE_PLC_URL`: another PLC directory (a local one, for the end-to-end tests).
// - `VITE_HANDLE_RESOLVER`: the service that turns a handle into a DID when signing in
//   (`com.atproto.identity.resolveHandle`). Signing in with a DID or a PDS's URL needs none.
// - `VITE_ALLOW_HTTP`: let sign-in talk to servers over plain HTTP (local tests only).
export const config = {
  plcUrl: (import.meta.env.VITE_PLC_URL as string | undefined) ?? 'https://plc.directory',
  handleResolver: (import.meta.env.VITE_HANDLE_RESOLVER as string | undefined) ?? 'https://bsky.social',
  allowHttp: import.meta.env.VITE_ALLOW_HTTP === 'true',
}
