import Foundation
import Testing

@testable import ATDriveCore

extension MountTests {
    private func fileVersions(in destination: Drive, from before: DriveSnapshot, to after: DriveSnapshot)
        async throws -> [String]
    {
        var written = [String]()
        for version in after.history.versions.values where before.history.versions[version.id] == nil {
            guard let record = after.history.record(at: version), record.kind == .file else { continue }
            let node = Node(id: version.node, cid: version.cid, record: record)
            var data = Data()
            try await destination.read(node) { data.append($0) }
            written.append(String(decoding: data, as: UTF8.self))
        }
        return written
    }

    /// A local deletion and redaction happen before a folder moves into another space.
    /// Inspect every destination version, even the ones absent from the final listing.
    @Test func movingFolderMustNotPublishRemovedOrRedactedBytes() async throws {
        let (destination, _) = try await mountSpace("shared", plain: true)
        _ = try await joined.update(nil)
        let docs = try await joined.createFolder(named: "docs", in: nil)
        _ = try await joined.upload(try file("private removed bytes"), as: "private.txt", in: docs.id)
        _ = try await joined.upload(try file("private draft bytes"), as: "draft.txt", in: docs.id)
        _ = try await joined.upload(try file("keep me"), as: "public.txt", in: docs.id)
        let ignored = try await joined.upload(try file("private ignored bytes"), as: ".DS_Store", in: docs.id)
        let sync = try sync()
        try await sync.sync()
        let before = try await destination.update(nil)

        let original = folder.appendingPathComponent("docs")
        try FileManager.default.removeItem(at: original.appendingPathComponent("private.txt"))
        try Data("redacted".utf8).write(to: original.appendingPathComponent("draft.txt"))
        try FileManager.default.moveItem(at: original, to: folder.appendingPathComponent("shared/docs"))
        try await sync.sync()

        let after = try await destination.update(before)
        let root = try #require(try after.tree.locate(DrivePath("/docs")))
        #expect(after.tree.children(of: root.id).map(\.name).sorted() == ["draft.txt", "public.txt"])
        let written = try await fileVersions(in: destination, from: before, to: after)
        #expect(written.contains("keep me"))
        #expect(written.contains("redacted"))
        #expect(!written.contains("private removed bytes"))
        #expect(!written.contains("private draft bytes"))
        #expect(!written.contains("private ignored bytes"))
        #expect(try await home.tree().nodes[ignored.id]?.record.parent == docs.id)
        #expect(try await sync.sync().changes == 0)
    }

    /// Interrupt once before the final upload and once before source retirement.
    /// Reopen the sync from disk in both cases, keeping the partial destination.
    @Test(arguments: [false, true])
    func transferRetryPreservesBothSides(untilCleanup: Bool) async throws {
        let (destination, _) = try await mountSpace("shared", plain: true)
        _ = try await joined.update(nil)
        let docs = try await joined.createFolder(named: "docs", in: nil)
        let sub = try await joined.createFolder(named: "sub", in: docs.id)
        let secret = try await joined.upload(try file("private version"), as: "z.txt", in: sub.id)
        let visible = try await joined.upload(try file("final"), as: "a.txt", in: sub.id)
        let before = try await destination.update(nil)
        do {
            let first = try sync()
            try await first.sync()
            let target = folder.appendingPathComponent("shared/docs")
            try FileManager.default.moveItem(at: folder.appendingPathComponent("docs"), to: target)
            try Data("safe".utf8).write(to: target.appendingPathComponent("sub/z.txt"))
            pds.failingAfter["com.atproto.space.applyWrites"] = untilCleanup ? 4 : 3
            await #expect(throws: XRPCError.self) { try await first.sync() }
            pds.failingAfter.removeAll()
            let state = StateFolder(root: first.root)
            let saved = try #require(try state.load())
            let live = try await joined.tree()
            #expect(Set(saved.items.keys) == Set(live.nodes.keys))
            #expect(live.nodes[secret.id] != nil && live.nodes[visible.id] != nil)
            #expect(try await contents(secret) == "private version")
            let scratch = try FileManager.default.contentsOfDirectory(atPath: state.downloads)
            #expect(scratch.isEmpty)
        }

        let restarted = try sync()
        try await restarted.sync()
        let complete = try await joined.tree()
        #expect(complete.nodes[docs.id] == nil && complete.nodes[secret.id] == nil)
        let after = try await destination.update(before)
        let final = try #require(try after.tree.locate(DrivePath("/docs/sub")))
        #expect(after.tree.children(of: final.id).map(\.name).sorted() == ["a.txt", "z.txt"])
        let written = try await fileVersions(in: destination, from: before, to: after)
        #expect(written.sorted() == ["final", "safe"])
        pds.resetCounts()
        #expect(try await restarted.sync().changes == 0)
        #expect(pds.count("com.atproto.space.applyWrites") == 0)
    }

