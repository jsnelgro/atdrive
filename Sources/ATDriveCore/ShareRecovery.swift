import Foundation

/// A private source for recovering late writes or an interrupted transfer. Kept
/// outside prunable history. Never include a public link key in this record.
struct ShareRecovery: Codable, Sendable {
    let name: String
    let privateMount: MountInfo

    static let prefix = "private-share-"
    static func key(_ version: String) -> String { prefix + version }

    init(name: String, info: MountInfo) {
        self.name = name
        privateMount = MountInfo(privateCopyOf: info)
    }
}

/// The source lock is unique per root. The second marker binds it to an exact
/// mount version. Replacing or finishing that stage must delete that marker, so
/// two competing retries can't both commit, even with the same mount ID.
struct ShareStage {
    let source: String
    let version: String

    static func lock(_ source: String) -> String { "sharing-" + source }
    var marker: String { "stage-\(source)-\(version)" }

    private func mark(_ key: String) -> SpaceWrite {
        .create(collection: Lexicon.settings, rkey: key, value: .object(["$type": .string(Lexicon.settings)]))
    }

    func begin(replacing previous: ShareStage?) -> [SpaceWrite] {
        let first: SpaceWrite
        if let previous {
            first = .delete(collection: Lexicon.settings, rkey: previous.marker)
        } else {
            first = mark(Self.lock(source))
        }
        return [first, mark(marker)]
    }

    var finish: [SpaceWrite] {
        [Self.lock(source), marker, ShareRecovery.key(version)].map {
            .delete(collection: Lexicon.settings, rkey: $0)
        }
    }

    enum Lookup {
        case new
        case legacy(MountInfo, ShareStage)
        case resume(Node, ShareStage)
        case unresolved
    }

    static func lookup(source: String, home: DriveSnapshot, owner: String) -> Lookup {
        let mounts = home.tree.nodes.values.filter {
            $0.isMount && $0.record.mount?.owner == owner && $0.record.transfer?.source == source
        }
        let locked = home.repo.cid(Lexicon.settings, lock(source)) != nil
        let staged = home.repo.records[Lexicon.settings]?.keys.filter { $0.hasPrefix("stage-\(source)-") } ?? []
        guard let pending = mounts.first else {
            guard !locked, staged.isEmpty else { return .unresolved }
            // Before markers, a damaged pending mount lost its source ID.
            // Its creation version still identifies it as an owner's mount.
            // A published one always has a subsequent move version.
            for id in home.tree.unreadable.keys {
                guard let last = home.history.versions(of: id).last,
                    last.record.change == .created, last.record.mount?.owner == owner
                else { continue }
                let tracked =
                    home.repo.records[Lexicon.settings]?.keys.contains {
                        $0.hasPrefix("stage-") && $0.hasSuffix("-" + last.id)
                    } == true
                if !tracked { return .unresolved }
            }
            // If the pre-marker mount's history is also unreadable, a
            // retirement from this root is reason to stop, never to assume
            // the source is now an empty folder.
            if !home.tree.unreadable.isEmpty, !home.history.unreadable.isEmpty {
                for version in home.history.versions.values where version.record.change == .shared {
                    if let prev = version.record.prev, home.history.versions[prev]?.record.parent == source,
                        home.tree.nodes[version.record.node] == nil
                    {
                        return .unresolved
                    }
                }
            }
            return .new
        }
        guard mounts.count == 1, let version = pending.record.version,
            pending.record.transfer?.writtenVersion == version,
            let info = pending.record.mount,
            pending.record.transfer?.operation == XRPCClient.spaceParts(info.space)?.key
        else { return .unresolved }
        let stage = ShareStage(source: source, version: version)
        if !locked, staged.isEmpty, home.repo.cid(Lexicon.settings, ShareRecovery.key(version)) == nil {
            return .legacy(info, stage)
        }
        guard locked, staged == [stage.marker],
            home.repo.cid(Lexicon.settings, ShareRecovery.key(version)) != nil
        else { return .unresolved }
        return .resume(pending, stage)
    }
}

