import Crypto
import Foundation

/// A drive: one atproto space holding one record per file or folder, with file contents
/// stored as chunked blobs. Everything here works by node ID; `DriveTree` maps paths to IDs.
///
/// Every write also records a version of what it changed, in the same transaction: that's the
/// drive's history (`DriveHistory`; restoring, purging and pruning are in `History.swift`).
///
/// A drive is plain or encrypted (`DriveMode`), and that can change (`Encryption.swift`). A device
/// finds out which when it opens the drive (`open`, in `DriveKeys.swift`); until then nothing can
/// be written. On an encrypted drive, records are sealed and file contents encrypted with the
/// drive's keyring (`StoredRecords.swift`), which the device unwraps from its own device record;
/// without it, everything sealed reads as unreadable, and writes fail.
///
/// One `Drive` is one space. A drive made of several spaces (shared folders mounted in it) is
/// several of these, each with its own mode, keys, history and change feed.
public final class Drive: Sendable {
    public let client: XRPCClient
    /// DID of the account that owns the drive (and, for now, the only one writing to it).
    public let owner: String
    /// The space's URI.
    public let space: String
    /// How file contents are cut into chunks (each encrypted and stored as a blob), how many move
    /// at once, and how long a chunk list a record holds.
    public let transfers: TransferOptions
    /// Recorded on every change this makes (`VersionRecord.device`).
    public let device: String
    /// Where new IDs (and so the times of changes) come from.
    public let tids: TIDSource
    /// The drive's mode and keys on this device, and this device. They can change while the drive
    /// is open: encryption turned on or off, or another device rotating the keyring
    /// (`refreshKeys`).
    let keys: Locked<DriveKeys>
    /// Saves this device's identity when what it trusts changes (`DeviceTrust`).
    let saveIdentity: (@Sendable (DeviceIdentity) -> Void)?

    public typealias Progress = @Sendable (_ bytesDone: Int, _ bytesTotal: Int) -> Void

    /// `identity` is this device, to open an encrypted drive with (`open`) and to save when what
    /// it trusts changes (`saveIdentity`). `mode`, if given, is used without opening the drive;
    /// so is `keyring`, which also makes it encrypted.
    public convenience init(
        client: XRPCClient, owner: String, key: String = Lexicon.defaultDriveKey,
        transfers: TransferOptions = .standard, device: String = DeviceName.current, tids: TIDSource = .system,
        identity: DeviceIdentity? = nil, mode: DriveMode? = nil, keyring: Keyring? = nil,
        saveIdentity: (@Sendable (DeviceIdentity) -> Void)? = nil
    ) {
        self.init(
            client: client, owner: owner,
            space: XRPCClient.spaceURI(authority: owner, type: Lexicon.driveSpace, key: key), transfers: transfers,
            device: device, tids: tids,
            keys: DriveKeys(mode: mode, keyring: keyring, identity: identity),
            saveIdentity: saveIdentity)
    }

    /// The drive in `space` (any of `owner`'s, such as a shared folder), read and written with
    /// `client`: the owner's own session, or a credential for another account's space
    /// (`SpaceCredentials`).
    public convenience init(
        client: XRPCClient, owner: String, space: String, transfers: TransferOptions = .standard,
        device: String = DeviceName.current, tids: TIDSource = .system, identity: DeviceIdentity? = nil,
        mode: DriveMode? = nil, keyring: Keyring? = nil
    ) {
        self.init(
            client: client, owner: owner, space: space, transfers: transfers, device: device, tids: tids,
            keys: DriveKeys(mode: mode, keyring: keyring, identity: identity),
            saveIdentity: nil)
    }

    private init(
        client: XRPCClient, owner: String, space: String, transfers: TransferOptions, device: String,
        tids: TIDSource, keys: DriveKeys, saveIdentity: (@Sendable (DeviceIdentity) -> Void)?
    ) {
        self.client = client
        self.owner = owner
        self.space = space
        self.transfers = transfers
        self.device = device
        self.tids = tids
        self.keys = Locked(keys)
        self.saveIdentity = saveIdentity
    }

    /// The logged-in account's drive, as `identity` (this device). It can't be written to until
    /// it's opened (`open`).
    public convenience init(
        session: SessionManager, transport: any HTTPTransport = URLSessionTransport(),
        identity: DeviceIdentity? = nil, saveIdentity: (@Sendable (DeviceIdentity) -> Void)? = nil
    ) async {
        let current = await session.session
        self.init(
            client: XRPCClient(service: current.service, session: session, transport: transport),
            owner: current.did, device: identity?.name ?? DeviceName.current, identity: identity,
            saveIdentity: saveIdentity)
    }

    /// Whether the drive is encrypted, as far as this device knows: `nil` until it's opened.
    public var mode: DriveMode? { keys.value.mode }

    /// An encrypted drive's keyring on this device: `nil` until it's unlocked, and on a plain
    /// drive.
    public var keyring: Keyring? { keys.value.keyring }

    /// This device, with what it now trusts.
    public var identity: DeviceIdentity? { keys.value.identity }

