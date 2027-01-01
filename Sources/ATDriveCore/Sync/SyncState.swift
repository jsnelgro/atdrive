import Foundation

public enum SyncError: Error, CustomStringConvertible, Equatable {
    case folderMissing(String)
    case stateMissing(String)
    case recoveryFailed(staged: String, destination: String)
    /// The drive this folder was synced with is gone from the server (folder path).
    case driveMissing(String)
    case otherAccount(folder: String, owner: String)
    case alreadyRunning(String)
    case notAFolder(String)
    /// The folder is (in) ATDrive's own Finder folder (`CloudFolders`).
    case insideFinderFolder(String)
    /// The folder is in one another sync app keeps (`CloudFolders`).
    case insideCloudFolder(folder: String, app: String)
    /// The folder has one another sync app keeps inside it (`CloudFolders`).
    case containsCloudFolder(folder: String, cloud: String)

    public var description: String {
        switch self {
        case .folderMissing(let folder):
            "\(folder) is gone, so syncing stopped (nothing was deleted from the drive)"
        case .stateMissing(let folder):
            "\(folder)/\(SyncIgnore.stateFolder) was removed, so syncing stopped. Run `atdrive sync` again "
                + "to start over: the folder and the drive are merged, and nothing is deleted"
        case .recoveryFailed(let staged, let destination):
            "Could not restore \(staged) to \(destination) or a recovered copy. The file and move journal were kept."
        case .driveMissing(let folder):
            "\(folder) was synced with a drive that's gone from the server (missing, or wiped and created "
                + "again), so syncing stopped (nothing in the folder was deleted). To start over with the "
                + "drive as it is now (or a new one), remove \(folder)/\(SyncIgnore.stateFolder) and run "
                + "`atdrive sync` again: the folder and the drive are merged"
        case .otherAccount(let folder, let owner):
            "\(folder) is synced with another account's drive (\(owner))"
        case .alreadyRunning(let folder):
            "\(folder) is already being synced by another `atdrive sync`"
        case .notAFolder(let path):
            "\(path) is not a folder"
        case .insideFinderFolder(let folder):
            "\(folder) is in ATDrive's Finder folder, which Finder already keeps in sync with the drive. Syncing "
                + "it again would upload every change twice, and the sync's own files over and over. Use it as "
                + "it is, or sync a folder outside ~/Library/CloudStorage"
        case .insideCloudFolder(let folder, let app):
            "\(folder) is in a folder that \(app) keeps in sync. Two sync apps on one folder keep sending each "
                + "other's changes round: choose a folder outside ~/Library/CloudStorage and iCloud Drive"
        case .containsCloudFolder(let folder, let cloud):
            "\(folder) has \(cloud) inside it, which other sync apps keep in sync. Two sync apps on one folder "
                + "keep sending each other's changes round: choose a folder that doesn't contain it"
        }
    }
}

/// Something the sync did, for the log.
public struct SyncEvent: Sendable, CustomStringConvertible {
    public enum Kind: Sendable, Equatable {
        /// From the folder to the drive.
        case uploaded, createdFolderOnDrive, movedOnDrive, deletedFromDrive
        /// From the drive to the folder.
        case downloaded, createdFolderHere, movedHere, deletedHere
        /// Edited in both places: both versions kept (`detail` is the copy).
        case conflict
        /// Two different things with one name: one renamed (`detail` is its new path).
        case renamed
        /// Changed on two devices at once (`detail` says what was kept).
        case raced
        /// Left alone for now (`detail` says why); tried again next time.
        case skipped
        /// On the drive, but this device can't read it (`detail` says why). Left as it is, here
        /// and on the drive, until it can.
        case unreadable
        /// Changed here inside a read-only folder: put back as the drive has it.
        case undone
        /// Edited or added here inside a read-only folder: kept at the top of the drive
        /// (`detail` is where), and the folder put back as the drive has it.
        case keptOutside
    }

    public var kind: Kind
    /// Where it is in the drive (and folder): `/docs/a.txt`.
    public var path: String
    /// The destination of a move, the name of a copy, or why something was skipped.
    public var detail: String?

    public init(_ kind: Kind, _ path: String, _ detail: String? = nil) {
        self.kind = kind
        self.path = path
        self.detail = detail
    }

