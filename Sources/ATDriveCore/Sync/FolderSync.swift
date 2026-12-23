import Foundation

/// Two-way sync between a local folder and the drive, like a Dropbox folder.
///
/// Each call to `sync()` is one pass: list the folder (cheap: `lstat` only, files are read only
/// when they look changed), fetch what changed on the drive since last time (one small request
/// when nothing did; see `Drive.update`), work out what changed on each side since the last
/// pass (`SyncPlan`), and apply that. Nothing is pushed without checking the drive first, and
/// nothing local is overwritten or deleted if it changed after the folder was listed: that's
/// left for the next pass.
///
/// What the last pass agreed on is saved in `.atdrive/state.json` inside the folder, so a pass
/// can tell "deleted here" from "new on the drive". Deleting that folder (or syncing into a new
/// one) starts over by merging: matching things are paired up and nothing is deleted. The drive
/// as last fetched is saved beside it (`drive.json`), to carry on from after a restart.
///
/// Two things are never taken for deletions on the drive: records this device can't read (left
/// alone on both sides, and reported), and a drive that's gone (syncing stops, as it does when
/// the folder disappears). A drive wiped and created again counts as gone: it has another ID
/// (`DriveSettings.driveID`). Sync never creates a drive: that shows a recovery key, so only
/// `atdrive login` does it.
///
/// Each pass that fetches changes also settles races between devices (`Drive.settleRaces`), and
/// once a day it prunes history (`Drive.prune`).
///
/// Not thread-safe: use it from one task.
public final class FolderSync {
    public let root: String
    /// Unlocked: it has the drive's keys. With the spaces mounted in it.
    public private(set) var drive: JoinedDrive
    /// Files changed more recently than this are left for the next pass (still being written).
    public let settle: TimeInterval
    /// What's left alone besides the built-in names: `.atdriveignore` files, and `.gitignore`
    /// files and config.toml's patterns as these say (`IgnoreRules`). Ignored things are neither
    /// uploaded nor downloaded, and never deleted on either side. Takes effect at the next pass.
    public var ignore: IgnoreSettings
    /// How often history is pruned.
    public static let pruneInterval: TimeInterval = 24 * 60 * 60

    private let folder: StateFolder
    private let log: @Sendable (SyncEvent) -> Void
    /// Skips already reported, so a file that can't be synced isn't reported on every pass.
    private var reported: Set<String> = []
    private var state: SyncState
    /// A pass may already have changed files on both sides when saving fails.
    private var pendingCheckpoint: SyncState?
    private var lockDescriptor: Int32
    /// The drive as last fetched.
    private var remote: JoinedSnapshot?
    /// Whether this process wrote to the drive since `remote` was fetched: it's brought up to
    /// date before it's trusted again.
    private var remoteIsStale = false
    /// When `remote` was last saved, and at what revision. Saving rewrites the whole tree, so
    /// it's done at most once a minute (any saved snapshot is a consistent one to resume from).
    private var saved: (at: Date, revision: String?)?
    /// The revision races were last looked for at: a race needs a new version, so there's
    /// nothing new to settle until the drive moves on.
    private var settledAt: String?

    public struct Result: Sendable {
        /// How many things were uploaded, downloaded, moved, deleted or renamed.
        public var changes: Int
        /// Whether the drive was checked for changes this time.
        public var checkedRemote: Bool
        /// Whether some files were left for later because they're still being written.
        public var waiting: Bool
        /// Every folder (absolute paths), for a `FolderWatcher`.
        public var folders: [String]
    }