    // MARK: Reading

    /// Every file and folder in the drive. An empty drive (or one never written to) is empty.
    /// Records this device can't read are in the tree's `unreadable`.
    public func tree() async throws -> DriveTree {
        guard let nodes = try await listCollection(Lexicon.node) else { return DriveTree([]) }
        var entries = nodes.map { readNode(id: $0.rkey, cid: $0.cid, value: $0.value) }
        // Files whose chunk lists continue in `chunks` records: those are listed (after the
        // nodes, so they're there for every node listed) only when there are any.
        let incomplete = entries.indices.filter {
            if case .unreadable(let record) = entries[$0], record.reason == .incomplete { return true }
            return false
        }
        if !incomplete.isEmpty, let listed = try await listCollection(Lexicon.chunks) {
            var continuations: [String: JSONValue] = [:]
            for record in listed { continuations[record.rkey] = record.value }
            for index in incomplete {
                let node = nodes[index]
                entries[index] = readNode(id: node.rkey, cid: node.cid, value: node.value, continuations: continuations)
            }
        }
        return DriveTree(entries)
    }

    /// Every record in a collection, pages followed to the end; `nil` if the drive has no repo.
    private func listCollection(_ collection: String) async throws -> [XRPCClient.SpaceRecordPage<JSONValue>.Record]? {
        var records: [XRPCClient.SpaceRecordPage<JSONValue>.Record] = []
        var cursor: String?
        repeat {
            let page: XRPCClient.SpaceRecordPage<JSONValue>
            do {
                page = try await client.listRawSpaceRecords(
                    space: space, repo: owner, collection: collection, cursor: cursor)
            } catch let error as XRPCError where Self.isMissing(error) {
                return nil
            }
            records += page.records
            cursor = page.records.isEmpty ? nil : page.cursor
        } while cursor != nil
        return records
    }

    // MARK: Following changes

    /// Every write since `revision`, in every collection, in order (pages followed to the end),
    /// and the commit the drive is now at: `nil` if the drive has no repo (gone, or never
    /// written to). The feed may have been compacted: `DriveSnapshot` checks that it connects.
    public func changes(since revision: String) async throws -> DriveChanges {
        var ops: [RepoOp] = []
        var cursor: String?
        while true {
            let page: RepoOpsPage
            do {
                page = try await client.listRepoOps(space: space, repo: owner, since: revision, cursor: cursor)
            } catch let error as XRPCError where Self.isMissing(error) {
                return DriveChanges(ops: [], commit: nil)
            }
            ops += page.ops
            // Every page carries the current commit; the feed ends at the page with no cursor.
            guard let next = page.cursor, !page.ops.isEmpty else {
                return DriveChanges(ops: ops, commit: page.commit)
            }
            cursor = next
        }
    }

    /// Brings a snapshot of the drive up to date: applies the changes since its revision, which
    /// is one request when nothing changed. Lists the whole drive instead when there's no
    /// snapshot (or revision), when the change feed doesn't connect to it or the server refuses
    /// it, and when the records stop matching the commit (a compacted feed can hide writes).
    /// While a listing itself doesn't match (say the server hashes differently), it also lists
    /// once per process and every hour (see `DriveSnapshot.needsFullListing`).
    ///
    /// A drive that's gone comes back as a snapshot with no revision: callers that have synced
    /// before must not take that for an empty drive.
    ///
    /// If the settings or this device's record changed (encryption was turned on or off, or
    /// another device rotated the keyring), the drive is opened again first, and every record is
    /// read again as the drive now reads them (`refreshKeys`).
    ///
    /// A drive served at an older revision than `snapshot`'s throws `DriveRolledBack`: the PDS
    /// (or a backup it was restored from) playing back an old copy, which would undo what
    /// changed since. Revisions only go forward. This catches it on a device that saw the newer
    /// one, not on one that didn't, nor one record rolled back alone (PLAN.md, "Rollback").
    public func update(_ snapshot: DriveSnapshot?, now: Date = Date()) async throws -> DriveSnapshot {
        var updated = try await fetch(snapshot, now: now)
        if let seen = snapshot?.revision, let served = updated.revision, served < seen {
            throw DriveRolledBack(seen: seen, served: served)
        }
        try await refreshKeys(seeing: updated)
        if updated.revision != nil, updated.readState != keys.value.readState {
            updated = try await listEverything(now: now)
        }
        return updated
    }

    private func fetch(_ snapshot: DriveSnapshot?, now: Date) async throws -> DriveSnapshot {
        guard var snapshot, let revision = snapshot.revision, !snapshot.needsFullListing(at: now),
            snapshot.readState == keys.value.readState
        else {
            return try await listEverything(now: now)
        }
        do {
            try snapshot.apply(try await changes(since: revision), strict: true, reading: self)
            return snapshot
        } catch let error where error is ChangeFeedGap || Self.isRefusal(error) {
            return try await listEverything(now: now)
        }
    }

