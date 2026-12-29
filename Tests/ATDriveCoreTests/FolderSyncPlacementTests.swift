import Foundation
import Testing

@testable import ATDriveCore

extension FolderSyncTests {
    @Test func aSymlinkSubstitutedDuringFetchCannotUpload() async throws {
        let sync = try open()
        try await sync.sync()
        try write("note", "selected bytes")
        let secret = try temporaryDirectory().appendingPathComponent("secret")
        try Data("private".utf8).write(to: secret)
        let note = folder.appendingPathComponent("note")
        pds.resetCounts()
        pds.meanwhile(before: "com.atproto.space.listRepoOps") {
            try FileManager.default.removeItem(at: note)
            try FileManager.default.createSymbolicLink(at: note, withDestinationURL: secret)
        }
        try await sync.sync()
        pds.onRequest = nil
        #expect(pds.uploads == 0)
        #expect(try await driveFiles().isEmpty)
        #expect(try String(contentsOf: secret, encoding: .utf8) == "private")
        try remove("note")
        try write("note", "approved")
        try await sync.sync()
        #expect(try await driveContents("/note") == "approved")
    }

    @Test func aReplacedFolderCannotBeStagedForARemoteMove() async throws {
        try write("before/file", "keep")
        let sync = try open()
        try await sync.sync()
        try await other.move(try await node("/before"), to: nil, as: "after")
        let before = folder.appendingPathComponent("before")
        let displaced = try temporaryDirectory().appendingPathComponent("displaced")
        pds.meanwhile(before: "com.atproto.space.listRepoOps") {
            try FileManager.default.moveItem(at: before, to: displaced)
            try Data("new file".utf8).write(to: before)
        }
        try await sync.sync()
        pds.onRequest = nil
        #expect(read("before") == "new file")
        #expect(!LocalFS.exists(folder.appendingPathComponent("after").path))
        try remove("before")
        try FileManager.default.moveItem(at: displaced, to: before)
        try await sync.sync()
        #expect(read("after/file") == "keep")
    }

    @Test func changedDownloadParentDoesNotRedirectPlacement() async throws {
        try write("docs/first", "keep")
        let sync = try open()
        try await sync.sync()
        try await put("/docs/second", "from the drive")
        let docs = folder.appendingPathComponent("docs")
        let outside = try temporaryDirectory()
        let displaced = outside.appendingPathComponent("displaced")
        pds.meanwhile(before: "com.atproto.space.getBlob") {
            try FileManager.default.moveItem(at: docs, to: displaced)
            try FileManager.default.createSymbolicLink(at: docs, withDestinationURL: outside)
        }
        try await sync.sync()
        pds.onRequest = nil
        #expect(!LocalFS.exists(outside.appendingPathComponent("second").path))
        try remove("docs")
        try FileManager.default.moveItem(at: displaced, to: docs)
        try await sync.sync()
        #expect(read("docs/second") == "from the drive")
    }

    @Test func uploadSnapshotRequiresPlannedBytesAndIsOwnerPrivate() throws {
        try write("file", "expected")
        let sync = try open()
        let state = StateFolder(root: sync.root)
        let source = folder.appendingPathComponent("file")
        let scanned = try #require(LocalFS.status(source.path)?.stat)
        #expect(try SyncUpload(from: source.path, scanned: scanned, digest: "other", folder: state) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: state.downloads).isEmpty)
        let digest = try LocalFS.sha256(source.path)
        let copy = try #require(try SyncUpload(from: source.path, scanned: scanned, digest: digest, folder: state))
        defer { copy.remove() }
        let attributes = try FileManager.default.attributesOfItem(atPath: copy.file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        try write("file", "new private bytes")
        #expect(try String(contentsOf: copy.file, encoding: .utf8) == "expected")
    }
}
