import Foundation

extension LocalFS {
    /// After a rename, unreadable bytes cannot authorize a replacement or deletion.
    static func hasDigest(_ expected: String, at path: String) -> Bool {
        do { return try sha256(path) == expected }
        catch {
            logFailure(error, during: "verify moved file")
            return false
        }
    }
}

/// Only retire bytes that still match this scan. The journal names the old
/// path before the first rename. Anything left in staging is recovered, even
/// after a crash or a competing save that took the original name.
struct ScannedFile {
    let stat: FileStat
    let digest: String

    func retire(
        _ path: String, staging old: String, replacingWith replacement: String? = nil,
        move: (String, String) -> Bool = LocalFS.move
    ) -> Bool {
        guard LocalFS.matches(path, isFolder: false, scanned: stat), move(path, old) else { return false }
        // Renaming changes ctime. Check the identity again now that the
        // name in the user's folder can no longer affect what we remove.
        guard LocalFS.matches(old, isFolder: false, scanned: stat.ignoringChangeTime),
            let before = LocalFS.status(old)?.stat
        else { return false }

        if let replacement {
            LocalFS.copyPermissions(from: old, to: replacement)
            // An editor may have claimed the name in the meantime.
            guard move(replacement, path) else { return false }
        }

        // A save through an already open descriptor can change the displaced
        // inode too. Recover any changed or unreadable copy from the journal.
        guard LocalFS.hasDigest(digest, at: old),
            LocalFS.matches(old, isFolder: false, scanned: before)
        else { return false }
        return LocalFS.removeFile(old)
    }
}

extension StateFolder {
    /// One journal per pass through placement, regardless of file count.
    func beginStaging(_ paths: [String: String]) throws {
        guard !paths.isEmpty else { return }
        try FileManager.default.createDirectory(
            atPath: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(paths).write(to: URL(fileURLWithPath: journal), options: .atomic)
    }
}
