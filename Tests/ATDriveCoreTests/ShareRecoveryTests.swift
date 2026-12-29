import Foundation
import Testing

@testable import ATDriveCore

extension ShareTests {
    @Test(arguments: [false, true])
    func unsharingFolderWithSameNamedChildPreservesKind(legacy: Bool) async throws {
        let folder = try await joined.createFolder(named: "report", in: nil)
        _ = try await joined.upload(try file("contents"), as: folder.name, in: folder.id)
        let before = try await listing()
        let mount = try await joined.share(folder)
        try #require(mount.isFolder)
        if legacy {
            let drive = try #require(joined.drive(ofMount: mount.id))
            var old = DriveSettings()
            old.name = folder.name
            let value = try drive.stored(old, with: drive.keyring)
            try await drive.apply([.update(collection: Lexicon.settings, rkey: Lexicon.settingsKey, value: value)])
        }
        try await joined.unshare(mount)
        let after = try await listing()
        #expect(after == before)
    }

    @Test func unshareKeepsALateOwnerWrite() async throws {
        let (photos, _) = try await populate()
        let mount = try await joined.share(photos)
        let share = try #require(joined.drive(ofMount: mount.id))
        let late = try file("saved by another device")
        // The seventh home transaction replaces the mount after the last
        // source check (one root and five child writes). Race that transaction.
        let writes = Locked(0)
        pds.onRequest = { method in
            guard method == "com.atproto.space.applyWrites",
                writes.update({
                    $0 += 1
                    return $0
                }) == 7
            else { return }
            do { _ = try await share.upload(late, as: "late.txt", in: nil) } catch { Issue.record(error) }
        }
        defer { pds.onRequest = nil }
        try await joined.unshare(mount)
        #expect(try await listing()["/photos/late.txt"] == nil)
        #expect(pds.policy(of: share.space)?.policy == .personal)
        let restarted = JoinedDrive(home: pds.device("fresh", keyring: home.keyring), access: pds.access())
        let kept = try #require(try await restarted.privateShares().first)
        let raw = try #require(pds.rawRecord(rkey: ShareRecovery.key(kept.id), collection: Lexicon.settings))
        #expect((raw["sealed"] != nil) == TestMode.encrypted)
        #expect((raw["privateMount"] != nil) != TestMode.encrypted)
        let recovered = try await restarted.recoverPrivateShare(kept.id, into: temporaryDirectory())
        let contents = try String(contentsOf: recovered.appendingPathComponent("late.txt"), encoding: .utf8)
        #expect(contents == "saved by another device")
    }