extension Drive {
    func keepPrivate(_ info: MountInfo, name: String, version: String, using access: WritableDrive) throws -> SpaceWrite
    {
        guard info.owner == owner, info.space != space, !info.mustBeEncrypted || info.spaceKeyring != nil else {
            throw DriveAccessError.damaged("share keys")
        }
        let key = ShareRecovery.key(version)
        let value = try stored(
            ShareRecovery(name: name, info: info), collection: Lexicon.settings, rkey: key, using: access)
        guard info.keyring == nil || SealedRecord.isSealed(value) else { throw SharingError.keyringWouldBeReadable }
        return .create(collection: Lexicon.settings, rkey: key, value: value)
    }

    /// The recovery record is immutable, including when a stale stage is
    /// superseded. It goes away only on publication of this exact stage.
    func stageShare(_ share: Drive, source: Node, in parent: String?, replacing previous: (Node, ShareStage)?)
        async throws
    {
        let name = JoinedDrive.sharingName(source.name)
        try DrivePath.validate(name: name)
        let info = MountInfo(space: share.space, keyring: share.keyring)
        let record = NodeRecord(mount: info, in: parent, as: name)
        let access = try keys.value.writable()
        let origin = CopyOrigin(source, operation: share.spaceKey, source: source.id)
        let write = change(
            previous == nil ? .create : .edit, node: previous?.0.id ?? tids.next(), record: record,
            prev: previous?.1.version, origin: origin)
        let stage = ShareStage(source: source.id, version: write.versionID)
        let recovery = try keepPrivate(info, name: source.name, version: write.versionID, using: access)
        let records = try writes(for: .write(write), using: access)
        try await apply(records + stage.begin(replacing: previous?.1) + [recovery], using: access)
    }
}

extension JoinedDrive {
    /// Private spaces kept for reconciliation, including incomplete stages.
    /// No address, keys or public URL is needed to select one.
    public func privateShares() async throws -> [(id: String, name: String)] {
        do {
            try Task.checkCancellation()
            return try await recoveries().map { ($0.id, $0.record.name) }
        } catch {
            logFailure(error, during: "List private shares")
            throw error
        }
    }

    /// A restored or second mount has a different version and may have no
    /// receipt at all. The private space itself must be absent from recovery
    /// before *any* mount can grant access. Also check pre-marker transfers.
    func canGrantAccess(to info: MountInfo, at id: String) async throws -> Bool {
        let space = XRPCClient.local(info.space)
        guard info.owner == owner, XRPCClient.spaceParts(space)?.type == Lexicon.driveSpace,
            space != XRPCClient.local(home.space),
            let snapshot = latestSnapshot?.home, snapshot.verified,
            let stored = snapshot.tree.nodes[id], stored.record.mount == info,
            stored.record.transfer == nil,
            stored.record.version.flatMap({ snapshot.repo.cid(Lexicon.settings, ShareRecovery.key($0)) }) == nil,
            !snapshot.tree.nodes.values.contains(where: {
                guard $0.record.transfer != nil, let pending = $0.record.mount else { return false }
                return XRPCClient.local(pending.space) == space
            })
        else { return false }
        let privateSpaces = try await recoveries(in: snapshot)
        return !privateSpaces.contains { XRPCClient.local($0.record.privateMount.space) == space }
    }

    private func recoveries() async throws -> [(id: String, record: ShareRecovery)] {
        try await recoveries(in: home.update(nil))
    }

