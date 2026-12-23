import Foundation
import Testing

@testable import ATDriveCore

extension MountTests {
    /// Two writers start from the same version. Only the mounted space advances.
    private func editTwice(_ space: Drive, from stale: Node) async throws {
        _ = try await space.upload(try file("first"), as: stale.name, in: nil, replacing: stale)
        _ = try await space.upload(try file("second"), as: stale.name, in: nil, replacing: stale)
    }

    @Test(arguments: [false, true])
    func folderSyncSettlesAnOwnedShareWithoutAHomeEdit(failOnce: Bool) async throws {
        let (space, _) = try await mountSpace("shared")
        let stale = try await space.upload(try file("original"), as: "notes.txt", in: nil)
        let log = Log()
        let sync = try FolderSync(folder: folder, drive: joined, settle: 0) { log.add($0) }
        try await sync.sync()
        let homeRevision = try await home.latestRevision()
        try await editTwice(space, from: stale)
        if failOnce {
            pds.failing["com.atproto.space.applyWrites"] = 1
            await #expect(throws: XRPCError.self) { try await sync.sync() }
        }
        try await sync.sync(checkRemote: !failOnce)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("shared").path)
        #expect(names.count == 2)
        let copy = try #require(names.first { $0.hasPrefix("notes (conflicted copy") })
        #expect(local("shared/notes.txt") == "second")
        #expect(local("shared/\(copy)") == "first")
        #expect(log.events.filter { $0.kind == .raced }.map(\.path) == ["/shared/notes.txt"])
        #expect(try await sync.sync().changes == 0)
        #expect(try await home.latestRevision() == homeRevision)
    }

    @Test func unavailableAndReadOnlySharesAreNotMarkedSettled() async throws {
        let (space, mount) = try await mountSpace("shared")
        let stale = try await space.upload(try file("original"), as: "notes.txt", in: nil)
        let before = try await joined.update(nil)
        let first = try await joined.settleRaces(in: before, since: .init())
        try await editTwice(space, from: stale)
        let after = try await joined.update(before)
        #expect(after.revision == before.revision)
        var state = try #require(after.mounts[mount.id])
        state.readOnly = true
        let readOnly = JoinedSnapshot(home: after.home, mounts: [mount.id: state])
        let skipped = try await joined.settleRaces(in: readOnly, since: first.checked)
        #expect(skipped.races.isEmpty)
        state.readOnly = false
        state.problem = .unreachable("offline")
        let held = JoinedSnapshot(home: after.home, mounts: [mount.id: state])
        let pending = try await joined.settleRaces(in: held, since: skipped.checked)
        #expect(pending.races.isEmpty)
        let recovered = try await joined.settleRaces(in: after, since: pending.checked)
        #expect(recovered.races.count == 1)
        #expect(recovered.races.first?.node == NodeID.join(mount.id, stale.id))
        let refreshed = try await joined.update(after)
        #expect(refreshed.mounts[mount.id]?.snapshot?.tree.nodes.count == 2)
        let idle = try await joined.settleRaces(in: refreshed, since: recovered.checked)
        #expect(idle.races.isEmpty)
    }
}
