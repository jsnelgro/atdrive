# ATDrive

A Dropbox-style drive stored in atproto spaces (permissioned data, public beta since Dec 2026).
Swift: one SwiftPM package, no .xcodeproj. The CLI runs on macOS and Linux. The Finder
integration (menu-bar app + File Provider extension) is macOS only. The one exception is the web
client in `web/` (Elm and TypeScript; `web/README.md`).

## Commands

- **No `swift` on PATH (Linux sandbox)?** Run `scripts/setup-swift.sh`, then source the file it
  names (`. ~/.swift/env.sh`). Don't hunt for another way to install Swift. It installs the
  newest release of the series CI uses (6.4) from `download.swift.org`. If that host isn't
  reachable (the sandbox's network allowlist), it falls back to Swift 6.0.3 from Ubuntu's
  package archive and holds swift-crypto at 4.x in a local-only change that git ignores.
  Everything builds and the tests pass that way, but CI is the real check, and
  `scripts/setup-swift.sh --undo` must run before a real change to `Package.swift`. Swift
  Testing on 6.0 can't take `try` inside `#expect(...)`: compute the value first.
- `scripts/test.sh`: unit tests (`--filter Name` to run some), run twice: the drive-logic suites
  on a plain drive, then on an encrypted one (`ATDRIVE_TEST_MODE=plain` or `=encrypted` runs one;
  `TestMode` in `FakePDS.swift`). Anything about how the drive behaves has to pass on both.
  Both `scripts/test.sh` and plain `swift test` select only the offline suite.
- `scripts/test-live.sh` selects `Tests/ATDriveIntegrationTests` and runs the live checks once,
  serially. Use `scripts/test-live.sh list` to compile and list them without running them. See
  README.md for the PDS account and Secret Service settings. Use dedicated test accounts.
- `scripts/build.sh`: release binary at `build/atdrive`. The Swift runtime is static on Linux.
- `scripts/build-static.sh`: fully static Linux binaries (musl, Swift's Static Linux SDK, x86_64
  and aarch64) packed into `dist/`, as released. Needs a Swift 6.4.x toolchain listed in the script
  (the SDK must match it exactly); installs the SDK.
  Linux-only code must build against musl as well as glibc (`#if canImport(Musl)`).
- Releases: a `v<version>` tag runs `.github/workflows/release.yml` and
  `.tangled/workflows/release-*.yml` (the Linux files, and the web client's from
  `scripts/build-web-release.sh`; `scripts/publish-tangled.sh` attaches them to the Tangled tag); `scripts/release-mac.sh` (on the maintainer's Mac) builds the Mac
  files to upload by hand. The repo is pushed to GitHub and Tangled: keep the release logic in
  `scripts/` and the workflows thin. See "Releasing" in the README.
- `flake.nix` (Linux): `nix develop` for a shell with Swift 6.4 from nixpkgs; `nix build .#atdrive`.
  When `Package.resolved` changes, update `swiftpmDeps`' hash in `flake.nix` (build, and copy the
  hash Nix prints). nixpkgs' Swift can't do the static musl build (its compiler adds Nix's glibc
  headers), and needs `SWT_SWIFT_ERROR_BACKTRACING_ENABLED=0` (set in the dev shell) or tests that
  throw crash. Scripts start with `#!/usr/bin/env bash`: NixOS (Tangled's CI) has no `/bin/bash`.
- The scripts that build (`build.sh`, `test.sh`, `build-app.sh`) clean the build first if the
  project has moved or been copied since its last build (`scripts/lib/build-path.sh`): SwiftPM's
  caches record the folder, and a moved one fails with "missing required module 'SwiftShims'".
- `scripts/format.sh`: formatting (config in `.swift-format`).
- `scripts/lexicons.sh`: `lint`, `breaking`, `check` and `publish` `lexicons/` as schema records
  (with goat, installed with Go; `docs/LEXICONS.md`). `lexicons.yml` publishes on merges to `main`
  once it has an app password; `atdrive dev lexicons publish` (OAuth) did it the first time.
- `scripts/test-web.sh`: the web client's checks, as CI runs them (`--e2e` also runs it end to
  end against the reference PDS in Chrome). In `web/`: `npm run dev`, `npm test`, `npm run
  format` (elm-format). No package.elm-lang.org in the sandbox? `python3 web/scripts/elm-offline.py`
  fills Elm's package cache from GitHub; don't hunt for another way.
- `scripts/deploy-web.sh`: the web client on Cloudflare (`web/wrangler.toml`, docs/CLOUDFLARE.md):
  my.atdrive.app on each release, and a Preview of each pull request (`web-preview.yml`; comment
  `/preview` on one stacked on another). The Worker writes `client-metadata.json` for the host
  it's asked on, so sign-in works on every Preview's URL. `scripts/deploy-site.sh`: the product
  page at atdrive.app (`site/`, static files with no build; `site-deploy.yml`, on each push to
  `main` that changes it).
- CI (`.github/workflows/`) runs on pull requests and `main`, not on branches without one:
  `ci.yml` (Swift, Linux and macOS) skips pull requests that change only what it doesn't read
  (`paths-ignore`), and `web-ci.yml` (`scripts/test-web.sh`) runs for what the web client is built
  from (`paths`). If either starts reading a new folder, update its list.
- `scripts/build-app.sh` / `scripts/run-app.sh` (macOS): build `build/ATDrive.app` (and install
  and launch it). Signing needs an Apple Development certificate; `ALLOW_ADHOC=1` builds
  without one (it can't add the drive to Finder).

## Layout

- `Sources/ATDriveCore`: everything except the CLI, so the macOS/iOS File Provider extension and
  the Linux synced folder can reuse it.
  - `XRPC.swift`, `Session.swift`: HTTP API client; `SessionManager` signs requests (DPoP),
    tracks DPoP nonces and refreshes tokens. A client made with `SpaceCredentials` reads another
    account's space instead (`SpaceCredentials.swift`: delegation token, credential, request
    signatures and commit MACs; the primitives are in `Crypto/SpaceAuth.swift`).
  - `OAuth.swift`, `DPoP.swift`, `LoopbackServer.swift`: atproto OAuth sign-in (PAR + PKCE +
    DPoP, loopback client ID, browser redirect caught on 127.0.0.1). The only way to sign in:
    atproto spaces refuse app passwords.
  - `Identity.swift`: handle → DID → PDS. Never hardcode a PDS or account.
  - Kept on this machine: secrets (the session, the device's key) in `SecretStorage.swift` (the
    login Keychain for `atdrive` on a Mac; the App Group container for the Mac app and the
    `atdrive` inside it; on Linux the Secret Service through `secret-tool`, in `SecretService.swift`,
    or files in `$XDG_STATE_HOME/atdrive` where there's none), read through `SessionStore.swift`. Several processes share a
    session (app, extension, CLI): make every `SessionManager` for a saved session with
    `store:`, so refreshing holds the store's lock and takes tokens another process refreshed to
    (a refresh token works once); and settings in `config.toml` (`Config.swift`, with
    the TOML subset in `TOML.swift`), shared by the CLI and the Mac app (on a Mac both use
    `~/.config/atdrive`: the CLI doesn't follow `XDG_CONFIG_HOME` there, as the app can't). **Never put a secret in
    `config.toml` or `~/.config`**: people keep that in version control. The drive's own settings
    are a record in the drive (`DriveSettings`), not local config.
  - `Spaces.swift`: **every** `com.atproto.space.*` call. The API changed weekly in the alpha,
    so keep it contained here. Space addresses: ATDrive stores and seals with `at://<did>/space/<type>/<key>`
    (`spaceURI`; changing it would break encrypted drives, see docs/FORMAT.md), and the PDS takes
    `at:space/<did>/<type>/<key>`: calls send `XRPCClient.wire(space)` and read spaces back with
    `local`. `FakePDS` refuses the old form in parameters, as the PDS does.
  - `Records.swift`, `Lexicon.swift`: the `app.atdrive.*` record model (matches `lexicons/`).
  - `RepoArchive.swift`: a whole repo as `getRepo` sends it (a STAR archive), read and written;
    `DagCBOR.swift`: the DAG-CBOR it holds, to and from records' JSON form, and record CIDs.
  - `DriveTree.swift`: in-memory tree and path lookup. `Drive.swift`: upload, download, move, delete.
    One `Drive` is one space; a drive made of several spaces (shared folders) is several of them.
  - `Mounts.swift`: `JoinedDrive` / `JoinedSnapshot`, the home drive with the spaces mounted in
    it, as one tree. Node IDs are the home record key, or `<mount>/<rkey>` (`NodeID`). Sync, the
    CLI's file commands and the Mac extension all use it. A mount that can't be read is held,
    never taken for empty.
  - Sharing: `Sharing.swift` (share, unshare, ending sharing when encryption switches),
    `Links.swift` (links, opening them), `People.swift` (members, the account's sharing key),
    `ShareKeys.swift` (member and link records), `Verification.swift` (verification codes).
    `Reset.swift`: `atdrive dev reset`.
  - History: `History.swift` (restoring, purging, pruning), `DriveHistory.swift` (versions,
    the trash, listings), per space. `JoinedHistory.swift`: the same across the joined drive
    (the spaces this account writes), under joined IDs and paths, for the Mac app.
  - `SpaceData.swift`: Spaces (#28): every space the account is in, of any app, read-only
    (`SpaceData` reads it, `SpaceTree` lays it out as files, by app, space and record type).
    `SpacesFolder` (in `Mounts.swift`) puts it in the joined drive as a read-only folder
    (`#spaces/…` node IDs), so the CLI, sync and the Mac show it like any folder. Off unless
    `spaces.enabled`; `spaces.include`/`exclude` in config.toml say which spaces. The web
    client's is `web/src/elm/Drive/Spaces.elm` (same layout and IDs): change the two together.
  - `StoredRecords.swift`: the **only** place records become stored values and back. A record is
    plain or sealed and says which; `Drive.mode` (from the settings record) picks the form for
    writes. `DriveKeys.swift`: opening a drive, keys, devices. `Encryption.swift`: turning
    encryption on and off, and converting what's there. `Crypto/`: the primitives. The formats
    are specified in `docs/FORMAT.md` (for other clients, e.g. a web app): change them together,
    with the vectors in `CryptoVectorTests`.
  - `ConflictRules.swift`: what happens when something changed in two places (edits, moves,
    deletes, deleted folders). **Both** `SyncPlan` and the Mac extension decide with it, so the
    platforms agree; change the rules there, not in either caller. `ConflictName.swift`: copy names.
  - `Ignore.swift`: `.atdriveignore` / `.gitignore` / `ignore.patterns` (#71), with git's meaning
    exactly: `IgnorePattern` is a port of git's wildmatch and line rules, `IgnoreRules` combines
    the files as git does. Sync applies one set of rules (read from the folder at the start of a
    pass) to the folder, the drive and the saved state alike, so what's ignored is left alone on
    both sides. `put -r` and the Mac extension (new items only, `excludedFromSync`) use it too.
    The clutter list (`.DS_Store`, swap files) is `IgnoreSettings.defaultPatterns`, explicit in
    config; `SyncIgnore` (in `Sync/LocalFiles.swift`) is only what ATDrive uses itself (`.atdrive`,
    `*.atdrive-partial`). `IgnoredFiles.swift`: what's ignored, for `atdrive dev list-ignored` / `delete-ignored`, which
    move local files to this computer's trash (`SystemTrash.swift`: the freedesktop.org spec on Linux).
  - `Sync/`: two-way folder sync (`atdrive sync`, the Linux "drive folder"). `SyncPlan` is the pure
    three-way merge (last agreed state vs. folder vs. drive, keyed by node ID); `FolderSync` /
    `SyncRun` apply it with POSIX calls; `FolderWatcher` is inotify. `CloudFolders` keeps it out
    of folders other sync apps keep on a Mac (ATDrive's own Finder folder would loop). On a Mac
    with the app, `sync.folder` is instead a link to the Finder folder (`FinderLink`, kept by the
    app; a folder `atdrive sync` kept there is synced once more and moved to the Trash). See
    PLAN.md, "Folder sync".
- `Sources/atdrive`: the CLI (swift-argument-parser). Commands are thin; logic belongs in the core.
- `Sources/Mac` (targets added in Package.swift only `#if os(macOS)`, Swift 5 language mode):
  - `FileProvider/`: `NSFileProviderReplicatedExtension`. `DriveIndex` caches trees by repo
    revision, and the revision is the sync anchor; enumerators diff snapshots. It's a dynamic
    library: an extension executable must have no `main` (the extension runtime calls `main` if
    present, so a main that starts the extension recurses until it crashes), and SwiftPM always
    gives executables one. `build-app.sh` links a code-free executable with `-e _NSExtensionMain`
    that loads the library, as Xcode does.
  - `App/`: SwiftUI `MenuBarExtra`. Signs in, adds the File Provider domain, polls with
    `signalEnumerator`, and keeps `~/atdrive` (`sync.folder`) a link to the Finder folder
    (`AppModel.keepFolderLinked`; the sandbox lets it into `~/atdrive`, and anywhere else once
    chosen in Settings: `FolderAccess`, a security-scoped bookmark).
  - `Support/`: shared by both. App Group container (the ID comes from Info.plist
    `ATDriveAppGroup`, filled in at build time) and the domain. `FinderRequests.swift`: how
    Finder's actions (sharing, Restore Previous Version…) reach the app (the extension can't show
    windows): a request in the App Group container plus a Darwin notification. The app's sharing
    windows and `atdrive://` handling are in `App/Sharing.swift`; the Trash and versions windows
    in `App/History.swift`.
- `Resources/{App,FileProvider,CLI}`: Info.plists and entitlements templates (`__BUNDLE_ID__`,
  `__APP_GROUP__`, `__VERSION__`). The version lives only in `Sources/ATDriveCore/Version.swift`
  (`scripts/version.sh` prints it). `build-app.sh` puts the CLI in the app at `Contents/Helpers/atdrive`, signed
  with the App Group, so it shares the app's session and device (`SecretStorage.standard`);
  `App/CommandLineTool.swift` shows how to put it on the PATH.
- `Tests/ATDriveCoreTests`: Swift Testing. `FakePDS` is an in-memory transport for drive-logic
  tests: several accounts (`addAccount`, `as(did)`), spaces with policies and members,
  credentials, MACs, DID documents and public repos.
- `lexicons/`: schemas for our NSIDs. Update them together with `Records.swift` (the web client
  generates its Elm decoders from them). They're published (`docs/LEXICONS.md`): change them only
  in ways old readers accept (new optional fields, new types); `scripts/lexicons.sh breaking` checks.
- `web/`: the web client (see `web/README.md`). **Elm decides, TypeScript does effects:** the
  logic is Elm (`src/elm/`: a `Platform.worker` in a Web Worker, and the page), the browser's APIs
  are narrow TypeScript services (`src/ts/services/`) that return results and never decide. Elm
  calls them as `elm-concurrent-task` tasks generated from `web/services/*.json` (`npm run gen`,
  into the ignored `web/generated/`, with the `Handlers` type the services must satisfy). Keys
  stay in the crypto service as non-extractable CryptoKeys. A format change lands in both
  clients: `Tests/vectors/crypto_vectors.py --json` writes the vectors both test against.
  Hosting (#105, `docs/SELF-HOSTING.md`): the build is a release (`web/vite/hosting.ts` writes
  `release.json`, every file's SHA-256, and must stay reproducible: no clock, no absolute paths);
  the service worker serves the installed release until the person accepts an update
  (`src/ts/release/`). Keep `sw.js` free of anything per release (version, file list), so it
  changes only when its code does. The CSP (`src/ts/csp.ts`) allows no other origin, no inline
  script, no eval: a new need goes there, with why.

## Conventions

- Swift 6 language mode (strict concurrency). Prefer value types, `async`/`await` and actors.
  No Combine.
- Code shared with Linux must avoid Apple-only frameworks. Use `#if canImport(FoundationNetworking)`
  for networking types. Anything AppKit/FileProvider goes in separate, platform-gated targets.
- Git: every change goes on its own branch and lands through a pull request whose description
  says what changed and why. Merge with a merge commit (not squash or fast-forward), so each
  feature stays one chunk in `main`'s history. Open the PR and leave merging to the repo owner
  unless asked to merge.
- Reference implementation for the spaces protocol: `bluesky-social/atproto`, `main` (the
  public beta; lexicons in `lexicons/com/atproto/space/`, the PDS in `packages/pds`, the
  primitives in `packages/space`). `FakePDS` follows it; PLAN.md's "Protocol notes" says where
  it was last checked.
