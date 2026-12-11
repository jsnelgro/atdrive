// The page's Content Security Policy. The build puts it in index.html (a `<meta>`, so it holds
// on any host), the service worker sends it with the pages it serves, and `_headers` gives it
// to hosts that read that file (with `frame-ancestors`, which only a header can carry).
// Shared by the build and the service worker, so the three can't disagree.

/** The policy. `allowHttp` (`VITE_ALLOW_HTTP`, local tests only) lets the page reach servers over
 * plain HTTP, as a local PDS is. */
export function contentSecurityPolicy({ allowHttp = false, header = false } = {}): string {
  const directives: [string, ...string[]][] = [
    ['default-src', "'none'"],
    // Only this release's own files: no inline script, no eval, no other origin. WebAssembly may
    // be compiled (the offline database is SQLite's wasm build, #103), but only from those files.
    ['script-src', "'self'", "'wasm-unsafe-eval'"],
    ['worker-src', "'self'"],
    ['style-src', "'self'"],
    // PDSes, PLC directories and handle resolvers are anywhere: atproto needs `https:`.
    ['connect-src', "'self'", 'https:', ...(allowHttp ? ['http:'] : [])],
    // Files are served by the service worker from this origin (`/file/…`); the icons in the
    // style sheet are `data:` SVGs.
    ['img-src', "'self'", 'data:'],
    ['media-src', "'self'"],
    ['frame-src', "'self'"],
    ['manifest-src', "'self'"],
    ['object-src', "'none'"],
    ['base-uri', "'none'"],
    ['form-action', "'self'"],
    // Trusted Types: Elm and the libraries never write HTML or script as strings, so those sinks
    // are refused; script URLs (the workers) go through the `default` policy, which takes only
    // this origin's (trustedTypes.ts).
    ['require-trusted-types-for', "'script'"],
    ['trusted-types', 'default'],
    // A `<meta>` policy can't carry these: they're for the header (`_headers`, the service worker).
    ...(header ? ([['frame-ancestors', "'none'"]] as [string, ...string[]][]) : []),
  ]
  return directives.map((d) => d.join(' ')).join('; ')
}