    /// Opens a folder for syncing with the drive, creating it if needed. Throws if it's synced
    /// with another account's drive or another `atdrive sync` is already syncing it, and on a Mac
    /// if another sync app keeps it (`CloudFolders`): ATDrive's own Finder folder included.
    public init(
        folder url: URL, drive: JoinedDrive, settle: TimeInterval = 2, ignore: IgnoreSettings = IgnoreSettings(),
        log: @escaping @Sendable (SyncEvent) -> Void = { _ in }
    ) throws {
        let path = url.standardizedFileURL.path
        #if os(macOS)
            // Before anything is created: a folder made in ATDrive's Finder folder is uploaded.
            if let problem = CloudFolders.problem(
                syncing: path, home: FileManager.default.homeDirectoryForCurrentUser.path)
            {
                throw problem
            }
        #endif
        if !LocalFS.exists(path) {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        root = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard LocalFS.isFolder(root) else { throw SyncError.notAFolder(path) }
        self.drive = drive
        self.settle = settle
        self.ignore = ignore
        self.log = log
        folder = StateFolder(root: root)
        if !LocalFS.makeFolder(folder.path) { throw SyncError.notAFolder(folder.path) }
        // Only this user: it holds the drive's metadata (names, history, and on an encrypted
        // drive the keys to chunks), and downloads in progress.
        chmod(folder.path, 0o700)
        lockDescriptor = try folder.lock()
        do {
            if let saved = try folder.load() {
                guard saved.owner == drive.owner, saved.space == drive.space else {
                    throw SyncError.otherAccount(folder: root, owner: saved.owner)
                }
                state = saved
            } else {
                state = SyncState(owner: drive.owner, space: drive.space)
                try folder.save(state)
            }
        } catch {
            close(lockDescriptor)
            throw error
        }
        // A head start for the first pass, which still brings it up to date before using it:
        // it may predate this folder's last writes.
        remote = folder.loadSnapshot(drive: drive.home).map { JoinedSnapshot(home: $0) }
        remoteIsStale = true
    }

    /// A folder synced with a drive that mounts nothing of other people's (their shares are held).
    public convenience init(
        folder url: URL, drive: Drive, settle: TimeInterval = 2, ignore: IgnoreSettings = IgnoreSettings(),
        log: @escaping @Sendable (SyncEvent) -> Void = { _ in }
    ) throws {
        try self.init(
            folder: url, drive: JoinedDrive(home: drive, access: nil), settle: settle, ignore: ignore, log: log)
    }

    deinit { close(lockDescriptor) }

    /// Switches to a new session for the same account (after signing in again).
    public func use(_ drive: Drive) throws { try use(JoinedDrive(home: drive, access: nil)) }

    public func use(_ drive: JoinedDrive) throws {
        guard drive.owner == state.owner, drive.space == state.space else {
            throw SyncError.otherAccount(folder: root, owner: state.owner)
        }
        self.drive = drive
    }

    /// One pass. `checkRemote: false` skips checking the drive unless something changed here
    /// (use it when woken by a local change, between regular checks of the drive).
    /// `downloading: false` leaves new and changed files on the drive for the next pass: for a
    /// last pass before the folder is put away (`FinderLink.retire`), which only has to send.
    @discardableResult
    public func sync(checkRemote: Bool = true, downloading: Bool = true) async throws -> Result {
        guard LocalFS.isFolder(root) else { throw SyncError.folderMissing(root) }
        guard LocalFS.exists(folder.stateFile) else { throw SyncError.stateMissing(root) }
        if let pendingCheckpoint { try checkpoint(pendingCheckpoint) }
        try folder.recoverStaging()
        try? FileManager.default.removeItem(atPath: folder.downloads)

        // The ignore rules come from the folder as it is now, and go for all three views alike.
        let scan = try FolderScan(root: root, ignore: ignore)
        let base = SyncBase(state.items, ignore: scan.ignore)
        let local = LocalView(scan: scan, base: base, root: root, settle: settle)
        for path in local.skipped { report(SyncEvent(.skipped, "/" + path, "not a regular file or folder")) }
        var checked = false
        if checkRemote || remote == nil || remoteIsStale || local.differs(from: base) {
            try await fetch()
            checked = true
        }
        // The drive's mode or keys changed and this device couldn't follow: encryption was turned
        // on and it has no keys yet, it was removed, or the settings can't be believed. Syncing on
        // would write in the wrong form, or treat what it can't read as gone, so it waits.
        if let problem = drive.accessProblem,
            problem == .encryptionRemoved || problem == .settingsRolledBack
                || (drive.mode == .encrypted && drive.keyring == nil)
                || (remote?.settings == nil && remote?.home.repo.cid(Lexicon.settings, Lexicon.settingsKey) != nil)
        {
            throw problem
        }
        try checkDrive()
        if checked, let revision = remote!.revision {
            if revision != settledAt {
                // Changes that lost a race between devices; then the drive as that left it.
                let settled = try await drive.settleRaces(in: remote!)
                if !settled.isEmpty {
                    try await fetch()
                    for race in settled { report(race) }
                }
                settledAt = remote!.revision
            }
            await pruneIfDue()
        }
        if remote!.revision == nil, !local.entries.isEmpty {
            // A first sync, with something to put in a drive the account doesn't have yet. Only
            // `atdrive login` creates one: a background sync shouldn't decide how.
            throw DriveAccessError.noDrive
        }
        let snapshot = remote!
        let view = RemoteView(snapshot.tree, base: base, held: snapshot.held, ignore: scan.ignore)
        reportUnknown(view, base: base)
        reportMounts(snapshot)
        // Other people's shares: the drive's version wins, and what was edited or added here is
        // kept at the top of the drive. Spaces: the drive's version wins, and that's all.
        var readOnly = ReadOnlyFolders(
            keepsCopies: Dictionary(
                uniqueKeysWithValues: snapshot.mounts.filter { $0.value.readOnly && !$0.value.isHeld }.map {
                    ($0.key, true)
                }))
        // Their names are their owners': moved here they stay moved, renamed they're named back.
        readOnly.named = Set(snapshot.mounts.filter { $0.value.readOnly && !$0.value.isHeld }.keys)
        if snapshot.spaces != nil {
            readOnly.keepsCopies[SpacesFolder.id] = false
            readOnly.locked.insert(SpacesFolder.id)
        }
        let plan = SyncPlan(
            base: base.entries, local: local, remote: view.entries, unknown: view.unknown, readOnly: readOnly)
        let run = SyncRun(
            plan: plan, base: base, local: local, remote: view, root: root, folder: folder, drive: drive,
            snapshot: snapshot
        ) { [unowned self] in self.report($0) }
        try run.arrangeFolder()
        var failure: Error?
        do {
            try await run.updateDrive()
            if downloading { try await run.download() }
        } catch {
            failure = error
        }
        if run.wroteRemote { remoteIsStale = true }
        let items = run.agreedItems()
        if items != state.items {
            var next = state
            next.items = items
            try checkpoint(next)
        }
        if let failure { throw failure }
        return Result(changes: run.changes, checkedRemote: checked, waiting: local.waiting, folders: local.folders)
    }

    /// Retry the exact checkpoint before another scan, even if no file has changed since.
    private func checkpoint(_ next: SyncState) throws {
        pendingCheckpoint = next
        try folder.save(next)
        state = next
        pendingCheckpoint = nil
    }

    /// Brings the drive as last fetched up to date, and saves it now and then.
    private func fetch() async throws {
        let updated = try await drive.update(remote)
        let now = Date()
        if updated.listedAt != remote?.listedAt
            || (updated.revision != saved?.revision && now.timeIntervalSince(saved?.at ?? .distantPast) >= 60)
        {
            folder.saveSnapshot(updated.home)
            saved = (now, updated.revision)
        }
        remote = updated
        remoteIsStale = false
    }

    /// Stops if the drive this folder was synced with is gone: missing (say the server was
    /// wiped), or wiped and created again (it has another ID). Missing isn't empty, and a new
    /// drive doesn't have what was deleted from this one: the folder may be the only copy left.
    private func checkDrive() throws {
        guard let snapshot = remote, snapshot.revision != nil else {
            if !state.items.isEmpty || state.driveID != nil { throw SyncError.driveMissing(root) }
            return
        }
        let id = snapshot.settings?.driveID
        if let known = state.driveID {
            guard id == known else { throw SyncError.driveMissing(root) }
        } else if let id {
            var next = state
            next.driveID = id
            try checkpoint(next)
        }
    }

    /// Prunes the drive's history if this folder hasn't in the last day.
    private func pruneIfDue() async {
        let now = Date()
        if let last = state.pruned, last <= now, now.timeIntervalSince(last) < Self.pruneInterval { return }
        var next = state
        next.pruned = now
        try? checkpoint(next)
        do {
            if try await drive.prune(remote!, now: now) > 0 { remoteIsStale = true }
        } catch {
            report(SyncEvent(.skipped, "/", "couldn't prune the drive's history (\(error)); trying again tomorrow"))
        }
    }

    /// Mounts that can't be read, once each: what was synced from them stays as it is.
    private func reportMounts(_ snapshot: JoinedSnapshot) {
        for (id, state) in snapshot.mounts.sorted(by: { $0.key < $1.key }) {
            guard let problem = state.problem, let node = snapshot.tree.nodes[id] ?? snapshot.home.tree.nodes[id]
            else { continue }
            let path = snapshot.tree.path(of: node).description
            if problem.isDeletion {
                report(
                    SyncEvent(.skipped, path, "its owner deleted this shared folder, so its files are gone here too"))
            } else {
                report(
                    SyncEvent(
                        .skipped, path, "can't read this shared folder (\(problem)); its files here stay as they are"))
            }
        }
        if let spaces = snapshot.spaces, let problem = spaces.problem {
            let path = snapshot.tree.nodes[SpacesFolder.id].map { snapshot.tree.path(of: $0).description }
            report(
                SyncEvent(
                    .skipped, path ?? "/\(spaces.settings.folder)",
                    "can't read your spaces just now (\(problem)); what's here stays as it is"))
        }
    }

    private func report(_ race: Drive.SettledRace) {
        let tree = remote!.tree
        let written = tree.nodes[race.written.id].map(tree.path(of:))?.description ?? "item \(race.written.id)"
        switch race.outcome {
        case .conflictedCopy:
            let original = tree.nodes[race.node].map(tree.path(of:))?.description ?? "item \(race.node)"
            report(SyncEvent(.raced, original, "kept both; the other change is \(written)"))
        case .restore:
            report(SyncEvent(.raced, written, "it was deleted while being edited, so it's back, with the edit"))
        case .contents:
            report(SyncEvent(.raced, written, "kept both changes"))
        case .dropped:
            break
        }
    }

    private func report(_ event: SyncEvent) {
        if event.kind == .skipped || event.kind == .unreadable, !reported.insert(event.description).inserted {
            return
        }
        log(event)
    }

    /// Says (once) what on the drive this device can't read: things synced before by where
    /// they are here, and the rest by record key.
    private func reportUnknown(_ view: RemoteView, base: SyncBase) {
        for id in view.unknown.sorted() {
            if let record = view.tree.unreadable[id] {
                let place = base.paths[id].map { "/" + $0 } ?? "item \(id)"
                report(SyncEvent(.unreadable, place, record.reason.description))
            } else if let place = base.paths[id] {
                report(SyncEvent(.unreadable, "/" + place, "it's in a folder that can't be read"))
            }
        }
    }
}

/// Applies one `SyncPlan`: first rearranges the folder (moves, deletes, new folders: no
/// network), then updates the drive, then downloads. Keeps track of where everything is as it
/// goes, and which merged items got all the way there (only those are saved as agreed).
final class SyncRun {
    enum Step { case local, remote, download }