    @Test func shareRetryDoesNotPublishOldDrafts() async throws {
        let original = try await home.upload(try file("PRIVATE DRAFT"), as: "report.txt", in: nil)
        // Let the settings, mount and first file be stored, then interrupt publication.
        pds.failingAfter["com.atproto.space.applyWrites"] = 3
        await #expect(throws: (any Error).self) { try await joined.share(original) }
        pds.failingAfter = [:]
        let staged = try await joined.update(nil)
        let draft = try #require(staged.tree.nodes.values.first { $0.isMount })
        await #expect(throws: ATDriveError.self) { try await joined.turnLinkOn(draft) }
        let reader = pds.addAccount("reader")
        await #expect(throws: ATDriveError.self) { try await joined.addMembers([reader], to: draft) }
        let corrected = try await home.upload(
            try file("redacted"), as: original.name, in: nil, replacing: original)
        let restarted = JoinedDrive(home: home, access: pds.access())
        let mount = try await restarted.share(corrected)
        let old = try #require(draft.record.mount)
        #expect(old.space != mount.record.mount?.space)
        #expect(pds.policy(of: old.space)?.policy == .personal)
        let kept = try #require(try await restarted.privateShares().first)
        let recovered = try await restarted.recoverPrivateShare(kept.id, into: temporaryDirectory())
        #expect(try String(contentsOf: recovered, encoding: .utf8) == "PRIVATE DRAFT")
        let link = try await restarted.turnLinkOn(mount)
        let opened = try await JoinedDrive.open(link, access: pds.access(as: nil))
        let recipient = try await opened.drive.update(nil)
        let live = try #require(recipient.tree.nodes.values.first)
        var visible = Data()
        try await opened.drive.read(live) { visible.append($0) }
        #expect(String(decoding: visible, as: UTF8.self) == "redacted")
        var contents: [String] = []
        for version in recipient.history.versions(of: live.id) {
            guard recipient.history.contentsAvailable(version),
                let record = recipient.history.record(at: version)
            else { continue }
            let historical = Node(id: live.id, cid: version.cid, record: record)
            var data = Data()
            try await opened.drive.read(historical) { data.append($0) }
            contents.append(String(decoding: data, as: UTF8.self))
        }
        #expect(
            !contents.contains("PRIVATE DRAFT"),
            "A signed-out link recipient could read a draft superseded before publication")
    }

    @Test func unreadablePendingMountCannotBecomeAnEmptyShare() async throws {
        let (photos, _) = try await populate()
        // Match interruptionBetweenTheLastDeleteBatchAndPublishingTheMount.
        pds.failingAfter["com.atproto.space.applyWrites"] = 8
        await #expect(throws: (any Error).self) { try await joined.share(photos) }
        pds.failingAfter = [:]
        let during = try await joined.update(nil)
        let pending = try #require(during.home.tree.nodes.values.first { $0.record.transfer?.source == photos.id })
        let firstShare = try #require(during.mounts[pending.id]?.snapshot)
        try #require(firstShare.tree.nodes.count == 5)
        try #require(during.home.tree.descendants(of: photos.id).isEmpty)
        // An unreadable, related home record. The private share still holds all five items.
        pds.insertRawRecord(rkey: pending.id, ["$type": Lexicon.node, "kind": "future"])
        let beforeRetry = try await home.tree()
        try #require(beforeRetry.unreadable[pending.id] != nil)
        let restarted = JoinedDrive(home: home, access: pds.access())
        let mount: Node
        do {
            mount = try await restarted.share(photos)
        } catch {
            let kept = try await home.tree()
            #expect(kept.nodes[photos.id] != nil)
            #expect(try await home.client.listSpaces(type: Lexicon.driveSpace).count == 2)
            let backup = try #require(try await restarted.privateShares().first)
            let recovered = try await restarted.recoverPrivateShare(backup.id, into: temporaryDirectory())
            #expect(try String(contentsOf: recovered.appendingPathComponent("c.jpg"), encoding: .utf8) == "c c c")
            return
        }
        let after = try await restarted.update(nil)
        let published = try #require(after.mounts[mount.id]?.snapshot)
        #expect(published.tree.nodes.count == 5, "Retry published an empty second share")
    }

    @Test func privateShareRecoversAfterSwitchingEncryption() async throws {
        let (_, notes) = try await populate()
        let mount = try await joined.share(notes)
        try await joined.unshare(mount)
        let kept = try #require(try await joined.privateShares().first)
        if TestMode.encrypted {
            try await home.disableEncryption()
            _ = try await home.convert()
            let raw = try #require(pds.rawRecord(rkey: ShareRecovery.key(kept.id), collection: Lexicon.settings))
            #expect(raw["sealed"] != nil)
            #expect(raw["privateMount"] == nil)
            let plain = try await joined.recoverPrivateShare(kept.id, into: temporaryDirectory())
            #expect(try String(contentsOf: plain, encoding: .utf8) == "notes!")
        }
        _ = try await home.enableEncryption()
        _ = try await home.convert()
        let restarted = JoinedDrive(home: pds.device("fresh", keyring: home.keyring), access: pds.access())
        let recovered = try await restarted.recoverPrivateShare(kept.id, into: temporaryDirectory())
        #expect(try String(contentsOf: recovered, encoding: .utf8) == "notes!")
    }

    @Test func olderSharesKeepAmbiguousFolders() throws {
        let legacy = try JSONDecoder().decode(DriveSettings.self, from: Data(#"{"name":"report"}"#.utf8))
        #expect(legacy.shareKind == .unspecified)
        #expect(!legacy.file)
        let current = DriveSettings(name: "report", file: false)
        #expect(try JSONValue(encoding: current)["file"] == .bool(false))
        #expect(try JSONValue(encoding: legacy)["file"] == nil)
    }

    @Test func retryAfterRevokingASupersededStage() async throws {
        let original = try await home.upload(try file("superseded"), as: "note.txt", in: nil)
        pds.failingAfter["com.atproto.space.applyWrites"] = 3
        await #expect(throws: (any Error).self) { try await joined.share(original) }
        pds.failingAfter = [:]
        let corrected = try await home.upload(try file("current"), as: original.name, in: nil, replacing: original)
        pds.failingAfter["com.atproto.space.applyWrites"] = 0
        await #expect(throws: (any Error).self) { try await joined.share(corrected) }
        pds.failingAfter = [:]
        let restarted = JoinedDrive(home: home, access: pds.access())
        let mount = try await restarted.share(corrected)
        let published = try #require(try await restarted.update(nil).mounts[mount.id]?.snapshot)
        #expect(published.history.versions.count == 1)
        #expect(try await listing()["/note.txt"] == "current")
    }

    @Test func unrelatedOldVersionIsNeverPublished() async throws {
        let original = try await home.upload(try file("current"), as: "note.txt", in: nil)
        pds.failingAfter["com.atproto.space.applyWrites"] = 3
        await #expect(throws: (any Error).self) { try await joined.share(original) }
        pds.failingAfter = [:]
        let pending = try #require(try await joined.update(nil).mounts.first)
        let draft = try #require(joined.drive(ofMount: pending.key))
        let privateFile = try await draft.upload(try file("unrelated"), as: "deleted.txt", in: nil)
        try await draft.delete([privateFile])
        let mount = try await joined.share(original)
        let published = try #require(try await joined.update(nil).mounts[mount.id]?.snapshot)
        #expect(mount.record.mount?.space != draft.space)
        #expect(published.history.versions.count == 1)
        #expect(published.history.versions(of: privateFile.id).isEmpty)
    }

    @Test func stagedFileWithChunkContinuationsCanBePublished() async throws {
        let tiny = TransferOptions(chunking: .init(minSize: 8, averageSize: 8, maxSize: 8), chunkListLimit: 420)
        let writer = pds.device("tiny", transfers: tiny, keyring: home.keyring)
        let drive = JoinedDrive(home: writer, access: pds.access())
        let contents = String(repeating: "chunked", count: 36)
        let original = try await writer.upload(try file(contents), as: "chunks.txt", in: nil)
        let mount = try await drive.share(original)
        let published = try #require(try await drive.update(nil).mounts[mount.id]?.snapshot)
        #expect(!published.continuations.isEmpty)
        #expect(try await listing()["/chunks.txt"] == contents)
    }

    @Test(arguments: [false, true])
    func aPreMarkerTransferIsAdoptedOnlyWhenReadable(damaged: Bool) async throws {
        let (photos, _) = try await populate()
        let expected = try await listing()
        pds.failingAfter["com.atproto.space.applyWrites"] = 8
        await #expect(throws: (any Error).self) { try await joined.share(photos) }
        pds.failingAfter = [:]
        let during = try await joined.update(nil)
        let pending = try #require(during.home.tree.nodes.values.first { $0.record.transfer?.source == photos.id })
        let stage = ShareStage(source: photos.id, version: try #require(pending.record.version))
        for key in [ShareStage.lock(photos.id), stage.marker, ShareRecovery.key(stage.version)] {
            pds.deleteRawRecord(rkey: key, collection: Lexicon.settings)
        }
        let restarted = JoinedDrive(home: home, access: pds.access())
        if damaged {
            pds.insertRawRecord(rkey: pending.id, ["$type": Lexicon.node, "kind": "future"])
            await #expect(throws: ATDriveError.self) { try await restarted.share(photos) }
            #expect(try await home.tree().nodes[photos.id] != nil)
        } else {
            let mount = try await restarted.share(photos)
            #expect(mount.id == pending.id)
            #expect(try await listing() == expected)
        }
        #expect(try await home.client.listSpaces(type: Lexicon.driveSpace).count == 2)
    }

    @Test func failedRecoveryCleansOnlyItsOwnOutput() async throws {
        let (photos, _) = try await populate()
        let mount = try await joined.share(photos)
        try await joined.unshare(mount)
        let kept = try #require(try await joined.privateShares().first)
        let destination = try temporaryDirectory()
        let existing = destination.appendingPathComponent(photos.name)
        try Data("mine".utf8).write(to: existing)
        pds.failingAfter["com.atproto.space.getBlob"] = 1
        await #expect(throws: (any Error).self) { try await joined.recoverPrivateShare(kept.id, into: destination) }
        pds.failingAfter = [:]
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path) == [photos.name])
        #expect(try String(contentsOf: existing, encoding: .utf8) == "mine")
    }

    @Test func anIncompleteShareAllowsRevocationWithoutRetiringItsSource() async throws {
        let original = try await home.upload(try file("draft"), as: "note.txt", in: nil)
        pds.failingAfter["com.atproto.space.applyWrites"] = 3
        await #expect(throws: (any Error).self) { try await joined.share(original) }
        pds.failingAfter = [:]
        let pending = try #require(try await joined.update(nil).tree.nodes.values.first { $0.isMount })
        let space = try #require(pending.record.mount?.space)
        let reader = pds.addAccount("reader")
        try await home.client.putMembers(space, [SpaceMember(did: reader)])
        #expect(try await joined.members(of: pending).map(\.did) == [reader])
        await #expect(throws: ATDriveError.self) { try await joined.unshare(pending) }
        #expect(pds.policy(of: space)?.policy == .personal)
        #expect(pds.policy(of: space)?.members == [])
        #expect(try await home.tree().nodes[original.id]?.cid == original.cid)
    }
}

