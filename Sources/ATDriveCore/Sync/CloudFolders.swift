import Foundation

/// The folders other sync apps keep on a Mac, which `atdrive sync` stays out of: File Provider
/// folders (`~/Library/CloudStorage`: ATDrive's own Finder folder, Dropbox, Google Drive,
/// OneDrive…) and iCloud Drive (`~/Library/Mobile Documents`).
///
/// Two sync apps on one folder keep sending each other's changes round. With ATDrive's own Finder
/// folder it's a loop: Finder uploads the sync's state files (`.atdrive`), which moves the drive
/// on, which the sync saves again, every minute, for good; and every edit is uploaded twice.
public enum CloudFolders {
    /// Relative to the home folder.
    static let roots = ["Library/CloudStorage", "Library/Mobile Documents"]

    /// The name macOS gives ATDrive's Finder folder in `~/Library/CloudStorage` is this, then
    /// the account's handle.
    static let ownPrefix = "ATDrive-"

    /// Why `folder` can't be synced, if it can't: it's in one of these folders, or has one inside
    /// it. Symlinks are followed (on the part of the path that exists), and names are compared
    /// ignoring case, as a Mac's disk does.
    public static func problem(syncing folder: String, home: String) -> SyncError? {
        let target = resolved(folder)
        let home = resolved(home)
        for root in roots {
            let cloud = "\(home)/\(root)"
            if let inside = relative(target, to: cloud) {
                let top = inside.split(separator: "/").first.map(String.init)
                if root == "Library/Mobile Documents" {
                    return .insideCloudFolder(folder: folder, app: "iCloud Drive")
                }
                guard let top else { return .insideCloudFolder(folder: folder, app: "other sync apps") }
                if top.lowercased().hasPrefix(ownPrefix.lowercased()) { return .insideFinderFolder(folder) }
                return .insideCloudFolder(folder: folder, app: app(named: top))
            }
            if LocalFS.exists(cloud), relative(cloud, to: target) != nil {
                return .containsCloudFolder(folder: folder, cloud: cloud)
            }
        }
        return nil
    }

    /// `Dropbox`, `GoogleDrive-alice@example.com` → `GoogleDrive`, `OneDrive-Personal` → `OneDrive`.
    private static func app(named folder: String) -> String {
        String(folder.split(separator: "-", maxSplits: 1).first ?? Substring(folder))
    }

    /// `path` below `folder` (`""` for `folder` itself), ignoring case; `nil` if it isn't there.
    static func relative(_ path: String, to folder: String) -> String? {
        let lowerPath = path.lowercased()
        let lowerFolder = folder.lowercased()
        if lowerPath == lowerFolder { return "" }
        guard lowerPath.hasPrefix(lowerFolder + "/") else { return nil }
        return String(path.dropFirst(folder.count + 1))
    }

    /// `path` with symlinks resolved as far as it exists: a folder that's about to be created
    /// is placed where its existing parent really is.
    static func resolved(_ path: String) -> String {
        var existing = URL(fileURLWithPath: path).standardizedFileURL
        var rest: [String] = []
        while !LocalFS.exists(existing.path), existing.path != "/" {
            rest.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        var result = existing.resolvingSymlinksInPath().path
        for name in rest { result = result == "/" ? "/\(name)" : "\(result)/\(name)" }
        return result
    }
}
