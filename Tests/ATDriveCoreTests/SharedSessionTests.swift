import Foundation
import Testing

@testable import ATDriveCore

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

extension SessionStore {
    /// Simulate a preexisting session or a different process replacing it.
    func seedForTest(_ session: Session) throws {
        try storage.withSessionLock {
            try storage.write(JSONEncoder().encode(session), as: "session")
        }
    }
}

/// One session used by several processes (the Mac app, its Finder extension, the `atdrive`
/// inside the app): a refresh token works only once, so they mustn't each refresh with it.
@Suite struct SharedSessionTests {
    let store: SessionStore
    let session = Session(
        did: "did:plc:test", handle: "alice.test", service: URL(string: "https://pds.test")!,
        accessJwt: "old-access", refreshJwt: "old-refresh",
        oauth: OAuthInfo(
            issuer: "https://auth.test", tokenEndpoint: URL(string: "https://auth.test/token")!,
            revocationEndpoint: nil, clientID: "http://localhost", dpopKey: DPoPKey().rawRepresentation,
            expiresAt: nil))

    init() throws {
        store = SessionStore(directory: try temporaryDirectory().appendingPathComponent("state"))
        try store.seedForTest(session)
    }

    static let expired = (401, #"{"error":"invalid_token","message":"Token has expired"}"#, [String: String]())
    static let ok = (200, #"{"value":1}"#, [String: String]())

    struct Output: Decodable { var value: Int }

    @Test func aProcessTakesTheTokensAnotherRefreshedTo() async throws {
        // The app refreshes first, and saves what it got.
        let app = ScriptedTransport([
            Self.expired,
            (
                200,
                #"{"access_token":"new-access","token_type":"DPoP","refresh_token":"new-refresh","sub":"did:plc:test","expires_in":3600}"#,
                [:]
            ),
            Self.ok,
        ])
        let appManager = SessionManager(session, store: store, transport: app)
        let _: Output = try await XRPCClient(service: session.service, session: appManager, transport: app)
            .query("com.example.thing")
        #expect(try store.load()?.refreshJwt == "new-refresh")

        // The extension still holds the old tokens. Its access token expires too: it takes the
        // app's new ones instead of refreshing with a refresh token that no longer works.
        let ext = ScriptedTransport([Self.expired, Self.ok])
        let extManager = SessionManager(session, store: store, transport: ext)
        let _: Output = try await XRPCClient(service: session.service, session: extManager, transport: ext)
            .query("com.example.thing")
        #expect(ext.requests.allSatisfy { $0.url != session.oauth.tokenEndpoint })
        #expect(
            ext.requests.map { $0.value(forHTTPHeaderField: "Authorization") } == [
                "DPoP old-access", "DPoP new-access",
            ])
        #expect(await extManager.session.refreshJwt == "new-refresh")
    }

    @Test func takenTokensThatHaveExpiredAreRefreshed() async throws {
        // Another process refreshed long ago; its access token has expired since.
        var older = session
        older.accessJwt = "other-access"
        older.refreshJwt = "other-refresh"
        older.oauth.expiresAt = Date().addingTimeInterval(-10)
        try store.seedForTest(older)

        let transport = ScriptedTransport([
            Self.expired,
            (
                200,
                #"{"access_token":"newest-access","token_type":"DPoP","refresh_token":"newest-refresh","sub":"did:plc:test"}"#,
                [:]
            ),
            Self.ok,
        ])
        let manager = SessionManager(session, store: store, transport: transport)
        let _: Output = try await XRPCClient(service: session.service, session: manager, transport: transport)
            .query("com.example.thing")
        // Refreshed with the saved refresh token, not its own spent one.
        let form = String(decoding: transport.requests[1].httpBody ?? Data(), as: UTF8.self)
        #expect(form.contains("refresh_token=other-refresh"))
        #expect(try store.load()?.refreshJwt == "newest-refresh")
    }

    @Test func anotherAccountsSessionIsntTaken() async throws {
        var other = session
        other.did = "did:plc:someone-else"
        other.refreshJwt = "their-refresh"
        try store.seedForTest(other)
        let transport = ScriptedTransport([Self.expired, Self.expired])
        let manager = SessionManager(session, store: store, transport: transport)
        await #expect(throws: ATDriveError.sessionEnded) {
            let _: Output = try await XRPCClient(service: session.service, session: manager, transport: transport)
                .query("com.example.thing")
        }
        #expect(transport.requests.count == 1)
        #expect(try store.load() == other)
    }