    public var description: String {
        switch kind {
        case .uploaded: "↑ \(path)"
        case .createdFolderOnDrive: "↑ \(path)/"
        case .movedOnDrive: "↑ moved \(path) → \(detail ?? "")"
        case .deletedFromDrive: "↑ deleted \(path)"
        case .downloaded: "↓ \(path)"
        case .createdFolderHere: "↓ \(path)/"
        case .movedHere: "↓ moved \(path) → \(detail ?? "")"
        case .deletedHere: "↓ deleted \(path)"
        case .conflict: "! \(path) changed in both places. Kept both: your version is \(detail ?? "")"
        case .renamed: "! two different items were named \(path); one is now \(detail ?? "")"
        case .raced: "! \(path) was changed on two devices at once: \(detail ?? "")"
        case .skipped: "? skipped \(path): \(detail ?? "")"
        case .unreadable: "? can't read \(path) on the drive: \(detail ?? ""). Left as it is, here and there"
        case .undone: "! \(path) is read-only: put back as it is on the drive"
        case .keptOutside: "! \(path) is read-only: your version is now \(detail ?? ""), and the original is back"
        }
    }
}

/// What the last sync left in agreement between the folder and the drive: one entry per node,
/// with the local file's `lstat` at the time. Changes on each side are found by comparing it
/// with that side now.
struct SyncState: Codable {
    struct Item: Codable, Equatable {
        enum Pending: String, Codable { case restoreSourceFolder }
        enum Contents: Equatable {
            case file(sha256: String?)
            // The source folder of a cross-space move may still contain ignored files.
            // Only folders can need restoration after a restart.
            case folder(Pending? = nil)
        }

        let parent: String?
        let name: String
        let contents: Contents
        let stat: FileStat

        var folder: Bool {
            if case .folder = contents { return true }
            return false
        }

        var sha256: String? {
            guard case .file(let digest) = contents else { return nil }
            return digest
        }

        var pending: Pending? {
            guard case .folder(let action) = contents else { return nil }
            return action
        }

        func relocated(to parent: String?, preservingSource: Bool) -> Self {
            let kept: Contents = folder && preservingSource ? .folder(.restoreSourceFolder) : contents
            return Self(parent: parent, name: name, contents: kept, stat: stat)
        }
    }

    static let currentVersion = 1
    let version: Int
    let owner: String
    let space: String
    let driveID: String?
    let pruned: Date?
    let items: [String: Item]

    init(
        version: Int = currentVersion, owner: String, space: String, driveID: String? = nil,
        pruned: Date? = nil, items: [String: Item] = [:]
    ) {
        self.version = version
        self.owner = owner
        self.space = space
        self.driveID = driveID
        self.pruned = pruned
        self.items = items
    }

    /// Each checkpoint records one decision. A failed write retains the exact candidate.
    enum Change {
        case identified(String)
        case pruned(Date)
        case agreed([String: Item])
    }

    func applying(_ change: Change) -> Self {
        switch change {
        case .identified(let id):
            Self(version: version, owner: owner, space: space, driveID: id, pruned: pruned, items: items)
        case .pruned(let date):
            Self(version: version, owner: owner, space: space, driveID: driveID, pruned: date, items: items)
        case .agreed(let next):
            Self(version: version, owner: owner, space: space, driveID: driveID, pruned: pruned, items: next)
        }
    }
}

// Keep the version-one checkpoint keys. Reject contradictory records before planning deletions.
extension SyncState.Item {
    private enum Keys: String, CodingKey { case parent, name, folder, sha256, stat, pending }

    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: Keys.self)
        let folder = try data.decode(Bool.self, forKey: .folder)
        let digest = try data.decodeIfPresent(String.self, forKey: .sha256)
        let pending = try data.decodeIfPresent(Pending.self, forKey: .pending)
        guard (folder ? digest == nil : pending == nil) else {
            throw DecodingError.dataCorruptedError(
                forKey: .folder, in: data, debugDescription: "Inconsistent sync checkpoint contents")
        }
        self.init(
            parent: try data.decodeIfPresent(String.self, forKey: .parent),
            name: try data.decode(String.self, forKey: .name),
            contents: folder ? .folder(pending) : .file(sha256: digest),
            stat: try data.decode(FileStat.self, forKey: .stat))
    }

    func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: Keys.self)
        try data.encodeIfPresent(parent, forKey: .parent)
        try data.encode(name, forKey: .name)
        try data.encode(folder, forKey: .folder)
        try data.encodeIfPresent(sha256, forKey: .sha256)
        try data.encode(stat, forKey: .stat)
        try data.encodeIfPresent(pending, forKey: .pending)
    }
}

/// The `.atdrive` folder inside a synced folder: the state file, the drive as last fetched, a
/// lock so only one sync runs, and scratch space for downloads and moves (on the same disk, so
/// renames are atomic).
struct StateFolder {
    let root: String
    var path: String { "\(root)/\(SyncIgnore.stateFolder)" }
    var stateFile: String { "\(path)/state.json" }
    var snapshotFile: String { "\(path)/drive.json" }
    var lockFile: String { "\(path)/lock" }
    var staging: String { "\(path)/staging" }
    var journal: String { "\(path)/staging.json" }
    var downloads: String { "\(path)/downloads" }

