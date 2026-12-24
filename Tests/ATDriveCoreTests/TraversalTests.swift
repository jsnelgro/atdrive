import Foundation
import Testing

@testable import ATDriveCore

extension FolderSyncTests {
    @Test func mixedSiblingsKeepBreadthFirstSyncOrder() async throws {
        for path in ["z/end", "a/b/nested", "a/leaf", "m"] {
            try write(path, path)
        }
        let log = Log()
        let sync = try FolderSync(folder: folder, drive: drive, settle: 0) { log.add($0) }
        let pass = try await sync.sync()
        let steps = log.events.filter { $0.kind == .uploaded || $0.kind == .createdFolderOnDrive }
        #expect(steps.map(\.path) == ["/a", "/m", "/z", "/a/b", "/a/leaf", "/z/end", "/a/b/nested"])
        #expect(pass.changes == steps.count)
        try await expectSettled(sync)
    }

    @Test func nestedNameClashKeepsBothPathsAfterPairingFolders() async throws {
        try write("one/two/name.txt", "local")
        try await put("/one/two/name.txt", "remote")
        let log = Log()
        let sync = try FolderSync(folder: folder, drive: drive, settle: 0) { log.add($0) }
        try await sync.sync()
        let renamed = try #require(log.events.first { $0.kind == .renamed })
        #expect(renamed.path == "/one/two/name.txt")
        let path = try #require(renamed.detail)
        #expect(path.hasPrefix("/one/two/name (conflicted copy "))
        #expect(path.hasSuffix(").txt"))
        #expect(read("one/two/name.txt") == "remote")
        #expect(read(String(path.dropFirst())) == "local")
        try await expectSettled(sync)
    }
}
