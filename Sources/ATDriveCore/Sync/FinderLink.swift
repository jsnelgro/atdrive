import Foundation

/// The synced folder (`sync.folder`, `~/atdrive` unless set) on a Mac where the ATDrive app keeps
/// the drive in Finder: a link to the Finder folder (`~/Library/CloudStorage/ATDrive-<handle>`),
/// so the drive is at a short path in Terminal too. Finder does all the syncing; there's one copy
/// of the drive on the Mac, so nothing loops (see `CloudFolders`).
///
/// The app keeps the link (and `atdrive sync`, inside the app, mends it). Nothing here replaces
/// anything but a link to an ATDrive Finder folder, or a link to nothing: someone's own folder or
/// link is left as it is, and said so. A folder `atdrive sync` kept in sync is the exception: it
/// was the drive, so it's synced one last time and moved to the Trash (`retire`), never deleted.
public enum FinderLink {
    /// What's at the synced folder's path.
    public enum Existing: Sendable, Equatable {
        case nothing
        /// A symlink, and where it points (as written).
        case link(String)
        /// A folder `atdrive sync` keeps in sync (it has `.atdrive/state.json`).
        case syncedFolder
        /// Any other folder.
        case folder
        /// A file, or something else.
        case other
    }

    public static func existing(at path: String) -> Existing {
        guard let status = LocalFS.status(path) else { return .nothing }
        switch status.kind {
        case .folder:
            return LocalFS.exists(StateFolder(root: path).stateFile) ? .syncedFolder : .folder
        case .file:
            return .other
        case .other:
            guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else {
                return .other
            }
            return .link(destination)
        }
    }

    /// Whether `path` is (or, for a link, points at) an ATDrive Finder folder, of any account:
    /// `…/Library/CloudStorage/ATDrive-…`. Case is ignored, as a Mac's disk does.
    public static func isFinderFolder(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let parent = url.deletingLastPathComponent().path.lowercased()
        return url.lastPathComponent.lowercased().hasPrefix(CloudFolders.ownPrefix.lowercased())
            && parent.hasSuffix("/library/cloudstorage")
    }

    public enum Outcome: Sendable, Equatable {
        /// Made, or pointed at the Finder folder again (it was a link to an old one, or to nothing).
        case linked
        /// It already was.
        case alreadyLinked
        /// Something else is there, which is left alone.
        case blocked(Existing)
    }

    /// Makes `path` a link to `finder`, the Finder folder, where that's safe: a link to an ATDrive
    /// Finder folder (an old name, after signing in again) or to nothing is replaced, and nothing
    /// else is. Its parent folder is made if needed.
    public static func link(_ path: String, to finder: String) throws -> Outcome {
        let existing = existing(at: path)
        switch existing {
        case .nothing:
            break
        case .link(let destination):
            if destination == finder { return .alreadyLinked }
            let absolute =
                destination.hasPrefix("/")
                ? destination
                : URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(destination).path
            guard isFinderFolder(absolute) || !LocalFS.exists(absolute) else { return .blocked(existing) }
            try FileManager.default.removeItem(atPath: path)
        case .syncedFolder, .folder, .other:
            return .blocked(existing)
        }
        try FileManager.default.createDirectory(
            atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: finder)
        return .linked
    }

    /// Removes the link at `path` if it points at an ATDrive Finder folder (signing out: it would
    /// point at nothing). Anything else is left. Whether it removed one.
    @discardableResult
    public static func remove(_ path: String) -> Bool {
        guard case .link(let destination) = existing(at: path), isFinderFolder(destination) else { return false }
        return (try? FileManager.default.removeItem(atPath: path)) != nil
    }

    /// A folder `atdrive sync` kept in sync, retired for the Finder folder.
    public struct Retired: Sendable, Equatable {
        /// Whether it was synced one last time first (it isn't if it's another account's).
        public var synced: Bool
        /// What was in it that the drive doesn't have (relative paths): what's ignored (the
        /// outermost thing, a folder rather than all that's in it), and what couldn't be synced.
        /// It's in the Trash, with the rest.
        public var onlyHere: [String]
    }

    /// Syncs a folder `atdrive sync` kept in sync once more, so what changed in it reaches the
    /// drive, then hands it to `moveToTrash`: never deleted. Throws, moving nothing, if it can't
    /// be synced now (another `atdrive sync` is syncing it: `SyncError.alreadyRunning`; something
    /// in it is still being written: `RetireError`; or the drive can't be reached): try again
    /// later. A folder synced with another account is moved
    /// without syncing (this account can't).
    public static func retire(
        _ path: String, drive: JoinedDrive, ignore: IgnoreSettings,
        moveToTrash: (String) async throws -> Void
    ) async throws -> Retired {
        var synced = false
        var onlyHere: Set<String> = []
        do {
            let skipped = SkippedPaths()
            let sync = try FolderSync(folder: URL(fileURLWithPath: path), drive: drive, ignore: ignore) { event in
                if event.kind == .skipped || event.kind == .unreadable { skipped.add(event.path) }
            }
            // Only what's here has to reach the drive: what's new there isn't downloaded into a
            // folder that's going to the Trash.
            var result = try await sync.sync(downloading: false)
            for _ in 0..<15 where result.waiting {  // files still being written
                try await Task.sleep(for: .seconds(2))
                result = try await sync.sync(checkRemote: false, downloading: false)
            }
            synced = true
            for skippedPath in skipped.paths {
                // Unreadable: on the drive but not readable here, which isn't this folder's.
                if LocalFS.exists(path + skippedPath) { onlyHere.insert(String(skippedPath.dropFirst())) }
            }
            if result.waiting { throw RetireError.stillChanging(path) }
        } catch SyncError.otherAccount(_, _) {
            // Another account's: moved as it is.
        }
        let scan = try FolderScan(root: path, ignore: ignore)
        onlyHere.formUnion(scan.ignored.map(\.path))
        onlyHere.formUnion(scan.skipped)
        try await moveToTrash(path)
        return Retired(synced: synced, onlyHere: onlyHere.sorted())
    }
}

