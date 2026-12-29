#if os(macOS)
    import Foundation
    import Testing

    @testable import ATDriveCore
    @testable import ATDriveFileProvider

    struct DriveIndexTests {
        private func input(_ did: String, spotlight: Bool = false, binding: Data = Data()) -> DriveIndex.Input {
            let service = URL(string: "https://example.invalid")!
            let login = DriveIndex.Login(did: did, service: service, binding: binding)
            return DriveIndex.Input(login: login, settings: SpacesSettings(), spotlight: spotlight) {
                JoinedDrive(home: Drive(client: XRPCClient(service: service), owner: did, mode: .plain), access: nil)
            }
        }

        private static func listing(_ revision: String, drive: JoinedDrive) throws -> JoinedSnapshot {
            let record = NodeRecord(name: revision, parent: nil, kind: .folder)
            let home = DriveSnapshot(
                listing: [(Lexicon.node, "folder", "cid", try JSONValue(encoding: record))],
                commit: RepoCommit(rev: revision, data: Data(repeating: 0, count: 32)),
                listedAt: Date(), reading: drive.home)
            return JoinedSnapshot(home: home, spaces: SpacesFolder(settings: SpacesSettings()))
        }

        @Test(arguments: [false, true])
        func lateRefreshCannotPublish(changeAccount: Bool) async throws {
            let source = Locked(input("did:plc:first"))
            let calls = Locked(0)
            let (waiting, signal) = AsyncStream.makeStream(of: CheckedContinuation<Void, Never>.self)
            let index = DriveIndex(
                load: { source.value },
                update: { drive, _ in
                    let call = calls.update {
                        $0 += 1
                        return $0
                    }
                    if call == 2 {
                        // Ignore cancellation, as a transport can still deliver its old response.
                        await withCheckedContinuation { continuation in
                            signal.yield(continuation)
                        }
                    }
                    return try Self.listing("revision-\(call)", drive: drive)
                })
            let first = try await index.refresh()
            let slow = try await index.refreshTask()
            var iterator = waiting.makeAsyncIterator()
            let release = await iterator.next()
            let joined = try await index.refreshTask()
            #expect(slow == joined)
            if changeAccount {
                source.update { $0 = input("did:plc:second", spotlight: true) }
            } else {
                try await index.write(first) {}
            }
            let new = try await index.refresh()
            release?.resume()
            await #expect(throws: CancellationError.self) { _ = try await slow.value }
            let current = await index.current
            #expect(current?.id == new.id)
            #expect(current?.tree.nodes["folder"]?.name == "revision-3")
            #expect(current?.revision.hasPrefix("revision-3 ") == true)
            #expect(current?.spotlight == changeAccount)
            #expect(current?.drive.owner == source.value.login.did)
            let previous = await index.tree(at: first.revision, for: new)
            #expect((previous == nil) == changeAccount)
        }

        /// What cuts a refresh short decides what a request waiting for it gets.
        enum Interruption: CaseIterable { case write, settings, stop, login }

        @Test(arguments: Interruption.allCases)
        func aWaitingRequestFailsOnlyWhenThereIsNothingToList(_ interruption: Interruption) async throws {
            let source = Locked(input("did:plc:first"))
            let calls = Locked(0)
            let (waiting, signal) = AsyncStream.makeStream(of: CheckedContinuation<Void, Never>.self)
            let index = DriveIndex(
                load: { source.value },
                update: { drive, _ in
                    let call = calls.update {
                        $0 += 1
                        return $0
                    }
                    if call == 2 { await withCheckedContinuation { signal.yield($0) } }
                    return try Self.listing("revision-\(call)", drive: drive)
                })
            let first = try await index.refresh()
            let request = Task { try await index.refresh() }
            var iterator = waiting.makeAsyncIterator()
            let release = await iterator.next()
            switch interruption {
            case .write: try await index.write(first) {}
            case .settings: source.update { $0 = input("did:plc:first", spotlight: true) }
            case .stop: await index.stop()
            case .login: source.update { $0 = input("did:plc:second") }
            }
            release?.resume()
            let result = await request.result
            switch interruption {
            case .write, .settings:
                let view = try result.get()
                #expect(view.tree.nodes["folder"]?.name == "revision-3")
            case .stop, .login:
                #expect(throws: CancellationError.self) { try result.get() }
            }
        }

        /// Requests that each list the drive and then write to it, as Finder's do, all at once.
        @Test func writesAtOnceDoNotFailEachOther() async throws {
            let source = input("did:plc:first")
            let calls = Locked(0)
            let index = DriveIndex(
                load: { source },
                update: { drive, _ in
                    let call = calls.update {
                        $0 += 1
                        return $0
                    }
                    try await Task.sleep(for: .milliseconds(5))
                    return try Self.listing("revision-\(call)", drive: drive)
                })
            try await withThrowingTaskGroup(of: Void.self) { group in
                for request in 0..<8 {
                    group.addTask {
                        for _ in 0..<5 {
                            let view = try await index.refresh()
                            try await index.write(view) { try await Task.sleep(for: .milliseconds(request)) }
                        }
                    }
                }
                try await group.waitForAll()
            }
        }

        @Test func logoutWhileWaitingWithoutAnotherRefresh() async throws {
            let account = Locked<DriveIndex.Input?>(input("did:plc:first"))
            let index = DriveIndex(
                load: {
                    guard let input = account.value else { throw CocoaError(.fileReadNoSuchFile) }
                    return input
                },
                update: { drive, _ in
                    account.update { $0 = nil }
                    return try Self.listing("stale", drive: drive)
                })
            await #expect(throws: CocoaError.self) { _ = try await index.refresh() }
            let view = await index.current
            #expect(view == nil)
        }

        enum DownloadEnd: CaseIterable { case unchanged, logout, login, stop }

        @Test(arguments: DownloadEnd.allCases)
        func aDownloadBelongsToTheLoginThatStartedIt(_ end: DownloadEnd) async throws {
            let account = Locked<DriveIndex.Input?>(input("did:plc:first"))
            let next = input("did:plc:first", binding: Data([1]))
            let index = DriveIndex(
                load: {
                    guard let input = account.value else { throw CocoaError(.fileReadNoSuchFile) }
                    return input
                },
                update: { drive, _ in try Self.listing("download", drive: drive) })
            let view = try await index.refresh()
            let destination = try temporaryDirectory().appendingPathComponent("download")
            let bytes = Data("private".utf8)
            let (waiting, signal) = AsyncStream.makeStream(of: CheckedContinuation<Void, Never>.self)
            let request = Task {
                try await index.download(view, to: destination) {
                    await withCheckedContinuation { signal.yield($0) }
                    try bytes.write(to: destination)
                }
            }
            var iterator = waiting.makeAsyncIterator()
            let release = await iterator.next()
            switch end {
            case .unchanged: break
            case .logout: account.update { $0 = nil }
            case .login: account.update { $0 = next }
            case .stop: await index.stop()
            }
            release?.resume()
            let result = await request.result
            if end == .unchanged {
                try result.get()
                #expect(try Data(contentsOf: destination) == bytes)
            } else {
                #expect(throws: (any Error).self) { try result.get() }
                #expect(!FileManager.default.fileExists(atPath: destination.path))
            }
        }

        @Test func retainedItemKeepsItsSpotlightAttributesAndMetadata() async throws {
            let source = Locked(input("did:plc:first"))
            let index = DriveIndex(
                load: { source.value },
                update: { drive, _ in
                    try Self.listing("same", drive: drive)
                })
            let spaces = Node(
                id: SpacesFolder.id, cid: "spaces", record: NodeRecord(name: "Spaces", parent: nil, kind: .folder))
            let original = try await index.refresh().item(spaces)
            let version = original.itemVersion.metadataVersion
            #expect(!original.extendedAttributes.isEmpty)
            source.update { $0 = input("did:plc:first", spotlight: true) }
            let replacement = try await index.refresh().item(spaces)
            #expect(replacement.extendedAttributes.isEmpty)
            #expect(replacement.itemVersion.metadataVersion != version)
            #expect(!original.extendedAttributes.isEmpty)
            #expect(original.itemVersion.metadataVersion == version)
        }
    }

    extension MountTests {
        @Test func finderRetriesAnOwnedShareWithoutAHomeEdit() async throws {
            let (space, mount) = try await mountSpace("shared")
            let stale = try await space.upload(try file("original"), as: "notes.txt", in: nil)
            let login = DriveIndex.Login(did: home.owner, service: home.client.service, binding: Data())
            let input = DriveIndex.Input(login: login, settings: nil, spotlight: false) { [joined] in joined }
            let index = DriveIndex(load: { input })
            let before = try await index.refresh()
            let homeRevision = try await home.latestRevision()
            _ = try await space.upload(try file("first"), as: stale.name, in: nil, replacing: stale)
            _ = try await space.upload(try file("second"), as: stale.name, in: nil, replacing: stale)
            pds.failing["com.atproto.space.applyWrites"] = 1
            await #expect(throws: XRPCError.self) { _ = try await index.refresh() }
            let retried = try await index.refresh()
            #expect(retried.revision != before.revision)
            let children = retried.tree.children(of: mount.id)
            #expect(children.count == 2)
            let copy = try #require(children.first { $0.name.hasPrefix("notes (conflicted copy") })
            #expect(try await contents(copy) == "first")
            let next = try await index.refresh()
            #expect(next.revision == retried.revision)
            #expect(try await home.latestRevision() == homeRevision)
        }
    }
#endif