    /// Finish a local account change after refresh starts but before the server replies.
    struct DuringRefresh: HTTPTransport {
        let change: @Sendable () throws -> Void

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try change()
            let reply = #"{"access_token":"a","token_type":"DPoP","refresh_token":"r","sub":"did:plc:test"}"#
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(reply.utf8), response)
        }
    }

    @Test(arguments: [true, false])
    func aLateRefreshCannotUndoLogoutOrANewLogin(signInAgain: Bool) async throws {
        var next = session
        next.oauth.dpopKey = DPoPKey().rawRepresentation
        next.refreshJwt = "new-login"
        let replacement = signInAgain ? next : nil
        let transport = DuringRefresh { [store] in
            _ = try store.takeForLogout()
            if let replacement { try store.seedForTest(replacement) }
        }
        let manager = SessionManager(session, store: store, transport: transport)
        await #expect(throws: ATDriveError.sessionEnded) {
            try await manager.refresh(expiredAccessToken: session.accessJwt)
        }
        #expect(try store.load() == replacement)
        #expect(await manager.session == session)
    }

    @Test func aLateRefreshCannotOverwriteNewerTokensForTheSameLogin() async throws {
        var next = session
        next.accessJwt = "already-rotated"
        next.refreshJwt = "another-token"
        let transport = DuringRefresh { [store, next] in try store.seedForTest(next) }
        let manager = SessionManager(session, store: store, transport: transport)
        await #expect(throws: ATDriveError.sessionEnded) {
            try await manager.refresh(expiredAccessToken: session.accessJwt)
        }
        #expect(try store.load() == next)
        #expect(await manager.session == session)
    }

    @Test func aFreshLoginForTheSameAccountIsNotARefresh() async throws {
        var next = session
        next.oauth.dpopKey = DPoPKey().rawRepresentation
        try store.seedForTest(next)
        let manager = SessionManager(session, store: store, transport: DuringRefresh { Issue.record("stale refresh") })
        await #expect(throws: ATDriveError.sessionEnded) {
            try await manager.refresh(expiredAccessToken: session.accessJwt)
        }
        #expect(try store.load() == next)
    }

    @Test(arguments: [true, false])
    func mismatchedRefreshCannotReplaceTheLogin(shared: Bool) async throws {
        let reply = #"{"access_token":"another","token_type":"DPoP","refresh_token":"new","sub":"did:plc:other"}"#
        let transport = ScriptedTransport([(200, reply, [:])])
        let manager =
            shared
            ? SessionManager(session, store: store, transport: transport)
            : SessionManager(session, transport: transport)
        await #expect(throws: ATDriveError.sessionEnded) {
            try await manager.refresh(expiredAccessToken: session.accessJwt)
        }
        #expect(await manager.session == session)
        #expect(try store.load() == session)
    }

    @Test(arguments: [
        #"{"access_token":"a","token_type":"Bearer","sub":"did:plc:test"}"#,
        #"{"access_token":"","token_type":"DPoP","sub":"did:plc:test"}"#,
        #"{"access_token":"a","refresh_token":"","token_type":"DPoP","sub":"did:plc:test"}"#,
    ])
    func aMalformedRefreshCannotReplaceTokens(reply: String) async throws {
        let transport = ScriptedTransport([(200, reply, [:])])
        let manager = SessionManager(session, store: store, transport: transport)
        await #expect(throws: ATDriveError.sessionEnded) {
            try await manager.refresh(expiredAccessToken: session.accessJwt)
        }
        #expect(try store.load() == session)
        #expect(await manager.session == session)
    }

    @Test func missingRotationKeepsTheRefreshToken() async throws {
        let reply = #"{"access_token":"updated","token_type":"DPoP","sub":"did:plc:test"}"#
        let transport = ScriptedTransport([(200, reply, [:])])
        let manager = SessionManager(session, store: store, transport: transport)
        try await manager.refresh(expiredAccessToken: session.accessJwt)
        var expected = session
        expected.accessJwt = "updated"
        #expect(await manager.session == expected)
        #expect(try store.load() == expected)
    }

    @Test func lockFailureNeverRunsTheBody() async throws {
        try await store.storage.withLock {
            await #expect(throws: POSIXError(.ETIMEDOUT)) {
                try await store.storage.withLock(timeout: .zero) { Issue.record("ran without the lock") }
            }
        }
        let bad = SecretStorage.directory(try #require(store.storage.directory).appendingPathComponent("session.json"))
        await #expect(throws: (any Error).self) {
            try await bad.withLock { Issue.record("ran without a lock file") }
        }
    }

    struct BrokenStore: SecretBackend {
        let base: any SecretBackend
        let failRead: Bool
        var lockFile: URL { base.lockFile }
        var description: String { "failed test storage" }
        func read(_ name: String) throws -> Data? {
            if failRead { throw POSIXError(.EIO) }
            return try base.read(name)
        }
        func write(_ data: Data, as name: String) throws { throw POSIXError(.ENOSPC) }
        func delete(_ name: String) throws { throw POSIXError(.EIO) }
    }

    @Test(arguments: [true, false])
    func storageErrorsPreventPublishingTokens(failRead: Bool) async throws {
        let backend = BrokenStore(base: store.storage.backend, failRead: failRead)
        let broken = SessionStore(storage: SecretStorage(backend: backend))
        let transport = DuringRefresh { if failRead { Issue.record("refreshed without reading storage") } }
        let manager = SessionManager(session, store: broken, transport: transport)
        let expected = failRead ? POSIXError(.EIO) : POSIXError(.ENOSPC)
        await #expect(throws: expected) { try await manager.refresh(expiredAccessToken: session.accessJwt) }
        #expect(try store.load() == session)
        #expect(await manager.session == session)
    }

    @Test func theCommandInsideTheAppFindsItsGroup() throws {
        let root = try temporaryDirectory()
        let contents = root.appendingPathComponent("ATDrive.app/Contents")
        let helpers = contents.appendingPathComponent("Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let executable = helpers.appendingPathComponent("atdrive")
        try Data().write(to: executable)
        // Without an Info.plist that names a group, it's not the app's.
        #expect(SecretStorage.enclosingAppGroup(executable: executable) == nil)
        let info = try PropertyListSerialization.data(
            fromPropertyList: ["ATDriveAppGroup": "TEAM123456.app.atdrive"], format: .xml, options: 0)
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        #expect(SecretStorage.enclosingAppGroup(executable: executable) == "TEAM123456.app.atdrive")
        // Run through a link on the PATH.
        let link = root.appendingPathComponent("bin/atdrive")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: executable)
        #expect(SecretStorage.enclosingAppGroup(executable: link) == "TEAM123456.app.atdrive")
        // A command built on its own isn't the app's.
        #expect(SecretStorage.enclosingAppGroup(executable: root.appendingPathComponent("build/atdrive")) == nil)

        let shared = SecretStorage.appGroup(container: root.appendingPathComponent("group"))
        #expect(shared.isSharedWithApp)
        #expect(shared.directory?.path.hasSuffix("group/Library/Application Support/ATDrive") == true)
    }

    @Test func oneRefreshAtATime() async throws {
        actor Overlap {
            var active = 0
            var most = 0
            func enter() {
                active += 1
                most = max(most, active)
            }
            func leave() { active -= 1 }
        }
        let overlap = Overlap()
        // Each with its own open file, as separate processes would have.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask { [store] in
                    try await store.storage.withLock {
                        await overlap.enter()
                        try await Task.sleep(for: .milliseconds(30))
                        await overlap.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(await overlap.most == 1)
    }
}
