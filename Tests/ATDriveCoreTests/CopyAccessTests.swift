import Foundation
import Testing

@testable import ATDriveCore

extension MountTests {
    @Test(arguments: ["com.atproto.space.getBlob", "com.atproto.repo.uploadBlob"])
    func crossModeCopyCannotAcquireFreshAccessMidTransfer(_ request: String) async throws {
        guard TestMode.encrypted else { return }
        let (plain, mount) = try await mountSpace("open", plain: true)
        _ = try await joined.update(nil)
        let original = try await joined.upload(try file("private"), as: "s.txt", in: nil)
        _ = try await joined.update(nil)
        let target = try #require(joined.drive(ofMount: mount.id))
        let before = try target.keys.value.writable()
        pds.resetCounts()
        pds.meanwhile(before: request) {
            target.keys.update { $0 = DriveKeys(mode: .plain) }
        }
        defer { pds.onRequest = nil }
        await #expect(throws: DriveAccessError.settingsChanged) {
            try await joined.move(original, to: mount.id, as: original.name)
        }
        #expect(throws: DriveAccessError.settingsChanged) { try target.keys.value.validate(before) }
        if request == "com.atproto.space.getBlob" { #expect(pds.uploads == 0) }
        #expect(try await plain.tree().nodes.isEmpty)
        #expect(try await home.tree().nodes[original.id]?.cid == original.cid)
        #expect(try await contents(original) == "private")
    }
}
