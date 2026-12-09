# ATDrive on the web

A static web app that reads ATDrive straight from the PDS: no server of its own. It opens public
links, signed out, on plain and encrypted shares; and signed in, your drive with the shares
mounted in it, and the shares waiting for you; an encrypted drive once this browser is one of its
devices. Browse, preview, download. Offline comes next (PLAN.md, *Web client*; milestone *Web
interface*).

## Running it

```sh
npm install
npm run dev        # codegen, then Vite on http://localhost:5173
npm test           # codegen, Vitest (tests/ts), elm-test (tests/*.elm)
npm run build      # web/dist/: the whole site, static
npm run e2e        # end to end (below); needs `npm install` in e2e/ first
npm run format     # elm-format
```

`../scripts/test-web.sh` runs what CI runs (`--e2e` adds the end-to-end run). Open a link with
`/open#at=<share address, percent-encoded>[&key=<link key>]`, or paste one on the start page.

**Signing in** uses atproto OAuth, from the worker (`src/ts/services/auth.ts`; the client's
metadata is `src/ts/oauthMetadata.ts`). On localhost it's a loopback client, which needs nothing
published (and the page moves itself to 127.0.0.1, where sign-in sends you back). On a real host,
`client-metadata.json` (its URL is the client ID) is the one file that differs per host: build
with `ATDRIVE_WEB_ORIGIN=https://your.host npm run build` to write it, or fill in
`dist/client-metadata.template.json` with `hosting/configure.sh` as a release does.

**Hosting** it: [docs/SELF-HOSTING.md](../docs/SELF-HOSTING.md); my.atdrive.app, and a Preview
of each pull request, are on Cloudflare: [docs/CLOUDFLARE.md](../docs/CLOUDFLARE.md). `npm
run build` makes a release: `dist/release.json` lists every file's SHA-256, and its own SHA-256
is the release's fingerprint (`vite/hosting.ts`). The build is reproducible, puts the CSP
(`src/ts/csp.ts`) in `index.html`, and writes `_headers`. The service worker installs a release
and serves it until the person accepts an update (`src/ts/release/serviceWorker.ts`, the banner
in `src/elm/Release.elm`); not on the dev server, where everything comes from Vite.
`../scripts/build-web-release.sh` packs the release as published.

**An encrypted drive** is read as one of its devices (docs/FORMAT.md, *Device keys and the
keyring*). The browser makes its own X25519 key pair (the private key non-extractable, in
IndexedDB, per account) and asks to be approved: it writes its device record, shows the request
code, and checks every 5 seconds until a device of the drive wraps the keyring for it; then the
person compares the approval code before it takes the keys. Or the recovery key enrolls it, as
`atdrive encryption unlock` does. Which keyrings it takes is `Drive/Keys.elm` (`KeyTrust` in the
Swift client). Writing device records is the one write the app asks for in its OAuth scope.
Signing out forgets the device: signing in again means approving the browser again.

Build-time settings (`src/ts/config.ts`): `VITE_HANDLE_RESOLVER` (the service that resolves a
handle at sign-in; `https://bsky.social` unless set; signing in with a DID or a PDS's URL needs
none), `VITE_PLC_URL`, and `VITE_ALLOW_HTTP` (local tests only).

No package.elm-lang.org where you are (a sandbox that only reaches GitHub)?
`python3 scripts/elm-offline.py` puts elm.json's packages in Elm's cache from GitHub.

## How it's built

**Elm decides; TypeScript does what only the browser's APIs can.**

- `src/elm/` — the logic and the UI, as two programs from one codebase:
  - `Worker.elm`, headless, in a Web Worker: opens a share (`Drive/Share.elm`) or your drive
    (`Drive/Home.elm`: the home space, its mounts joined in as `<mount>/<rkey>`, held when they
    can't be read; `Drive/Device.elm` and `Drive/Keys.elm` when it's encrypted), finds shares waiting for you (`Drive/Inbox.elm`), reads records
    as the format says (`Drive/Records.elm`, `Drive/Readable.elm` for FORMAT.md's table), builds
    the tree (`Drive/Tree.elm`), plans downloads (`Drive/Download.elm`).
  - `Main.elm`, the page.
  - `Protocol.elm` — what the two say to each other; both import it, so they can't disagree.
- `src/ts/services/` — the side effects, each a narrow service that returns results and never
  decides: `auth.ts` (OAuth sign-in and out: the session and its DPoP key in IndexedDB, the key
  non-extractable), `space.ts` (your own spaces through your PDS; anyone's with a credential,
  traded for a delegation token when signed in; signed requests, verified repos, with the reference
  `@atproto/space`), `identity.ts` (DID documents), `crypto.ts` (WebCrypto: keys stay here,
  non-extractable; Elm holds handles), `device.ts` (this browser as a device: its key pair, its
  record, what it trusts), `files.ts` (streaming files, checked and decrypted, to
  the service worker).
- `src/ts/worker.ts`, `main.ts`, `sw.ts` — wiring: the worker, the page, and the service worker
  that serves `/file/…` URLs from the worker (protocol in `fileProtocol.ts`), so previews and
  downloads stream and never sit in memory, and everything else from the installed release
  (`release/`).

**Calls from Elm to TypeScript** are `elm-concurrent-task` tasks. Each service has a schema in
`services/*.json` (the language is in `codegen/schema.ts`); `npm run gen` writes
`generated/elm/Service/*.elm` (types, decoders, one task per function) and
`generated/ts/services.ts` (the same types, and `Handlers`, which `src/ts/worker.ts` must
implement, so a missing or mistyped handler fails `tsc`). It also writes `generated/elm/Lexicon/*`
from `../lexicons/`. `generated/` isn't checked in: every script runs codegen first.

To add a service function: add it to its schema, run `npm run gen`, implement it in
`src/ts/services/`, and call the generated task from Elm.

**Kept in step with the Swift client** by the format (`../docs/FORMAT.md`), the lexicons, and
the vectors: `tests/ts/vectors.test.ts` checks the crypto against
`../Tests/vectors/crypto_vectors.json`, the same known answers `CryptoVectorTests` checks.

## End to end

`e2e/run.ts` runs the reference PDS and a PLC directory in-process (`@atproto/dev-env`), writes
shares, home drives with mounts, and invites on it the way the Swift client does
(`e2e/fixtures.ts`, written independently of the client's code), builds the client against them,
opens links in Chrome, and signs in through the PDS's own sign-in and consent pages (`CHROME=/path/to/chrome` if it isn't found). Screenshots go to `e2e/out/`.

## Safety

- The page runs only its own release's code: a CSP with no inline script, no eval and no other
  origin, Trusted Types (`src/ts/trustedTypes.ts`), and updates only when the person accepts
  them (*Hosting*, above).

- A link's key is only ever in a fragment: no server sees it.
- Files are served from this origin, so nothing that could run is shown inline: HTML, SVG and
  anything not on a short list are downloads only, and every file response carries
  `Content-Security-Policy: sandbox` and `nosniff` (`src/ts/services/files.ts`).
- Markdown is rendered in pure Elm (`src/elm/MarkdownView.elm`): raw HTML isn't rendered (such a
  file shows as source), links go only to http(s) and mailto, and images aren't loaded (that
  would tell their host who's reading); they're links instead.
- Everything read is verified before it's shown: the commit's MAC, every record's CID, every
  plain chunk's CID, every encrypted chunk's tag, and a whole file's SHA-256 (a download that
  doesn't match fails).
