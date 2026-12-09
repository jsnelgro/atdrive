// The page's only Trusted Types policy (the CSP allows just `default`, csp.ts). Strings that
// would become HTML or script are refused (no `createHTML`, no `createScript`); a script URL, as
// the worker and the service worker are started from, is let through only if it's this origin's.

type Policy = { createScriptURL(url: string): string }
type TrustedTypes = { createPolicy(name: string, rules: Policy): unknown }

export function installTrustedTypesPolicy(): void {
  const tt = (globalThis as { trustedTypes?: TrustedTypes }).trustedTypes
  tt?.createPolicy('default', {
    createScriptURL(url) {
      if (new URL(url, location.href).origin !== location.origin) throw new TypeError(`refused a script from ${url}`)
      return url
    },
  })
}
