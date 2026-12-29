import Foundation
import Testing

@testable import ATDriveCore

extension TransferTests {
    @Test(arguments: [false, true])
    func temporaryPlaintextIsPrivateAndRemovedEvenAfterFailure(_ fail: Bool) async throws {
        let bytes = Data("keep private".utf8)
        let input = directory.appendingPathComponent("original")
        try bytes.write(to: input)
        let node = try await laptop.upload(input, as: "copy", in: nil)
        var visited: URL?
        do {
            try await laptop.withPrivateCopy(of: node) { file in
                let folder = file.deletingLastPathComponent()
                visited = folder
                for (url, expected) in [(folder, 0o700), (file, 0o600)] {
                    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                    let mode = try #require((attrs[.posixPermissions] as? NSNumber)?.intValue)
                    #expect(mode & 0o777 == expected)
                }
                #expect(try Data(contentsOf: file) == bytes)
                if fail { throw CancellationError() }
            }
            #expect(!fail)
        } catch is CancellationError {
            #expect(fail)
        }
        let folder = try #require(visited)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
}
