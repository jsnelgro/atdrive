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
    private enum Checkpoint {
        case saved(SyncState)
        case retry(saved: SyncState, candidate: SyncState)

        /// Fold later changes into a pending write without publishing it as durable.
        func applying(_ change: SyncState.Change) -> SyncState {
            switch self {
            case .saved(let value), .retry(_, let value): value.applying(change)
            }
        }

        var saved: SyncState {
            switch self {
            case .saved(let value), .retry(let value, _): value
            }
        }
    }

    private enum RemoteCache {
        case stale(JoinedSnapshot?)
        case current(JoinedSnapshot)

        var snapshot: JoinedSnapshot? {
            switch self {
            case .stale(let previous): previous
            case .current(let value): value
            }
        }
    }

    private var checkpoint: Checkpoint
    private var state: SyncState { checkpoint.saved }
    private let lockDescriptor: Int32
    private var cache: RemoteCache
    /// When `remote` was last saved, and at what revision. Saving rewrites the whole tree, so
    /// it's done at most once a minute (any saved snapshot is a consistent one to resume from).
    private var saved: (at: Date, revision: String?)?
    private var settlement = JoinedDrive.Settlement()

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
        let descriptor = try folder.lock()
        do {
            if let saved = try folder.load() {
                guard saved.owner == drive.owner, saved.space == drive.space else {
                    throw SyncError.otherAccount(folder: root, owner: saved.owner)
                }
                checkpoint = .saved(saved)
            } else {
                let initial = SyncState(owner: drive.owner, space: drive.space)
                try folder.save(initial)
                checkpoint = .saved(initial)
            }
        } catch {
            logFailure(error, during: "open sync checkpoint")
            StateFolder.unlock(descriptor)
            throw error
        }
        lockDescriptor = descriptor
        // A head start for the first pass, which still brings it up to date before using it:
        // it may predate this folder's last writes.
        cache = .stale(folder.loadSnapshot(drive: drive.home).map { JoinedSnapshot(home: $0) })
    }

    /// A folder synced with a drive that mounts nothing of other people's (their shares are held).
    public convenience init(
        folder url: URL, drive: Drive, settle: TimeInterval = 2, ignore: IgnoreSettings = IgnoreSettings(),
        log: @escaping @Sendable (SyncEvent) -> Void = { _ in }
    ) throws {
        try self.init(
            folder: url, drive: JoinedDrive(home: drive, access: nil), settle: settle, ignore: ignore, log: log)
    }

    deinit { StateFolder.unlock(lockDescriptor) }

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
        do {
            try Task.checkCancellation()
            return try await pass(checkRemote: checkRemote, downloading: downloading)
        } catch {
            logFailure(error, during: "sync folder")
            throw error
        }
    }

    private func pass(checkRemote: Bool, downloading: Bool) async throws -> Result {
        guard LocalFS.isFolder(root) else { throw SyncError.folderMissing(root) }
        guard LocalFS.exists(folder.stateFile) else { throw SyncError.stateMissing(root) }
        if case .retry(_, let candidate) = checkpoint { try save(candidate) }
        try folder.recoverStaging()
        folder.discardIfPresent(folder.downloads)

        let scan = try FolderScan(root: root, ignore: ignore)
        let base = SyncBase(state.items, ignore: scan.ignore)
        let scanned = try LocalView(scan: scan, base: base, root: root, settle: settle)
        for path in scanned.skipped { report(SyncEvent(.skipped, "/" + path, "not a regular file or folder")) }
        let (snapshot, checked) = try await snapshotForPass(refresh: checkRemote || scanned.differs(from: base))
        guard snapshot.revision != nil || scanned.items.isEmpty else { throw DriveAccessError.noDrive }
        let view = RemoteView(snapshot.tree, base: base, held: snapshot.held, ignore: scan.ignore)
        let readOnly = ReadOnlyFolders(snapshot: snapshot)
        let (local, preserved) = try scanned.separatingTransfers(
            in: snapshot, base: base, remote: view, readOnly: readOnly)
        let plan = SyncPlan(
            base: base.entries, local: local, remote: view.entries, unknown: view.unknown,
            readOnly: readOnly, keepingFolders: preserved)
        let run = SyncRun(
            plan: plan, base: base, local: local, remote: view, root: root, folder: folder, drive: drive,
            snapshot: snapshot
        ) { [unowned self] in self.report($0) }

        reportUnknown(view, base: base)
        reportMounts(snapshot)
        try Task.checkCancellation()
        try run.arrangeFolder()
        // Checkpoint finished items even when a later transfer fails or is cancelled.
        let transfer = await attempt {
            try await run.updateDrive()
            if downloading { try await run.download() }
            try Task.checkCancellation()
        }
        if run.wroteRemote { cache = .stale(snapshot) }
        let items = run.agreedItems(keepingFolders: preserved, now: Date())
        if items != state.items {
            do { try save(checkpoint.applying(.agreed(items))) }
            catch {
                // Both failures matter. The checkpoint error takes precedence at the boundary.
                transfer.logged("transfer before failed checkpoint")
                throw error
            }
        }
        try transfer.get()
        return Result(changes: run.changes, checkedRemote: checked, waiting: local.status == .settling, folders: local.folders)
    }

    /// Publish only a durable state. Keep the exact candidate for a retry before any new scan.
    private func save(_ candidate: SyncState) throws {
        do {
            try folder.save(candidate)
            checkpoint = .saved(candidate)
        } catch {
            checkpoint = .retry(saved: state, candidate: candidate)
            throw error
        }
    }

    private func snapshotForPass(refresh: Bool) async throws -> (snapshot: JoinedSnapshot, checked: Bool) {
        if !refresh, case .current(let cached) = cache {
            try validate(cached)
            return (cached, false)
        }
        let fetched = try await fetch()
        try validate(fetched)
        guard fetched.revision != nil else { return (fetched, true) }

        // A failed settlement may already have written to one space. Re-fetch on retry.
        cache = .stale(fetched)
        let result = try await drive.settleRaces(in: fetched, since: settlement)
        let snapshot: JoinedSnapshot
        if result.races.isEmpty {
            snapshot = fetched
        } else {
            snapshot = try await fetch()
            try validate(snapshot)
            for race in result.races { report(race, in: snapshot.tree) }
        }
        settlement = result.checked
        cache = .current(snapshot)
        try await pruneIfDue(snapshot, now: Date())
        return (snapshot, true)
    }

    private func fetch() async throws -> JoinedSnapshot {
        let previous = cache.snapshot
        let updated = try await drive.update(previous)
        let now = Date()
        if updated.listedAt != previous?.listedAt
            || (updated.revision != saved?.revision && now.timeIntervalSince(saved?.at ?? .distantPast) >= 60)
        {
            folder.saveSnapshot(updated.home)
            saved = (now, updated.revision)
        }
        cache = .current(updated)
        return updated
    }

    /// A new or inaccessible drive must never look like an empty copy of this one.
    private func validate(_ snapshot: JoinedSnapshot) throws {
        if let problem = drive.accessProblem,
            problem == .encryptionRemoved || problem == .settingsRolledBack
                || (drive.mode == .encrypted && drive.keyring == nil)
                || (snapshot.settings == nil && snapshot.home.repo.cid(Lexicon.settings, Lexicon.settingsKey) != nil)
        {
            throw problem
        }
        guard snapshot.revision != nil else {
            if !state.items.isEmpty || state.driveID != nil { throw SyncError.driveMissing(root) }
            return
        }
        let id = snapshot.settings?.driveID
        if let known = state.driveID {
            guard id == known else { throw SyncError.driveMissing(root) }
        } else if let id {
            try save(checkpoint.applying(.identified(id)))
        }
    }

    private func pruneIfDue(_ snapshot: JoinedSnapshot, now: Date) async throws {
        if let last = state.pruned, last <= now, now.timeIntervalSince(last) < Self.pruneInterval { return }
        try Task.checkCancellation()
        do {
            let count = try await drive.prune(snapshot, now: now)
            if count > 0 { cache = .stale(snapshot) }
        } catch {
            try checkCancellation(error)
            logFailure(error, during: "prune history")
            report(SyncEvent(.skipped, "/", "couldn't prune the drive's history (\(error)); trying again tomorrow"))
        }
        // A cancelled prune stays due. A failed timestamp write is retried by the checkpoint.
        try Task.checkCancellation()
        do { try save(checkpoint.applying(.pruned(now))) }
        catch { logFailure(error, during: "save prune timestamp") }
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

    private func report(_ race: Drive.SettledRace, in tree: DriveTree) {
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
    private typealias PlanID = SyncIdentities.PlanID

    private struct Item {
        let entry: SyncEntry
        let path: String
        let progress: SyncProgress

        func with(_ next: SyncProgress) -> Self {
            Self(entry: entry, path: path, progress: next)
        }
    }

    let plan: SyncPlan
    let base: SyncBase
    let local: LocalView
    let remote: RemoteView
    let root: String
    let folder: StateFolder
    let drive: JoinedDrive
    let log: (SyncEvent) -> Void

    /// Immutable reverse lookup for the scan, including conflict copies.
    private let mergedOf: [LocalID: PlanID]
    private var identities: SyncIdentities
    private var items: [PlanID: Item]
    private let order: [PlanID]
    private var deletedHere: Set<LocalID> = []
    private var deletedThere: Set<String> = []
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
        mergedOf = Dictionary(plan.localSource.map { (LocalID($1), PlanID($0)) }, uniquingKeysWith: { a, _ in a })
        identities = SyncIdentities(remote.tree)

        let schedule = Self.schedule(plan, local: local, remote: remote, mergedOf: mergedOf)
        items = schedule.items
        order = schedule.order
    }

    /// Only this traversal builds the parent-first schedule. No I/O or progress updates.
    private static func schedule(
        _ plan: SyncPlan, local: LocalView, remote: RemoteView, mergedOf: [LocalID: PlanID]
    ) -> (items: [PlanID: Item], order: [PlanID]) {
        let children = Dictionary(grouping: plan.merged, by: { $0.value.parent })
        var items: [PlanID: Item] = [:]
        var order: [PlanID] = []
        var queue: [(String?, String)] = [(nil, "")]
        var index = 0
        while index < queue.count {
            let (parent, path) = queue[index]
            index += 1
            let parentWork = parent.flatMap { items[PlanID($0)]?.progress.remote }
            for (id, entry) in (children[parent] ?? []).sorted(by: { $0.key < $1.key }) {
                let childPath = path.isEmpty ? entry.name : "\(path)/\(entry.name)"
                let key = PlanID(id)
                let progress = initialProgress(
                    id, entry, plan: plan, local: local, remote: remote, mergedOf: mergedOf, parentWork: parentWork)
                items[key] = Item(entry: entry, path: childPath, progress: progress)
                order.append(key)
                queue.append((id, childPath))
            }
        }
        return (items, order)
    }

    private func reportPlan() {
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
            guard let folder = items[PlanID(id)]?.path.parentPath else { continue }
            log(SyncEvent(.renamed, "/" + (folder.isEmpty ? before : "\(folder)/\(before)"), display(id)))
            changes += 1
        }
    }

    private static func initialProgress(
        _ id: String, _ entry: SyncEntry, plan: SyncPlan, local: LocalView, remote: RemoteView,
        mergedOf: [LocalID: PlanID], parentWork: SyncProgress.Remote?
    ) -> SyncProgress {
        func sameParent(_ here: String?, _ planned: String?) -> Bool {
            guard let here else { return planned == nil }
            guard let planned else { return false }
            return mergedOf[LocalID(here)] == PlanID(planned)
        }

        if plan.held.contains(id) { return .held }
        let needsRemote =
            remote.entries[id].map {
                $0.location != entry.location || (!entry.isFolder && $0.sha256 != entry.sha256)
            } ?? true
        let next: SyncProgress.Local
        if let source = plan.localSource[id] {
            guard let observed = local.items[source] else { return .blocked }
            let here = observed.entry
            let stat = observed.stat
            let localID = LocalID(source)
            if plan.splitFrom[id] != nil {
                next = .split(localID, stat)
            } else if here.name != entry.name || !sameParent(here.parent, entry.parent) {
                next = .move(localID)
            } else if !entry.isFolder, here.sha256 != entry.sha256 {
                next = .replace(stat)
            } else {
                next = .ready(stat, .scanned)
            }
            if observed.source == .saved {
                // Its saved bytes stand in for a file we couldn't scan.
                if case .ready = next { return .held }
                return .blocked
            }
        } else {
            next = entry.isFolder ? .createFolder : .download
        }
        if needsRemote { return .active(next, .write) }
        if let parentWork, parentWork != .ready {
            return .active(next, .waitingForParent)
        }
        return .active(next, .ready)
    }

    private func display(_ id: String) -> String { "/" + (items[PlanID(id)]?.path ?? "?") }
    private func absolute(_ relative: String) -> String { "\(root)/\(relative)" }

    /// Resolve a destination only through a folder that's already in place.
    /// A held folder can still contain readable children at its scanned path.
    private enum Placement {
        case root
        case folder(PlanID)
        case blocked
    }

    private func placement(in parent: String?) -> Placement {
        guard let parent else { return LocalFS.isFolder(root) ? .root : .blocked }
        let key = PlanID(parent)
        guard let item = items[key], item.entry.isFolder else { return .blocked }
        let expected: FileStat
        switch item.progress {
        case .active(.ready(let stat, _), _): expected = stat
        case .held:
            guard let source = plan.localSource[parent], let stat = local.items[source]?.stat else { return .blocked }
            expected = stat
        default: return .blocked
        }
        guard LocalFS.matches(absolute(item.path), isFolder: true, scanned: expected) else { return .blocked }
        return .folder(key)
    }

    private func destination(_ key: PlanID) -> String? {
        guard let item = items[key] else { return nil }
        switch placement(in: item.entry.parent) {
        case .root, .folder: return absolute(item.path)
        case .blocked: return nil
        }
    }

    /// Before placement, follow the scan up to the first staged ancestor.
    private func deletionPath(_ source: LocalID) -> String? {
        guard let entry = local.items[source.value]?.entry else { return nil }
        guard let parent = entry.parent else { return absolute(entry.name) }
        let parentID = LocalID(parent)
        if let key = mergedOf[parentID], let item = items[key] {
            switch item.progress {
            case .blocked: return nil
            case .active(.staged(_, let path), _): return path + "/" + entry.name
            default: break
            }
        }
        return deletionPath(parentID).map { $0 + "/" + entry.name }
    }

    /// A split file follows its original folder until the download lands.
    private func splitPath(_ source: LocalID) -> String? {
        guard let entry = local.items[source.value]?.entry else { return nil }
        guard let parent = entry.parent else { return absolute(entry.name) }
        guard let key = mergedOf[LocalID(parent)] else { return local.items[source.value].map { absolute($0.path) } }
        guard case .folder = placement(in: key.value), let path = destination(key) else { return nil }
        return path + "/" + entry.name
    }

    private func noteWritten(_ key: PlanID, at path: String) {
        guard let item = items[key], let current = LocalFS.status(path),
            current.kind == (item.entry.isFolder ? .folder : .file)
        else {
            block(key)
            return
        }
        advance(key, to: .ready(current.stat, .written))
    }

    private func block(_ key: PlanID, _ reason: String? = nil) {
        items[key] = items[key]?.with(.blocked)
        if let reason { log(SyncEvent(.skipped, display(key.value), reason)) }
    }

    private func advance(_ key: PlanID, to next: SyncProgress.Local) {
        guard let item = items[key] else { return }
        items[key] = item.with(item.progress.advancing(to: next))
    }

    // MARK: 1. The folder: moves, deletions, new folders

    func arrangeFolder() throws {
        reportPlan()
        // Move what moves out of the way first (deepest first, so nothing moves under it),
        // so swaps and moves into folders that are about to be created work.
        let moving = order.compactMap { key -> (key: PlanID, source: LocalID, path: String)? in
            guard case .move(let source) = items[key]?.progress.local, let path = local.items[source.value]?.path else {
                return nil
            }
            return (key, source, path)
        }.sorted { $0.path.depth > $1.path.depth }
        let doomed = local.items.filter { id, item in
            mergedOf[LocalID(id)] == nil && item.source == .scanned
        }.sorted { $0.value.path.depth > $1.value.path.depth }
        let removedFiles = doomed.compactMap { id, item -> (LocalID, String)? in
            item.entry.isFolder ? nil : (LocalID(id), item.path)
        }
        let staging = try StagingPlan(removedFiles + moving.map { ($0.source, $0.path) }, in: folder)
        try folder.beginStaging(staging.journal)
        for (key, source, path) in moving {
            let from = absolute(path)
            guard let to = staging.paths[source] else { throw ATDriveError.integrity("missing staged move") }
            // Moving children can change a folder's timestamps. A file, though,
            // must still be the one we scanned before awaiting the drive.
            guard let item = local.items[source.value],
                LocalFS.matches(from, isFolder: item.entry.isFolder, scanned: item.stat)
            else {
                block(key, "it changed here since; trying again")
                continue
            }
            if LocalFS.move(from, to: to) {
                advance(key, to: .staged(source, at: to))
            } else {
                block(key, "couldn't move it (\(LocalFS.errorDescription()))")
            }
        }
        // Delete what's gone: deepest first, and only if unchanged since the folder was listed.
        let doomedSet = Set(doomed.map(\.key))
        for (localID, item) in doomed {
            let entry = item.entry
            let relative = item.path
            let scanned = item.stat
            guard let path = deletionPath(LocalID(localID)),
                LocalFS.matches(path, isFolder: entry.isFolder, scanned: scanned)
            else { continue }
            let removed: Bool
            if entry.isFolder {
                removed = LocalFS.removeFolder(path)
            } else if let old = staging.paths[LocalID(localID)], let digest = entry.sha256 {
                removed = ScannedFile(stat: scanned, digest: digest).retire(path, staging: old)
            } else {
                continue
            }
            guard removed else {
                // Usually ignored files (never deleted): the folder stays here, and stays deleted
                // on the drive unless something that isn't ignored is put in it.
                if entry.isFolder, LocalFS.isFolder(path) {
                    log(
                        SyncEvent(
                            .skipped, "/" + relative,
                            "deleted on the drive, but kept here: there are ignored files in it"))
                }
                continue
            }
            deletedHere.insert(LocalID(localID))
            if let parent = entry.parent, doomedSet.contains(parent) { continue }
            log(SyncEvent(.deletedHere, "/" + relative))
            changes += 1
        }

        // Walk even unchanged folders: a failed move blocks their entire subtree.
        for key in order {
            guard let item = items[key], let target = destination(key) else {
                block(key)
                continue
            }
            switch item.progress.local {
            case .staged(let source, let from):
                guard let observed = local.items[source.value] else {
                    block(key)
                    continue
                }
                let scanned = observed.stat.ignoringChangeTime
                let original = observed.path
                guard LocalFS.matches(from, isFolder: item.entry.isFolder, scanned: scanned),
                    LocalFS.move(from, to: target)
                else {
                    block(key, "couldn't move it into place (\(LocalFS.errorDescription()))")
                    continue
                }
                // A rename changes ctime, but says nothing about the bytes. Only
                // trust a new stat for replacement after checking those bytes.
                if item.entry.isFolder {
                    noteWritten(key, at: target)
                } else if observed.entry.sha256 != item.entry.sha256 {
                    guard let moved = LocalFS.status(target), moved.kind == .file,
                        let expected = observed.entry.sha256,
                        LocalFS.hasDigest(expected, at: target), LocalFS.status(target)?.stat == moved.stat
                    else {
                        block(key, "it changed here since; trying again")
                        continue
                    }
                    advance(key, to: .replace(moved.stat))
                } else {
                    // In a rename-only pass, let the next scan verify the contents.
                    advance(key, to: .ready(scanned, .scanned))
                }
                log(SyncEvent(.movedHere, "/" + original, display(key.value)))
            case .createFolder:
                guard LocalFS.makeFolder(target) else {
                    block(key, "couldn't create it (\(LocalFS.errorDescription()))")
                    continue
                }
                noteWritten(key, at: target)
                log(SyncEvent(.createdFolderHere, display(key.value)))
            default: continue
            }
            changes += 1
        }
        if !staging.journal.isEmpty { try folder.recoverStaging() }
    }

    // MARK: 2. The drive: new things, edits, moves, then deletions

    /// Who shared the read-only folder a node (or new child of `parent`) is in, if it's in one.
    private func readOnlyOwner(of id: String?) -> String? {
        guard let id else { return nil }
        let mount = NodeID.split(id).mount ?? (snapshot.mounts[id] != nil ? id : nil)
        guard let mount, let state = snapshot.mounts[mount], state.readOnly else { return nil }
        return state.owner
    }

    /// A held parent may only have its checkpoint ID. Any other parent
    /// must have finished its remote step before a child can use that ID.
    private func remoteParent(in parent: String?) -> SyncIdentities.Parent? {
        switch placement(in: parent) {
        case .root: return .root
        case .blocked: return nil
        case .folder(let key):
            guard
                plan.held.contains(key.value)
                    || (items[key]?.progress.remote == .ready && identities[key] != nil)
            else { return nil }
            return identities.parent(key)
        }
    }

    func updateDrive() async throws {
        for key in order {
            try Task.checkCancellation()
            guard let item = items[key] else { continue }
            let entry = item.entry
            guard let parent = remoteParent(in: entry.parent) else {
                block(key)
                continue
            }
            switch item.progress.remote {
            case .waitingForParent:
                items[key] = item.with(item.progress.finishingRemote())
                continue
            case .write: break
            case .ready, nil: continue
            }
            // (Someone else's share itself is a record of yours: it can move. Its name is put
            // back before this: `ReadOnlyFolders.named`.)
            let inside = identities[key].flatMap { NodeID.split($0.id).mount }
            if let owner = readOnlyOwner(of: parent.value) ?? readOnlyOwner(of: inside) {
                // Shared with this account, read-only: the change stays here, never uploaded.
                block(key, "read-only, shared by \(owner)")
                continue
            }
            if case .ready(let stat, _) = item.progress.local,
                !LocalFS.matches(absolute(item.path), isFolder: entry.isFolder, scanned: stat)
            {
                block(key, "it changed here since; trying again")
                continue
            }
            let target = parent.value.flatMap { snapshot.mounts[$0] != nil ? $0 : NodeID.split($0).mount }
            let action = SyncRemoteAction.plan(
                entry, existing: identities[key], original: remote.entries[key.value], destination: target)
            guard let written = try await perform(action, for: key, in: parent, name: entry.name) else { continue }
            wroteRemote = true
            try identities.remember(written, as: key)
            let events = action.events(in: remote.tree, destination: display(key.value))
            events.forEach(log)
            changes += events.count
            items[key] = item.with(item.progress.finishingRemote())
        }
        try Task.checkCancellation()
        try await removeObsoleteNodes()
    }

    private func perform(
        _ action: SyncRemoteAction, for key: PlanID, in parent: SyncIdentities.Parent, name: String
    ) async throws -> Node? {
        switch action {
        case .spaceChanged:
            block(key, "its space changed since the scan; trying again")
            return nil
        case .createFolder:
            return try await drive.createFolder(named: name, in: parent.value)
        case .upload:
            return try await upload(key, as: name, in: parent)
        case .update(let existing, _):
            return try await upload(key, as: name, in: parent, replacing: existing)
        case .move(let existing):
            do {
                return try await drive.moveWithinSpace(existing, to: parent.value, as: name)
            } catch let error as ATDriveError {
                guard case .notFound = error else { throw error }
                logFailure(error, during: "move sync item")
                block(key, "it was deleted on the drive meanwhile")
                return nil
            }
        }
    }

    private func removeObsoleteNodes() async throws {
        // A missing source may have a new destination elsewhere, even after
        // restarting a partial transfer. Keep the old bytes until all local
        // changes have been scanned and every upload has landed.
        guard local.status == .complete,
            !items.values.contains(where: {
                if case .blocked = $0.progress { return true }
                return false
            })
        else { return }

        // Deleted here: delete on the drive, along with anything ignored inside deleted folders.
        // A folder that still holds something kept (whose move was skipped) waits for next time.
        let missing = Set(remote.entries.keys.filter { plan.merged[$0] == nil })
        let protected = missing.filter { snapshot.mounts[$0] == nil && readOnlyOwner(of: $0) != nil }
        let doomed = SyncDeletions.removable(
            missing.subtracting(protected), retaining: plan.merged.keys, identities: identities)
        for id in protected.sorted() {
            guard remote.entries[id]?.parent.map(missing.contains) != true,
                let owner = readOnlyOwner(of: id), let node = identities[PlanID(id)]
            else { continue }
            log(SyncEvent(.skipped, remote.tree.path(of: node).description,
                "read-only, shared by \(owner): not deleted from the drive"))
        }
        guard !doomed.isEmpty else { return }
        let deletions = SyncDeletions(doomed, in: remote.tree) { id in
            guard remote.entries[id] == nil, !remote.unknown.contains(id) else { return false }
            if let mount = NodeID.split(id).mount, let state = snapshot.mounts[mount] {
                return !state.readOnly && !state.isHeld
            }
            return true
        }
        // Resolve every replacement ID before the first write. Only outermost
        // deletions need paths, always from the original tree.
        let ordered = try deletions.ordered.map { id in
            guard let current = identities[PlanID(id)] else { throw ATDriveError.notFound(id) }
            return current
        }
        let paths = try deletions.roots.map { id in
            guard let original = remote.tree.nodes[id] else { throw ATDriveError.notFound(id) }
            return remote.tree.path(of: original).description
        }
        // A multi-space deletion may commit in one space before another fails.
        wroteRemote = true
        try await drive.delete(ordered)
        deletedThere = Set(deletions.ordered)
        for path in paths.sorted() {
            log(SyncEvent(.deletedFromDrive, path))
            changes += 1
        }
    }

    /// Uploads a merged item's local file. `nil` (and the item is left for next time) if the
    /// file can't be read, e.g. because it was deleted since the folder was listed.
    private func upload(
        _ key: PlanID, as name: String, in parent: SyncIdentities.Parent, replacing existing: Node? = nil
    )
        async throws -> Node?
    {
        let stat: FileStat
        switch items[key]?.progress.local {
        case .split(_, let scanned), .ready(let scanned, _): stat = scanned
        default:
            block(key)
            return nil
        }
        do {
            guard let path = filePath(key), let digest = items[key]?.entry.sha256,
                let source = try SyncUpload(from: path, scanned: stat, digest: digest, folder: folder)
            else {
                block(key, "it changed here since; trying again")
                return nil
            }
            defer { source.remove() }
            let node = try await drive.upload(
                source.file, as: name, in: parent.value, replacing: existing, modified: source.modified, known: known)
            for chunk in node.record.chunks ?? [] { known.insert(chunk.cid) }
            return node
        } catch where Self.isLocal(error) {
            logFailure(error, during: "read upload source")
            block(key, "couldn't read it (\(error.localizedDescription))")
            return nil
        }
    }

    /// A problem with a file on this computer (gone, unreadable, disk full), not the network.
    private static func isLocal(_ error: Error) -> Bool {
        error is CocoaError || (error as NSError).domain == NSPOSIXErrorDomain
    }

    // MARK: 3. Downloads

    private func filePath(_ key: PlanID) -> String? {
        switch items[key]?.progress.local {
        case .split(let source, _): return splitPath(source)
        case .ready, .replace: return destination(key)
        default: return nil
        }
    }

    func download() async throws {
        let replacements = order.compactMap { key -> (PlanID, String)? in
            guard let item = items[key], case .replace = item.progress.local else { return nil }
            return (key, item.path)
        }
        let staging = try StagingPlan(replacements, in: folder)
        try folder.beginStaging(staging.journal)
        let copies = Dictionary(plan.splitFrom.map { (PlanID($1), PlanID($0)) }, uniquingKeysWith: { a, _ in a })
        for (index, key) in order.enumerated() {
            try Task.checkCancellation()
            let expected: FileStat?
            switch items[key]?.progress.local {
            case .download: expected = nil
            case .replace(let stat): expected = stat
            default: continue
            }
            guard let node = identities[key], let target = destination(key) else {
                block(key)
                continue
            }
            try FileManager.default.createDirectory(atPath: folder.downloads, withIntermediateDirectories: true)
            let scratch = "\(folder.downloads)/\(index)"
            // The copy here, changed since the last pass or not, holds what the two versions
            // share: only the rest is fetched. It's left alone until the new one replaces it.
            let previous = filePath(copies[key] ?? key).map { URL(fileURLWithPath: $0) }
            do {
                try await drive.download(node, to: URL(fileURLWithPath: scratch), previous: previous)
            } catch let error as ATDriveError {
                logFailure(error, during: "download sync item")
                block(key, error.description)
                continue
            } catch where Self.isLocal(error) {
                logFailure(error, during: "save sync download")
                block(key, "couldn't save it (\(error.localizedDescription))")
                continue
            }
            defer { folder.discardFileIfPresent(scratch) }
            try Task.checkCancellation()

            // Recheck the parent after the network wait, before any placement.
            guard destination(key) == target else {
                block(key, "its folder changed here since; trying again")
                continue
            }
            // Edited in both places: the local file becomes the conflicted copy.
            if let copy = copies[key] {
                guard case .split(let source, let stat) = items[copy]?.progress.local,
                    let from = splitPath(source), let copyTarget = destination(copy)
                else {
                    block(key)
                    continue
                }
                guard LocalFS.matches(from, isFolder: false, scanned: stat), LocalFS.move(from, to: copyTarget) else {
                    block(key, "it changed again here; trying again")
                    block(copy)
                    continue
                }
                noteWritten(copy, at: copyTarget)
            }

            if let expected {
                guard let source = plan.localSource[key.value], let digest = local.items[source]?.entry.sha256,
                    let old = staging.paths[key],
                    ScannedFile(stat: expected, digest: digest).retire(target, staging: old, replacingWith: scratch)
                else {
                    block(key, "couldn't safely replace it; trying again")
                    continue
                }
            } else if !LocalFS.move(scratch, to: target) {
                block(key, LocalFS.exists(target) ? "something else is there now" : LocalFS.errorDescription())
                continue
            }
            noteWritten(key, at: target)
            log(SyncEvent(.downloaded, display(key.value)))
            changes += 1
        }
        if !staging.journal.isEmpty { try folder.recoverStaging() }
    }

    // MARK: Result

    /// What both sides now agree on: everything that got all the way there, plus the last
    /// sync's view of anything that didn't (so the next pass picks it up where this one left).
    func agreedItems(keepingFolders: Set<String>, now: Date) -> [String: SyncState.Item] {
        var items: [String: SyncState.Item] = [:]
        for (id, previous) in base.items {
            if plan.merged[id] == nil {
                let goneHere =
                    local.items[id] == nil || deletedHere.contains(LocalID(id)) || mergedOf[LocalID(id)] != nil
                let goneThere = remote.entries[id] == nil || deletedThere.contains(id)
                if goneHere && goneThere { continue }
            }
            // A later upload might have failed. Keep the last agreed bytes and
            // stat, but the copied node and its parent already have new IDs.
            guard let node = identities.current(PlanID(id)),
                let parent = identities.parent(previous.parent.map(PlanID.init))
            else { continue }
            items[node.value] = previous.relocated(to: parent.value, preservingSource: keepingFolders.contains(id))
        }
        let recently = Int64((now.timeIntervalSince1970 - 2) * 1_000_000_000)
        for key in order {
            guard let item = self.items[key] else { continue }
            let entry = item.entry
            guard let stat = item.progress.agreedStat(isFolder: entry.isFolder, recently: recently),
                let nodeID = identities.current(key), let parent = remoteParent(in: entry.parent)
            else { continue }
            items[nodeID.value] = SyncState.Item(
                parent: parent.value, name: entry.name,
                contents: entry.isFolder ? .folder() : .file(sha256: identities[key]?.record.sha256 ?? entry.sha256),
                stat: stat)
        }
        return items
    }
}

extension FolderSync {
    /// Whether `path` is a folder `atdrive sync` keeps in sync with `drive`: its `.atdrive` state
    /// says so.
    public static func isSynced(_ path: String, with drive: Drive) -> Bool {
        do {
            guard let state = try StateFolder(root: path).load() else { return false }
            return state.owner == drive.owner && state.space == drive.space
        } catch {
            logFailure(error, during: "read sync state")
            return false
        }
    }
}
