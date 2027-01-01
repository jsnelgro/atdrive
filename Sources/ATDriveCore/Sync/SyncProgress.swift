/// Only the folder scan assigns local IDs. Files created during the pass
/// already have a planned destination and don't need a synthetic local ID.
struct LocalID: Hashable {
    let value: String

    init(_ value: String) { self.value = value }
}

/// Progress for one plan key. A blocked item has no runnable work and a
/// staged file has no stat we can publish as the agreed version.
enum SyncProgress {
    case held
    case blocked
    case active(Local, Remote)

    /// Unchanged descendants of a pending move still depend on its outcome.
    /// Only the drive pass can resolve that dependency, in parent-first order.
    enum Remote { case write, waitingForParent, ready }

    enum Origin { case scanned, written }

    enum Local {
        case move(LocalID)
        case staged(LocalID, at: String)
        case createFolder
        case download
        case replace(FileStat)
        case split(LocalID, FileStat)
        case ready(FileStat, Origin)
    }

    var local: Local? {
        guard case .active(let local, _) = self else { return nil }
        return local
    }

    var remote: Remote? {
        guard case .active(_, let remote) = self else { return nil }
        return remote
    }

    func finishingRemote() -> Self {
        guard case .active(let local, _) = self else { return self }
        return .active(local, .ready)
    }

    func advancing(to next: Local) -> Self {
        guard case .active(_, let remote) = self else { return self }
        return .active(next, remote)
    }

    /// Only a completed item can advance the checkpoint. A recent scan
    /// may still share a coarse timestamp with a later edit.
    func agreedStat(isFolder: Bool, recently: Int64) -> FileStat? {
        guard case .active(.ready(let stat, let origin), .ready) = self else { return nil }
        let verifyAgain = !isFolder && origin == .scanned && stat.changed > recently
        return verifyAgain ? stat.ignoringChangeTime : stat
    }
}

extension FileStat {
    /// A rename changes ctime even when the bytes are unchanged.
    var ignoringChangeTime: Self {
        Self(device: device, inode: inode, size: size, modified: modified, changed: 0)
    }
}

/// The journal and destinations come from the same list, before the first file moves.
/// Tokens are local to one staging directory, which is recovered between phases.
struct StagingPlan<Key: Hashable> {
    let journal: [String: String]
    let paths: [Key: String]

    init(_ files: [(Key, String)], in folder: StateFolder) throws {
        let entries = files.enumerated().map { index, file in
            (key: file.0, original: file.1, token: String(index + 1))
        }
        journal = Dictionary(uniqueKeysWithValues: entries.map { ($0.token, $0.original) })
        paths = try Dictionary(entries.map { ($0.key, "\(folder.staging)/\($0.token)") }) { _, _ in
            throw ATDriveError.integrity("duplicate source in staging plan")
        }
    }
}

/// Decide from the two views before making a request. Only an existing node can
/// move or be replaced. A cross-space move must already have been split into
/// a fresh destination and a deferred deletion by separatingTransfers.
enum SyncRemoteAction {
    case spaceChanged
    case createFolder
    case upload
    case update(Node, moved: Bool)
    case move(Node)

    static func plan(
        _ entry: SyncEntry, existing: Node?, original: SyncEntry?, destination: String?
    ) -> Self {
        guard let node = existing, let original else {
            return entry.isFolder ? .createFolder : .upload
        }
        guard NodeID.split(node.id).mount == destination else { return .spaceChanged }
        guard !entry.isFolder, entry.sha256 != node.record.sha256 else { return .move(node) }
        return .update(node, moved: original.location != entry.location)
    }

    func events(in tree: DriveTree, destination: String) -> [SyncEvent] {
        func moved(_ source: Node) -> SyncEvent {
            SyncEvent(.movedOnDrive, tree.path(of: source).description, destination)
        }
        switch self {
        case .spaceChanged: return []
        case .createFolder: return [SyncEvent(.createdFolderOnDrive, destination)]
        case .move(let source): return [moved(source)]
        case .update(let source, moved: true): return [moved(source), SyncEvent(.uploaded, destination)]
        case .update(_, moved: false), .upload: return [SyncEvent(.uploaded, destination)]
        }
    }
}
