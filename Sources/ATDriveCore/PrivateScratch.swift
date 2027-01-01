import Foundation

/// Internal conversions may put decrypted bytes in a shared temporary directory.
/// Create both levels exclusively and privately, before writing the first byte.
/// The consumer only sees a closed, completely written file.
func withPrivateScratch<T>(
    write: (FileHandle) async throws -> Void, use: (URL) async throws -> T
) async throws -> T {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("atdrive-copy-\(UUID().uuidString)", isDirectory: true)
    guard mkdir(directory.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer {
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            logFailure(error, during: "Remove private copy directory")
        }
    }
    let file = directory.appendingPathComponent("contents")
    let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    let written = await attempt { try await write(handle) }
    // Always close before handing off the file. A close failure must never mask
    // the original write error or allow a partial copy to reach the consumer.
    let closed = Result { try handle.close() }.logged("close private copy")
    try written.logged("write private copy").get()
    try closed.get()
    try Task.checkCancellation()
    return try await use(file)
}

extension Drive {
    func withPrivateCopy<T>(of node: Node, _ use: (URL) async throws -> T) async throws -> T {
        try await withPrivateScratch { handle in
            try await read(node) { try handle.write(contentsOf: $0) }
        } use: { file in
            try await use(file)
        }
    }
}