    /// Both startup and a partially completed pass must account for every staged file
    /// before sync can interpret an absent path as a deletion.
    func recoverStaging(move: (String, String) -> Bool = LocalFS.move) throws {
        guard let entry = try LocalFS.lookup(staging) else { return }
        guard entry.kind == .folder else { throw SyncError.notAFolder(staging) }
        let files = FileManager.default
        let tokens = try files.contentsOfDirectory(atPath: staging)
        let originals: [String: String]
        if try LocalFS.lookup(journal) != nil {
            let data = try Data(contentsOf: URL(fileURLWithPath: journal))
            originals = try JSONDecoder().decode([String: String].self, from: data)
        } else {
            originals = [:]
        }
        // Follow only actual folders below the sync root. A parent could have been
        // replaced by a symlink while the process was stopped.
        func canRestore(_ relative: String) -> Bool {
            var parent = root
            let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                parts.first != Substring(SyncIgnore.stateFolder)
            else { return false }
            for component in parts.dropLast() {
                parent += "/\(component)"
                if !LocalFS.isFolder(parent) { return false }
            }
            return true
        }
        // A child may need its parent restored first.
        for token in tokens.sorted(by: { (originals[$0]?.depth ?? 0) < (originals[$1]?.depth ?? 0) }) {
            let from = "\(staging)/\(token)"
            let relative = originals[token]
            let name = relative.map { ($0 as NSString).lastPathComponent } ?? token
            if let relative, canRestore(relative), move(from, "\(root)/\(relative)") {
                continue
            }
            let recovered = ConflictName.make(for: name) { LocalFS.exists("\(root)/\($0)") }
            guard move(from, "\(root)/\(recovered)") else {
                throw SyncError.recoveryFailed(staged: from, destination: "\(root)/\(relative ?? recovered)")
            }
        }
        // A new or unaccounted-for file must never be removed by cleanup.
        guard rmdir(staging) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: staging])
        }
        if try LocalFS.lookup(journal) != nil { try files.removeItem(atPath: journal) }
    }

    func load() throws -> SyncState? {
        guard try LocalFS.lookup(stateFile) != nil else { return nil }
        let data = try Data(contentsOf: URL(fileURLWithPath: stateFile))
        return try JSONDecoder().decode(SyncState.self, from: data)
    }

    func save(_ state: SyncState) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try write(try encoder.encode(state), to: stateFile)
    }

    /// The drive as last fetched, if it was saved for the same drive by a compatible version.
    func loadSnapshot(drive: Drive) -> DriveSnapshot? {
        FileManager.default.contents(atPath: snapshotFile).flatMap { DriveSnapshot(saved: $0, drive: drive) }
    }

    /// Saves the drive as fetched. Only a head start for after a restart, so a failure to save
    /// just removes the old one.
    func saveSnapshot(_ snapshot: DriveSnapshot) {
        do {
            guard let data = try snapshot.saved() else { throw CocoaError(.fileWriteUnknown) }
            try write(data, to: snapshotFile)
        } catch {
            logFailure(error, during: "save drive snapshot")
            discardFileIfPresent(snapshotFile)
        }
    }

    /// A replacement directory must never be removed recursively.
    func discardFileIfPresent(_ path: String) {
        guard !LocalFS.removeFile(path) else { return }
        let code = errno
        guard code != ENOENT else { return }
        logFailure(NSError(domain: NSPOSIXErrorDomain, code: Int(code)), during: "remove sync file")
    }

    /// An absent cache is normal. Any other cleanup failure should be diagnosable.
    func discardIfPresent(_ path: String) {
        let removal = Result { try FileManager.default.removeItem(atPath: path) }
        if case .failure(let error) = removal, (error as? CocoaError)?.code != .fileNoSuchFile {
            logFailure(error, during: "remove sync cache")
        }
    }

    /// Replaces a file atomically, readable only by its owner.
    private func write(_ data: Data, to file: String) throws {
        let temporary = "\(path)/.\(URL(fileURLWithPath: file).lastPathComponent).tmp"
        guard
            FileManager.default.createFile(
                atPath: temporary, contents: data, attributes: [.posixPermissions: 0o600])
        else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary])
        }
        try replace(URL(fileURLWithPath: file), with: URL(fileURLWithPath: temporary))
    }

    /// Keep the descriptor until the owner calls unlock(_:) on it.
    func lock() throws -> Int32 {
        let descriptor = open(lockFile, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: lockFile])
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw SyncError.alreadyRunning(root)
        }
        return descriptor
    }

    /// A forked child can still have a copy of this descriptor until it calls exec.
    /// Release the lock now so an immediate restart needn't wait for that copy to close.
    static func unlock(_ descriptor: Int32) {
        while flock(descriptor, LOCK_UN) != 0 && errno == EINTR {}
        close(descriptor)
    }
}