    let plan: SyncPlan
    let base: SyncBase
    let local: LocalView
    let remote: RemoteView
    let root: String
    let folder: StateFolder
    let drive: JoinedDrive
    let log: (SyncEvent) -> Void

    /// Merged ID → local ID, growing as things are created here.
    private var localSource: [String: String]
    /// Local ID → merged ID, as planned.
    private let mergedOf: [String: String]
    /// The folder's layout by local ID, kept current as things move.
    private var localParent: [String: String?]
    private var localName: [String: String]
    private var stats: [String: FileStat]
    /// Local IDs whose stat was taken right after this pass wrote them.
    private var wroteHere: Set<String> = []
    private var staged: [String: String] = [:]
    private typealias PlanID = SyncIdentities.PlanID
    private var identities: SyncIdentities
    private var pending: [String: Set<Step>] = [:]
    private var blocked: Set<String> = []
    private var deletedHere: Set<String> = []
    private var deletedThere: Set<String> = []
    private var order: [String] = []
    private var mergedPaths: [String: String] = [:]
    private var counter = 0
    private(set) var wroteRemote = false
    private(set) var changes = 0
    /// The drive as fetched, for `known`, and which mounts are read-only.
    private let snapshot: JoinedSnapshot
    /// Chunks the drive has, so uploads skip them: from the drive as fetched, plus what this
    /// pass uploaded. Worked out on the first upload.
    private lazy var known = snapshot.chunkCIDs

