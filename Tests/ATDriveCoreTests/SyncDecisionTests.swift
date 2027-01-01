import Foundation
import Testing

@testable import ATDriveCore

struct SyncDecisionTests {
    private func checkpointItem(_ fields: String) throws -> SyncState.Item {
        let json = """
            {"name":"entry","stat":{"device":1,"inode":2,"size":3,"modified":4,"changed":5},\(fields)}
            """
        return try JSONDecoder().decode(SyncState.Item.self, from: Data(json.utf8))
    }

    @Test func versionOneItemsRoundTrip() throws {
        let file = try checkpointItem(#""folder":false,"sha256":"digest""#)
        let folder = try checkpointItem(#""folder":true,"pending":"restoreSourceFolder""#)
        #expect(file.contents == .file(sha256: "digest"))
        #expect(folder.contents == .folder(.restoreSourceFolder))
        for item in [file, folder] {
            let data = try JSONEncoder().encode(item)
            let decoded = try JSONDecoder().decode(SyncState.Item.self, from: data)
            #expect(decoded == item)
        }
    }

    @Test func rejectsContradictoryCheckpoints() {
        #expect(throws: DecodingError.self) {
            try checkpointItem(#""folder":true,"sha256":"digest""#)
        }
        #expect(throws: DecodingError.self) {
            try checkpointItem(#""folder":false,"pending":"restoreSourceFolder""#)
        }
    }

    @Test func onlyAgreedProgressCanAdvanceTheCheckpoint() {
        let stat = FileStat(device: 1, inode: 2, size: 3, modified: 4, changed: 5)
        let scanned = SyncProgress.active(.ready(stat, .scanned), .write)
        let completed = scanned.finishingRemote()
        #expect(scanned.agreedStat(isFolder: false, recently: 3) == nil)
        #expect(completed.agreedStat(isFolder: false, recently: 3)?.changed == 0)
        #expect(completed.agreedStat(isFolder: false, recently: 6) == stat)
        let blocked = SyncProgress.blocked.advancing(to: .ready(stat, .written)).finishingRemote()
        #expect(blocked.agreedStat(isFolder: false, recently: 3) == nil)
    }

    @Test func rejectsDuplicateStagingSourcesBeforeMovingAnything() {
        let folder = StateFolder(root: "/unused")
        #expect(throws: ATDriveError.self) {
            try StagingPlan([("id", "one"), ("id", "two")], in: folder)
        }
    }

    @Test func renameAndEditAreOneRemoteUpdateWithinASpace() {
        let original = SyncEntry(parent: nil, name: "old", contents: .file(sha256: "before"))
        let desired = SyncEntry(parent: nil, name: "new", contents: .file(sha256: "after"))
        let record = NodeRecord(name: "old", parent: nil, kind: .file, sha256: "before")
        let node = Node(id: "id", cid: "cid", record: record)
        let update = SyncRemoteAction.plan(desired, existing: node, original: original, destination: nil)
        guard case .update(let source, moved: true) = update else {
            Issue.record("Expected an update that also moves the file")
            return
        }
        #expect(source == node)
        let events = update.events(in: DriveTree([node]), destination: "/new")
        #expect(events.map(\.kind) == [.movedOnDrive, .uploaded])
        let other = SyncRemoteAction.plan(desired, existing: node, original: original, destination: "share")
        guard case .spaceChanged = other else {
            Issue.record("A cross-space move must be planned separately")
            return
        }
        #expect(other.events(in: DriveTree([node]), destination: "/new").isEmpty)
    }

    @Test func failuresLogTheOperationWithoutPrivateDetails() {
        let error = ATDriveError.notFound("/private/account/report")
        let summary = failureSummary(error, during: "read checkpoint")
        #expect(summary.contains("read checkpoint"))
        #expect(summary.contains("ATDriveError"))
        #expect(!summary.contains("private"))
        #expect(!summary.contains("report"))
    }
}

extension FolderSyncTests {
    @Test(arguments: [SyncEvent.Kind.uploaded, .downloaded])
    func cancellationCheckpointsOnlyFinishedTransfers(after event: SyncEvent.Kind) async throws {
        for name in ["a.txt", "b.txt"] {
            if event == .uploaded { try write(name, name) }
            else { try await put(name, name) }
        }

        // Cancel between transfers, after the first one has landed on the other side.
        let pass = Task { [folder, drive] in
            let sync = try FolderSync(folder: folder, drive: drive, settle: 0) { change in
                if change.kind == event { withUnsafeCurrentTask { $0?.cancel() } }
            }
            _ = try await sync.sync()
        }
        await #expect(throws: CancellationError.self) { try await pass.value }
        let completed = try savedState().items.values.map(\.name)
        #expect(completed.count == 1)
        if event == .uploaded {
            #expect(try await driveFiles() == completed)
        } else {
            #expect(try localFiles() == completed)
        }

        let resumed = try open()
        #expect(try await resumed.sync().changes == 1)
        try await expectSettled(resumed)
    }

