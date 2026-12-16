# ATDrive on the web

A static web app that reads ATDrive straight from the PDS: no server of its own. It opens public
links, signed out, on plain and encrypted shares; and signed in, your drive with the shares
mounted in it, and the shares waiting for you; an encrypted drive once this browser is one of its
devices. Browse, preview, download; and offline, what this browser keeps (PLAN.md, *Web client*;
milestone *Web interface*).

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

**Where you are is in the address** (`src/elm/Location.elm`), so Back and Forward work and a copied
address opens the same folder or file: `/#/Photos/beach.jpg` in your drive,
`/open#at=…&key=…&path=/Photos/beach.jpg` in a share. The path is by name, each name
percent-encoded, and always in the fragment, like the link key: names are private too, and a
fragment never reaches a server. A name two items in one folder share is followed by `;<ID>`.
Folders and files are links (`<a href>`), so they open in a new tab and copy like any link;
signing in (at the top right, on any page) comes back to the address you started from. Signed in, the top right shows your avatar and display name, from your `app.bsky.actor.profile` on your own PDS (`identity:profile`: the avatar is fetched from the PDS, not a CDN, checked against its CID, and shown as a `data:` URL; only JPEG, PNG or WebP).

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

**Links to shares** are this page, `/open#at=…[&key=…]`: the CLI and the Mac app make them on
`my.atdrive.app` unless `web.host` in config.toml names another host. To have them open the Mac
app where it's installed (Universal Links), build with `ATDRIVE_APPLE_APP_ID=<Team ID>.app.atdrive`
too: that writes `dist/.well-known/apple-app-site-association`, which the host must serve as
`application/json`; and build the app with `LINK_DOMAIN` (`scripts/build-app.sh`). Elsewhere
the page has **Open in ATDrive app**, the `atdrive://` link, for a computer with ATDrive.

**An encrypted drive** is read as one of its devices (docs/FORMAT.md, *Device keys and the
keyring*). The browser makes its own X25519 key pair (the private key non-extractable, in
IndexedDB, per account) and asks to be approved. Where WebCrypto can't do that (Safari before
18.4 has no X25519; Safari 26 loses one kept in IndexedDB, WebKit bug 328001), X25519 is
`@noble/curves` and the private key is raw bytes, kept sealed with a non-extractable AES-GCM key
(`src/ts/util/x25519.ts`, `device.ts`). Asking to be approved: it writes its device record, shows the request
code, and checks every 5 seconds until a device of the drive wraps the keyring for it; then the
person compares the approval code before it takes the keys. Or the recovery key enrolls it, as
`atdrive encryption unlock` does. Which keyrings it takes is `Drive/Keys.elm` (`KeyTrust` in the
Swift client). Signing out forgets the device: signing in again means approving the browser again.

**Uploading** (#106, `Drive/Upload.elm`, `src/ts/services/upload.ts`): **Upload** on a folder of
your own (your drive, or a share you own; not a share someone else owns, nor the Spaces folder),
or files and folders dropped on it, adds them as the Swift client's `put` does. The worker cuts
each file with FastCDC (`src/ts/util/fastcdc.ts`, the same cuts as `Chunker`), hashes it,
encrypts its chunks on an encrypted drive, uploads the chunks the drive doesn't have already, and
writes the node and its first version in one transaction, sealed on an encrypted drive. Nothing is
replaced: a name that's taken gets a number (`notes (2).txt`), and a folder dropped where one of
the same name is goes into it. Clutter (`.DS_Store`, swap files) isn't taken from a folder. Two
files at a time; the panel at the bottom right shows each, and can cancel one. It's online only,
and the tab has to stay open until it's done (it asks before closing).

**The OAuth scope** (`src/ts/oauthMetadata.ts`) asks to read ATDrive's spaces and to write only
in your own: this browser's device record, and *creating* `node`, `version` and `chunks` records
and uploading blobs (`writeScope`). Nothing already in the drive can be changed or deleted from
the web. A session from before uploading came asks you to sign in again to upload
(`Drive.Upload.grantsUpload` reads the scope granted).

**Offline,** the drive opens from a database in this browser (SQLite in OPFS, `src/ts/store/`),
kept up to date from each space's change feed (`Drive/Sync.elm`) every minute while the tab is
visible. The first time, each space's whole repo is read as it downloads and checked in one pass
(`src/ts/util/repoArchive.ts`, with the set hash in `lthash.ts`), the page says how far it's got,
and the drive is shown before it's saved (in parts, so a search isn't held up). Only records are synced; a file's contents are fetched when it's opened, and cached by
chunk (`src/ts/services/cache.ts`) until the room is needed, least recently used first. "Keep
offline" on a file or folder fetches it now and keeps it. How much the cache may take is
`Drive/Offline.elm`, from what the browser says it allows. One tab's worker owns the database
and syncs (a Web Lock elects it); the others ask it over a `BroadcastChannel`
(`src/ts/store/db.ts`). Signing out deletes it all.

