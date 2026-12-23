import Foundation
import Testing

@testable import ATDriveCore

@Suite struct LiveSecretServiceTests {
    /// Against a real Secret Service: run where one is unlocked, e.g.
    ///
    ///     dbus-run-session -- sh -c 'echo pw | gnome-keyring-daemon --unlock --components=secrets >/dev/null; \
    ///       ATDRIVE_SECRET_SERVICE_TESTS=1 scripts/test-live.sh --filter LiveSecretServiceTests'
    ///
    /// It uses its own service name, so it never touches your ATDrive items.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ATDRIVE_SECRET_SERVICE_TESTS"] != nil))
    func aRealSecretService() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = try #require(SecretTool.find(environment: ProcessInfo.processInfo.environment))
        let backend = SecretToolBackend(
            lockFile: directory.appendingPathComponent(".lock"), run: runner, service: "app.atdrive.test")
        let secret = Data("{\n  \"line\": \"two\"\n}\u{00e9}".utf8)
        try backend.write(secret, as: "session")
        #expect(try backend.read("session") == secret)
        try backend.write(Data("again".utf8), as: "session")
        #expect(try backend.read("session") == Data("again".utf8))
        try backend.delete("session")
        #expect(try backend.read("session") == nil)
        try backend.delete("session")
    }
}
