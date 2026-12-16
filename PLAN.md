# ATDrive plan

A Dropbox/Google Drive–style drive backed by **atproto spaces**. **Swift only**: one SwiftPM
package with one core module that every target builds on.

## Why Swift

| Platform | How a "cloud drive" plugs into the OS | Implication |
|---|---|---|
| iOS | A File Provider extension. **It's the only option** | Swift |
| macOS | File Provider (Dropbox, Google Drive and OneDrive all use it). FUSE needs a third-party install | Swift |
| Linux | **No File Provider–like API exists.** The standard approach is a FUSE mount (e.g. `rclone mount`) or a synced folder | Swift on Linux works for the CLI. FUSE needs a small libfuse wrapper |

Rust only reaches iOS and macOS through a Swift layer, which means two languages. Swift covers
all three platforms and is memory-safe by default (Swift 6 adds data-race checking).

The one exception is the web client (`web/`, see *Web client*): Elm for its logic and UI, and
TypeScript for what only the browser's APIs can do. It shares the format (`docs/FORMAT.md`), the
lexicons and the test vectors with the Swift code, not code.

## Status

- [x] **Phase 1, CLI (macOS + Linux):** `login`, `logout`, `whoami`, `ls`, `tree`, `put`, `get`,
  `cat`, `mkdir`, `mv`, `rm`.
  - Unit tests pass on Linux and macOS (CI).
  - Used against the live alpha PDS: OAuth sign-in, `ls`, `cat`, `put`.
  - Remote machines sign in by pasting the browser's redirect address. The flow has been tested
    up to the browser approval; a full remote sign-in is still to be tried.
- [x] **Phase 2, macOS File Provider:** a menu-bar host app plus an
  `NSFileProviderReplicatedExtension`, assembled by `scripts/build-app.sh` without an .xcodeproj.
  - **Verified on a real Mac against the alpha PDS:**
    - OAuth sign-in from the menu bar, and enabling the drive in Finder (the first-run prompt).
    - Uploading by drag-and-drop.
    - Re-downloading after "Remove Download".
    - A file `put` from the CLI appearing in Finder.
    - Apple Development signing works; no provisioning profile needed.
  - **How it works:** the sync anchor is the repo revision (`getLatestCommit`), and changes are
    found by diffing tree snapshots held in memory. Changes made here are settled against the
    drive with `ConflictRules` (shared with `atdrive sync`; see "Conflict rules" below), using the
    base version macOS passes with each change. `Item`'s metadata version records the folder and
    name for that. `DriveIndex` remembers what this Mac has seen of the drive, for deleted
    folders, and re-reports items a delete kept so macOS puts them back.
  - **Not yet exercised:** rename, move and delete from Finder; conflicted copies; large files.
    Of the conflict rules, on a real Mac: deletes that keep an edit (do kept items come back in
    Finder?), the drive's move winning (does Finder move the item back?), and a name clash
    renaming the new item.
  - **Next:**
    - Persist snapshots across extension restarts.
    - Push instead of polling.
    - Upload/download progress in Finder.
    - Show "click Enable in Finder" in the menu until the drive is enabled.
- [x] **Phase 3, Linux: a synced folder,** `atdrive sync [~/atdrive]` (plus `--install` for a
  systemd user service). Chosen over a FUSE mount because it works on any server (no root,
  `/dev/fuse` or libfuse), keeps working offline, and every program sees ordinary files.
  - **Tested** with unit tests against `FakePDS` and real folders: first-sync merges, edits,
    moves and deletes in both directions, conflicts, interrupted passes, and the inotify watcher.
  - **Not yet exercised:** against the live alpha PDS, and under systemd on a real server.
  - **How it works:** see *Folder sync* below.
  - **Later:** a FUSE mount, for drives too big to keep a full copy of (files fetched on demand).
- [ ] **Phase 4, iOS:** the same extension code with an iOS host app.
- [x] **Storage v2** (see *Storage v2* below): incremental sync; 30 days of history (edits,
  renames, moves, deletes) that also stops races from losing edits; optional encryption (off by
  default, switchable at any time); and transferring only changed chunks.
  - **Tested** with unit tests against `FakePDS` on Linux, also with a 512 KiB stack (what Apple
    platforms give threads other than the main one). macOS CI builds the app.
  - **Not yet exercised:** any of it against the live alpha PDS, and the Mac app's new screens on a
    real Mac.
  - **Follow-ups:**
    - **Live PDS:** run `LiveTests` and `LiveChangeFeedTests` (they need `ATDRIVE_LIVE_STATE`, a
      folder `atdrive login` saved a session to; spaces refuse app passwords).
      Unverified there: `listRepoOps`, `listRecords` across collections, `createRecord`,
      `applyWrites` results, and the OAuth scope with the new collections.
    - **Mac:**
      - Try sign-in, the recovery key window and approval on a real Mac.
      - Approve and remove devices from the app (the CLI does it today).
      - Records the extension can't read (#12): kept in Finder as they were last read
        (`DriveIndex.held`, saved in the App Group container), deletes and downloads of them
        wait, and a folder deleted in Finder stays on the drive while one is inside it. A
        commit mismatch is logged. Compiled by CI, not yet tried on a real Mac. One gap: an item
        that became unreadable while the extension wasn't running, and was never read by it
        since it started, has no last state, so a full listing leaves it out.
    - **Mac:** turning encryption on and off from the app (the CLI does it today), and a way
      out of "the drive's settings can't be believed" other than the CLI.
    - **Encryption:** see *Step 3, open problems*, and `docs/SECURITY.md` for the review. A
      removed device keeps its session until it's signed out on the PDS, and `.atdrive/drive.json`
      holds decrypted metadata.
- [x] **Phase 5, sharing** (see *Sharing* below): share a file or folder with specific people, or
  with anyone who has its link, read-only, from Finder and the CLI, on encrypted and unencrypted
  drives alike. Tracked in #26; built in #42.
  - **Tested** with unit tests against `FakePDS`, which now hosts several accounts and checks
    credentials, request signatures and MACs as the protocol has them. The spaces crypto is
    checked against the reference's vectors. macOS CI builds the app.
  - **Not yet exercised:** against the live alpha PDS (two accounts: `ATDRIVE_LIVE_STATE` and
    `_B`), and the Finder actions, badges, windows and `atdrive://` links on a real Mac.
  - **Done since:** the lexicons are published (docs/LEXICONS.md) and
    `OAuthLogin.lexiconsPublished` is set, which narrows the scope to ATDrive's spaces.
