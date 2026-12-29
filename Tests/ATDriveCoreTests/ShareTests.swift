import Foundation
import Testing

@testable import ATDriveCore

/// `share` and `unshare` (#20): moving a file or folder into a space of its own, mounted where it
/// was. Runs on a plain and an encrypted drive.
@Suite struct ShareTests {
    let pds = FakePDS()
    let home: Drive
    let joined: JoinedDrive

    init() async throws {
        home = pds.device("here")
        _ = try await home.create(encrypted: TestMode.encrypted)
        joined = JoinedDrive(home: home, access: pds.access())
    }

    func file(_ contents: String) throws -> URL {
        let url = try temporaryDirectory().appendingPathComponent("f.txt")
        try Data(contents.utf8).write(to: url)
        return url
    }

    /// `/photos/2026/trip/a.jpg`, `/photos/2026/b.jpg`, `/photos/c.jpg`, and `/notes.txt`.
    func populate() async throws -> (photos: Node, notes: Node) {
        let photos = try await joined.createFolder(named: "photos", in: nil)
        let year = try await joined.createFolder(named: "2026", in: photos.id)
        let trip = try await joined.createFolder(named: "trip", in: year.id)
        _ = try await joined.upload(try file("a, a long one"), as: "a.jpg", in: trip.id)
        _ = try await joined.upload(try file("b"), as: "b.jpg", in: year.id)
        _ = try await joined.upload(try file("c c c"), as: "c.jpg", in: photos.id)
        let notes = try await joined.upload(try file("notes!"), as: "notes.txt", in: nil)
        return (photos, notes)
    }

    /// Every path in the drive, with each file's contents.
    func listing() async throws -> [String: String] {
        let tree = try await joined.tree()
        var result: [String: String] = [:]
        for node in tree.nodes.values {
            var data = Data()
            if !node.isFolder { try await joined.read(node) { data.append($0) } }
            result[tree.path(of: node).description] = node.isFolder ? "/" : String(decoding: data, as: UTF8.self)
        }
        return result
    }

    @Test func sharingAFolderLeavesTheDriveLookingTheSame() async throws {
        let (photos, _) = try await populate()
        let before = try await listing()
        pds.resetCounts()

        let mount = try await joined.share(photos)
        #expect(mount.isMount && mount.name == "photos")
        #expect(pds.uploads == 0, "the chunks are reused: nothing is uploaded")
        #expect(try await listing() == before)

        let info = try #require(mount.record.mount)
        #expect(pds.policy(of: info.space)?.policy == .members(publicRead: false))
        #expect(pds.policy(of: info.space)?.members == [])
        #expect(XRPCClient.spaceParts(info.space)?.key.count == 26)
        #expect((info.keyring != nil) == TestMode.encrypted)

        // The originals are gone from the home drive, kept in its history, and not in the trash.
        let snapshot = try await home.update(nil)
        #expect(snapshot.tree.nodes[photos.id] == nil)
        #expect(snapshot.history.versions(of: photos.id).last?.record.change == .shared)
        #expect(snapshot.trash().isEmpty)
    }

    /// A shared file is still the file: same place, name and contents, not a folder holding it.
    @Test func sharingAFile() async throws {
        let (_, notes) = try await populate()
        let before = try await listing()
        let mount = try await joined.share(notes)
        #expect(mount.name == "notes.txt" && mount.isMount && !mount.isFolder)
        #expect(try await listing() == before)
        let space = try #require(mount.record.mount?.space)
        let settings = try await Drive(client: home.client, owner: home.owner, space: space).settingsRecord()
        #expect(settings != nil)
    }

