import Crypto
import Foundation

extension LocalFS {
    /// Folder timestamps change as children move. A rename can also change
    /// ctime, which the placement step marks unknown with a zero timestamp.
    static func matches(_ path: String, isFolder: Bool, scanned: FileStat) -> Bool {
        guard let actual = status(path), actual.kind == (isFolder ? .folder : .file),
            actual.stat.device == scanned.device, actual.stat.inode == scanned.inode
        else { return false }
        if isFolder { return true }
        return actual.stat.size == scanned.size && actual.stat.modified == scanned.modified
            && (scanned.changed == 0 || actual.stat.changed == scanned.changed)
    }
}

/// A URL upload may reopen the file after an await (e.g. to retry a missing
/// blob). Pin the scanned file, then check a private copy against the planned
/// digest before exposing even the first chunk. The sync clears this scratch
/// directory at startup too, in case it crashed while uploading.
struct SyncUpload {
    let file: URL
    let modified: Date

    init?(from path: String, scanned: FileStat, digest: String, folder: StateFolder) throws {
        guard LocalFS.matches(path, isFolder: false, scanned: scanned) else { return nil }
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw Self.failure() }
        let source = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            do { try source.close() }
            catch { logFailure(error, during: "close sync upload source") }
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            logFailure(Self.failure(), during: "check sync upload source")
            return nil
        }
        guard info.st_mode & S_IFMT == S_IFREG, UInt64(info.st_ino) == scanned.inode else { return nil }
        #if canImport(Darwin)
            guard UInt64(UInt32(bitPattern: info.st_dev)) == scanned.device else { return nil }
        #else
            guard UInt64(info.st_dev) == scanned.device else { return nil }
        #endif

        guard mkdir(folder.downloads, 0o700) == 0 || (errno == EEXIST && LocalFS.isFolder(folder.downloads))
        else { throw Self.failure() }
        let scratch = folder.downloads + "/" + UUID().uuidString
        let output = open(scratch, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw Self.failure() }
        let copy = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        let copied = Result { try Self.copyAndHash(source, to: copy) }.logged("write sync upload copy")
        let closed = Result { try copy.close() }.logged("close sync upload copy")
        let result = copied.flatMap { actual in closed.map { actual } }
        switch result {
        case .failure(let error):
            Self.discard(scratch)
            throw error
        case .success(let actual):
            guard actual == digest, LocalFS.matches(path, isFolder: false, scanned: scanned) else {
                Self.discard(scratch)
                return nil
            }
        }
        file = URL(fileURLWithPath: scratch)
        modified = Date(timeIntervalSince1970: TimeInterval(scanned.modified) / 1_000_000_000)
    }

    private static func copyAndHash(_ source: FileHandle, to copy: FileHandle) throws -> String {
        var hash = SHA256()
        while let bytes = try source.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
            try copy.write(contentsOf: bytes)
        }
        return hash.finalize().hexString
    }

    private static func failure() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    private static func discard(_ path: String) {
        if !LocalFS.removeFile(path), errno != ENOENT {
            logFailure(failure(), during: "remove sync upload copy")
        }
    }

    func remove() { Self.discard(file.path) }
}