    @Test func movingFolderLeavesConcurrentSourceChangesPrivate() async throws {
        let (destination, _) = try await mountSpace("shared", plain: true)
        _ = try await joined.update(nil)
        let docs = try await joined.createFolder(named: "docs", in: nil)
        let note = try await joined.upload(try file("superseded"), as: "note", in: docs.id)
        let removed = try await joined.upload(try file("withdrawn"), as: "gone", in: docs.id)
        let publicFile = try await joined.upload(try file("public"), as: "public", in: docs.id)
        let sync = try sync()
        try await sync.sync()
        try FileManager.default.moveItem(
            at: folder.appendingPathComponent("docs"), to: folder.appendingPathComponent("shared/docs"))
        try await joined.delete([removed])
        _ = try await joined.upload(try file("unseen edit"), as: "note", in: docs.id, replacing: note)
        _ = try await joined.upload(try file("unseen file"), as: "private", in: docs.id)
        try await sync.sync()
        #expect(local("docs/note") == "unseen edit")
        #expect(local("docs/private") == "unseen file")
        #expect(local("shared/docs/note") == nil)
        #expect(local("shared/docs/gone") == nil)
        #expect(local("shared/docs/public") == "public")
        let history = try await destination.update(nil).history
        let files = history.versions.values.compactMap { history.record(at: $0) }.filter { $0.kind == .file }
        #expect(files.map(\.sha256) == [publicFile.record.sha256])
        #expect(try await sync.sync().changes == 0)
    }

    @Test func aSyncMoveCannotImplicitlyCopyAcrossSpaces() async throws {
        let (destination, mount) = try await mountSpace("shared", plain: true)
        _ = try await joined.update(nil)
        let docs = try await joined.createFolder(named: "docs", in: nil)
        let child = try await joined.upload(try file("private"), as: "child", in: docs.id)
        pds.resetCounts()
        for node in [docs, child] {
            await #expect(throws: ATDriveError.self) {
                try await joined.moveWithinSpace(node, to: mount.id, as: node.name)
            }
        }
        #expect(pds.count("com.atproto.space.applyWrites") == 0)
        #expect(try await destination.tree().nodes.isEmpty)
        #expect(try await home.tree().nodes[child.id] != nil)
    }

    @Test func aChangedTransferSourceBlocksDeletionUntilItsUploadLands() async throws {
        let (destination, _) = try await mountSpace("shared", plain: true)
        _ = try await joined.update(nil)
        let docs = try await joined.createFolder(named: "docs", in: nil)
        let child = try await joined.upload(try file("private draft"), as: "child", in: docs.id)
        let sync = try sync()
        try await sync.sync()
        let target = folder.appendingPathComponent("shared/docs")
        try FileManager.default.moveItem(at: folder.appendingPathComponent("docs"), to: target)
        pds.meanwhile {
            try Data("approved".utf8).write(to: target.appendingPathComponent("child"), options: .atomic)
        }
        try await sync.sync()
        pds.onRequest = nil
        #expect(try await home.tree().nodes[child.id] != nil)
        let partial = try await destination.update(nil)
        #expect(partial.history.versions.values.allSatisfy { partial.history.record(at: $0)?.kind != .file })
        try await sync.sync()
        let final = try await joined.tree()
        let transferred = try #require(try final.locate(DrivePath("/shared/docs/child")))
        #expect(try await contents(transferred) == "approved")
        #expect(final.nodes[child.id] == nil && final.nodes[docs.id] == nil)
        #expect(try await sync.sync().changes == 0)
    }
}