/// Why a synced folder wasn't retired yet (`FinderLink.retire`).
public enum RetireError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Something in it kept changing: it's still being written.
    case stillChanging(String)

    public var description: String {
        switch self {
        case .stillChanging(let folder): "something in \(folder) is still being written"
        }
    }
}

/// What a pass reported skipping, collected from its log (which may be called from any task).
private final class SkippedPaths: @unchecked Sendable {
    private let lock = NSLock()
    private var collected: Set<String> = []
    func add(_ path: String) { lock.withLock { _ = collected.insert(path) } }
    var paths: Set<String> { lock.withLock { collected } }
}

/// What the app records for the `atdrive` inside it: where the Finder folder is, for which
/// account. `finder-folder.json` in the App Group container. It's written when the app adds the
/// drive to Finder, and removed when it signs out.
public struct FinderFolderRecord: Codable, Sendable, Equatable {
    /// The account's DID.
    public var account: String
    /// The Finder folder (`~/Library/CloudStorage/ATDrive-<handle>`).
    public var path: String

    public init(account: String, path: String) {
        self.account = account
        self.path = path
    }

    static func file(in container: URL) -> URL { container.appendingPathComponent("finder-folder.json") }

    public static func load(container: URL) -> FinderFolderRecord? {
        guard let data = FileManager.default.contents(atPath: file(in: container).path) else { return nil }
        return try? JSONDecoder().decode(FinderFolderRecord.self, from: data)
    }

    public func save(container: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.file(in: container), options: .atomic)
    }

    public static func delete(container: URL) {
        try? FileManager.default.removeItem(at: file(in: container))
    }
}

/// What `atdrive sync` does on a Mac: sync a folder, as on Linux, unless the ATDrive app keeps
/// the drive in Finder there. Then Finder does the syncing, alone (two copies of one drive on one
/// Mac only send each other's changes round), and `sync.folder` is a link to its folder
/// (`FinderLink`): the `atdrive` inside the app makes or mends it; another `atdrive` says so.
public enum FinderMode: Sendable, Equatable {
    /// No Finder folder: sync, as on Linux.
    case folderSync
    /// Make `sync.folder` a link to this Finder folder (the `atdrive` inside the app).
    case link(finder: String)
    /// The app keeps the drive in this Finder folder, and this `atdrive` isn't the app's.
    case refuse(finder: String)

    /// `record`: what the app recorded (`FinderFolderRecord`), which only the `atdrive` inside
    /// it can read (`insideApp`). Without one, ATDrive Finder folders in `home` say the app is
    /// there; the `atdrive` inside the app uses one only if it's the only one.
    public static func decide(record: FinderFolderRecord?, insideApp: Bool, home: String) -> FinderMode {
        let folders = finderFolders(home: home)
        if insideApp {
            if let record { return .link(finder: record.path) }
            return folders.count == 1 ? .link(finder: folders[0]) : .folderSync
        }
        return folders.first.map { .refuse(finder: $0) } ?? .folderSync
    }

    /// The ATDrive Finder folders in `home` (`~/Library/CloudStorage/ATDrive-…`), sorted.
    public static func finderFolders(home: String) -> [String] {
        let cloud = "\(home)/Library/CloudStorage"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: cloud)) ?? []
        return names.map { "\(cloud)/\($0)" }.filter { FinderLink.isFinderFolder($0) && LocalFS.isFolder($0) }.sorted()
    }
}

/// Why `atdrive sync` won't, on a Mac where the app keeps the drive in Finder.
public enum FinderModeError: Error, Sendable, Equatable, CustomStringConvertible {
    /// This `atdrive` isn't the one inside the app. `folder`: `sync.folder`, where the app links to it.
    case appKeepsIt(finder: String, folder: String)
    /// Something of the user's is where the link goes.
    case blocked(folder: String, FinderLink.Existing)

    public var description: String {
        switch self {
        case .appKeepsIt(let finder, let folder):
            "The ATDrive app keeps your drive in sync on this Mac, in Finder (\(finder)), and links \(folder) "
                + "(sync.folder) to it: atdrive sync won't keep a second copy beside it. Use the folder as it is, or the "
                + "atdrive command inside the app (ATDrive's menu > Install Command-Line Tool…), which "
                + "mends the link. To sync with this command instead, sign out in the ATDrive app first"
        case .blocked(let folder, let existing):
            "\(folder) is \(existing == .other ? "a file" : existing == .folder ? "a folder" : "a link") of yours, "
                + "so atdrive sync didn't put a link to your drive there. Move it, or set sync.folder in "
                + "~/.config/atdrive/config.toml to another place"
        }
    }
}
