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

    mutating func finishRemote() {
        guard case .active(let local, _) = self else { return }
        self = .active(local, .ready)
    }

    mutating func advance(to next: Local) {
        guard case .active(_, let remote) = self else { return }
        self = .active(next, remote)
    }

    /// Only a completed item can advance the checkpoint. A recent scan
    /// may still share a coarse timestamp with a later edit.
    func agreedStat(isFolder: Bool, recently: Int64) -> FileStat? {
        guard case .active(.ready(var stat, let origin), .ready) = self else { return nil }
        if !isFolder, origin == .scanned, stat.changed > recently { stat.changed = 0 }
        return stat
    }
}