extension MountTests {
    @Test(arguments: [false, true])
    func aTransferRetryKeepsIgnoredSourceContents(sourceBlocked: Bool) async throws {
        let (destination, _) = try await mountSpace("shared", plain: true)
        _ = try await joined.update(nil)
        let docs = try await joined.createFolder(named: "docs", in: nil)
        let ignored = try await joined.upload(try file("ignored private bytes"), as: ".DS_Store", in: docs.id)
        _ = try await joined.upload(try file("public"), as: "public", in: docs.id)
        let source = folder.appendingPathComponent("docs")
        let target = folder.appendingPathComponent("shared/docs")
        do {
            let first = try sync()
            try await first.sync()
            try FileManager.default.moveItem(at: source, to: target)
            if sourceBlocked {
                let outside = try temporaryDirectory()
                try FileManager.default.createSymbolicLink(at: source, withDestinationURL: outside)
            }
            pds.failingAfter["com.atproto.space.applyWrites"] = 1
            await #expect(throws: XRPCError.self) { try await first.sync() }
            pds.failingAfter.removeAll()
            #expect(try await home.tree().nodes[ignored.id]?.record.parent == docs.id)
            let checkpoint = try #require(try StateFolder(root: first.root).load())
            #expect((checkpoint.items[docs.id]?.pending == .restoreSourceFolder) == sourceBlocked)
        }
        if sourceBlocked { try FileManager.default.removeItem(at: source) }
        let restarted = try sync()
        try await restarted.sync()
        let final = try await home.tree()
        #expect(final.nodes[ignored.id]?.record.parent == docs.id)
        #expect(final.nodes[docs.id]?.isFolder == true)
        #expect(try await destination.tree().locate(DrivePath("/docs/public")) != nil)
        let checkpoint = try #require(try StateFolder(root: restarted.root).load())
        #expect(checkpoint.items[docs.id]?.pending == nil)
        #expect(try await restarted.sync().changes == 0)
    }
}

@Test func transferRemappingIsAtomicAndPreservesTheScan() throws {
    let folder = SyncEntry(parent: nil, name: "docs", isFolder: true, sha256: nil)
    let note = SyncEntry(parent: "folder", name: "note", isFolder: false, sha256: "sha")
    let stat = FileStat(device: 1, inode: 2, size: 3, modified: 4, changed: 5)
    let scan = LocalView(
        items: [
            "folder": .init(entry: folder, path: "docs", stat: stat, source: .scanned),
            "note": .init(entry: note, path: "docs/note", stat: stat, source: .saved),
        ], status: .settling, sourceEdits: [], skipped: [], folders: [])
    let destination = temporaryID("docs")
    let child = temporaryID("docs/note")
    let result = try scan.remapping(["folder": destination, "note": child], retaining: [])

    #expect(result.items[child]?.entry.parent == destination)
    #expect(result.items[child]?.path == "docs/note")
    #expect(result.items[child]?.stat == stat)
    #expect(result.items[child]?.source == .saved)
    #expect(result.status == .settling)
    #expect(throws: ATDriveError.self) {
        try scan.remapping(["folder": destination, "note": destination], retaining: [])
    }
    #expect(scan.items["note"]?.entry == note)
    #expect(scan.items["note"]?.path == "docs/note")
    #expect(scan.items["note"]?.source == .saved)
}