    /// The whole drive, every collection, read from scratch: in one request where the host can
    /// send the whole repo (`getRepo`), else listed. It's kept even if it doesn't match the
    /// commit, as `mismatch`: reading again wouldn't help.
    public func listEverything(now: Date = Date()) async throws -> DriveSnapshot {
        do {
            let archive = try await client.getSpaceRepo(space: space, repo: owner)
            return DriveSnapshot(
                listing: archive.records.map { ($0.collection, $0.rkey, $0.cid, $0.value) }, commit: archive.commit,
                atCommit: true, listedAt: now, reading: self)
        } catch let error as XRPCError where Self.isMissing(error) {
            return DriveSnapshot(listedAt: now)
        } catch let error where XRPCClient.cantGetRepo(error) {
            return try await listPageByPage(now: now)
        }
    }

    /// The whole drive listed page by page. Writes made while listing are caught up on with the
    /// change feed, so the snapshot is exactly at a revision.
    func listPageByPage(now: Date) async throws -> DriveSnapshot {
        var problem = ChangeFeedGap(description: "the drive kept changing while it was listed")
        for _ in 0..<3 {
            guard let commit = try await client.latestSpaceCommit(space: space, repo: owner) else {
                return DriveSnapshot(listedAt: now)
            }
            var listing: [(collection: String, rkey: String, cid: String, value: JSONValue?)] = []
            var cursor: String?
            repeat {
                let page: XRPCClient.SpaceRecordPage<JSONValue>
                do {
                    page = try await client.listRawSpaceRecords(
                        space: space, repo: owner, collection: nil, cursor: cursor)
                } catch let error as XRPCError where Self.isMissing(error) {
                    return DriveSnapshot(listedAt: now)
                }
                listing += page.records.map { ($0.collection ?? Lexicon.node, $0.rkey, $0.cid, $0.value) }
                cursor = page.records.isEmpty ? nil : page.cursor
            } while cursor != nil
            var snapshot = DriveSnapshot(listing: listing, commit: commit, listedAt: now, reading: self)
            do {
                try snapshot.apply(try await changes(since: commit.rev), strict: false, reading: self)
                return snapshot
            } catch let gap as ChangeFeedGap {
                problem = gap
            }
        }
        throw problem
    }

    static func isMissing(_ error: XRPCError) -> Bool {
        error.error == "SpaceNotFound" || error.error == "RepoNotFound"
    }

    /// The server answered, but not with changes we could use (e.g. a revision it no longer
    /// knows). Network trouble isn't one of these: a full listing would fail the same way.
    private static func isRefusal(_ error: Error) -> Bool {
        if error is XRPCError { return true }
        if case .unexpectedResponse? = error as? ATDriveError { return true }
        return false
    }

    /// Streams a file's contents in order, decrypted, verifying every chunk (its CID, then that
    /// it decrypts with its ID) and the whole file (its SHA-256, from the sealed record).
    ///
    /// `previous` is a local file that may hold an older version of it (a synced copy, say): the
    /// chunks the two share are read from there instead of fetched (see `LocalChunks`). The rest
    /// are fetched `transfers.parallel` at a time.
    public func read(
        _ node: Node, previous: URL? = nil, progress: Progress? = nil, into write: (Data) throws -> Void
    ) async throws {
        guard !node.isFolder else { throw ATDriveError.isAFolder(node.name) }
        let chunks = node.record.chunks ?? []
        let total = node.record.size ?? 0
        var local: LocalChunks?
        if let previous, let scheme = chunkScheme(of: chunks) {
            local = await LocalChunks(of: previous, wanted: chunks, scheme: scheme, chunking: transfers.chunking)
        }
        var hasher = SHA256()
        var done = 0
        try await readChunks(chunks, of: node.name, local: local) { data in
            hasher.update(data: data)
            try write(data)
            done += data.count
            progress?(done, total)
        }
        guard done == total else {
            throw ATDriveError.integrity("\(node.name) is \(done) bytes, expected \(total)")
        }
        if let expected = node.record.sha256, hasher.finalize().hexString != expected {
            throw ATDriveError.integrity("\(node.name) doesn't match its SHA-256")
        }
    }