- [x] **Spaces** (#28, see *Spaces* below): everything in the spaces you're in, not just
  ATDrive's files, as a read-only folder at the top of the drive: in Finder, a synced folder and
  the CLI. Off unless `spaces.enabled` is on in config.toml.
  - **Tested** with unit tests against `FakePDS` (`listWriters`, `repoRev` in `listSpaces`,
    `resolveLexicon` and `AppNotAuthorized` added). macOS CI builds the app.
  - **Not yet exercised:** against the live alpha PDS (#17's probes for it: is a member-only
    space listed, what does a Bulletin space look like, the scope string, `allowedApps`;
    whether the PDS answers `resolveLexicon`), and the folder on a real Mac: the "can't be read"
    badge and Spotlight's handling of it included.
  - **On the web** (#125, see *Web client → The Spaces folder*): a switch in the account panel.
  - **Later:** spaces shared with you found without their address (#56); public repo data as a
    view of its own, with record type filters (#57).
- [x] **Ignore files** (#71, see *Folder sync* below): `.atdriveignore` files, `.gitignore` files
  and `ignore.patterns` in config.toml, exactly as git reads them, in `atdrive sync`, `atdrive put
  -r` (`--include-ignored`) and the Mac app (new items stay on that Mac). The clutter list is
  `ignore.patterns`' default, not built in. `atdrive dev list-ignored` / `delete-ignored` show and clean up both sides.
  - **Tested** with unit tests: the matcher against git's `t3070-wildmatch` cases, the combining
    rules, and sync scenarios. macOS CI builds the app.
  - **Not yet exercised:** the Mac part on a real Mac (`excludedFromSync` in `createItem`).
- [ ] **Web client** (see *Web client* below): browse, search, preview and download your drive in
  a browser, offline included, encrypted drives included; and open public links without ATDrive.
  Milestone *Web interface*, #98 to #106.
- [ ] **Later:**
  - Shared folders others can edit (#25).
  - `x-callback-url` actions, for Shortcuts and other apps (#31).

## Folder sync

`FolderSync` (in `Sources/ATDriveCore/Sync/`) runs in passes: on a local change (inotify), and
every 30 seconds to check the drive (`getLatestCommit`; the tree is listed only when the revision
moved).

- **Three-way merge, by node ID.** `.atdrive/state.json` in the folder records what the last pass
  left in agreement: each node's parent, name, hash, and the local file's `lstat`. Each side is
  compared with it, so "deleted here" and "new on the drive" can be told apart. Local items keep
  their node ID by path, then by inode (renames and moves, including whole folders), then by hash
  (copied and deleted, e.g. across disks). Files are read only when their `lstat` changed.
- **Rules** (`SyncPlan`): the per-item decisions come from `ConflictRules`, shared with the Mac
  app (see "Conflict rules" below). Across items, it keeps folders that something kept is in, and
  gives each name in a folder to one item. A first sync is just this, starting from an empty
  state.
- **Applying** (`SyncRun`): local moves go through `.atdrive/staging` (with a journal, so a killed
  pass is recovered), so swaps and moves into new folders work. Then the drive is updated, then
  files are downloaded to `.atdrive/downloads` and renamed into place. Nothing local is
  overwritten or deleted if its `lstat` changed since the folder was listed; it's left for the next
  pass. Only items that got all the way through are saved as agreed, so an interrupted pass picks
  up where it left off (and an interrupted conflict doesn't make two copies).
- **Ignore files** (#71, `Ignore.swift`): `.atdriveignore`, `.gitignore` (unless
  `ignore.respect_gitignore` is off) and `ignore.patterns`, with git's meaning. The rules are read from
  the folder at the start of each pass and applied to all three views (the folder, the drive and
  the saved state), so whatever they ignore is invisible to the merge: left alone on both sides,
  and dropped from the state. Un-ignored, it's new on both sides and paired up by path and
  contents. A folder deleted on the drive that still holds ignored files here stays here (and
  stays in the state, so putting something new in it brings it back on the drive).
- **Guards:** it stops if the folder or `.atdrive` disappears, refuses a folder synced with
  another account, and takes a lock so only one sync runs per folder. On a Mac it refuses a
  folder another sync app keeps (`CloudFolders`: `~/Library/CloudStorage`, iCloud Drive), above
  all ATDrive's own Finder folder, where Finder would upload `.atdrive` and loop; the extension
  keeps `SyncIgnore`'s names on the Mac too, in case one gets in.
- **On a Mac with the app** there's no second copy: `sync.folder` (`~/atdrive`) is a link to the
  Finder folder, which the app keeps (`FinderLink`; mended when the Finder folder's name changes,
  removed at sign-out). It replaces only its own links. A folder `atdrive sync` kept there is
  synced once more (`FinderLink.retire`; not while another sync holds its lock) and moved to the
  Trash, with what only it had (ignored, unsyncable) listed. `atdrive sync` there (`FinderMode`):
  the `atdrive` inside the app makes or mends the link (any `sync.folder`, which the sandboxed app
  can't reach) and exits; any other `atdrive` refuses while an ATDrive Finder folder exists. Files changed in the last
  couple of seconds wait (they may still be being written).

## Conflict rules

`ConflictRules` (`Sources/ATDriveCore/ConflictRules.swift`) is the one place that decides what
happens when something changed in two places. The README's "Conflicts" section says it for users.

| | `atdrive sync` (`SyncPlan`) | Mac app (File Provider extension) |
|---|---|---|
| Base version | `.atdrive/state.json` | The `NSFileProviderItemVersion` macOS passes with each change: content version = SHA-256; metadata version records the folder and name |
| Edited on both sides | `contents` | `modifyItem` |
| Moved on both sides | `location` | `modifyItem` |
| Deleted here, edited there | `deleteStands` | `deleteItem` (the kept file is re-reported so macOS puts it back) |
| Edited here, deleted there | `deleteStands` | `modifyItem` writes it back under its own ID |
| Folder deleted, changed inside | Folders kept if needed by what's kept | `keptWhenDeleting`, against what this Mac has seen (`DriveIndex`) |
| Something added to a folder deleted there | The folder is kept | `folderID` puts the folder back |
| Name clash | Newcomer renamed; identical ones paired | `createItem` / `modifyItem` rename the newcomer, or pair identical items macOS doesn't already have |

`ConflictRulesAgreeWithSyncTests` runs a deleted-folder case through `atdrive sync` and checks it
keeps exactly what `keptWhenDeleting` keeps.

## Data model

- **One drive = one space:** `at://<did>/space/app.atdrive.drive/default`, under the
  `personalspace` policy. It's created on the first write.
- **One record per file or folder:** `app.atdrive.node`. The rkey is a TID and is
  permanent. Fields:
  - `parent`: rkey, absent for the top level
  - `name`, `kind`, `createdAt`
  - files only: `size`, `sha256`, `modifiedAt`, `chunks: [blob]`
- **File contents:** 4 MiB chunks, uploaded with `com.atproto.repo.uploadBlob` and read back with
  `com.atproto.space.getBlob`. Every chunk is verified against its CID, and the whole file
  against its SHA-256.
- **Damaged trees:** a node whose parent was deleted, and a cycle created by concurrent moves,
  are both shown at the top level, so nothing is ever hidden.

## Storage v2

Goals:
- Fetch only what changed, and upload only what changed.
- Keep 30 days of history: edits, renames, moves and deletes. The trash is part of it.
- Never lose an edit to two devices writing at once.
- Let people keep file contents and names unreadable to whoever runs the PDS, if they want that
  and are willing to look after keys. Encryption is optional, off by default, and can be turned
  on or off at any time (see *Encryption is optional*).

There are no users yet, so none of this is backward compatible. The format changes in place, and
existing test drives are wiped, not migrated. Built in four steps, in this order. Steps 2 and 3
end with what was decided while building them ("As built").

### What shapes the design

Checked against the reference branch at `704b9e2` (2026-11-05):

- **A blob lives only while a record references it.** The PDS can't see links inside blobs, so
  blobs that point to other blobs (how IPFS stores big files) would be garbage-collected. Every
  link to a blob has to be in a record, and records are capped at 1 MiB.
- **No compare-and-swap.** `putRecord` and `applyWrites` take no expected version, so the last
  write wins.
  - **So no Dolt- or git-style tree with one root.** That design works only because moving the
    head is a compare-and-swap. Without one, two devices that each build a new root from the same
    old one silently overwrite each other.
  - Every edit would also rewrite each folder above it, up to the root, so edits in unrelated
    folders would compete for the same records.
  - One record per file stays: edits to different files never touch the same record. Anything
    several devices write gets one record per writer.
- **What there is instead:**
  - Create-if-absent: `createRecord` and `applyWrites#create` fail with `RecordAlreadyExists`.
  - Updates and deletes of a missing record fail with `RecordNotFound`.
  - `applyWrites` is one transaction of up to 200 writes.
- **There's a change feed:** `com.atproto.space.listRepoOps(since:)` returns every write after a
  revision, with the record values. It isn't history: the server may compact it.
- **`listRecords` lists a whole collection.** It can't start at a key or prefix: only a cursor
  and `reverse`.
- **A space's commit is a set hash** (LtHash over the repo's records), not a Merkle tree. There's
  no server-side tree to reuse; the change feed finds what changed.
- **Blobs are content-addressed** (CID = SHA-256 of the bytes), so identical chunks are stored once.
- **Self-hosted PDSes default to a 5 MB blob limit,** so chunks stay at most 4 MiB.

**Not doing:**
- **A DHT:** handle → DID → PDS already says where everything is.
- **Erasure coding:** one PDS is one point of failure, and shards on it protect nothing.
- **A root that every write goes through:** see compare-and-swap above. Version records (step 2)
  give the useful parts: the drive as of any time, and cheap comparisons.
- **Per-device logs (Hypercore):** the change feed plus `ConflictRules` already cover it.

### Step 1: incremental sync

- **Sync must never mistake "can't see it" for "deleted".** Today two things look like deletions
  to `SyncPlan`, so it would delete local copies:
  - A record this device can't read: `Drive.tree()` drops it. After step 3, that includes a record
    sealed with a key this device doesn't have yet.
  - A drive that's gone, say because the alpha PDS was wiped: on `SpaceNotFound`, `tree()` returns
    an empty drive. The local folder may then be the only copy left.
- **The fix:**
  - `tree()` returns unreadable records as unknown. Sync and the Mac extension leave those IDs
    alone and say why.
  - A missing drive that this device has synced before stops sync, as a missing folder does.
- **Applying changes:**
  - `Spaces.swift` gets `listRepoOps`. `Drive.changes(since:)` turns ops into upserts and deletes,
    and `DriveTree` applies them.
  - `FolderSync` and `DriveIndex` keep the tree and its revision, and apply changes instead of
    listing everything. A poll becomes one request, which returns nothing when nothing changed. It
    replaces `getLatestCommit`.
- **Gaps:**
  - Each op's `prev` must equal the CID we hold for that record (none for a create). A mismatch, an
    error, or no saved revision means a full listing. Where the host has `getRepo` that's one
    request, the records exactly at a commit, so there's nothing to catch up on; otherwise it's
    `listRecords` page by page, then the change feed from the commit it started at.
  - After the last page, check our copy against the commit. Its `data` is an LtHash over every
    record in the repo (`RepoSetHash` in `LtHash.swift`, on `BLAKE3.swift`). A mismatch means a
    full listing.
  - The check covers every collection, including ones this client doesn't understand. Those are
    tracked by CID without being decoded, so they can't make the check fail forever.
- Persisting the tree also covers the Mac's "persist snapshots across extension restarts".

### Step 2: history

Thirty days of every change: edits, renames, moves and deletes.

- **One version record per change.**
  - Every write to a file or folder also writes an `app.atdrive.version` record, in the
    same `applyWrites`. Its rkey is a new TID (when).
  - It holds the node's ID; the kind of change (created, edited, moved, deleted, restored); the
    device; and `prev`, the version the change was based on.
  - It also holds the node's state after the change: name and folder, and, for files, size, hash,
    modified time and chunks.
  - A rename or move doesn't copy the chunk list. It names the version that holds the contents, so
    it's tiny.
- **The node record stays the current state,** so listing the tree is still one collection. It
  also names its current version.
- **Versions keep old chunks alive:** the PDS deletes a blob only once no record references it.
- **Two devices changing the same file at once can't lose an edit.**
  - Today the second node update silently replaces the first (README, "Current limitations").
  - Version records have unique keys, so both survive even when one node update wins. Their shared
    `prev` shows the race.
  - Any client that sees a version the node's current version doesn't descend from applies
    `ConflictRules` to it, as for changes in two places today:
    - A lost edit comes back as a conflicted copy, or restores the file if the winner deleted it.
    - A lost move is dropped (the drive's move wins), but stays in history.
  - The conflicted copy's node ID is the lost version's ID, written with create-if-absent, so two
    clients that notice the same race make one copy.
- **The drive as of a time T** in the last 30 days: for each node, its newest version from before
  T. No version, or a delete, means it didn't exist then.
- **Trash** is the deletes of the last 30 days: nodes whose newest version is a delete.
  - Restoring one creates the node again under its own ID, from the version before the delete (a
    create, so it fails if the node is already back). It also writes a "restored" version.
  - It brings back the folders it was in, if they were deleted too.
- **Folders:** deleting a folder deletes, and versions, everything in it. That's one node delete
  and one version per item, deepest first, 100 items per `applyWrites`.
- **Finding a file's versions:** clients list the `version` collection once, then keep it current
  with the change feed, which includes record values.
- **Pruning:**
  - The retention (30 days) is in the drive's `app.atdrive.settings` record (rkey `self`),
    so every device agrees.
  - Versions older than that are deleted, except what's needed to know each node's state at the
    start of the window: its newest older version, and the version that one takes its contents
    from.
  - A node deleted before the window loses all of its versions.
  - Any device may prune during a sync pass. If another device already deleted a version, the
    batch fails with `RecordNotFound`; retry without it.
  - Deleting versions lets the PDS delete chunks nothing else uses. Storage grows with how much
    changes, not with how many versions are kept.
- **Purging** deletes a file or folder and all of its versions now, for things that mustn't stay
  around.
- **Later:**
  - **Thinning past 30 days** (one a day, then one a week), as Dropbox does. It only changes which
    versions pruning deletes.
  - **Snapshots:** `atdrive snapshot` writes records listing every node's current version, and
    pruning keeps whatever a snapshot lists. The drive as of that moment stays restorable past 30
    days, and costs only the chunks that change afterwards.
- **Caveat:** times come from the writing device's clock, which also decides which side of a race
  lost.
- **As built:**
  - **Node records name their contents version too** (`contentsFrom`), so a move doesn't have to
    look up the current version to find the chunks.
  - **What happens to a lost change** is `ConflictRules.lostChange`:
    - A lost edit becomes a conflicted copy (made once, under the lost version's ID).
    - If the winner only moved the file, the lost edit's contents go on the file instead.
    - If the winner deleted the file, the lost edit restores it.
    - A lost move or delete is dropped, but stays in history. A move can't bring back a deleted
      file: only edits and restores do.
  - **The drive as of a time** follows each node's line of changes. Changes that lost a race show
    in `history`, not in the past view. Only races within the retention period are settled.
  - **Items deleted with their folder** are those deleted within a second before it. They're
    hidden from the top level of the trash, and come back with the folder.
  - **Restoring a folder to a time** brings back what was in it then, and leaves what's been
    added since.
  - **Drives are created only on purpose** (`createsDrive`). Sync saves the drive's ID and when it
    last pruned in `state.json`.
  - **The OAuth scope** names the new collections, so sessions from before need a new sign-in.

### Step 3: encryption

How an encrypted drive works. Whether a drive is one is the next section, *Encryption is
optional*. Spaces' access control applies either way; encryption protects against the PDS
operator.

- **Records** (`node`, `version`, and `chunks` from step 4):
  - Only what the PDS needs stays readable: `chunks` (so blobs are kept) and a key ID.
  - Everything else, `parent` included, is `sealed`: AES-GCM under a key derived from the drive
    key. The space, collection and rkey are associated data, so the PDS can't swap records
    between files, or between drives.
  - There's no plaintext `sha256`: it would let the server confirm you hold a known file.
- **Chunks: keyed convergent encryption,** as in Tahoe-LAFS and borg:
  - A chunk's ID is HMAC(drive key, plaintext), and its key is derived from that ID. Each key
    encrypts exactly one plaintext, so AES-GCM can use a fixed nonce.
  - Chunk IDs, and step 4's chunker seed, always come from the keyring's **first** key. Replacing
    the keys (#46) makes a keyring of one new key and stores every file again under it, so the
    old keys name and open nothing.
  - Identical chunks encrypt to identical bytes, so they're stored once and step 4 can skip them.
    Without the drive key, the server can't test for known files.
  - Chunk IDs go in the sealed metadata. Sharing a folder later can hand over those, not the
    drive key.
- **The rest of the code doesn't change.** `NodeRecord` stays the in-memory type, and sealing is a
  layer between `Drive` and `Spaces`. `SyncPlan`, `ConflictRules` and the extension compare
  hashes after decryption.
- **What the server still sees:**
  - How many records there are.
  - Chunk counts and sizes (so roughly file sizes).
  - Creation times (TIDs), and when writes happen.
  - Which chunks are shared between files and versions.
  - A malicious PDS can drop or roll back records, but can't read or forge them.
- **Keys:**
  - **The drive key** is 32 random bytes, made when the drive is created. The keyring is every
    drive key so far, oldest first; the newest seals new records.
  - **Each device has its own key pair** (Curve25519), stored where its session is.
  - **One record per device** (`app.atdrive.device`) holds the keyring wrapped for that
    device's public key. One more (rkey `recovery`) wraps it for the recovery key. They're separate
    records because two devices editing one shared keyring record would overwrite each other.
  - **Wrapping uses HPKE in auth mode** (X25519, HKDF-SHA256, AES-256-GCM: all in WebCrypto, so
    a browser can be a device), bound to the space, so a device can tell which device wrapped its
    keyring.
    Anyone can wrap a keyring for a public key, the PDS included. A device accepts one only from
    itself or from a device it has confirmed, so the PDS can't get it to seal new records under a
    key the PDS knows.
  - **The recovery key** is 256 random bits, shown once when the drive is created as 14 groups of 4
    letters and digits (Crockford base32, with a checksum that catches typos). It's high-entropy,
    so it needs no password KDF (swift-crypto has no Argon2).
  - **Adding a device:** `atdrive login`, then one of:
    - `atdrive encryption unlock` with the recovery key.
    - Approve it from a device that has the key:
      - The new device posts its public key, and shows its **request code**: 20 digits from its
        own key and the drive's space, nothing else. The approving device shows the request code
        of the key it would wrap for, and the user approves only if the two match.
      - Only then does the approver wrap the keyring for the new device, and show its
        **approval code**: 20 digits from its key and the new device's, in that order. The new
        device shows the approval code for the key that wrapped what it got, and accepts it only
        once the user confirms the match. From then on it trusts that approver.
      - Two codes, each with a side the PDS can't choose, because both devices get the other's
        key from the PDS. Pairing code v2 was one code over both keys, shown on each side: a PDS
        could swap both keys, and then needed only two keys of its own whose codes collide (about
        2^27 tries for 16 digits, seconds). Now it needs a key matching a code it didn't choose:
        10^20 tries, while the user waits.
  - **Removing a device:**
    - Delete its record, and replace the drive's keys with a new one (#46): wrap it for the
      remaining devices and the recovery key, then seal every record and store every file again
      under it, history included (or delete the history first, `--drop-history`). The old keys
      are retired while that runs, then forgotten but for their IDs and fingerprints
      (`formerKeys`): a record sealed with one is refused (#14).
    - What the removed device already downloaded stays with it.
    - It still holds a session for the account, so it can still delete records, until it's signed
      out on the PDS's account page (no API lets one client revoke another's OAuth session).
      Remaining devices ignore keyrings it wraps.
  - Losing every device and the recovery key loses the data. Creating the drive says so, next to
    the recovery key.
  - **Creating a drive is interactive,** because it has to show the recovery key: `atdrive login`
    does it (and unlocks, or asks for approval, on a drive that exists), and so does the Mac app's
    first sign-in. The background `atdrive sync` service never creates a drive.
- **As built:**
  - **Only `create()` makes a drive,** from `atdrive login` or the Mac app's first sign-in. Writes
    never do, and `atdrive sync` and `put` on an account with no drive say to run `atdrive login`.
  - **The roster** (the approved devices) is one sealed membership per device, in its own device
    record (`member`: its ID, name and public key, sealed with the drive's *current* key for that
    record). When keys rotate, the keyring is wrapped only for devices whose membership opens,
    never for keys merely read from device records, which the PDS can change.
    - It was first built as a list in the settings record, where two approvals at once could
      overwrite each other (#13). One record per device fixes that: an approval writes only the
      new device's record.
    - Removing a device rotates the key and seals every remaining membership again, so the PDS
      can't bring a removed device back by restoring its old record.
    - A device approved at the very moment another is removed is left with the old keys, and has
      to be approved again. That fails safe.
  - **A device takes a keyring only if** it holds every key the device accepted before (devices
    keep fingerprints of past keys, so made-up or replayed keyrings are refused), and it was
    wrapped by the device itself, by its confirmed approver (its first keyring only), or by a
    device in the roster.
  - **The pairing codes** are SHA-256 over the new device's key (request), and over the approver's
    key and the new device's (approval), shown as 20 digits each (`PairingCode`).
  - **Device records aren't sealed,** since a waiting device has no key yet. The PDS sees device
    names.
  - **Removing a device asks for the recovery key,** since only it can wrap the new keyring for
    recovery. Pressing Enter instead makes a new recovery key and shows it.
  - **Each device's key** is kept beside the session (`SecretStorage`): the Keychain for the CLI on
    a Mac, `device.json` (mode 600) in `$XDG_STATE_HOME/atdrive` elsewhere, or the App Group
    container for the Mac app. Never in `~/.config`, which people keep in version control. The keyring itself is never stored; it's unwrapped from the device's
    record, and again whenever that record changes.
  - **Approving and removing devices** is CLI-only for now. The Mac app can create a drive, show
    the recovery key, unlock with it, and be approved.
  - **Open problems:**
    - A removed device keeps an account session until it's signed out on the PDS, and records it
      writes with old keys are read until the re-encryption finishes.
    - `.atdrive/drive.json` holds decrypted metadata next to the synced files.


### Encryption is optional

Decided after step 3 was built encrypted-only: encryption is off by default, for people who'd
rather trust whoever runs their PDS than risk losing keys, and can be turned on or off at any
time. The format is specified in `docs/FORMAT.md`.

- **Each record is plain or sealed, and says which** (a sealed one has a `sealed` field). Every
  client reads both. So a drive can be a mix while it's converted, a conversion can stop and
  resume, and nothing depends on one big atomic switch, which spaces couldn't give us anyway.
- **The drive's mode is how its settings record is stored:** plain, or sealed. A device reads it
  when it opens the drive (`Drive.open`) and again whenever that record changes, and writes in
  that form. A drive can't be written to before it's opened.
- **A plain drive** stores records' fields and files' bytes as they are. Chunks are named by
  their blob CIDs, and the chunker's seed is fixed. It has no keys, devices or recovery key, and
  a device needs no identity. History, the trash, the change feed, the LtHash check, FastCDC and
  skipping chunks already uploaded all work the same: `scripts/test.sh` runs the drive-logic
  suites on both.
- **Turning it off is one write.** The settings become plain and publish the drive's keys
  (`retiredKeys`); the device records go.
  - Everything sealed stays readable with the published keys, to every device and to the PDS,
    so nothing has to be rewritten and no device can be left holding records nobody can read.
  - The published keys are also the proof. A device that held the keys believes the drive
    stopped being encrypted only if the settings publish them: its own devices can, the PDS
    can't. Otherwise it refuses to write (`encryptionRemoved`), so the PDS can't get a device to
    start writing in the clear by swapping the settings record.
  - `convert` then rewrites records as plain ones, for clients that can't decrypt. Optional.
- **Turning it on is the expensive direction.** New keys, a recovery key, and the settings
  sealed with `converting` set, in one write. Then `convert` rewrites every record and stores
  every file again, encrypted, history included (versions keep their IDs), and clears
  `converting`.
  - The CLI says how much there is and asks first. It can be interrupted and resumed, on any
    device with the keys.
  - While `converting`, devices still read plain records. Once it's cleared they don't: on an
    encrypted drive, a record that isn't sealed with its keys could be the PDS's.
  - A device that hadn't noticed the switch may write plain records after that. They're held as
    unreadable, never taken for deletions, and `atdrive encryption on` offers to adopt them.
  - Settings carry a `generation`, and a device refuses sealed settings older than ones it has
    read, so the PDS can't replay the `converting` settings to get its own records read.
  - Other devices must be approved again: the keys are new.
- **A new device asks whether a plain drive is expected** (#35). Whether a drive is encrypted is
  how the PDS serves its settings, and a device that never held the keys has nothing to check
  that against: everything it can read comes from the PDS, and a second device or the recovery
  key, the only independent sources, are what a new device doesn't have yet. So the user, who
  knows, is asked the first time a device opens a plain drive (`atdrive login`, the Mac app's
  sign-in; `Drive.plainDriveCheck`), and the answer is kept with the device's identity
  (`confirmedPlain`). No stops before the device writes anything. Not asked: the device that
  created the drive plain, and one that saw its own devices turn encryption off. A plain drive
  that still has device or recovery records (which turning encryption off deletes) is pointed
  out, though a PDS that lies can hide those too. Accepted as a limit: a device that was offline
  while encryption was turned off and on again can be shown the old "off" settings, which are
  genuine and publish keys it knows.
- **Rollback** (#36): the PDS can serve an older copy of the drive, or of single records, and
  nothing it serves can prove it's the newest. A real fix is a signed head that every write
  advances, which needs a compare-and-swap on every write (see *What shapes the design*). What's
  built instead, each on devices that saw the newer state, never on a new one:
  - **The drive as a whole** (`DriveRolledBack`): revisions only go forward, so `Drive.update`
    refuses a drive served at an older revision than the snapshot it was given (a synced
    folder's `drive.json`, the Mac's index), and nothing is changed. Only until the PDS writes on
    top of the old copy: a newer revision then hides the rollback, and records that disappeared
    look like a compacted feed.
  - **The settings** carry a generation, refused if older than one the device has read.
  - **The keys:** a device refuses a keyring missing a key it accepted, device memberships are
    sealed with the current key, and once a rotation is converted, records sealed with the old
    keys are refused (`formerKeys`).
  - Accepted for the alpha. Devices vouching for each other (sealed checkpoints of the drive's
    set hash, compared between devices) would catch a PDS showing different devices different
    drives; a signed head would catch the rest, if spaces get compare-and-swap.
- **Chunks say which key named them** (`chunkKey`), so a conversion can tell a chunk encrypted
  under the current keyring from one left over from before, whatever record now points at it.
- **Long chunk lists** are rewritten into new `chunks` records numbered after the old ones
  (`continuationsFrom`), and the version and node switch to them in one write.
- **A race during conversion** (another device edits a file as its record is rewritten) shows
  up as a lost change and is settled like any other. Nothing is lost.

### What this means for sharing and the web

Checked against the sharing plan (#26, #27) and the web milestone while reworking the format:

- **One `Drive` is one space,** with its own mode, keyring, history and change feed. A drive
  made of several spaces (mounts, #19) is several of them; nothing in the core assumes the
  space is the account's own, or its only one.
- **Sealing and key wrapping are bound to the space,** so a record or a wrapped keyring can't be
  replayed from the home drive into a shared space or back, even if they ever share a key.
- **Device trust is kept per space,** not one per device.
- **Each space has its own mode,** so an encrypted drive can hold a plain share. Not the other
  way round: a plain drive's mount would hold the share's keyring readable (see *Sharing →
  Encrypted and plain shares*).
- **Memberships are one sealed record each.** Member records for shares (#22) should take the
  same shape: one record per member, sealed with the share's current key, re-sealed on rotation.
- **Turning a share's encryption off** publishes that share's keys, not the drive's.
- **Switching a drive's encryption, either way, ends its sharing.** Turning it off publishes the
  home keys, and with them what's sealed in the home drive: the keyrings of encrypted shares (in
  mounts) and the account's sharing key. Rather than handle each case, a switch stops all
  sharing first, and the user shares again afterwards (*Sharing → Encrypted and plain shares*).
- **A web client** needs no cryptography for a plain drive, which is the default, and only
  WebCrypto for an encrypted one. See `docs/FORMAT.md`, *A web client*.
- **Not done here:** node IDs as (space, rkey), mounts, credentials for other accounts' spaces.
  Those are #18 and #19.

### Step 4: transfer only changed chunks

- **Content-defined chunking (FastCDC):**
  - Boundaries follow the content, so an insert near the start changes one or two chunks instead of
    every chunk after it. A new version then costs only those chunks.
  - Min 256 KiB, average 1 MiB, max 4 MiB. The mean comes out at about 1.1 MiB, since nothing is
    cut before 256 KiB.
  - The chunker is seeded from the drive's first key, so chunk sizes don't fingerprint files and
    boundaries don't move when keys rotate.
- **Skip chunks the drive already has.** The tree lists every chunk's CID, and an encrypted chunk
  whose CID is already there isn't uploaded. Copying a file within the drive uploads nothing.
- **Download only missing chunks.**
  - Re-chunk the local copy of the previous version (the synced file, or what the Mac has on disk).
    Reuse chunks whose IDs match the file's sealed chunk IDs, and fetch the rest.
  - The local file is the cache.
- **Parallel transfers:** a few chunks at a time.
  - Chunks never change, and writing the node record is what makes the new contents current. An
    interrupted upload leaves the old version in place.
- **Bigger files:** smaller chunks mean more of them per record (about 6 GB per record at a
  1 MiB average, with chunk IDs). Past that, the chunk list continues in
  `app.atdrive.chunks` records, written in the same `applyWrites`.

### Lexicons

Add `version`, `settings`, `device` and `chunks` to `lexicons/`, to `drive.json`'s
`collections`, and to the narrow OAuth scope. The schemas describe the plain form; a sealed
record has only `chunks` and `sealed`.

### CLI

| Command | What it does |
|---|---|
| `history [path]` | Changes to a file, or to a folder and everything in it (the whole drive without a path): when, what, which device |
| `ls` / `tree` / `get` / `cat --at <when>` | The drive as it was. `<when>` is `2h` or `3d` (ago), `2026-11-08`, `2026-11-08T14:00`, or a version ID. Paths are looked up as of then, so something moved since is found under its old path |
| `restore <path> --at <when>` | Put a file or folder back as it was: contents, name and place. For a folder, everything in it too. It's recorded as new versions, so it can be undone |
| `restore <path>` | Something deleted: back from the trash, where it was. Anything else: undo its latest change |
| `trash` | What was deleted in the last 30 days |
| `trash empty [path…]` | Delete what's in the trash (or just these) now, with all history |
| `dev du` | Space used by current files and by history, and what they share |
| `encryption` / `encryption on` / `encryption off` | Whether the drive is encrypted; turn it on (and convert what's there) or off |
| `devices` | The devices that hold an encrypted drive's key |
| `devices approve [name]` / `devices rm <name>` | Add or remove one |
| `encryption rotate` | Replace the drive's keys and encrypt everything again with the new one |
| `encryption unlock` / `encryption rotate-recovery-key` | Set up this device with the recovery key / replace the recovery key |

Retention is applied once a day by `atdrive sync` and by the Mac app.

The time is a flag rather than part of the path (`path@when`), because file names can contain `@`
(`icon@2x.png`).

On the Mac, trash and history start in a menu-bar window. A Finder right-click action ("Restore
Previous Version…", a File Provider custom action) could open it there. Whether Finder can show
history itself is an open question.

### Tests

- **`FakePDS` gains:**
  - `listRepoOps`, with compaction, to test gaps.
  - Create-if-absent, and `RecordNotFound` in `applyWrites`.
  - Blob garbage collection: a blob disappears once nothing references it, so history that doesn't
    keep its chunks fails a test.
  - A way to wipe the space, for the missing-drive guard.
- **The guards:** a record this device can't read, and a drive that's gone, must not delete local
  files.
- **History replay:**
  - Run random edits, renames, moves, deletes and restores, snapshotting the tree as they go.
  - Check that the drive rebuilt for each snapshot's time matches the snapshot, before and after
    pruning.
- **Races:** two devices change the same file at once. Both versions must survive, and exactly one
  conflicted copy must appear, even when both devices notice the race.
- **Chunking** gets fixed test vectors, so every platform cuts the same boundaries.

### Open questions

- **Create-if-absent:** is it reliable under concurrent writes on the live PDS? Restores and
  conflicted copies rely on it.
- **Finder:** can it show history (File Provider has no obvious API for server-side versions)?

## Sharing

Share a file or folder with specific people, or with anyone who has its link. Read-only;
editing together comes later (#25). Works on encrypted and plain drives. Built in #42; not
backward compatible.

- Share from Finder (right-click) and from the CLI.
- What's shared with you shows up in your own drive: in Finder, and in `atdrive sync` folders.
- **Links open ATDrive directly** (`atdrive://`). Nothing hosted. (Since #100 they're the web
  client's pages, with `atdrive://` kept: see *Links*.)
- An encrypted share stays unreadable to whoever runs the PDS, even behind a public link.

### What shapes the design

Checked against the proposal and the reference branch on 2026-11-17:

- **Access is set per space, not per record,** so a shared folder is a space of its own.
- **The `memberspace` policy:** a member list (`putMembers`, `removeMembers`, `listMembers`),
  `publicRead`, and `allowedApps`. `updateSpace` replaces the policy; changing its type drops the
  member list (which is all `unshare` needs). These take `manage=update`; `deleteSpace` takes
  `manage=delete`.
- **Reading someone else's space** (0016, "Credential flow"):
  1. Your own PDS signs a delegation token (`getDelegationToken`). It takes a `read` grant for the
     space, under any authority (`authority=*`). Skipped for a public space.
  2. The owner's PDS trades it for a credential (`authorizeSpaceSync`), bound to a P-256 key made
     fresh for each credential. Credentials last about 10 minutes, and **nothing revokes one**
     on the reference PDS (beta, Dec 2026): a member removed, a link turned off or a space
     deleted still reads with a credential already issued until it expires (a deleted space's
     records are gone, so its owner's repo reads as missing). Getting a new one is refused. So a
     reader asks for a new one before taking in anything new (`SpaceCredentials.confirm`, in
     `JoinedDrive` and `SpaceData`): once per change, not per poll.
  3. Each read carries `Authorization: Atproto-Space-Credential <credential>` and
     `Atproto-Space-Audience` (the repo's DID), signed per RFC 9421 (`ecdsa-p256-sha256`, raw
     `r || s`, tag `atproto-space-credential`).
  4. **Commits come with a MAC:** the reader derives a fresh secret from the owner's
     `#atproto_kem` key (HPKE secret export, P-256) and checks an HMAC over
     `Atproto-Space-Commit`, so a host that isn't the owner's can't serve a commit that passes.
  - Non-members get `SpaceNotFound`; a deleted space answers `SpaceDeleted` (readers should then
    delete their copies, and ATDrive does).
- **Blobs belong to the account** and are linked to records per space; the reference PDS accepts
  a record in a new space referencing a blob already uploaded, and garbage-collects across all
  spaces. So sharing uploads nothing.
- **There's no "shared with me" list** in the protocol (#56): `listSpaces` leaves out spaces
  you're only a member of, and `putMembers` tells nobody. ATDrive delivers its own invites
  ("Pending shares", below); a link still works too.
- **`memberspace` has `publicWrite`:** the host tracks anyone's writes to the space (lists them in
  `listWriters`), except members whose write access is off. Anyone can always write their own
  repo in a space; tracking is what makes readers find it.
- **Spaces refuse app passwords** (since 2026-11-16): OAuth only.

### Shared folders are drives

- **A shared folder is a space of the drive's type,** `at://<owner>/space/app.atdrive.drive/<key>`,
  under `memberspace`, its key 128 random bits in base32 (a plain share's public link has only its
  address to protect it). It's a drive in every way: nodes, versions, chunks, and `settings`
  (with its mode, and its `name`, for those who open it).
- **A mount** (a node of kind `mount`) marks where a space appears in a drive. It holds the
  space's address and, for an encrypted space you own, its keyring (and its link key, if its
  link is on); for someone else's encrypted share opened by link, the link key. A plain drive
  refuses to write a keyring into one.
- **A shared file is the file.** Its space holds just that file, and its settings say `file`.
  The joined tree shows the mount as the file (kind `file`, still with its `mount`, under the
  mount's ID and name), not a folder holding it: for its owner, everyone it's shared with, sync
  and Finder alike. Its contents (reading, new versions) go to the file in the space; renaming,
  moving and deleting go to the mount.
- **`JoinedDrive`** joins the home drive and its mounts into one tree. A node's ID is its record
  key at home, `<mount>/<rkey>` in a mounted space: strings, as before, so sync state and the
  Mac's identifiers didn't change shape. Each space follows its own change feed; the Mac's sync
  anchor holds every space's revision.
- **A move between spaces** is a copy, then a delete (a new ID). Chunks are reused between
  spaces of the same mode, and transferred again otherwise.
- **A mount that can't be read is held:** it keeps its last contents, or, never read, shows as an
  unreadable record, so neither sync nor Finder takes what came from it for deleted. A share
  its owner deleted (or unshared) is the exception: it disappears, and its copies go.
- **Other people's shares are read-only:** Finder gives their items no write capabilities. In
  `atdrive sync` the drive's version always wins (`ReadOnlyFolders` in `SyncPlan`): edits,
  deletions, moves and renames made inside one are put back at the next sync, and something of
  yours moved in goes back where it was. What was edited or added in one is kept first, at the
  top of your drive: an edit as a conflicted copy, something new as it is. Nothing is uploaded
  to, or deleted from, the share.
- **Their names are their owners' (#68):** the joined tree shows someone else's share under the
  name its owner gives it (a shared file's name, or a shared folder's `settings.name`), numbered
  if something beside it has that name (`JoinedSnapshot.sharedNames`); the mount record's own
  name is used only until the share has been read. The mount is still yours: it can move
  anywhere in your drive, or be removed, but `JoinedDrive.move` refuses a new name
  (`notYoursToRename`), Finder doesn't offer renaming (and names it back if it happens anyway),
  and a synced folder puts the name back (`ReadOnlyFolders.named`), and a shared file's
  contents too. Renaming a share of yours renames it in its space as well, so everyone who has
  it sees the new name.
- **No nesting:** nothing inside a mount can be shared, and a mount can't go in another.

### Sharing a folder

`atdrive share <path>` (or `JoinedDrive.share`):
1. Create the space, in the share's mode, and **write the mount first**, as `name (sharing…)`,
   holding an encrypted share's keyring (sealed in the drive): nothing is ever lost if it's
   interrupted.
2. Copy the folder's contents (or the file) into it, keeping record keys, each with one
   `created` version. Chunks and their IDs are reused; nothing is uploaded (except for a plain
   share from an encrypted drive, which the core can make but no command asks for).
3. Delete the originals with a `shared` version (the trash skips it), and rename the mount.

- **History stays behind.** Members see the share from the moment of sharing.
- **Running it again** finishes an interrupted share: the mount is found by name, and what's
  been copied by record key.
- **On the command line,** `share <path> <people…>` adds people, and `share <path>` alone turns
  the public link on. `unshare <path> <people…>` takes people off, and once nobody has it (no
  people, no link) it's unshared; `unshare <path>` alone does that straight away.
- **`unshare`:** first back to `personalspace` (dropping members and `publicRead`) with member
  and link records deleted, so access ends at once; then the share moves back into the drive,
  where it is, an ordinary file or folder again, and its space is deleted. Those who had it see
  it disappear. Run again, it finishes an interrupted one. Sharing it again makes a new space
  (and link).

### Encrypted and plain shares

- A share takes its drive's mode. (The core can make a plain share from an encrypted drive; no
  command or button asks for one, since anyone can open an encrypted share from its link.)
- **Switching the drive's encryption ends its sharing:** each share moves back into the drive
  where it was (a shared file comes back as the file) and its space is deleted; mounts of other
  people's shares are removed; the sharing key is replaced. The CLI lists what stops being
  shared, and with whom, first. Moving back, rather than converting each share, means the
  drive's own conversion covers everything, and no keyring is ever left readable.
- Anyone can open either kind. An encrypted share sent to someone whose drive is plain warns the
  owner (their sharing key is readable on their PDS) but isn't blocked.

### Keys for encrypted shares

- **A share's keyring** reaches the owner's devices through the mount (sealed in the drive),
  members through their member record, and link holders through the link record.
- **Each account has a sharing key** (X25519), kept in its home drive's settings (sealed on an
  encrypted drive, readable on a plain one) and published as `app.atdrive.shareKey`
  (`self`), with `protected`. Signing in publishes it; switching encryption replaces it; removing
  a device rotates it.
- **Member records** (`app.atdrive.member`, key = their DID): the keyring wrapped for their
  sharing key with HPKE auth mode from the owner's, accepted only if the sender is the owner's
  published key; and their membership sealed with the share's key, so the PDS can't make one.
- **The link record** (`app.atdrive.link`, `self`): the keyring sealed with a key derived
  from a random 256-bit link key, which travels in the link's `#fragment`.
- **Removing a member, or turning the link off,** rotates the key and wraps it again for those who
  stay. What they already had stays theirs.
- **Verification codes** (#30): 40 digits from both accounts' DIDs and sharing keys, compared out
  of band. 40, because both keys come from PDSes, so one swapping both needs only a collision:
  about 2^66 tries at 40 digits (it was 2^27 at 16). Verified
  keys are kept in the home drive (`app.atdrive.contact`). A key that changed since it was
  verified or last wrapped for is refused unless the owner confirms.

### Links

- **Format** (#100): `https://<web host>/open#at=<the space's address, URL-encoded>`, plus
  `&key=<link key>` for an encrypted share's public link: the web client's page (*Web client →
  Links in the browser*). The web host is `web.host` in config.toml, `my.atdrive.app` by default;
  `""` makes links `atdrive://open?at=<address>[#<link key>]` again, the form before #100. Every
  form opens everywhere, whatever this machine's `web.host`: the page on any host, `atdrive://`
  and the bare `at://` address. A link works for members and, with the link on, for anyone.
- **Nothing local needs the page:** the CLI and the Mac app read the address and key out of an
  `https://` link without fetching it, so links work with the host down.
- **Opening one:** in a browser, the web client (signed out for a public link), whose page has
  **Open in ATDrive app** (the `atdrive://` link). The Mac app (`CFBundleURLTypes`, and Universal
  Links when built with `LINK_DOMAIN`: a window with Add to My Drive and Download…),
  `atdrive accept <link>`, or `atdrive get <link>` to download once (signed out for a public
  link). `atdrive sync --install` makes ATDrive the `x-scheme-handler/atdrive` on a Linux desktop
  (running `atdrive accept %u`).
- **A link to another app's space** says so; the Spaces folder (#28) shows those (`spaces.include`).
- **Clickability:** many email and chat apps don't make `atdrive://` links clickable, which is
  why links became `https://` pages of the web client (#100).

### Pending shares

Sharing with someone leaves the share waiting for them to accept or decline it (#68), instead of
a link to pass along (`Invites.swift`, `docs/FORMAT.md`).

- **An inbox per account:** `at://<did>/space/app.atdrive.inbox/self`, a `memberspace` with no
  members (only its owner reads it) and `publicWrite` (anyone's writes are tracked). Made at
  sign-in (`atdrive login`, the Mac app opening the drive) and whenever one is found missing
  (`ensureInbox`).
- **An invite** (`app.atdrive.invite`, keyed by the share's space key) goes in the sharer's own
  repo in the recipient's inbox when they're added (`addMembers`); their PDS hears of it as of
  any write to a space it's the authority of. Taking them off, or unsharing, deletes it (best
  effort). Adding them again writes it again, which tells their PDS again: the way to re-send.
- **It's only a pointer:** it names the share, nothing else, so an encrypted share's name stays
  sealed. Being a member is what gives access. Invites to anyone's share but their writer's are
  ignored, and a share that says you aren't a member (any more) isn't pending.
- **Checking again is cheap:** `pendingShares` keeps the inbox's credential and where its writer
  set was read up to (`JoinedDrive.inboxState`), and reads again only the senders whose repo
  moved since: with nothing new, the inbox costs one request.
- **Pending shares** (`pendingShares`): the inbox's writers (`listWriters`, with a credential for
  your own space), each one's invites, minus shares already mounted (anywhere in the drive) and
  declined ones, each opened for its name, newest first. **Accepting** mounts it at the top, as a
  link does. **Declining** writes `app.atdrive.declined` in the home drive (sealed on an
  encrypted drive), so it's declined on every device; its link still opens it.
- **The CLI:** `atdrive shares` lists them; `atdrive accept` goes through them one by one, or
  takes numbers, names, `--all`, or links (it replaced `open-share`, which stays as a hidden
  alias); `atdrive decline` says no.
- **The Mac app:** the menu lists them (Add, Decline), checked every 5 minutes and whenever the
  menu opens; the menu-bar icon gets a ＋ while something's waiting.
- **Scope:** writing invites into other people's inboxes needs
  `space:<type>?authority=*&collection=app.atdrive.invite&action=create&action=update&action=delete`.
  Sessions from before it can receive invites but not send them: they're told to sign in again,
  and the share is made all the same.
- **Not covered:** someone who hasn't opened this version yet has no inbox, so an invite sent
  meanwhile isn't tracked (their PDS refuses the write notification). Share with them again once
  they have, or send the link. Blocking a sender (`putMembers` on the inbox with no write access)
  could come later.

### Finder

- **Right-click actions** (File Provider custom actions, by each item's `userInfo.sharing`):
  Share…, Copy Link, Stop Sharing. The extension can't show UI, so it hands each to the menu-bar
  app through the App Group container and a Darwin notification (`FinderRequest`). Restore
  Previous Version… (by `userInfo.history`, #11) goes the same way.
- **Badges:** `Sharing` decorations on your shares and on those shared with you.
- **The Share window** (menu-bar app): people (with verified / unencrypted-drive / changed-key
  notes), adding and removing them, and the link.

### Lexicons and scope

- **Records:** `mount` as a node and version kind; `shared` as a change; `sharingKey` and `name`
  in `settings`; `member`, `link`, `contact` and `declined` in the drive space type's collections;
  `shareKey` in the public repo; the `inbox` space type, with `invite` its collection.
- **Scope:** your drive spaces (read, write ATDrive's collections, `manage=create/update/delete`),
  other accounts' drive spaces read-only (`authority=*&action=read`), your inbox, invites in
  other accounts' inboxes, and `repo:` the share key.
  Naming the space type needs its lexicon published (the PDS resolves it for the consent
  screen): they are (docs/LEXICONS.md; `scripts/lexicons.sh` keeps them in sync), and
  `OAuthLogin.lexiconsPublished` is set. Before, the scope used `space:*`.

### Later

- **Editing together (#25):** several writers' repos in one space; the tree is the union over
  `listWriters`, and `ConflictRules` settles races between people as between devices.
- **`x-callback-url` actions (#31).**
- **Write notifications** (`authorizeSpaceSync`'s `notify`) need an HTTPS endpoint: ATDrive polls.

## Spaces

What's in every space you're in (#28), as a read-only folder at the top of the drive:
`SpaceData` reads it, `SpaceTree` lays it out as files, and `SpacesFolder` (in `Mounts.swift`)
puts it in the joined drive, so the CLI, a synced folder and Finder all show it like the rest of
the drive.

- **Where it comes from:**
  1. `listSpaces` on your PDS: the spaces you own or wrote to, with your repo's revision in each.
     Your own repos are read with your session (`listRecords` with no collection).
  2. Everyone else's: a credential from the space's host (`SpaceCredentials`, as for shares),
     `listWriters` there, then each writer's repo at their PDS with that credential.
  3. Spaces shared with you that you never wrote to: `listSpaces` doesn't list them, and nothing
     else does (#56), so they're named in `spaces.include` in config.toml. `spaces.exclude` hides
     any space (found by itself or included): it's listed, never read. Both are addresses
     (`at://<handle or DID>/space/<type>/<key>`), resolved to URIs once per process.
- **Not shown:** ATDrive's own drive spaces (any `app.atdrive.drive`): they're the drive.
- **Layout:** `<app>/<space>/<record type>/<record>.json`, blobs in `<record>.blobs/`.
  - The app folder is per space type: its declaration's `title` (`resolveLexicon` on your PDS),
    else the last part of the type's domain, capitalized (`my.bulletin.board` → `Bulletin`).
    Types that would share a name get their last segment added, or failing that their whole NSID
    with spaces for dots. Never a dot of ours: Finder takes what follows one for an extension,
    and hides it (`bulletin.my` showed as `bulletin`).
  - Spaces are named by key; someone else's start with `@<owner handle> `.
  - Record types drop the space type's authority (`my.bulletin.note` → `note`); ones from
    another domain keep their full NSID.
  - Records are `<rkey>.json`; someone else's start with `@<handle> `, so each person's sort
    together (a record key is unique only within one account's records).
  - Blobs whose CID isn't sha2-256 (none of atproto's) are left out: every file has a SHA-256
    (`SpaceTree.Item.sha256`, a blob's from its CID), which downloads are checked against and a
    synced folder compares by.
- **In the drive:** the folder's node is `SpacesFolder.id` (`#spaces`: `#` is never in a record
  key), and its items are `#spaces/<item ID>`, so `NodeID.split` puts them in a "mount" no space
  is. `JoinedDrive` reads their contents from `SpaceData` and refuses every write in it
  (`ATDriveError.inSpaces`). Its name is `spaces.folder`, numbered if a folder of yours has it.
  Its nodes' `cid`s change whenever anything shown about them does (contents, name, badge,
  date), which is what Finder's enumerators compare, and the joined anchor includes the folder's
  name; a folder's date is the newest of what's in it. It's read again at most every
  `JoinedDrive.spacesReuse` (5 s), so Finder asking for an item
  and then its folder costs one read. If it can't be read, what was read before stays; never
  read, it's an unreadable node, so nothing in it is taken for deleted.
- **Read-only, and always what's on the server:** a synced folder treats it as a read-only
  folder whose root is locked too (`ReadOnlyFolders`, with no copies kept): what's edited,
  added, deleted, moved or renamed there is put back at the next sync. Finder gives its items
  read-only capabilities (`SharingRole.spaces`), and no sharing actions.
- **Refreshing:** the writer set is followed from the space revision it was read up to
  (`listWriters` with that as its cursor, `writerChanges`): with nothing new, one request per space
  and an empty answer. A writer that changed but couldn't be read keeps the space where it was,
  so it's asked about again. A repo whose revision (`repoRev`, or the writer's) hasn't
  moved is reused. One that moved follows `listRepoOps` from the last revision; a gap (an op whose
  `prev` isn't what's held, or a value never seen) reads it again in full: one `getRepo`,
  checked against its commit (a repo that doesn't match is an error, and asked about again).
- **Unreadable spaces:** `AppNotAuthorized`, `SpaceNotFound` and the like keep your own records
  and drop everyone else's; the space's folder is marked (`SpaceTree.Item.unreadable`): a badge
  in Finder, the reason in `atdrive spaces`. Network trouble keeps what was read last time.
  Losing access only removes a read-only copy, so nothing is held back for it.
- **Item IDs** are built from the space type, space URI, DID, collection and rkey, so they
  survive handle and title changes.
- **Scope:** `space:*?authority=*&action=read` (`OAuthLogin.spacesScope`). The broad scope already
  includes it; with the narrow one it's asked for only when `spaces.enabled` is on.
- **On a Mac:** the extension can't read config.toml, so the app passes `spaces.*` on through the
  App Group's defaults (`SpacesShare`). Spotlight is off by default (`spaces.spotlight`): items
  carry `com.apple.metadata:kMDItemSupportFileType = MDSystemFile`, which keeps them out of
  Spotlight's results. It's deprecated and undocumented, so check it on a real Mac.

## Web client

ATDrive in a browser (milestone *Web interface*): a static app at `my.atdrive.app` (`atdrive.app`
is the product's page), or anywhere someone hosts the same files, that talks to the PDS directly. It's another client of the same
drive, as the Mac app and the CLI are, and also the page a public link opens for people who
don't have ATDrive.

**The MVP reads:** sign in, browse, search, filter, preview and download, offline included, on
plain and encrypted drives; and public links, signed out. Changing files comes after (#106):
uploading is built (below), the rest isn't.

### What makes it possible

Checked against `bluesky-social/atproto` `main` on 2026-12-08:

- **The PDS serves browsers:** CORS on every XRPC route, and the space methods expose the MAC
  headers (`Atproto-Space-Commit`, `Signature-Input`, `Signature`) "so that a browser app can read
  the MAC from a cross-origin response" (`api/com/atproto/space/util.ts`).
- **Everything the protocol signs is in WebCrypto:** P-256 ECDSA with raw `r || s` (request
  signatures), ECDH P-256 and HKDF (the commit MAC's HPKE export), and OAuth's DPoP.
- **Everything the format needs is too** (`docs/FORMAT.md`, *A web client*): nothing for a plain
  drive; AES-GCM, HKDF, HMAC and X25519 for an encrypted one.
- **A public space needs no account:** `authorizeSpaceSync` without a delegation token, as
  `atdrive get` does signed out.

### How it's built

- **`web/` in this repo,** not its own: the format is alpha and changes, and a change should land
  in the Swift clients and the web one in the same PR. What's shared is the format, `lexicons/`
  and the test vectors, not code: compiling ATDriveCore to WebAssembly would bring Foundation and
  BoringSSL for what WebCrypto and `fetch` already do.
- **Elm owns the logic, TypeScript does the effects.** Elm decides: records' meaning, the drive
  tree and mounts, what's readable (FORMAT.md's table), `KeyTrust`, the sync engine, download
  plans, later `ConflictRules`. TypeScript services do what only browser APIs can: the network
  (XRPC, OAuth, space credentials, request signatures), crypto (WebCrypto), and storage (SQLite,
  OPFS, IndexedDB). They return results and never decide. Bytes stay on the TypeScript side; Elm
  handles CIDs and references.
- **Two Elm programs from one codebase:** a headless `Platform.worker` in a Web Worker, next to
  the services, and the `Browser.application` UI. The messages between them are one Elm module
  both import, so its encoders and decoders can't disagree.
- **Calls into TypeScript** are `elm-concurrent-task` tasks (structured concurrency, errors,
  responses matched to requests). Each service has a schema (`web/services/*.json`), from which
  codegen writes the Elm wrappers and a TypeScript interface its handlers must implement: a
  missing or mistyped handler fails `tsc`. `elm-ts-interop` covers the few plain ports (flags, the
  OAuth redirect). Libraries aren't bound wholesale: each service is a small facade written by
  hand, so the unsafe surface stays small.
- **Lexicons → Elm:** codegen writes Elm types, decoders and encoders from `lexicons/` (there's
  no existing generator for Elm).
- **A service worker** serves `/file/<id>`: it assembles a file from cached or fetched chunks,
  decrypts and checks them, and answers range requests. Previews (`<img>`, `<video>`, pdf.js) and
  downloads use those URLs, so large files stream and never sit in memory.
- **Kept in step with Swift** by the vectors: crypto (`Tests/vectors/crypto_vectors.py`), and,
  as the logic is ported, `KeyTrust`, `ConflictRules` and the chunker. A rule changed in one
  client changes in the vectors, and the other client's tests fail until it follows.

### Links in the browser

- **`/open#at=<space address>[&key=<link key>]`.** Both stay in the fragment, so the host never
  sees what's opened or its key. The page also takes `atdrive://` links and bare addresses.
- **Links are this page** (#100): `https://<web host>/open#…`, opening ATDrive where it's
  installed (Universal Links on Apple platforms) and the page elsewhere. The web host is
  `my.atdrive.app` (where the web client is hosted; `atdrive.app` is the product's page) unless
  `web.host` says otherwise. `/open` stays the route: it's a page of its own
  already, links into a share add `&path=` to it, and the drive's own pages are `/#/…`.
- **Universal Links** need three things outside the code: the web client hosted at the link
  host (`my.atdrive.app`, which is the associated domain; `atdrive.app` needs nothing), built with `ATDRIVE_APPLE_APP_ID=<Team ID>.app.atdrive` (it writes
  `/.well-known/apple-app-site-association`, served as `application/json`); a provisioning
  profile for the app whose App ID has Associated Domains; and the app built with
  `LINK_DOMAIN=<host> APP_PROFILE=…` (`build-app.sh`). Without them, links open the page, whose
  **Open in ATDrive app** opens the app.

### Encrypted drives

- **The browser is a device:** an X25519 key pair made with WebCrypto, its private key
  non-extractable in IndexedDB, approved from another device (comparing request codes) or with
  the recovery key (#102).
- **Drive keys are imported non-extractable** (HKDF, HMAC, AES-GCM), so script can use them but
  never read them out. Script that the host changes could still use them: see *Trust and
  updates*.

### Offline

Built (#103). **Only records sync eagerly; file contents are fetched when they're read**, or
kept offline, because a browser gives a site a limited, evictable share of the disk.

- **SQLite in the worker** (`@sqlite.org/sqlite-wasm`, `opfs-sahpool`; `web/src/ts/store/`):
  records as fetched (sealed ones still sealed), each space's revision and set hash, what's kept
  offline, and a full-text index of names. **Names are kept in plaintext for search**, as the
  Mac keeps files on disk; signing out deletes everything, and a database that isn't the
  signed-in account's is wiped before use.
- **The Elm worker syncs** (`Drive/Sync.elm`): each space's change feed (`listRepoOps` from the
  kept revision; for a credential, the commit's MAC checked), each write's value checked against
  its CID, the writes applied only if they follow what's kept (`prev`) and hash to the new
  commit (LtHash); otherwise a full listing. Credentials are renewed before anything new is
  taken in; a space that can't be read is held, never emptied; a server behind what's kept is
  refused. It polls every minute while a tab is visible, and when it comes online or is focused:
  write notifications need a server (see *Sharing → Later*).
- **Chunks are cached in OPFS by CID,** as fetched (encrypted chunks stay encrypted), checked
  again when read back. "Keep offline" pins files and folders (everything in them, now and
  later) and fetches their chunks; the rest is evicted least-recently-used. The limits come from
  `navigator.storage.estimate()` (`Drive/Offline.elm`): 80% of what the rest of the origin
  leaves, of which at most half, and at most 2 GiB, for what was only read. A write the browser
  refuses for want of space makes room and tries once more; a file that still doesn't fit is
  served from the network. "Keep offline" asks for persistent storage.
- **One tab syncs:** a Web Lock elects the tab whose worker owns the database (OPFS's sync access
  handles work only in a dedicated worker); others reach it over a `BroadcastChannel`, hear of
  changes on it, and take over when it closes. Without OPFS each tab syncs into memory.
- **An outbox table exists from the start,** empty until changing files (#106), so that needs no
  migration.
- **Reloading offline** needs the page itself kept: the release cache (#105).
- **The first open of a large drive** reads its whole repo (`getRepo`, about 19 MB for 50,000
  files): it's read as it downloads, each record hashed into the set hash once (`SetHash`, a
  BLAKE3 specialized to set-hash elements, several times faster than the reference's), with
  "Reading your drive · N items" shown meanwhile. The drive is shown before it's saved; saving
  (and indexing the names) then goes in parts, so a search isn't held up, and a space whose save
  was cut short isn't kept and is read again. Sealed records are opened in one call to the crypto
  service. 50,000 files, end to end on the reference PDS: signing in to the drive on screen went
  from about 23 s to about 6 s (2 s of it the PDS's own sign-in pages); opening it again takes
  about 3.5 s. The reference PDS doesn't compress `getRepo` (`application/vnd.dasl.star` isn't in
  its compression filter), which a slow network feels most.

### The Spaces folder

Built (#125): the Spaces folder (#28, *Spaces* below) in the web client, as `SpacesFolder` shows
it in Finder and the CLI, read-only.

- **A setting of this browser's,** a switch in the account panel, kept in the local database with
  the drive (so signing out forgets it). Not a record: the web client writes no records but its
  device's and what an upload adds, and the native apps keep theirs in config.toml.
- **Read by the tab that syncs** (`Drive/Spaces.elm`), at most every minute: `listSpaces` on your
  PDS, then each repo as a drive's is kept (`Drive/Sync.elm`: verified, followed by its change
  feed, read again only when its revision moved). Your own repo through your PDS; everyone
  else's with a credential from the space's host, at their own PDS (`space:via`). What was read
  is kept in the database, so it opens offline and in the other tabs.
- **Files:** a record is served as its JSON from the worker (`files:register` with `text`); a
  blob is a one-chunk file, fetched, checked against its CID and cached like a drive's chunk.
  Neither is kept offline on purpose: "Keep offline" isn't offered there.
- **What can't be read says why:** a space nothing of which can be read is held, like a mount; one
  that keeps only others' records from this account (`allowedApps`, say) shows yours, and says
  why the rest isn't shown.
- **Not yet:** spaces shared with you that you never wrote to (`spaces.include` in config.toml;
  #56 would find them).

### Search, filters and previews

Built (#104).

- **Search is by name, from the index** (SQLite FTS5, each word a prefix, best match first),
  answered by the tab that syncs; where there's no index yet (or the index finds nothing, as
  just after signing in), the Elm worker searches the tree it has. A public link searches in the
  page. Results show where each one is, and stay within the folder searched from unless "Search
  all of …" is picked. On a drive of 50,000 files a keystroke takes about 0.2 s, once the names
  are indexed (indexing again after a sync writes only the names that changed).
- **Filters:** kind (folders, images, video, audio, documents, archives, from `Mime.elm`),
  modified within a day / week / month / year, size, shared with me (in someone else's space
  mounted here) or by me (in a space of this account's mounted here), and kept offline. Sorting by name, date or size,
  folders first. The search and its filters are in the address (`#/Photos?q=…&kind=image`, or
  `&q=…` after a link's `path=`), written once typing pauses.
- **The list is virtualized** (rows of a fixed height, only those on screen drawn), and works by
  keyboard, much as Finder's column view is, and with nothing focused too: ↓/↑ or j/k,
  Home/End and Page Up/Down move, Enter opens, →/l goes into a folder and ←/h back out, Space
  previews (and while a preview is open it follows the cursor, as Quick Look does), `/` searches,
  Escape closes the preview or clears the search, Backspace or Alt+↑ goes up.
- **Columns**, as in Finder's column view, chosen beside the filters and kept by this browser:
  the folders this one is in to its left (each with the next picked out), this one, and to its
  right what the cursor is on (a folder's contents, or a file's preview, which follows it). Search
  results stay a list, and so does a screen too narrow for two columns. Sorting is the list's.
- **Previews** read `/file/…` from the service worker, so they fetch only what they show and are
  cached within the same limits: images (over 50 MB only when asked, unless kept offline), video
  and audio (seeking by range), PDFs (`<pdf-view>`, a custom element around pdf.js, loaded when
  first needed, in its own worker, by range, with a text layer to select from), text and code
  highlighted in Elm (`Highlight.elm`, the first megabyte), and Markdown rendered. Anything else
  gets its details and a download button. All of it works under the strict CSP (#105) and
  offline for a file that's kept offline.
- **Not yet:** pdf.js's CMaps and standard fonts aren't shipped (PDFs that need them, CJK ones
  in particular, may draw wrongly), and search is by name only, not contents.

### Trust and updates

A hosted page can read whatever it holds keys for, and its host can change it (FORMAT.md, *A web
client*). So (#105; how to host it: docs/SELF-HOSTING.md):

- **Releases are immutable,** content-hashed and published with their hashes. The build writes
  `release.json` (`web/vite/hosting.ts`): every file and its SHA-256. Its own SHA-256 is the
  release's *fingerprint*, which names every byte of it. The build is reproducible (the commit's
  time, not the clock; files sorted), so anyone can rebuild a tag and compare.
  `scripts/build-web-release.sh` packs it; both forges' release workflows publish it, with
  `release.json` and checksums.
- **The service worker keeps the installed version** until the user accepts an update, so a host
  can't swap the code under someone already using it (`web/src/ts/release/serviceWorker.ts`).
  The first visit installs what the host serves, checked against its `release.json`, into Cache
  Storage; from then on the page and its code come only from there. A newer release is
  downloaded and checked the same way, then offered with its fingerprint (`Release.elm`); "Not
  now" keeps the old one. The first load still trusts the host: people who'd rather not host it
  themselves.
  - **The limit:** browsers replace a service worker whose `sw.js` changed, at least daily, and
    the old one can't refuse, so a host that changed `sw.js` could change everything. `sw.js`
    holds nothing per release, so it's byte for byte the same unless its code changes, and its
    hash is in every `release.json` for anyone watching. WAICT (a browser-enforced, publicly
    logged manifest of a site's hashes; Firefox Nightly behind a setting, late 2026) would close
    it; `release.json` is that kind of manifest.
- **No third-party origins** and a strict CSP (`web/src/ts/csp.ts`): only the page's own
  scripts (no inline script, no eval; wasm allowed for #103's SQLite), `connect-src 'self' https:`
  (PDSes are anywhere), Trusted Types (the one policy lets only this origin's script URLs
  through). In the page's `<meta>`, so it holds on any host; as a header too (`_headers`, and
  the service worker's responses) with `frame-ancestors 'none'`.
- **Self-hosting is one folder.** The release is the same for every host; only
  `client-metadata.json` (the OAuth client ID is its URL) differs, and `configure.sh` writes it
  from a template in the release, after checking every file against `release.json`.
- **Installable:** a web app manifest and icons, so it can be added to a home screen (which also
  keeps Safari from clearing its storage).

### Uploading

Built (part of #106): adding new files and folders, on plain and encrypted drives, online only
(`web/README.md`, *Uploading*).

- **Create only.** The scope adds `create` on `node`, `version` and `chunks` in your own drive
  spaces, and `blob:application/octet-stream`; no `update` or `delete`. So a page whose host was
  changed could add to a drive, never take from it or its history; nothing is replaced (a taken
  name gets a number). Editing, moving, renaming and deleting will need `update` and `delete`,
  and a consent screen that asks for them.
- **The same records as `Drive.upload`:** a node naming its first version (`version`,
  `contentsFrom`), the version (`created`, this browser's name as `device`) holding the chunk
  list, `chunks` records when the list is too long for one, transactions of at most 200 writes.
  Sealed with the keyring's newest key; chunks named and encrypted with its first, and cut with
  its chunker seed, so the native clients deduplicate the same files the same way.
- **Chunks the drive has already** (any record of the space refers to them, history included) are
  referred to, not sent again. One taken as there that the PDS has since dropped is uploaded, and
  the write tried, once more.
- **Not yet:** resuming an upload after the tab closes (the outbox table is still unused);
  uploading while offline; replacing a file of the same name (a new version), which needs
  `update`. The reference PDS limits `uploadBlob` to 1,000 a day per account, about 1 GB of
  1 MiB chunks: the Swift client has the same limit.

### Issues, in order

1. #98 project setup, codegen, shared vectors
2. #99 public links, signed out (plain and encrypted)
3. #100 links become `https://` pages (can follow #99 at any point)
4. #101 sign in and browse (plain drives, mounts, Spaces)
5. #102 the browser as a device (encrypted drives)
6. #103 offline: database, change-feed sync, chunk cache
7. #104 search, filters, previews (built)
8. #105 hosting, self-hosting, updates on consent
9. #106 changing files (after the MVP): uploading built

### Not doing

- **An S3-compatible API:** a separate project, not part of the web client. It needs a server:
  S3 clients send requests to an endpoint, which a page can't be.

## Protocol notes (public beta, as of 2026-12-03)

- **The public beta** (2026-12-01, https://atproto.com/blog/the-spaces-public-beta-is-now-live):
  spaces are on by default on Bluesky's and other PDSes (no separate alpha host). Checked against
  `bluesky-social/atproto` `main` and the npm packages it published that day (`@atproto/pds`
  0.6.1, `@atproto/space` 0.1.0, `@atproto/api` 0.32.11): the `com.atproto.space.*`,
  `memberspace.*` and `personalspace.*` lexicons are the same as `permissioned-data-alpha`'s,
  and so are the credential signature, the commit MAC (HPKE export, `atproto-mac`) and the
  LtHash. What differed from `FakePDS`, and is now as the reference:
  - Credentials aren't revoked (see "Reading someone else's space").
  - `listWriters` takes a space credential only (audience: the authority), not the authority's
    session; a writer whose write access is taken away is listed as `repoRemoved`.
  - Credential errors are 401s named `MissingJwt`, `BadJwt`, `JwtExpired`, `BadSpaceSignature`,
    `BadSpaceAudience` or `CredentialRevoked`.
  - `listSpaces` filters by `spaceDid`, and (with OAuth) checks the filters against the scope:
    an unfiltered listing needs a `space:*?authority=*` grant.
  - New, and used here:
    - `listWriters`' cursor (a space revision): a poll asks for the writers that changed since
      the last one (`XRPCClient.writerChanges`).
    - `excludeValues` on `listRecords`, where only the keys are wanted
      (`listSpaceRecordKeys`).
    - `getRepo`: a whole repo in one request, as a STAR archive (`RepoArchive`, with the
      DAG-CBOR it needs in `DagCBOR.swift`): the commit as its metadata (MAC'd for a
      credential), then each record, `<collection>/<rkey>` → its DAG-CBOR, in path order. Each
      record's CID is computed from its bytes and the set checked against the commit. A full
      listing is this one request where the host has it (`Drive.listEverything`,
      `SpaceData.readRepo`); a host without it (501) is listed page by page as before.
  - New and unused here: `getRecord` (with a record MAC), `importRepo`, `listBlobs`,
    `removeWriter`, `exportSpaceMeta`/`importSpaceMeta` (account migration), `managedspace`,
    `authorizeSpaceSync`'s `notify` (push notifications to a service) and
    `clientAttestation`, `excludeValues` on `listRepoOps`, and `memberspace`'s `publishPolicy`
    and `publishMembers`.
- **Reference implementation:** `bluesky-social/atproto` `main` (the alpha branch,
  `permissioned-data-alpha`, has the same space lexicons).
- **Limits:**
  - Records: at most 1 MiB.
  - `applyWrites`: at most 200 writes.
  - Blobs: the hosted alpha advertises a 300 MB limit, while the PDS default is 5 MB.
- **Auth and privacy:**
  - **OAuth is how you sign in.** It's implemented here: PAR + PKCE + DPoP, a loopback client
    ID, and a redirect to 127.0.0.1. Spaces refuse app passwords.
  - **Naming a space type in a scope** (`space:app.atdrive.drive?…`) makes the PDS
    resolve that type's lexicon for the consent screen. If the lexicon can't be resolved, the
    sign-in fails with `invalid_scope: Unable to retrieve space declarations`.
  - **So ATDrive's lexicons are published** (2026-12-14), and the scope names its space types
    (`OAuthLogin.lexiconsPublished`, `narrowScope`; the web client's in `oauthMetadata.ts`):
    1. `atdrive dev lexicons publish <handle>` wrote the `com.atproto.lexicon.schema` records.
    2. The DNS TXT record `_lexicon.atdrive.app` → `did=<that account's DID>`.
    Later changes: `scripts/lexicons.sh publish` (goat; `.github/workflows/lexicons.yml` on each
    merge to `main`, given an app password). See docs/LEXICONS.md, which also says what this
    ties to the domain. The web end-to-end test publishes them on its PDS
    (`lexiconDidAuthority`).
  - **Public OAuth clients get two-week sessions** on Bluesky's PDS, so you sign in again after
    that.
  - Spaces are **not** end-to-end encrypted.
- **No compare-and-swap** on space writes, so conflict detection has to happen on the client.
  Creates do fail if the record exists (`RecordAlreadyExists`), which is how changes to the
  settings are made one at a time: each creates a marker for its generation, in the same
  transaction (`Drive.applyChangingSettings`, #37).
- **Change feed:** `listRepoOps(since:)` lists writes after a revision. Since 2026-11-12 every
  page carries the current commit (with its MAC), and the feed ends at the page with no cursor.
  See *Storage v2*.
- **Checked against the 2026-11-12 migration guide** (`alpha-migrations/prompt-11-12-26.md`):
  that paging change was the only one ATDrive needed.