    /// Editing, renaming and moving a shared file: the contents go to its space, the rest to the
    /// mount, and it stays one shared file.
    @Test func aSharedFileCanBeEditedRenamedAndMoved() async throws {
        let (photos, notes) = try await populate()
        var shared = try await joined.share(notes)
        let space = try #require(shared.record.mount?.space)

        shared = try await joined.upload(try file("new notes"), as: "notes.txt", in: nil, replacing: shared)
        #expect(shared.isMount && !shared.isFolder)
        #expect(try await listing()["/notes.txt"] == "new notes")
        let inShare = try await joined.update(nil).sharedFile(of: shared.id)
        #expect(inShare?.record.size == 9, "the new contents are in the share's space")

        shared = try await joined.move(shared, to: photos.id, as: "renamed.txt")
        let listing = try await listing()
        #expect(listing["/photos/renamed.txt"] == "new notes")
        #expect(listing["/notes.txt"] == nil)
        let tree = try await joined.tree()
        let node = try #require(try tree.locate(DrivePath("/photos/renamed.txt")))
        #expect(node.isMount && node.record.mount?.space == space)
        #expect(tree.children(of: node.id).isEmpty)
    }

    @Test func aPlainShareFromAnEncryptedDriveUploadsAgain() async throws {
        guard TestMode.encrypted else { return }
        let (photos, _) = try await populate()
        let before = try await listing()
        pds.resetCounts()
        let mount = try await joined.share(photos, plain: true)
        #expect(pds.uploads > 0)
        #expect(mount.record.mount?.keyring == nil)
        #expect(try await listing() == before)
        #expect(try await joined.update(nil).mounts[mount.id]?.mode == .plain)
    }