    init(
        plan: SyncPlan, base: SyncBase, local: LocalView, remote: RemoteView, root: String, folder: StateFolder,
        drive: JoinedDrive, snapshot: JoinedSnapshot, log: @escaping (SyncEvent) -> Void
    ) {
        self.plan = plan
        self.base = base
        self.local = local
        self.remote = remote
        self.root = root
        self.folder = folder
        self.drive = drive
        self.snapshot = snapshot
        self.log = log
        localSource = plan.localSource
        mergedOf = Dictionary(plan.localSource.map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        localParent = local.entries.mapValues(\.parent)
        localName = local.entries.mapValues(\.name)
        stats = local.stats
        identities = SyncIdentities(remote.tree)

        // Parents before children.
        var children: [String?: [String]] = [:]
        for (id, entry) in plan.merged { children[entry.parent, default: []].append(id) }
        var queue: [(String?, String)] = [(nil, "")]
        while !queue.isEmpty {
            let (parent, path) = queue.removeFirst()
            for id in (children[parent] ?? []).sorted() {
                let childPath = path.isEmpty ? plan.merged[id]!.name : "\(path)/\(plan.merged[id]!.name)"
                mergedPaths[id] = childPath
                order.append(id)
                queue.append((id, childPath))
            }
        }
        for id in order { pending[id] = plan.held.contains(id) ? [] : steps(for: id) }
        for (copy, original) in plan.splitFrom where plan.movedOut[copy] == nil {
            log(SyncEvent(.conflict, display(original), display(copy)))
            changes += 1
        }
        for (id, path) in plan.movedOut.sorted(by: { $0.value < $1.value }) {
            log(SyncEvent(.keptOutside, "/" + path, display(id)))
            changes += 1
        }
        for id in plan.undone.sorted() {
            if plan.splitFrom.values.contains(id) { continue }  // said above, with its copy
            log(SyncEvent(.undone, display(id)))
            changes += 1
        }
        for (id, before) in plan.renamed where plan.splitFrom[id] == nil {
            let folder = mergedPaths[id]!.parentPath
            log(SyncEvent(.renamed, "/" + (folder.isEmpty ? before : "\(folder)/\(before)"), display(id)))
            changes += 1
        }
    }

    private func steps(for id: String) -> Set<Step> {
        let entry = plan.merged[id]!
        var steps: Set<Step> = []
        let here = localSource[id].flatMap { local.entries[$0] }
        if plan.splitFrom[id] != nil {
            steps.insert(.local)  // done along with the original's download
        } else if let here, let localID = localSource[id] {
            let parentNow = here.parent.map { mergedOf[$0] ?? "?" }
            if parentNow != entry.parent || here.name != entry.name { steps.insert(.local) }
            if !entry.isFolder, here.sha256 != entry.sha256 { steps.insert(.download) }
            if local.frozen.contains(localID), !steps.isEmpty { blocked.insert(id) }
        } else {
            steps.insert(entry.isFolder ? .local : .download)
        }
        if let there = remote.entries[id] {
            if there.location != entry.location || (!entry.isFolder && there.sha256 != entry.sha256) {
                steps.insert(.remote)
            }
        } else {
            steps.insert(.remote)
        }
        return steps
    }

    /// Local ID for something this pass creates here; distinct from the folder's own IDs (node
    /// IDs and `+<path>`), which matters when a conflicted copy keeps an item's old local ID.
    private static func createdHere(_ mergedID: String) -> String { "=" + mergedID }

    private func display(_ mergedID: String) -> String { "/" + (mergedPaths[mergedID] ?? "?") }
    private func absolute(_ relative: String) -> String { "\(root)/\(relative)" }

    /// Where a local item is right now.
    private func currentPath(_ localID: String) -> String {
        if let staged = staged[localID] { return staged }
        let name = localName[localID]!
        guard let parent = localParent[localID] ?? nil else { return absolute(name) }
        return "\(currentPath(parent))/\(name)"
    }

    private func noteWritten(_ localID: String, at path: String) {
        if let now = LocalFS.status(path) { stats[localID] = now.stat }
        wroteHere.insert(localID)
    }

    private func finish(_ id: String, _ step: Step) { pending[id]?.remove(step) }

    private func block(_ id: String, _ reason: String? = nil) {
        blocked.insert(id)
        if let reason { log(SyncEvent(.skipped, display(id), reason)) }
    }

    private func nextScratchName() -> String {
        counter += 1
        return String(counter)
    }

    // MARK: 1. The folder: moves, deletions, new folders

    func arrangeFolder() throws {
        // Move what moves out of the way first (deepest first, so nothing moves under it),
        // so swaps and moves into folders that are about to be created work.
        let moving = order.filter {
            pending[$0]!.contains(.local) && plan.splitFrom[$0] == nil && !blocked.contains($0)
                && localSource[$0] != nil
        }
        .map { localSource[$0]! }
        .sorted { local.paths[$0]!.depth > local.paths[$1]!.depth }
        if !moving.isEmpty {
            try FileManager.default.createDirectory(atPath: folder.staging, withIntermediateDirectories: true)
            var journal: [String: String] = [:]
            var tokens: [String: String] = [:]
            for localID in moving {
                let token = nextScratchName()
                tokens[localID] = token
                journal[token] = local.paths[localID]
            }
            try JSONEncoder().encode(journal).write(to: URL(fileURLWithPath: folder.journal), options: .atomic)
            for localID in moving {
                let to = "\(folder.staging)/\(tokens[localID]!)"
                let from = currentPath(localID)
                // Moving children can change a folder's timestamps. A file, though,
                // must still be the one we scanned before awaiting the drive.
                if local.entries[localID]?.isFolder == false, LocalFS.status(from)?.stat != local.stats[localID] {
                    block(mergedOf[localID]!, "it changed here since; trying again")
                    continue
                }
                if LocalFS.move(from, to: to) {
                    staged[localID] = to
                } else {
                    block(mergedOf[localID]!, "couldn't move it (\(LocalFS.errorDescription()))")
                }
            }
        }
        // Delete what's gone: deepest first, and only if unchanged since the folder was listed.
        let doomed = local.entries.keys.filter { mergedOf[$0] == nil && !local.frozen.contains($0) }
            .sorted { local.paths[$0]!.depth > local.paths[$1]!.depth }
        let doomedSet = Set(doomed)
        for localID in doomed {
            let path = currentPath(localID)
            let removed =
                local.entries[localID]!.isFolder
                ? LocalFS.removeFolder(path)
                : LocalFS.status(path)?.stat == stats[localID] && LocalFS.removeFile(path)
            guard removed else {
                // Usually ignored files (never deleted): the folder stays here, and stays deleted
                // on the drive unless something that isn't ignored is put in it.
                if local.entries[localID]!.isFolder, LocalFS.isFolder(path) {
                    log(
                        SyncEvent(
                            .skipped, "/" + local.paths[localID]!,
                            "deleted on the drive, but kept here: there are ignored files in it"))
                }
                continue
            }
            deletedHere.insert(localID)
            if let parent = local.entries[localID]!.parent, doomedSet.contains(parent) { continue }
            log(SyncEvent(.deletedHere, "/" + local.paths[localID]!))
            changes += 1
        }

        // Put things where they go, and create new folders: parents first.
        for id in order where pending[id]!.contains(.local) && plan.splitFrom[id] == nil && !blocked.contains(id) {
            let entry = plan.merged[id]!
            let target = absolute(mergedPaths[id]!)
            let parentLocal: String?? = entry.parent.map { localSource[$0] }
            guard parentLocal != .some(nil) else {
                block(id)
                continue
            }
            if let localID = localSource[id] {
                guard let from = staged[localID] else { continue }
                guard LocalFS.move(from, to: target) else {
                    block(id, "couldn't move it into place (\(LocalFS.errorDescription()))")
                    continue
                }
                staged[localID] = nil
                localParent[localID] = parentLocal ?? nil
                localName[localID] = entry.name
                // A rename changes ctime, but says nothing about the bytes. Only
                // trust a new stat for replacement after checking those bytes.
                if entry.isFolder {
                    stats[localID] = LocalFS.status(target)?.stat
                } else if pending[id]?.contains(.download) == true {
                    guard let moved = LocalFS.status(target), moved.kind == .file,
                        let expected = local.entries[localID]?.sha256,
                        (try? LocalFS.sha256(target)) == expected, LocalFS.status(target)?.stat == moved.stat
                    else {
                        block(id, "it changed here since; trying again")
                        continue
                    }
                    stats[localID] = moved.stat
                } else {
                    // In a rename-only pass, let the next scan verify the contents.
                    stats[localID]?.changed = 0
                }
                log(SyncEvent(.movedHere, "/" + local.paths[localID]!, display(id)))
            } else {
                guard LocalFS.makeFolder(target) else {
                    block(id, "couldn't create it (\(LocalFS.errorDescription()))")
                    continue
                }
                let localID = Self.createdHere(id)
                localSource[id] = localID
                localParent[localID] = parentLocal ?? nil
                localName[localID] = entry.name
                noteWritten(localID, at: target)
                log(SyncEvent(.createdFolderHere, display(id)))
            }
            changes += 1
            finish(id, .local)
        }
        if !moving.isEmpty {
            try folder.recoverStaging()
            staged.removeAll()
        }
    }

    // MARK: 2. The drive: new things, edits, moves, then deletions

    /// Who shared the read-only folder a node (or new child of `parent`) is in, if it's in one.
    private func readOnlyOwner(of id: String?) -> String? {
        guard let id else { return nil }
        let mount = NodeID.split(id).mount ?? (snapshot.mounts[id] != nil ? id : nil)
        guard let mount, let state = snapshot.mounts[mount], state.readOnly else { return nil }
        return state.owner
    }

    func updateDrive() async throws {
        for id in order where pending[id]!.contains(.remote) && !blocked.contains(id) {
            let entry = plan.merged[id]!
            let key = PlanID(id)
            guard let parent = identities.parent(entry.parent.map(PlanID.init)) else {
                blocked.insert(id)
                continue
            }
            // (Someone else's share itself is a record of yours: it can move. Its name is put
            // back before this: `ReadOnlyFolders.named`.)
            let inside = identities[key].flatMap { NodeID.split($0.id).mount }
            if let owner = readOnlyOwner(of: parent.value) ?? readOnlyOwner(of: inside) {
                // Shared with this account, read-only: the change stays here, never uploaded.
                block(id, "read-only, shared by \(owner)")
                continue
            }
            if let parentID = entry.parent {
                guard !blocked.contains(parentID), identities[PlanID(parentID)] != nil || plan.held.contains(parentID)
                else {
                    blocked.insert(id)
                    continue
                }
            }
            let node: Node
            if let existing = identities[key], let original = remote.entries[id] {
                if !entry.isFolder, entry.sha256 != existing.record.sha256 {
                    guard let uploaded = try await upload(id, as: entry.name, in: parent, replacing: existing) else {
                        continue
                    }
                    node = uploaded
                    if original.location != entry.location {
                        log(SyncEvent(.movedOnDrive, remote.tree.path(of: existing).description, display(id)))
                        changes += 1
                    }
                    log(SyncEvent(.uploaded, display(id)))
                } else {
                    do {
                        let moved = try await drive.moveWithReplacements(existing, to: parent.value, as: entry.name) {
                            // Earlier steps can have moved children into or out of this subtree.
                            guard wroteRemote else { return remote.tree }
                            return DriveTree(identities.currentNodes, unreadable: Array(remote.tree.unreadable.values))
                        }
                        wroteRemote = true
                        try identities.replace(moved.replacements)
                        node = moved.node
                    } catch ATDriveError.notFound(_) {
                        block(id, "it was deleted on the drive meanwhile")  // settled next time
                        continue
                    }
                    log(SyncEvent(.movedOnDrive, remote.tree.path(of: existing).description, display(id)))
                }
            } else if entry.isFolder {
                node = try await drive.createFolder(named: entry.name, in: parent.value)
                log(SyncEvent(.createdFolderOnDrive, display(id)))
            } else {
                guard let uploaded = try await upload(id, as: entry.name, in: parent) else { continue }
                node = uploaded
                log(SyncEvent(.uploaded, display(id)))
            }
            wroteRemote = true
            try identities.remember(node, as: key)
            changes += 1
            finish(id, .remote)
        }

        // Deleted here: delete on the drive, along with anything ignored inside deleted folders.
        // A folder that still holds something kept (whose move was skipped) waits for next time.
        var doomed = Set(remote.entries.keys.filter { plan.merged[$0] == nil })
        for id in doomed where snapshot.mounts[id] == nil {
            guard let owner = readOnlyOwner(of: id) else { continue }
            // Deleted here from a read-only share: it stays on the drive.
            doomed.remove(id)
            blocked.insert(id)
            if remote.entries[id]?.parent.map(doomed.contains) != true, let node = identities[PlanID(id)] {
                log(
                    SyncEvent(
                        .skipped, remote.tree.path(of: node).description,
                        "read-only, shared by \(owner): not deleted from the drive"))
            }
        }
        var holding = Set(plan.merged.keys.compactMap { identities.parentPlanID(of: PlanID($0))?.value })
        while let folder = holding.first(where: doomed.contains) {
            doomed.remove(folder)
            holding.remove(folder)
            if let parent = identities.parentPlanID(of: PlanID(folder)) { holding.insert(parent.value) }
        }
        guard !doomed.isEmpty else { return }
        var all = doomed
        for id in doomed where remote.entries[id]?.isFolder == true {
            for inside in remote.tree.descendants(of: id)
            where remote.entries[inside.id] == nil && !remote.unknown.contains(inside.id) {
                all.insert(inside.id)
            }
        }
        // Depth and log paths belong to the original tree. Delete the current IDs.
        let deletions = try all.map { id -> (id: String, path: DrivePath, node: Node) in
            guard let original = remote.tree.nodes[id], let current = identities[PlanID(id)] else {
                throw ATDriveError.notFound(id)
            }
            return (id, remote.tree.path(of: original), current)
        }
        let ordered = deletions.sorted { $0.path.components.count > $1.path.components.count }
        try await drive.delete(ordered.map { $0.node })
        wroteRemote = true
        deletedThere = all
        let roots = deletions.filter {
            doomed.contains($0.id) && remote.entries[$0.id]?.parent.map(doomed.contains) != true
        }
        for root in roots.sorted(by: { $0.path.description < $1.path.description }) {
            log(SyncEvent(.deletedFromDrive, root.path.description))
            changes += 1
        }
    }

    /// Uploads a merged item's local file. `nil` (and the item is left for next time) if the
    /// file can't be read, e.g. because it was deleted since the folder was listed.
    private func upload(
        _ id: String, as name: String, in parent: SyncIdentities.Parent, replacing existing: Node? = nil
    )
        async throws -> Node?
    {
        guard let localID = localSource[id] else {
            blocked.insert(id)
            return nil
        }
        let path = currentPath(localID)
        do {
            let node = try await drive.upload(
                URL(fileURLWithPath: path), as: name, in: parent.value, replacing: existing, known: known)
            for chunk in node.record.chunks ?? [] { known.insert(chunk.cid) }
            return node
        } catch  where Self.isLocal(error) {
            block(id, "couldn't read it (\(error.localizedDescription))")
            return nil
        }
    }

    /// A problem with a file on this computer (gone, unreadable, disk full), not the network.
    private static func isLocal(_ error: Error) -> Bool {
        error is CocoaError || (error as NSError).domain == NSPOSIXErrorDomain
    }

    // MARK: 3. Downloads

    func download() async throws {
        let copies = Dictionary(plan.splitFrom.map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        for id in order where pending[id]!.contains(.download) && !blocked.contains(id) {
            let entry = plan.merged[id]!
            guard let node = identities[PlanID(id)] else { continue }
            let parentLocal: String?? = entry.parent.map { localSource[$0] }
            guard parentLocal != .some(nil) else {
                blocked.insert(id)
                continue
            }
            try FileManager.default.createDirectory(atPath: folder.downloads, withIntermediateDirectories: true)
            let scratch = "\(folder.downloads)/\(nextScratchName())"
            // The copy here, changed since the last pass or not, holds what the two versions
            // share: only the rest is fetched. It's left alone until the new one replaces it.
            let previous = (localSource[id] ?? copies[id].flatMap { localSource[$0] }).map {
                URL(fileURLWithPath: currentPath($0))
            }
            do {
                try await drive.download(node, to: URL(fileURLWithPath: scratch), previous: previous)
            } catch let error as ATDriveError {
                block(id, error.description)
                continue
            } catch  where Self.isLocal(error) {
                block(id, "couldn't save it (\(error.localizedDescription))")
                continue
            }
            defer { LocalFS.removeFile(scratch) }
            let target = absolute(mergedPaths[id]!)

            // Edited in both places: the local file becomes the conflicted copy.
            if let copy = copies[id] {
                guard !blocked.contains(copy), let localID = localSource[copy] else {
                    blocked.insert(id)
                    continue
                }
                let from = currentPath(localID)
                let copyTarget = absolute(mergedPaths[copy]!)
                guard LocalFS.status(from)?.stat == stats[localID], LocalFS.move(from, to: copyTarget) else {
                    block(id, "it changed again here; trying again")
                    blocked.insert(copy)
                    continue
                }
                localParent[localID] = plan.merged[copy]!.parent.flatMap { localSource[$0] }
                localName[localID] = plan.merged[copy]!.name
                noteWritten(localID, at: copyTarget)
                finish(copy, .local)
            }

            if let localID = localSource[id] {
                // An edit from the drive: replace the file, unless it changed here since.
                guard LocalFS.status(target)?.stat == stats[localID] else {
                    block(id, "it changed here since; trying again")
                    continue
                }
                LocalFS.copyPermissions(from: target, to: scratch)
                guard rename(scratch, target) == 0 else {
                    block(id, "couldn't replace it (\(LocalFS.errorDescription()))")
                    continue
                }
                noteWritten(localID, at: target)
            } else {
                guard LocalFS.move(scratch, to: target) else {
                    block(id, LocalFS.exists(target) ? "something else is there now" : LocalFS.errorDescription())
                    continue
                }
                let localID = Self.createdHere(id)
                localSource[id] = localID
                localParent[localID] = parentLocal ?? nil
                localName[localID] = entry.name
                noteWritten(localID, at: target)
            }
            log(SyncEvent(.downloaded, display(id)))
            changes += 1
            finish(id, .download)
        }
    }

    // MARK: Result

    /// What both sides now agree on: everything that got all the way there, plus the last
    /// sync's view of anything that didn't (so the next pass picks it up where this one left).
    func agreedItems() -> [String: SyncState.Item] {
        var items: [String: SyncState.Item] = [:]
        for (id, previous) in base.items {
            if plan.merged[id] == nil {
                let goneHere = local.entries[id] == nil || deletedHere.contains(id) || mergedOf[id] != nil
                let goneThere = remote.entries[id] == nil || deletedThere.contains(id)
                if goneHere && goneThere { continue }
            }
            // A later upload might have failed. Keep the last agreed bytes and
            // stat, but the copied node and its parent already have new IDs.
            guard let node = identities.current(PlanID(id)),
                let parent = identities.parent(previous.parent.map(PlanID.init))
            else { continue }
            var item = previous
            item.parent = parent.value
            items[node.value] = item
        }
        let recently = Int64((Date().timeIntervalSince1970 - 2) * 1_000_000_000)
        for id in order where pending[id]!.isEmpty && !blocked.contains(id) && !plan.held.contains(id) {
            let entry = plan.merged[id]!
            guard let localID = localSource[id], !local.frozen.contains(localID), var stat = stats[localID]
            else { continue }
            // Timestamps are coarse (a few ms, or worse), so a file changed just before it was
            // listed could change again without its stat changing. Make sure it's read again.
            if !entry.isFolder, !wroteHere.contains(localID), stat.changed > recently { stat.changed = 0 }
            let key = PlanID(id)
            guard let nodeID = identities.current(key),
                let parent = identities.parent(entry.parent.map(PlanID.init))
            else { continue }
            items[nodeID.value] = SyncState.Item(
                parent: parent.value, name: entry.name, folder: entry.isFolder,
                sha256: entry.isFolder ? nil : identities[key]?.record.sha256 ?? entry.sha256, stat: stat)
        }
        return items
    }
}

extension FolderSync {
    /// Whether `path` is a folder `atdrive sync` keeps in sync with `drive`: its `.atdrive` state
    /// says so.
    public static func isSynced(_ path: String, with drive: Drive) -> Bool {
        guard let state = try? StateFolder(root: path).load() else { return false }
        return state.owner == drive.owner && state.space == drive.space
    }
}