    private func recoveries(in snapshot: DriveSnapshot) async throws -> [(id: String, record: ShareRecovery)] {
        guard snapshot.verified else { throw DriveAccessError.damaged("home drive") }
        let expected = Set(
            snapshot.repo.records[Lexicon.settings]?.keys.filter { $0.hasPrefix(ShareRecovery.prefix) } ?? [])
        guard !expected.isEmpty else { return [] }
        var records: [String: ShareRecovery] = [:]
        var cursor: String?
        repeat {
            try Task.checkCancellation()
            let page = try await home.client.listRawSpaceRecords(
                space: home.space, repo: owner, collection: Lexicon.settings, cursor: cursor)
            for item in page.records where item.rkey.hasPrefix(ShareRecovery.prefix) {
                guard expected.contains(item.rkey), records[item.rkey] == nil,
                    item.cid == snapshot.repo.cid(Lexicon.settings, item.rkey),
                    let record = home.read(
                        item.value, as: ShareRecovery.self, collection: Lexicon.settings, rkey: item.rkey)
                else { throw DriveAccessError.damaged("private share") }
                records[item.rkey] = record
            }
            cursor = page.records.isEmpty ? nil : page.cursor
        } while cursor != nil
        // A truncated listing cannot prove that access is safe to grant.
        guard records.count == expected.count else { throw DriveAccessError.damaged("private share") }
        return records.map { key, value in
            (id: String(key.dropFirst(ShareRecovery.prefix.count)), record: value)
        }.sorted { $0.id < $1.id }
    }

    /// Downloads into a new, private directory. Never re-grant access to an
    /// abandoned stage or overwrite the copy the user already has.
    public func recoverPrivateShare(_ id: String, into folder: URL) async throws -> URL {
        do {
            try Task.checkCancellation()
            return try await restorePrivateShare(id, into: folder)
        } catch {
            logFailure(error, during: "Recover private share")
            throw error
        }
    }

    private func restorePrivateShare(_ id: String, into folder: URL) async throws -> URL {
        guard let record = try await recoveries().first(where: { $0.id == id })?.record else {
            throw ATDriveError.notFound(id)
        }
        let info = record.privateMount
        try DrivePath.validate(name: record.name)
        guard info.owner == owner, info.space != home.space,
            XRPCClient.spaceParts(info.space)?.type == Lexicon.driveSpace,
            !info.mustBeEncrypted || info.spaceKeyring != nil
        else { throw DriveAccessError.damaged("private share") }
        let mode: DriveMode = info.mustBeEncrypted ? .encrypted : .plain
        let drive = Drive(
            client: home.client, owner: owner, space: info.space, transfers: home.transfers, mode: mode,
            keyring: info.spaceKeyring)
        guard let source = CompleteSnapshot(try await drive.update(nil)), let settings = source.snapshot.settings
        else { throw DriveAccessError.damaged("private share") }
        let destination = folder.appendingPathComponent("atdrive-recovery-\(UUID().uuidString)")
        try Task.checkCancellation()
        try FileManager.default.createDirectory(
            at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // Install cleanup only after exclusive creation succeeds. A failed
        // download never touches a pre-existing file in the chosen folder.
        let root = destination.appendingPathComponent(record.name)
        do {
            try await restoreContents(of: source, using: drive, singleFile: settings.file, to: root)
            return root
        } catch {
            do {
                try FileManager.default.removeItem(at: destination)
            } catch {
                logFailure(error, during: "Remove incomplete private recovery")
            }
            throw error
        }
    }

    /// Download only the checked snapshot. Another owner may still be writing.
    /// Never collapse duplicate names on the local disk.
    private func restoreContents(of source: CompleteSnapshot, using drive: Drive, singleFile: Bool, to root: URL)
        async throws
    {
        let top = source.tree.children(of: nil)
        if singleFile, let file = top.first, !file.isFolder, source.tree.nodes.count == 1 {
            try await drive.download(file, to: root)
        } else {
            func restore(_ nodes: [Node], to parent: URL) async throws {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
                for node in nodes {
                    try Task.checkCancellation()
                    try DrivePath.validate(name: node.name)
                    let path = parent.appendingPathComponent(node.name)
                    guard !FileManager.default.fileExists(atPath: path.path) else {
                        throw ATDriveError.alreadyExists(path.path)
                    }
                    if node.isFolder {
                        try await restore(source.tree.children(of: node.id), to: path)
                    } else {
                        try await drive.download(node, to: path)
                    }
                }
            }
            try await restore(top, to: root)
        }
    }
}