extension ShareTests {
    /// History and a second mount can both point to a private space without
    /// carrying the pending operation's receipt or its original version ID.
    @Test(arguments: [false, true])
    func privateSpacesCannotBeGrantedThroughAnotherMount(restored: Bool) async throws {
        let original = try await home.upload(try file("private draft"), as: "note.txt", in: nil)
        pds.failingAfter["com.atproto.space.applyWrites"] = 3
        await #expect(throws: (any Error).self) { try await joined.share(original) }
        pds.failingAfter = [:]
        let staged = try await joined.update(nil)
        let pending = try #require(staged.home.tree.nodes.values.first { $0.isMount })
        let info = try #require(pending.record.mount)
        try await joined.delete([pending])
        let id: String
        if restored {
            let deleted = try await home.update(nil)
            try await home.restoreFromTrash([pending.id], in: deleted)
            id = pending.id
        } else {
            var alias = info
            alias.space = XRPCClient.wire(info.space)
            id = try await joined.mount(alias, named: "alternative", in: nil).id
        }
        let restarted = JoinedDrive(home: home, access: pds.access())
        let after = try await restarted.update(nil)
        let mount = try #require(after.home.tree.nodes[id])
        #expect(mount.record.transfer == nil)
        #expect(mount.record.version != pending.record.version)
        let reader = pds.addAccount("reader")
        await #expect(throws: ATDriveError.self) { try await restarted.turnLinkOn(mount) }
        await #expect(throws: ATDriveError.self) { try await restarted.addMembers([reader], to: mount) }
        #expect(try await restarted.link(of: mount) == nil)
        #expect(pds.policy(of: info.space)?.policy == .personal)
        #expect(pds.policy(of: info.space)?.members == [])
        #expect(try await restarted.privateShares().count == 1)
    }
}

