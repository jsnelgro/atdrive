import Foundation
import Testing

@testable import ATDriveCore

struct SyncDeletionTests {
    private func folder(_ id: String, in parent: String? = nil) -> Node {
        Node(id: id, cid: id, record: NodeRecord(name: id, parent: parent, kind: .folder))
    }

    @Test func deletesIgnoredChildrenButStopsAtProtectedAndRetainedFolders() {
        let tree = DriveTree([
            folder("root"), folder("nested", in: "root"), folder("ignored", in: "nested"),
            folder("below", in: "ignored"), folder("unknown", in: "root"), folder("held", in: "root"),
            folder("readOnly", in: "root"), folder("retained", in: "root"), folder("travels", in: "retained"),
            folder("other"), folder("last", in: "other"),
        ])
        let deleted: Set<String> = ["root", "nested", "other", "last"]
        let result = SyncDeletions(deleted, in: tree) { ["ignored", "below", "travels"].contains($0) }
        #expect(result.roots == ["other", "root"])
        #expect(Set(result.ordered) == deleted.union(["ignored", "below"]))
        #expect(result.ordered.count == 6)
        var done = Set<String>()
        for id in result.ordered {
            if let parent = tree.parent(of: id) { #expect(!done.contains(parent)) }
            done.insert(id)
        }
    }

    @Test func deepDeletionHasOneEntryPerNodeInPostorder() {
        // Typed, and a step at a time: as one expression the compiler gave up on it.
        let nodes: [Node] = (0..<1000).map { (index: Int) -> Node in
            let parent: String? = index == 0 ? nil : String(index - 1)
            return folder(String(index), in: parent)
        }
        let result = SyncDeletions(Set(nodes.map(\.id)), in: DriveTree(nodes)) { _ in false }
        #expect(result.roots == ["0"])
        #expect(result.ordered == nodes.reversed().map(\.id))
    }
}

extension FolderSyncTests {
    @Test func reportsOnlyTheOutermostDeletionsIncludingIgnoredContents() async throws {
        try write(".atdriveignore", "*.cache\n")
        try write("one/nested/file", "1")
        try write("two/child", "2")
        let log = Log()
        let sync = try FolderSync(folder: folder, drive: drive, settle: 0) { log.add($0) }
        try await sync.sync()
        try await put("/one/nested/ignored.cache", "ignored")
        try remove("one")
        try remove("two")
        try await sync.sync()
        #expect(try await driveFiles() == [".atdriveignore"])
        #expect(log.events.filter { $0.kind == .deletedFromDrive }.map(\.path) == ["/one", "/two"])
        try await expectSettled(sync)
    }
}
