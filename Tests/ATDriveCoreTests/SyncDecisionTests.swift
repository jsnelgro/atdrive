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
        let original = SyncEntry(parent: nil, name: "old", isFolder: false, sha256: "before")
        let desired = SyncEntry(parent: nil, name: "new", isFolder: false, sha256: "after")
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
}