    @Test func missingBytesKeepTheLastAgreedDigestWithoutAuthorizingAWrite() throws {
        try write("note", "new bytes")
        let scan = try FolderScan(root: folder.path)
        let previous = FileStat(device: 1, inode: 2, size: 3, modified: 4, changed: 5)
        let item = SyncState.Item(parent: nil, name: "note", contents: .file(sha256: "old"), stat: previous)
        let base = SyncBase(["id": item])
        // Reproduce a read failure after enumeration without relying on permissions.
        try remove("note")
        let view = try LocalView(scan: scan, base: base, root: folder.path, settle: 0)
        #expect(view.status == .incomplete)
        #expect(view.items["id"]?.entry.sha256 == "old")
        #expect(view.items["id"]?.source == .saved)
        #expect(base.items["id"] == item)
    }

    @Test func unavailableNewFileWaitsWithoutInventingAnEntry() throws {
        try write("note", "new bytes")
        let scan = try FolderScan(root: folder.path)
        let stat = try #require(scan.items["note"]?.stat)
        let now = Date(timeIntervalSince1970: Double(stat.changed) / 1_000_000_000)
        let view = try LocalView(scan: scan, base: SyncBase([:]), root: folder.path, now: now, settle: 10)
        #expect(view.status == .settling)
        #expect(view.items.isEmpty)
    }

    @Test func matchingStatWithoutADigestStillReadsTheFile() throws {
        try write("note", "still here")
        let scan = try FolderScan(root: folder.path)
        let stat = try #require(scan.items["note"]?.stat)
        let saved = SyncState.Item(parent: nil, name: "note", contents: .file(sha256: nil), stat: stat)
        let base = SyncBase(["id": saved])
        let view = try LocalView(scan: scan, base: base, root: folder.path, settle: 0)
        let digest = try LocalFS.sha256(folder.appendingPathComponent("note").path)
        #expect(view.status == .complete)
        #expect(view.items["id"]?.entry.sha256 == digest)
        let plan = SyncPlan(base: base.entries, local: view, remote: base.entries)
        #expect(plan.merged["id"]?.sha256 == digest)
    }

    @Test func hardLinkCannotClaimAnUnreadableDescendantsID() throws {
        try write("private/note", "still here")
        let note = folder.appendingPathComponent("private/note")
        try FileManager.default.linkItem(at: note, to: folder.appendingPathComponent("alias"))
        // Simulate a listing failure even when the test runner can bypass file permissions.
        var scan = try FolderScan(root: folder.path)
        let directory = try #require(scan.items["private"])
        let file = try #require(scan.items["private/note"])
        scan.unreadable = ["private"]
        scan.items.removeValue(forKey: "private/note")
        let digest = try LocalFS.sha256(note.path)
        let base = SyncBase([
            "parent": .init(parent: nil, name: "private", contents: .folder(), stat: directory.stat),
            "child": .init(parent: "parent", name: "note", contents: .file(sha256: digest), stat: file.stat),
        ])
        let view = try LocalView(scan: scan, base: base, root: folder.path, settle: 0)
        #expect(view.status == .incomplete)
        #expect(view.items["child"]?.path == "private/note")
        #expect(view.items["child"]?.source == .saved)
        #expect(view.items[temporaryID("alias")]?.source == .scanned)
    }
}