**The Spaces folder** (#125; #28 in the native apps): what's in every space you're in, other apps'
data included, read-only at the top of your drive, while its switch in the account panel is on
(a setting of this browser's, kept in its database). `Drive/Spaces.elm` reads it (`listSpaces`
on your PDS, then every repo in each space as `Drive/Sync.elm` keeps a drive's: yours through your
PDS, everyone else's at their own PDS with a credential from the space's host) and lays it out by
app, space and record type, as `SpaceTree` does in the Swift client. Records are files of their
JSON, and the blobs they refer to are beside them.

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
    can't be read; `Drive/Device.elm` and `Drive/Keys.elm` when it's encrypted), finds shares waiting for you (`Drive/Inbox.elm`), reads the Spaces folder (`Drive/Spaces.elm`), reads records
    as the format says (`Drive/Records.elm`, `Drive/Readable.elm` for FORMAT.md's table), builds
    the tree (`Drive/Tree.elm`), plans downloads (`Drive/Download.elm`), syncs what's kept
    here (`Drive/Sync.elm`) and decides what's kept offline (`Drive/Offline.elm`).
  - `Main.elm`, the page; `Location.elm`, where in a drive or share its address says.
  - `Drive/Search.elm`: what a search and its filters match (`#/Photos?q=…&kind=image` in the
    address), and name matching where there's no index; `Highlight.elm`, code highlighted for
    previews.
  - `Protocol.elm` — what the two say to each other; both import it, so they can't disagree.
- `src/ts/services/` — the side effects, each a narrow service that returns results and never
  decides: `auth.ts` (OAuth sign-in and out: the session and its DPoP key in IndexedDB, the key
  non-extractable), `space.ts` (your own spaces through your PDS; anyone's with a credential,
  traded for a delegation token when signed in; signed requests, verified repos, with the reference
  `@atproto/space`), `identity.ts` (DID documents), `crypto.ts` (WebCrypto: keys stay here,
  non-extractable; Elm holds handles), `device.ts` (this browser as a device: its key pair, its
  record, what it trusts), `files.ts` (streaming files, checked and decrypted, to
  the service worker), `store.ts` (the local database), `cache.ts` (the chunk cache).
- `src/ts/store/` — the local database: `ops.ts` (every query, plain SQL, tested on an in-memory
  database in `tests/ts/store.test.ts`), `chunks.ts` (chunk files in OPFS), `db.ts` (which tab
  owns it, and calls to it from the others).
- `src/ts/worker.ts`, `main.ts`, `sw.ts` — wiring: the worker, the page, and the service worker
  that serves `/file/…` URLs from the worker (protocol in `fileProtocol.ts`), so previews and
  downloads stream and never sit in memory, and everything else from the installed release
  (`release/`).
- `src/ts/elements/` — custom elements Elm puts in the page: `<pdf-view src>` (pdf.js, imported
  when first needed, reading by range from those URLs; its decoders' WebAssembly is served from
  `/pdfjs/`, by a plugin in `vite.config.ts`).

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

`E2E_ONLY='<part of a check's name>|…'` runs some checks. `E2E_BIG=<n>` sets the files in the large
shared folder (5,000); `E2E_BIG_HOME=<n>` adds a drive of that many files and times opening it
(the first time and again) and searching it (about a minute and a half for 50,000);
`E2E_BIG_HOME_ENCRYPTED=1` an encrypted one too (writing 50,000 sealed records takes minutes).
`E2E_PROFILE=1` writes CPU profiles of the large drive's page and worker to `e2e/out/`
(`e2e/profile.ts`), unminified.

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