    @Test func anInterruptedShareFinishesWhenRunAgain() async throws {
        let (photos, _) = try await populate()
        let before = try await listing()
        // Cut off partway through copying.
        pds.failingAfter["com.atproto.space.applyWrites"] = 4
        await #expect(throws: (any Error).self) { try await joined.share(photos) }
        pds.failingAfter = [:]
        // Meanwhile the folder is still there (maybe twice); it never disappears.
        let during = try await joined.tree()
        #expect(try during.locate(DrivePath("/photos/c.jpg")) != nil)

        let mount = try await joined.share(try #require(try during.locate(DrivePath("/photos"))))
        #expect(try await listing() == before)
        let spaces = try await home.client.listSpaces(type: Lexicon.driveSpace)
        #expect(spaces.count == 2, "the home drive and one share")
        #expect(mount.name == "photos")
    }

    @Test(arguments: [false, true])
    func retrySharesTheLatestVersionOfAnAlreadyCopiedFile(plain: Bool) async throws {
        if plain && !TestMode.encrypted { return }
        let (photos, _) = try await populate()
        var expected = try await listing()
        // Settings, mount, then four of the five descendants.
        pds.failingAfter["com.atproto.space.applyWrites"] = 6
        await #expect(throws: (any Error).self) { try await joined.share(photos, plain: plain) }
        pds.failingAfter = [:]
        let during = try await joined.update(nil)
        let pending = try #require(during.home.tree.nodes.values.first { $0.record.transfer?.source == photos.id })
        let partial = try #require(during.mounts[pending.id]?.snapshot)
        let copied = try #require(partial.tree.nodes.values.first { !$0.isFolder })
        let original = try #require(during.home.tree.nodes[copied.id])
        let updated = try await home.upload(
            try file("latest"), as: original.name, in: original.record.parent, replacing: original)
        expected[during.home.tree.path(of: original).description] = "latest"

        let restarted = JoinedDrive(home: home, access: pds.access())
        let mount = try await restarted.share(photos, plain: plain)
        let after = try await restarted.update(nil)
        let shared = try #require(after.mounts[mount.id]?.snapshot)
        #expect(mount.id == pending.id)
        #expect(mount.record.mount?.space != pending.record.mount?.space)
        #expect(shared.history.versions.count == 5)
        #expect(shared.history.versions.values.allSatisfy { $0.record.change == .created })
        #expect(after.home.tree.nodes[mount.id]?.record.transfer == nil)
        #expect(shared.tree.nodes.count == 5)
        #expect(shared.tree.nodes[original.id]?.record.sha256 == updated.record.sha256)
        #expect(try await listing() == expected)
    }

    @Test func interruptionBetweenTheLastDeleteBatchAndPublishingTheMount() async throws {
        let (photos, _) = try await populate()
        let expected = try await listing()
        // Settings, mount, five copies and one batch retiring the descendants.
        pds.failingAfter["com.atproto.space.applyWrites"] = 8
        await #expect(throws: (any Error).self) { try await joined.share(photos) }
        pds.failingAfter = [:]
        let homeTree = try await home.tree()
        #expect(homeTree.nodes[photos.id] != nil)
        #expect(homeTree.descendants(of: photos.id).isEmpty)
        let restarted = JoinedDrive(home: home, access: pds.access())
        let mount = try await restarted.share(photos)
        #expect(try await restarted.tree().descendants(of: mount.id).count == 5)
        #expect(try await listing() == expected)
    }

    @Test func decoratedNamesDoNotIdentifyTransfers() async throws {
        let (photos, _) = try await populate()
        let other = try await home.createFolder(named: JoinedDrive.sharingName(photos.name), in: nil)
        _ = try await home.upload(try file("different share"), as: "keep.txt", in: other.id)
        let unrelatedMount = try await joined.share(other)
        let sibling = try await home.createFolder(named: JoinedDrive.unmountingName(photos.name), in: nil)
        let keep = try await home.upload(try file("ordinary folder"), as: "keep.txt", in: sibling.id)
        let before = try await listing()

        pds.failingAfter["com.atproto.space.applyWrites"] = 4
        await #expect(throws: (any Error).self) { try await joined.share(photos) }
        pds.failingAfter = [:]
        let mount = try await joined.share(photos)
        #expect(mount.id != unrelatedMount.id)
        #expect(mount.record.mount?.space != unrelatedMount.record.mount?.space)
        pds.failingAfter["com.atproto.space.applyWrites"] = 3
        await #expect(throws: (any Error).self) { try await joined.unshare(mount) }
        pds.failingAfter = [:]
        try await JoinedDrive(home: home, access: pds.access()).unshare(mount)
        let after = try await home.tree()
        #expect(after.nodes[unrelatedMount.id]?.cid == unrelatedMount.cid)
        #expect(after.nodes[sibling.id]?.cid == sibling.cid)
        #expect(after.nodes[keep.id]?.cid == keep.cid)
        #expect(try await listing() == before)
    }

    @Test func refusesWhatCantBeShared() async throws {
        let (photos, _) = try await populate()
        let mount = try await joined.share(photos)
        await #expect(throws: SharingError.alreadyShared("/photos")) { try await joined.share(mount) }
        let inside = try #require(try await joined.tree().locate(DrivePath("/photos/c.jpg")))
        await #expect(throws: SharingError.self) { try await joined.share(inside) }
    }

    /// Unsharing restores the folder and keeps a private recovery copy.
    @Test func unsharingPutsTheFolderBack() async throws {
        let (photos, _) = try await populate()
        let before = try await listing()
        let mount = try await joined.share(photos)
        let bob = pds.addAccount("bob")
        let space = try #require(mount.record.mount?.space)
        try await home.client.putMembers(space, [SpaceMember(did: bob)])

        try await joined.unshare(mount)
        #expect(try await listing() == before)
        #expect(pds.policy(of: space)?.policy == .personal)
        #expect(pds.policy(of: space)?.members == [])
        #expect(try await joined.privateShares().map(\.name) == ["photos"])
        let folder = try #require(try await joined.tree().locate(DrivePath("/photos")))
        #expect(!folder.isMount && folder.isFolder)
        _ = try await joined.upload(try file("new"), as: "new.jpg", in: folder.id)
        #expect(try await listing()["/photos/new.jpg"] == "new")
    }

    @Test func unsharingAFilePutsTheFileBack() async throws {
        let (_, notes) = try await populate()
        let before = try await listing()
        let mount = try await joined.share(notes)
        try await joined.unshare(mount)
        #expect(try await listing() == before)
        let file = try #require(try await joined.tree().locate(DrivePath("/notes.txt")))
        #expect(!file.isMount && !file.isFolder)
    }

    @Test func aSingleFileEditedBeforeTheFinalHomeTransactionCanBeRetried() async throws {
        let (_, notes) = try await populate()
        let mount = try await joined.share(notes)
        pds.failingAfter["com.atproto.space.applyWrites"] = 1
        await #expect(throws: (any Error).self) { try await joined.unshare(mount) }
        pds.failingAfter = [:]
        let during = try await home.tree()
        let copy = try #require(during.nodes.values.first { $0.record.transfer?.source == mount.id })
        #expect(during.nodes[mount.id] != nil)
        _ = try await joined.upload(try file("after copy"), as: notes.name, in: nil, replacing: mount)
        try await JoinedDrive(home: home, access: pds.access()).unshare(mount)
        let after = try await home.tree()
        #expect(after.nodes[mount.id] == nil)
        #expect(after.nodes[copy.id]?.record.transfer == nil)
        #expect(after.nodes[copy.id]?.name == notes.name)
        #expect(after.nodes.count == during.nodes.count - 1)
        #expect(try await listing()["/notes.txt"] == "after copy")
    }

    @Test(arguments: [false, true], [false, true])
    func anUnreadableShareStaysPrivateAndCanBeRecovered(singleFile: Bool, endAll: Bool) async throws {
        let (photos, notes) = try await populate()
        let before = try await listing()
        let mount = try await joined.share(singleFile ? notes : photos)
        let space = try #require(mount.record.mount?.space)
        let share = try #require(joined.drive(ofMount: mount.id))
        let path = singleFile ? "/notes.txt" : "/2026/trip/a.jpg"
        let original = try #require(try await share.tree().locate(DrivePath(path)))
        let record = try #require(pds.rawRecord(rkey: original.id, space: space))
        let member = pds.addAccount("reader")
        try await home.client.putMembers(space, [SpaceMember(did: member)])
        pds.insertRawRecord(rkey: original.id, space: space, ["$type": Lexicon.node, "kind": "future"])

        if endAll {
            await #expect(throws: ATDriveError.self) { try await joined.endSharing() }
        } else {
            await #expect(throws: ATDriveError.self) { try await joined.unshare(mount) }
        }
        #expect(pds.exists(space))
        #expect(pds.policy(of: space)?.policy == .personal)
        #expect(pds.policy(of: space)?.members == [])
        #expect(try await home.tree().nodes[mount.id]?.isMount == true)
        #expect(pds.cid(of: original.id, space: space) != nil)

        pds.insertRawRecord(rkey: original.id, space: space, record)
        try await joined.unshare(mount)
        #expect(try await listing() == before)
        #expect(pds.exists(space))
        #expect(pds.policy(of: space)?.policy == .personal)
    }

    /// Something in the home drive that can't be read has nothing to do with what's shared, even
    /// if it says it's in that folder: it's left alone.
    @Test(arguments: [false, true])
    func anUnreadableRecordInTheDriveDoesNotStopSharing(inTheFolder: Bool) async throws {
        let (photos, notes) = try await populate()
        let before = try await listing()
        var record: [String: Any] = ["$type": Lexicon.node, "kind": "future"]
        if inTheFolder { record["parent"] = photos.id }
        let unreadable = home.tids.next()
        pds.insertRawRecord(rkey: unreadable, record)
        let cid = try #require(pds.cid(of: unreadable))
        #expect(try await home.tree().unreadable[unreadable] != nil)

        let mount = try await joined.share(photos)
        #expect(try await listing() == before)
        try await joined.unshare(mount)
        #expect(try await listing() == before)
        _ = try await joined.share(notes)
        #expect(try await joined.endSharing() == ["/notes.txt"])
        #expect(try await listing() == before)
        #expect(pds.cid(of: unreadable) == cid)
        #expect(try await home.tree().unreadable[unreadable] != nil)
    }

    @Test func anEditDuringUnsharingKeepsTheSourceForRetry() async throws {
        let (photos, _) = try await populate()
        let mount = try await joined.share(photos)
        let share = try #require(joined.drive(ofMount: mount.id))
        let file = try file("arrived during the copy")
        pds.meanwhile {
            _ = try await share.upload(file, as: "new.txt", in: nil)
        }
        await #expect(throws: ATDriveError.self) { try await joined.unshare(mount) }
        pds.onRequest = nil
        #expect(pds.exists(share.space))
        #expect(try await home.tree().nodes[mount.id]?.isMount == true)
        try await joined.unshare(mount)
        #expect(try await listing()["/photos/new.txt"] == "arrived during the copy")
        #expect(pds.exists(share.space))
        #expect(pds.policy(of: share.space)?.policy == .personal)
    }

    /// Cut off partway through copying back, unsharing again finishes it, with nothing doubled.
    @Test func anInterruptedUnshareFinishesWhenRunAgain() async throws {
        let (photos, _) = try await populate()
        let before = try await listing()
        let mount = try await joined.share(photos)
        pds.failingAfter["com.atproto.space.applyWrites"] = 3
        await #expect(throws: (any Error).self) { try await joined.unshare(mount) }
        pds.failingAfter = [:]
        let partial = try await home.tree().nodes.values.filter { $0.record.transfer != nil }
        #expect(partial.count == 3)
        try await JoinedDrive(home: home, access: pds.access()).unshare(mount)
        let after = try await home.tree()
        #expect(partial.allSatisfy { after.nodes[$0.id] != nil })
        #expect(after.nodes.count == before.count)
        #expect(try await listing() == before)
    }

    @Test(arguments: [false, true])
    func unshareRetryChecksBothEndsOfAPartialCopy(editDestination: Bool) async throws {
        let (photos, _) = try await populate()
        var expected = try await listing()
        let mount = try await joined.share(photos)
        let share = try #require(joined.drive(ofMount: mount.id))
        pds.failingAfter["com.atproto.space.applyWrites"] = 5
        await #expect(throws: (any Error).self) { try await joined.unshare(mount) }
        pds.failingAfter = [:]
        let during = try await home.tree()
        let copy = try #require(during.nodes.values.first { !$0.isFolder && $0.record.transfer != nil })
        let id = try #require(copy.record.transfer?.source)
        let source = try await share.tree()
        let original = try #require(source.nodes[id])
        let restarted = JoinedDrive(home: home, access: pds.access())
        if editDestination {
            let edit = try await home.upload(try file("mine"), as: copy.name, in: copy.record.parent, replacing: copy)
            await #expect(throws: ATDriveError.self) { try await restarted.unshare(mount) }
            #expect(try await home.tree().nodes[copy.id]?.cid == edit.cid)
            #expect(try await share.tree().nodes[id]?.cid == original.cid)
        } else {
            let edit = try await share.upload(
                try file("changed"), as: original.name, in: original.record.parent, replacing: original)
            expected["/photos" + source.path(of: original).description] = "changed"
            try await restarted.unshare(mount)
            let after = try await home.tree()
            #expect(after.nodes[copy.id]?.record.sha256 == edit.record.sha256)
            #expect(after.nodes.count == expected.count)
            #expect(try await listing() == expected)
        }
    }

    @Test func endingSharingPutsSharesBackInTheDrive() async throws {
        let (photos, notes) = try await populate()
        let before = try await listing()
        _ = try await joined.share(photos)
        _ = try await joined.share(notes)
        let spaces = try await home.client.listSpaces(type: Lexicon.driveSpace)
        #expect(spaces.count == 3)

        let ended = try await joined.endSharing()
        #expect(Set(ended) == ["/photos", "/notes.txt"])
        let tree = try await joined.tree()
        #expect(tree.nodes.values.allSatisfy { !$0.isMount })
        #expect(try await listing() == before, "a shared file comes back as the file")
        #expect(Set(try await home.client.listSpaces(type: Lexicon.driveSpace)) == Set(spaces))
        #expect(Set(try await joined.privateShares().map(\.name)) == ["photos", "notes.txt"])
        #expect(spaces.allSatisfy { pds.policy(of: $0)?.policy == .personal })
    }
}