    /// Downloads a file to `destination`, replacing it atomically, and restores its
    /// modification time. A failed download leaves nothing behind.
    ///
    /// `previous` is a local file that may hold an older version (often `destination` itself):
    /// only the chunks it doesn't have are fetched (see `read`). It's left as it is: the new
    /// contents go to a file beside `destination`, which replaces it once complete.
    public func download(_ node: Node, to destination: URL, previous: URL? = nil, progress: Progress? = nil)
        async throws
    {
        // A short name even for a destination already at NAME_MAX. Keep the
        // descriptor we exclusively created so overlapping downloads never
        // truncate or remove one another's work.
        let partial = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString)\(SyncIgnore.partialSuffix)")
        let handle = try createPartial(at: partial)
        // Close even if reading failed. When both fail, preserve the read error.
        let download = await attempt {
            try await read(node, previous: previous, progress: progress) { try handle.write(contentsOf: $0) }
        }
        let closed = Result { try handle.close() }
        do {
            try download.get()
            try closed.get()
            if let modified = node.record.modifiedDate {
                do {
                    try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: partial.path)
                } catch {
                    logFailure(error, during: "Restore downloaded file time")
                }
            }
            try Task.checkCancellation()
            try replace(destination, with: partial)
        } catch {
            if case .failure = download, case .failure(let closeError) = closed {
                logFailure(closeError, during: "Close incomplete download")
            }
            logFailure(error, during: "Download file")
            if unlink(partial.path) != 0, errno != ENOENT {
                logFailure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO), during: "Remove incomplete download")
            }
            throw error
        }
    }

    /// The revision (TID) of the latest change to the drive, or `nil` if nothing has ever been
    /// written. To follow changes, use `update` (or `changes(since:)`) instead.
    public func latestRevision() async throws -> String? {
        try await client.latestSpaceRevision(space: space, repo: owner)
    }

    // MARK: Writing

    /// The drive's settings, or `nil` if it has none (it doesn't exist) or they can't be read
    /// here (see `readSettings`).
    public func settings() async throws -> DriveSettings? {
        try await settingsRecord(markers: false).flatMap { readSettings($0.value) }
    }

    /// The settings record as stored, or `nil` if there's none: no settings means no drive
    /// (creating one writes them first).
    ///
    /// `markers`: whether to read the markers beside it too, which changing the settings needs
    /// (`applyChangingSettings`). That takes every page of the collection, and a PDS sends a
    /// cursor with every page that isn't empty, so it's one more request than finding the
    /// settings record, on every command and every shared folder. Just reading the settings
    /// (opening the drive) stops once it has the record.
    func settingsRecord(markers readMarkers: Bool = true) async throws -> SettingsRecord? {
        var found: (cid: String, value: JSONValue?)?
        var markers: [String] = []
        var cursor: String?
        repeat {
            let page: XRPCClient.SpaceRecordPage<JSONValue>
            do {
                page = try await client.listRawSpaceRecords(
                    space: space, repo: owner, collection: Lexicon.settings, cursor: cursor)
            } catch let error as XRPCError where Self.isMissing(error) {
                return nil
            }
            for record in page.records {
                if record.rkey == Lexicon.settingsKey {
                    found = (record.cid, record.value)
                } else if record.rkey.hasPrefix(SettingsRecord.markerPrefix) {
                    markers.append(record.rkey)
                }
            }
            if !readMarkers, found != nil { break }
            cursor = page.records.isEmpty ? nil : page.cursor
        } while cursor != nil
        return found.map { SettingsRecord(cid: $0.cid, value: $0.value, markers: readMarkers ? markers.sorted() : nil) }
    }

    /// Writes `writes`, which change the settings record to `generation`, as one transaction
    /// that fails if another device changed the settings since `read` was read. Throws
    /// `DriveAccessError.settingsChanged` then, and nothing is written: read them again, and
    /// decide again.
    ///
    /// The PDS has no compare-and-swap, so the transaction makes one: it also creates a marker
    /// record next to the settings, keyed by the new generation (`generation-<n>`), and deletes
    /// the markers that were there when `read` was read. Two devices that read the same settings
    /// create the same marker, and the second one's transaction fails; one that read settings
    /// replaced since deletes a marker that's gone, and fails too. (A drive written to before
    /// markers existed has none to delete, the first time.)
    @discardableResult
    func applyChangingSettings(_ writes: [SpaceWrite], generation: Int, read: SettingsRecord) async throws
        -> [String?]
    {
        var all = writes
        all.append(
            .create(
                collection: Lexicon.settings, rkey: SettingsRecord.marker(generation),
                value: .object(["$type": .string(Lexicon.settings)])))
        guard let markers = read.markers else {
            preconditionFailure("changing the settings needs them read with their markers")
        }
        all += markers.map { .delete(collection: Lexicon.settings, rkey: $0) }
        do {
            return try await apply(all)
        } catch let error as XRPCError where Self.isRace(error) {
            throw DriveAccessError.settingsChanged
        }
    }

    @discardableResult
    public func createFolder(named name: String, in parent: String?) async throws -> Node {
        try DrivePath.validate(name: name)
        let folder = NodeRecord(name: name, parent: parent, kind: .folder)
        return try await commit(change(.create, node: tids.next(), record: folder, prev: nil))
    }

    /// Uploads a local file as `name` inside `parent`. Pass `replacing` to overwrite an existing
    /// file in place (it keeps its ID, so other devices see an edit rather than a new file).
    /// The recorded modification time is `modified`, or else the local file's.
    ///
    /// The file is cut where its contents say (`Chunker`), so an edit changes only the chunks
    /// around it. Chunks a record in the drive already references (`known`: their CIDs, as
    /// `DriveSnapshot.chunkCIDs` or `DriveTree.chunkCIDs` give them) aren't uploaded again, so a
    /// new version costs only what changed, and a copy of a file in the drive costs nothing. The
    /// rest go up `transfers.parallel` at a time (see `store`). Writing the node comes last, so
    /// an upload that's interrupted leaves the file as it was.
    ///
    /// A chunk reused that way can be deleted before the node is written, by another device
    /// pruning or purging the last record that had it. The PDS then refuses the write, and the
    /// chunks it reused are uploaded, and the write tried, once more.
    @discardableResult
    public func upload(
        _ file: URL, as name: String, in parent: String?, replacing existing: Node? = nil,
        modified: Date? = nil, known: Set<String> = [], progress: Progress? = nil
    ) async throws -> Node {
        try DrivePath.validate(name: name)
        if let existing, existing.isFolder { throw ATDriveError.isAFolder(existing.name) }
        let modified =
            try modified ?? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        let progress = progress.map(Self.monotonic)
        let contents = try await store(file, known: known, progress: progress)
        do {
            return try await write(contents, as: name, in: parent, replacing: existing, modified: modified)
        } catch where Self.isMissingBlob(error) && !contents.reused.isEmpty {
            try checkCancellation(error)
            logFailure(error, during: "Upload with reused chunks")
            let known = known.subtracting(contents.reused).union(contents.uploaded)
            let again = try await store(file, known: known, progress: progress)
            return try await write(again, as: name, in: parent, replacing: existing, modified: modified)
        }
    }

    /// Writes a file's node (and version) for contents just stored.
    private func write(
        _ contents: StoredContents, as name: String, in parent: String?, replacing existing: Node?, modified: Date?
    ) async throws -> Node {
        var record = NodeRecord(
            name: name, parent: parent, kind: .file, size: contents.size, sha256: contents.sha256,
            chunks: contents.chunks, modifiedAt: modified)
        guard let existing else {
            return try await commit(
                change(.create, node: tids.next(), record: record, prev: nil, newContents: true),
                using: contents.access)
        }
        record.createdAt = existing.record.createdAt
        let edit = change(
            .edit, node: existing.id, record: record, prev: existing.record.version, newContents: true)
        do {
            return try await commit(edit, using: contents.access)
        } catch let error as XRPCError where error.error == "RecordNotFound" {
            // Deleted elsewhere meanwhile: an edit outlives a delete (`ConflictRules`), so it's
            // written back under its own ID. The delete's version lost the race.
            try checkCancellation(error)
            logFailure(error, during: "Update deleted node")
            return try await commit(edit.retrying(as: .create), using: contents.access)
        }
    }

    /// Whether a local file has the same contents as a file in the drive.
    public func isUnchanged(_ file: URL, comparedTo node: Node) throws -> Bool {
        guard !node.isFolder, let size = node.record.size, let sha256 = node.record.sha256,
            (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue == size
        else { return false }
        return try Self.sha256(of: file) == sha256
    }

    /// A local file's hex SHA-256, as recorded in `NodeRecord.sha256`.
    public static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty { hasher.update(data: data) }
        return hasher.finalize().hexString
    }

    /// Renames and/or moves a file or folder. Folders move with everything inside them. Throws
    /// `notFound` if it was deleted meanwhile: a move doesn't keep something deleted elsewhere
    /// (`ConflictRules`).
    @discardableResult
    public func move(_ node: Node, to parent: String?, as name: String) async throws -> Node {
        try DrivePath.validate(name: name)
        var record = node.record
        record.parent = parent
        record.name = name
        do {
            return try await commit(change(.move, node: node.id, record: record, prev: node.record.version))
        } catch let error as XRPCError where error.error == "RecordNotFound" {
            throw ATDriveError.notFound(node.name)
        }
    }

    /// Writes a node back under its own ID, e.g. a folder deleted elsewhere that something is
    /// being added to here (see `ConflictRules`). Its contents, if a file, must still exist.
    @discardableResult
    public func restore(_ node: Node) async throws -> Node {
        try DrivePath.validate(name: node.name)
        let restore = change(.restore(.create), node: node.id, record: node.record, prev: node.record.version)
        do {
            return try await commit(restore)
        } catch let error as XRPCError where error.error == "RecordAlreadyExists" {
            try checkCancellation(error)
            logFailure(error, during: "Restore existing node")
            return try await commit(restore.retrying(as: .update))
        }
    }

    /// Deletes files and folders, recording each in history (so they're in the trash). To delete
    /// a folder's contents too, include them (see `DriveTree.descendants`), deepest first, so an
    /// interrupted delete leaves no orphans. Anything already deleted elsewhere is skipped.
    public func delete(_ nodes: [Node]) async throws {
        // All the versions first: one delete happens at one moment (see `DriveHistory.sameDeletion`).
        try await delete(nodes, recordedAs: .deleted)
    }

    var spaceKey: String { String(space.split(separator: "/").last!) }

    /// A copy is either a new container or a node read from a specific drive.
    /// Callers cannot supply converted chunks stripped of their write access.
    enum CopySource {
        case folder
        case node(Node, from: Drive)
    }

    /// A move creates a fresh node. A transfer can replace only a previous
    /// copy validated by the plan. Its history and receipt are stamped together.
    func writeCopy(of input: CopySource, in parent: String?, as name: String, to destination: CopyPlan.Write)
        async throws -> Node
    {
        try DrivePath.validate(name: name)
        let access = try keys.value.writable()
        do {
            let copy = try await prepareCopy(input, in: parent, as: name, using: access)
            let write = copyWrite(copy, to: destination)
            try Task.checkCancellation()
            return try await commit(write, using: access)
        } catch {
            logFailure(error, during: "Copy drive node")
            throw error
        }
    }

    /// Copy only the payload and original timestamps. The destination supplies
    /// its own history, transfer receipt and continuation keys.
    private func prepareCopy(
        _ input: CopySource, in parent: String?, as name: String, using access: WritableDrive
    ) async throws -> NodeRecord {
        guard case .node(let node, let source) = input else {
            return NodeRecord(name: name, parent: parent, kind: .folder)
        }
        let reading = try source.keys.value.writable()
        let converting = !node.isFolder && (reading.keyring == nil) != (access.keyring == nil)
        guard converting else { return NodeRecord(copying: node.record, in: parent, as: name) }

        let contents = try await source.withPrivateCopy(of: node) { file in
            try source.keys.value.validate(reading)
            return try await store(file, known: [], progress: nil, using: access)
        }
        try source.keys.value.validate(reading)
        try keys.value.validate(contents.access)
        return NodeRecord(copying: node.record, in: parent, as: name, converted: contents)
    }

    private func copyWrite(_ copy: NodeRecord, to destination: CopyPlan.Write) -> NodeWrite {
        switch destination {
        case .fresh:
            return change(.create, node: tids.next(), record: copy, prev: nil, newContents: true)
        case .create(let id, let origin):
            return change(.create, node: id, record: copy, prev: nil, newContents: true, origin: origin)
        case .replace(let prior):
            return change(
                .edit, node: prior.node.id, record: copy, prev: prior.node.record.version, newContents: true,
                origin: prior.origin)
        }
    }

    struct CopyOrigin {
        let operation: String
        let source: String
        let revision: String

        init(_ node: Node, operation: String, source: String) {
            self.operation = operation
            self.source = source
            revision = node.record.version ?? node.cid
        }

        func receipt(version: String) -> NodeRecord.Transfer {
            NodeRecord.Transfer(operation: operation, source: source, sourceRevision: revision, writtenVersion: version)
        }
    }

    /// Deletes nodes that moved to another space: recorded as `kind` (`.shared` keeps them out of
    /// the trash), everything else as `delete` does.
    func delete(_ nodes: [Node], recordedAs kind: Removal) async throws {
        let changes = nodes.map { removal(of: $0, recordedAs: kind) }
        _ = try await commit(changes)
    }

    // MARK: Writing with history

    /// Create/update always carry a record. A retry can change the required
    /// existence of the node without changing the version or the history event.
    struct NodeWrite: Sendable {
        enum Method: Sendable { case create, update }

        enum Intent {
            case create, edit, move
            case restore(Method)

            var operation: (Method, VersionRecord.Change) {
                switch self {
                case .create: return (.create, .created)
                case .edit: return (.update, .edited)
                case .move: return (.update, .moved)
                case .restore(let method): return (method, .restored)
                }
            }
        }

        fileprivate let method: Method
        let record: NodeRecord
        let versionID: String
        let version: VersionRecord
        let continuations: [[ChunkRef]]
        var node: String { version.node }

        fileprivate func retrying(as method: Method) -> Self {
            Self(method: method, record: record, versionID: versionID, version: version, continuations: continuations)
        }

        fileprivate func saved(cid: String?) throws -> Node {
            guard let cid else { throw ATDriveError.integrity("missing CID for written node") }
            return Node(id: node, cid: cid, record: record)
        }
    }

    enum Removal: Sendable { case deleted, shared }

    enum NodeChange: Sendable {
        case write(NodeWrite)
        case remove(node: String, versionID: String, previous: String?, reason: Removal)

        var node: String {
            switch self {
            case .write(let write): return write.node
            case .remove(let id, _, _, _): return id
            }
        }
    }

    func removal(of node: Node, recordedAs reason: Removal) -> NodeChange {
        .remove(node: node.id, versionID: tids.next(), previous: node.record.version, reason: reason)
    }

    /// The node and its history entry are always submitted together. Only the
    /// explicit removal case can produce a delete.
    func writes(for change: NodeChange, using access: WritableDrive) throws -> [SpaceWrite] {
        switch change {
        case .remove(let id, let versionID, let previous, let reason):
            let version = VersionRecord(
                node: id, change: reason == .shared ? .shared : .deleted, device: device, prev: previous,
                state: nil, holdsContents: false)
            return [
                .delete(collection: Lexicon.node, rkey: id),
                .create(
                    collection: Lexicon.version, rkey: versionID,
                    value: try stored(version, id: versionID, using: access)),
            ]
        case .write(let write):
            let record = try stored(write.record, id: write.node, using: access)
            let node: SpaceWrite
            switch write.method {
            case .create: node = .create(collection: Lexicon.node, rkey: write.node, value: record)
            case .update: node = .update(collection: Lexicon.node, rkey: write.node, value: record)
            }
            let version = try stored(write.version, id: write.versionID, using: access)
            let history = SpaceWrite.create(collection: Lexicon.version, rkey: write.versionID, value: version)
            let parts = try write.continuations.enumerated().map { index, part in
                let key = Lexicon.continuationKey(of: write.versionID, index + 1)
                return SpaceWrite.create(
                    collection: Lexicon.chunks, rkey: key, value: try stored(part, key: key, using: access))
            }
            return [node, history] + parts
        }
    }

    /// Stamp live content once, including any transfer receipt. Moves and
    /// restores keep the existing pointer to the version holding the chunks.
    func change(
        _ intent: NodeWrite.Intent, node: String, record: NodeRecord, prev: String?,
        newContents: Bool = false, origin: CopyOrigin? = nil
    ) -> NodeWrite {
        let versionID = tids.next()
        let (stamped, continuations) = record.stamped(
            version: versionID, origin: origin, newContents: newContents, chunkLimit: transfers.chunkListLimit)
        let (method, kind) = intent.operation
        let version = VersionRecord(
            node: node, change: kind, device: device, prev: prev, state: stamped,
            holdsContents: stamped.contentsFrom == versionID)
        return NodeWrite(
            method: method, record: stamped, versionID: versionID, version: version, continuations: continuations)
    }

    /// Writes a live node and returns it with its committed CID.
    ///
    /// Its records go in one transaction if they fit (`transfers.transactionLimit`). If they
    /// don't, the `chunks` records go first, a transaction at a time, then the node and version
    /// together: until the version exists nothing names those records, so an interrupted change
    /// leaves the drive as it was (and records that pruning deletes, see `orphanedContinuations`).
    @discardableResult
    func commit(_ change: NodeWrite) async throws -> Node {
        try await commit(change, using: keys.value.writable())
    }

    private func commit(_ change: NodeWrite, using access: WritableDrive) async throws -> Node {
        let writes = try writes(for: .write(change), using: access)
        let together = fits(writes)
        if !together {
            for batch in transactions(Array(writes.dropFirst(2))) {
                do {
                    try await apply(batch, using: access)
                } catch let error as XRPCError where error.error == "RecordAlreadyExists" {
                    // Written by an earlier try of this same change: their keys are its version's.
                    try checkCancellation(error)
                    logFailure(error, during: "Retry existing continuation records")
                }
            }
        }
        let cids = try await apply(together ? writes : Array(writes.prefix(2)), using: access)
        return try change.saved(cid: cids.first ?? nil)
    }

    /// Each change occupies a contiguous range in the request and its response.
    /// The end of the range includes the history entry and all continuations.
    private struct BatchEntry {
        let change: NodeChange
        let records: [SpaceWrite]
        let range: Range<Int>
        let bytesThrough: Int

        init(_ change: NodeChange, records: [SpaceWrite], after previous: BatchEntry?) {
            let offset = previous?.range.upperBound ?? 0
            self.change = change
            self.records = records
            range = offset..<(offset + records.count)
            bytesThrough = (previous?.bytesThrough ?? 0) + Drive.size(of: records)
        }

        func fits(limit: Int) -> Bool {
            // A single oversized change goes through the continuation writer.
            range.lowerBound == 0 || (range.upperBound <= XRPCClient.maxWrites && bytesThrough <= limit)
        }
    }

    private enum Outcome {
        case written(Node), removed, skipped(NodeChange)

        var savedNode: Node? {
            guard case .written(let node) = self else { return nil }
            return node
        }

        var skippedChange: NodeChange? {
            guard case .skipped(let change) = self else { return nil }
            return change
        }
    }

    /// Stream changes in order. Only one transaction needs to be encoded at a time.
    func commit(_ changes: [NodeChange]) async throws -> (written: [Node], skipped: [NodeChange]) {
        let access = try keys.value.writable()
        var batch: [BatchEntry] = []
        var results: [(written: [Node], skipped: [NodeChange])] = []
        for change in changes {
            let records = try writes(for: change, using: access)
            let entry = BatchEntry(change, records: records, after: batch.last)
            if entry.fits(limit: transfers.transactionLimit) {
                batch.append(entry)
            } else {
                results.append(try await commit(batch, using: access))
                batch = [BatchEntry(change, records: records, after: nil)]
            }
        }
        if !batch.isEmpty { results.append(try await commit(batch, using: access)) }
        return (results.flatMap { $0.written }, results.flatMap { $0.skipped })
    }

    private func commit(_ batch: [BatchEntry], using access: WritableDrive) async throws
        -> (written: [Node], skipped: [NodeChange])
    {
        if batch.count > 1 {
            try Task.checkCancellation()
            let records = batch.flatMap(\.records)
            do {
                let cids = try await apply(records, using: access)
                guard cids.count == records.count else { throw ATDriveError.integrity("missing write results") }
                let written = try batch.compactMap { entry -> Node? in
                    guard case .write(let write) = entry.change else { return nil }
                    return try write.saved(cid: cids[entry.range.lowerBound])
                }
                return (written, [])
            } catch let error as XRPCError where Self.isRace(error) {
                try checkCancellation(error)
                logFailure(error, during: "Commit node batch")
            }
        }

        // A raced batch had no effect. Retry each entry independently in order.
        var results: [Outcome] = []
        for entry in batch {
            try Task.checkCancellation()
            do {
                switch entry.change {
                case .write(let write):
                    let saved = try await commit(write, using: access)
                    results.append(.written(saved))
                case .remove:
                    try await apply(entry.records, using: access)
                    results.append(.removed)
                }
            } catch let error as XRPCError where Self.isRace(error) {
                try checkCancellation(error)
                logFailure(error, during: "Commit single node change")
                results.append(.skipped(entry.change))
            }
        }
        return (results.compactMap(\.savedNode), results.compactMap(\.skippedChange))
    }

    /// Whether writes fit in one transaction: at most `XRPCClient.maxWrites` of them, and
    /// `transfers.transactionLimit` bytes.
    func fits(_ writes: [SpaceWrite]) -> Bool {
        writes.count <= XRPCClient.maxWrites && Self.size(of: writes) <= transfers.transactionLimit
    }

    static func size(of writes: [SpaceWrite]) -> Int { writes.reduce(0) { $0 + size(of: $1) } }

    /// Writes split into transactions that fit, in order. A write too big on its own is a
    /// transaction of its own.
    func transactions(_ writes: [SpaceWrite]) -> [[SpaceWrite]] {
        var transactions: [[SpaceWrite]] = []
        var current: [SpaceWrite] = []
        var size = 0
        for write in writes {
            let added = Self.size(of: write)
            if !current.isEmpty, current.count == XRPCClient.maxWrites || size + added > transfers.transactionLimit {
                transactions.append(current)
                current = []
                size = 0
            }
            current.append(write)
            size += added
        }
        if !current.isEmpty { transactions.append(current) }
        return transactions
    }

    /// About how many bytes a write takes in an `applyWrites` request.
    static func size(of write: SpaceWrite) -> Int {
        let overhead = 150 + write.collection.utf8.count + write.rkey.utf8.count
        switch write {
        case .create(_, _, let value), .update(_, _, let value): return overhead + value.serialized().count
        case .delete: return overhead
        }
    }

    /// Runs `body`, which reads the settings and changes them (`applyChangingSettings`), again
    /// if another device changed them first: up to three times. `reopening` opens the drive
    /// again before each retry, so a `body` that doesn't open it itself sees what changed, the
    /// keys included.
    func retryingSettingsRaces<T>(reopening: Bool = false, _ body: () async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do {
                return try await body()
            } catch DriveAccessError.settingsChanged where attempt < 3 {
                try Task.checkCancellation()
                logFailure(DriveAccessError.settingsChanged, during: "Change drive settings")
                attempt += 1
                if reopening { try await open() }
            }
        }
    }

    /// Applies writes as one transaction. Writes never create the drive: only `create` does (see
    /// `DriveKeys.swift`).
    @discardableResult
    func apply(_ writes: [SpaceWrite]) async throws -> [String?] {
        // Device approval and settings changes can run before the drive is unlocked.
        // Data writes (including deletions) always require resolved access.
        let state = keys.value
        if state.needsRefresh { throw DriveAccessError.notOpened }
        if writes.contains(where: { [Lexicon.node, Lexicon.version, Lexicon.chunks].contains($0.collection) }) {
            return try await apply(writes, using: state.writable())
        }
        return try await submit(writes)
    }

    @discardableResult
    func apply(_ writes: [SpaceWrite], using access: WritableDrive) async throws -> [String?] {
        try keys.value.validate(access)
        return try await submit(writes)
    }

    private func submit(_ writes: [SpaceWrite]) async throws -> [String?] {
        do {
            return try await client.applySpaceWrites(space: space, repo: owner, writes: writes)
        } catch let error as XRPCError where error.error == "SpaceNotFound" {
            throw DriveAccessError.noDrive
        }
    }

    /// A write that failed because another device changed the same record first.
    static func isRace(_ error: XRPCError) -> Bool {
        error.error == "RecordAlreadyExists" || error.error == "RecordNotFound"
    }
}

/// What the change feed says happened since a revision (`Drive.changes(since:)`).
public struct DriveChanges: Sendable {
    /// Every write, in every collection, in order. An op's value is there only while its
    /// version is the record's current one, so ops that later ones replaced have none.
    public var ops: [RepoOp]
    /// The commit the drive is now at; `nil` if it has no repo (gone, or never written to).
    public var commit: RepoCommit?

    public init(ops: [RepoOp], commit: RepoCommit?) {
        self.ops = ops
        self.commit = commit
    }

    public var revision: String? { commit?.rev }
}

/// Never opens a file that's already there. The partial becomes the download, so it's made with
/// the permissions of any new file: 0666, less what the umask takes away.
private func createPartial(at partial: URL) throws -> FileHandle {
    let descriptor = open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
    guard descriptor >= 0 else {
        let cause = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        logFailure(cause, during: "Create download partial")
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: partial.path, NSUnderlyingErrorKey: cause])
    }
    return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
}