extension ShareTests {
    @Test(arguments: [false, true])
    func missingRetirementHistoryCannotPublishAnEmptyFolder(pruned: Bool) async throws {
        let (photos, _) = try await populate()
        // The private space now holds the only live copies of all five items.
        pds.failingAfter["com.atproto.space.applyWrites"] = 8
        await #expect(throws: (any Error).self) { try await joined.share(photos) }
        pds.failingAfter = [:]
        let during = try await joined.update(nil)
        let pending = try #require(during.home.tree.nodes.values.first { $0.record.transfer?.source == photos.id })
        let staged = try #require(during.mounts[pending.id]?.snapshot)
        try #require(staged.tree.nodes.count == 5)
        try #require(during.home.tree.descendants(of: photos.id).isEmpty)
        if pruned {
            let afterRetention = Date().addingTimeInterval(100 * 24 * 60 * 60)
            _ = try await home.prune(during.home, now: afterRetention)
        } else {
            for id in staged.tree.nodes.keys {
                let last = try #require(during.home.history.versions(of: id).last)
                try #require(last.record.change == .shared)
                pds.insertRawRecord(
                    rkey: last.id, collection: Lexicon.version, ["$type": Lexicon.version, "change": "future"])
            }
        }
        let restarted = JoinedDrive(home: home, access: pds.access())
        await #expect(throws: ATDriveError.self) { try await restarted.share(photos) }
        let after = try await restarted.update(nil)
        #expect(after.home.tree.nodes[photos.id] != nil)
        #expect(after.home.tree.nodes[pending.id]?.cid == pending.cid)
        #expect(after.mounts[pending.id]?.snapshot?.tree.nodes.count == 5)
        #expect(try await home.client.listSpaces(type: Lexicon.driveSpace).count == 2)
        let backup = try #require(try await restarted.privateShares().first)
        let recovered = try await restarted.recoverPrivateShare(backup.id, into: temporaryDirectory())
        #expect(try String(contentsOf: recovered.appendingPathComponent("c.jpg"), encoding: .utf8) == "c c c")
    }
}
