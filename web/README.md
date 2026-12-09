# ATDrive on the web

A static web app that reads ATDrive straight from the PDS: no server of its own. For now it opens
public links, signed out, on plain and encrypted shares: browse, preview, download. Signing in,
encrypted drives and offline come next (PLAN.md, *Web client*; milestone *Web interface*).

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

No package.elm-lang.org where you are (a sandbox that only reaches GitHub)?
`python3 scripts/elm-offline.py` puts elm.json's packages in Elm's cache from GitHub.

## How it's built

**Elm decides; TypeScript does what only the browser's APIs can.**

- `src/elm/` — the logic and the UI, as two programs from one codebase:
  - `Worker.elm`, headless, in a Web Worker: opens a share (`Drive/Share.elm`), reads its records
    as the format says (`Drive/Records.elm`, `Drive/Readable.elm` for FORMAT.md's table), builds
    the tree (`Drive/Tree.elm`), plans downloads (`Drive/Download.elm`).
  - `Main.elm`, the page.
  - `Protocol.elm` — what the two say to each other; both import it, so they can't disagree.
- `src/ts/services/` — the side effects, each a narrow service that returns results and never
  decides: `space.ts` (credentials, signed requests, verified repos, with the reference
  `@atproto/space`), `identity.ts` (DID documents), `crypto.ts` (WebCrypto: keys stay here,
  non-extractable; Elm holds handles), `files.ts` (streaming files, checked and decrypted, to
  the service worker).
- `src/ts/worker.ts`, `main.ts`, `sw.ts` — wiring: the worker, the page, and the service worker
  that serves `/file/…` URLs from the worker (protocol in `fileProtocol.ts`), so previews and
  downloads stream and never sit in memory.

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

`e2e/run.ts` runs the reference PDS and a PLC directory in-process (`@atproto/dev-env`), writes a
plain and an encrypted share on it the way the Swift client does (`e2e/fixtures.ts`, written
independently of the client's code), builds the client against that PLC directory, and opens
their links in Chrome (`CHROME=/path/to/chrome` if it isn't found). Screenshots go to `e2e/out/`.

## Safety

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
