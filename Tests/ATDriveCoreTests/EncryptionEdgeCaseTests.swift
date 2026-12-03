import Crypto
import Foundation
import Testing

@testable import ATDriveCore

/// An encrypted drive at its edges: files of awkward sizes, blobs the PDS cuts short or swaps,
/// records whose sealed part is malformed, and replacing the keys when it's interrupted, done
/// twice, or followed by the PDS playing back what was there before. Whatever the PDS does, a
/// device reads the file as it was written or not at all.
@Suite struct EncryptionEdgeCaseTests {
    let pds = FakePDS()
    let laptop: Drive
    let recoveryKey: RecoveryKey
    let directory: URL

    init() async throws {
        laptop = pds.unopened("laptop")
        recoveryKey = try #require(try await laptop.create(encrypted: true))
        directory = try temporaryDirectory()
    }

    func file(_ data: Data) throws -> URL {
        let url = directory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        return url
    }

    func file(_ contents: String) throws -> URL { try file(Data(contents.utf8)) }

    func bytes(_ node: Node, drive: Drive? = nil) async throws -> Data {
        var data = Data()
        try await (drive ?? laptop).read(node) { data += $0 }
        return data
    }

    func contents(_ node: Node, drive: Drive? = nil) async throws -> String {
        String(decoding: try await bytes(node, drive: drive), as: UTF8.self)
    }

    /// A new device, set up with the recovery key.
    func unlocked(_ name: String, transfers: TransferOptions = .fixed(8)) async throws -> Drive {
        let device = pds.unopened(name, transfers: transfers)
        try await device.unlock(recoveryKey: recoveryKey)
        return device
    }

    /// The same device after a restart: its identity as saved, and nothing else.
    func restarted(_ drive: Drive) throws -> Drive {
        pds.unopened(drive.device, transfers: drive.transfers, identity: try #require(drive.identity))
    }

    func randomData(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        var data = Data(capacity: count + 8)
        while data.count < count {
            withUnsafeBytes(of: generator.next() as UInt64) { data.append(contentsOf: $0) }
        }
        return data.prefix(count)
    }

    /// The key ID a stored record is sealed with.
    func sealingKey(of rkey: String, _ collection: String = Lexicon.node) -> String? {
        (pds.rawRecord(rkey: rkey, collection: collection)?["sealed"] as? [String: Any])?["keyID"] as? String
    }

    // MARK: Sizes

    /// Empty, one byte, and around the chunk size (8 here): each reads back on another device,
    /// each stored blob is its chunk and the tag, and an empty file stores no blob at all.
    @Test func filesOfAwkwardSizesRoundTrip() async throws {
        let phone = try await unlocked("phone")
        var uploaded: [(Node, Data)] = []
        for size in [0, 1, 7, 8, 9, 15, 16, 17, 100] {
            let data = randomData(size)
            uploaded.append((try await laptop.upload(try file(data), as: "\(size).bin", in: nil), data))
        }
        let view = try await phone.update(nil)
        #expect(view.tree.unreadable.isEmpty)
        for (node, data) in uploaded {
            let chunks = node.record.chunks ?? []
            #expect(chunks.reduce(0) { $0 + $1.size } == data.count)
            #expect(chunks.allSatisfy { $0.blob.size == $0.size + 16 && $0.id != nil })
            if data.isEmpty { #expect(chunks.isEmpty) }
            let read = try await bytes(try #require(view.tree.nodes[node.id]), drive: phone)
            #expect(read == data, "\(node.record.name)")
        }
    }

    /// Several standard chunks, the biggest 4 MiB, each under the PDS's blob limit once
    /// encrypted.
    @Test func aLargeFileRoundTripsInStandardChunks() async throws {
        let desk = try await unlocked("desk", transfers: .standard)
        let data = randomData(9 << 20)
        let node = try await desk.upload(try file(data), as: "big.bin", in: nil)
        let chunks = try #require(node.record.chunks)
        #expect(chunks.count >= 3)
        let limit = try #require(pds.blobLimit)
        #expect(
            chunks.allSatisfy { $0.blob.size <= Chunker.Configuration.standard.maxSize + 16 && $0.blob.size < limit })
        let read = try await bytes(try #require(try await laptop.tree().nodes[node.id]))
        #expect(read == data)
    }

    // MARK: Blobs

    /// A blob served cut short, emptied, padded, or replaced by another chunk's: the download
    /// fails, and never hands over a byte that isn't the file's.
    @Test func aTamperedBlobFailsTheDownloadAndDeliversNothingWrong() async throws {
        let original = Data("aaaaaaaabbbbbbbbcccccccc".utf8)  // three chunks
        let node = try await laptop.upload(try file(original), as: "a.txt", in: nil)
        let other = try await laptop.upload(try file("dddddddd"), as: "d.txt", in: nil)
        let otherCID = try #require(other.record.chunks?.first?.cid)
        let otherBlob = try #require(pds.blobs[otherCID])
        let chunks = try #require(node.record.chunks)
        let tamperings: [(String, @Sendable (Data) -> Data)] = [
            ("cut short", { $0.dropLast() }),
            ("emptied", { _ in Data() }),
            ("padded", { $0 + Data([0]) }),
            ("swapped", { _ in otherBlob }),
            (
                "a flipped tag byte",
                { data in
                    var data = data
                    data[data.endIndex - 1] ^= 1
                    return data
                }
            ),
        ]
        for which in [0, chunks.count - 1] {
            let target = try #require(pds.blobs[chunks[which].cid])
            for (name, tamper) in tamperings {
                pds.tamperWithBlobs = { $0 == target ? tamper($0) : $0 }
                let delivered = Locked(Data())
                await #expect(throws: ATDriveError.self, "chunk \(which), \(name)") {
                    try await laptop.read(node) { data in delivered.update { $0 += data } }
                }
                let got = delivered.value
                #expect(original.starts(with: got), "chunk \(which), \(name)")
                if which == 0 { #expect(got.isEmpty, "\(name)") }
            }
        }
        pds.tamperWithBlobs = nil
        #expect(try await bytes(node) == original)
    }

    // MARK: Malformed records

    /// A sealed part that's malformed is unreadable: never read as plain, and never a file.
    @Test func malformedSealedPartsAreUnreadable() async throws {
        let a = try await laptop.upload(try file("aaaa"), as: "a.txt", in: nil)
        let good = try #require(pds.rawRecord(rkey: a.id))
        let sealed = try #require(good["sealed"] as? [String: Any])
        let plain: [String: Any] = ["name": "evil.txt", "kind": "file", "createdAt": "2026-12-01T00:00:00Z"]
        var cases: [(String, [String: Any], UnreadableNode.Reason)] = []
        func with(_ change: (inout [String: Any]) -> Void) -> [String: Any] {
            var record = good
            change(&record)
            return record
        }
        cases.append(("sealed as a string", with { $0["sealed"] = "AAAA" }.merging(plain) { a, _ in a }, .notSealed))
        cases.append(("no key ID", with { $0["sealed"] = ["sealed": sealed["sealed"]!] }, .newerFormat))
        cases.append(
            (
                "not base64", with { $0["sealed"] = ["keyID": sealed["keyID"]!, "sealed": ["$bytes": "!!"]] },
                .newerFormat
            ))
        cases.append(
            (
                "nothing sealed", with { $0["sealed"] = ["keyID": sealed["keyID"]!, "sealed": ["$bytes": ""]] },
                .tampered
            ))
        cases.append(
            (
                "sealed removed, plain fields left",
                with { $0.removeValue(forKey: "sealed") }.merging(plain) { a, _ in a }, .notSealed
            ))
        for (name, record, reason) in cases {
            pds.insertRawRecord(rkey: a.id, record)
            let tree = try await laptop.tree()
            #expect(tree.nodes[a.id] == nil, "\(name)")
            #expect(tree.unreadable[a.id]?.reason == reason, "\(name)")
        }

        // Plain fields beside a good sealed part are ignored: the sealed ones are the record.
        pds.insertRawRecord(rkey: a.id, good.merging(plain) { a, _ in a })
        let node = try #require(try await laptop.tree().nodes[a.id])
        #expect(node.record.name == "a.txt")
        #expect(try await contents(node) == "aaaa")
    }

    /// Sealed with the drive's key, so authentic, but not a node this version understands.
    @Test func anAuthenticRecordOfAnUnknownShapeIsFromANewerVersion() async throws {
        let keyring = try #require(laptop.keyring)
        try pds.insertSealed(rkey: "3zzzzzzzzzzz2", ["something": "else"], keyring: keyring)
        try pds.insertSealed(
            rkey: "3zzzzzzzzzzz3", ["name": "x", "kind": "a kind from the future", "createdAt": "2026"],
            keyring: keyring)
        let tree = try await laptop.tree()
        #expect(tree.nodes.isEmpty)
        #expect(tree.unreadable["3zzzzzzzzzzz2"]?.reason == .newerFormat)
        #expect(tree.unreadable["3zzzzzzzzzzz3"]?.reason == .newerFormat)
    }

    // MARK: Replacing the keys

    /// While the keys are being replaced, what's sealed with the old ones reads; a plain record
    /// doesn't (it could be the PDS's), unlike while encryption is first turned on.
    @Test func aPlainRecordWrittenWhileTheKeysAreReplacedIsNotRead() async throws {
        let a = try await laptop.upload(try file("aaaa"), as: "a.txt", in: nil)
        try await laptop.rotateKeys(recoveryKey: recoveryKey)
        #expect(try await laptop.encryptionStatus().rotating)
        let straggler = pds.device("straggler", mode: .plain)
        let late = try await straggler.upload(try file("written plain"), as: "late.txt", in: nil)
        let view = try await laptop.update(nil)
        #expect(view.tree.nodes[late.id] == nil)
        #expect(view.tree.unreadable[late.id]?.reason == .notSealed)
        #expect(try await contents(try #require(view.tree.nodes[a.id])) == "aaaa")
    }

    /// Replacing the keys, cut off partway: everything reads meanwhile, on every device, under
    /// a mix of old and new keys; and any device with the keys can finish it.
    @Test func replacingTheKeysPicksUpWhereItStopped() async throws {
        let phone = try await unlocked("phone")
        var nodes: [Node] = []
        for index in 0..<6 {
            nodes.append(try await laptop.upload(try file("file \(index)"), as: "\(index).txt", in: nil))
        }
        let edited = try await laptop.upload(try file("file 0, edited"), as: "0.txt", in: nil, replacing: nodes[0])
        nodes[0] = edited
        let old = try #require(laptop.keyring)
        try await laptop.rotateKeys(recoveryKey: recoveryKey)
        let keyring = try #require(laptop.keyring)

        pds.failingAfter["com.atproto.space.applyWrites"] = 1
        await #expect(throws: (any Error).self) { try await laptop.convert() }
        pds.failingAfter = [:]
        let midway = try await laptop.encryptionStatus()
        #expect(midway.rotating && midway.pending > 0)
        // A mix: some records sealed again already, some still under the old keys.
        let before = try await laptop.update(nil)
        let rkeys =
            nodes.map { ($0.id, Lexicon.node) }
            + nodes.flatMap { node in before.history.versions(of: node.id).map { ($0.id, Lexicon.version) } }
        let sealedWith = rkeys.compactMap { sealingKey(of: $0.0, $0.1) }
        #expect(sealedWith.count == rkeys.count)
        #expect(sealedWith.contains(keyring.current.id.rawValue))
        #expect(sealedWith.contains { old.key(id: KeyID(rawValue: $0)) != nil })
        for device in [laptop, phone] {
            let view = try await device.update(nil)
            #expect(view.tree.unreadable.isEmpty && view.history.unreadable.isEmpty)
            for node in nodes {
                let expected =
                    node.id == edited.id ? "file 0, edited" : "file \(nodes.firstIndex { $0.id == node.id }!)"
                #expect(try await contents(try #require(view.tree.nodes[node.id]), drive: device) == expected)
            }
        }

        let status = try await restarted(phone).convert()
        #expect(status.isSettled && status.unreadable == 0)
        let settings = try #require(try await laptop.settings())
        #expect(!settings.rotating && settings.retiredKeys.isEmpty)
        #expect(Set(settings.formerKeys.map(\.id)) == Set(old.keys.map(\.id)))
        let stored = try await laptop.update(nil)
        for node in nodes {
            #expect(sealingKey(of: node.id) == keyring.current.id.rawValue)
            for version in stored.history.versions(of: node.id) {
                #expect(sealingKey(of: version.id, Lexicon.version) == keyring.current.id.rawValue)
            }
        }
        #expect(try await contents(try #require(stored.tree.nodes[edited.id])) == "file 0, edited")
    }

    /// Replaced twice before converting: one conversion seals everything with the newest keys,
    /// and both older keyrings become former keys.
    @Test func replacingTheKeysTwiceBeforeConverting() async throws {
        let phone = try await unlocked("phone")
        let node = try await laptop.upload(try file("aaaa"), as: "a.txt", in: nil)
        let first = try #require(laptop.keyring)
        try await laptop.rotateKeys(recoveryKey: recoveryKey)
        let second = try #require(laptop.keyring)
        try await laptop.rotateKeys(recoveryKey: recoveryKey)
        let third = try #require(laptop.keyring)
        #expect(Set([first, second, third].map(\.current.id)).count == 3)

        let status = try await laptop.convert()
        #expect(status.isSettled && status.unreadable == 0)
        #expect(sealingKey(of: node.id) == third.current.id.rawValue)
        let settings = try #require(try await laptop.settings())
        #expect(Set((first.keys + second.keys).map(\.id)).isSubset(of: Set(settings.formerKeys.map(\.id))))
        let view = try await phone.update(nil)
        #expect(phone.keyring == third)
        #expect(try await contents(try #require(view.tree.nodes[node.id]), drive: phone) == "aaaa")
    }

    /// Once everything is sealed with the new keys, the PDS serving the record as it was before
    /// (sealed with a key the drive no longer uses) is refused, not read as the file.
    @Test func anOldCopyOfARecordPlayedBackAfterReplacingTheKeysIsRefused() async throws {
        let a = try await laptop.upload(try file("aaaa"), as: "a.txt", in: nil)
        let before = try #require(pds.rawRecord(rkey: a.id))
        _ = try await laptop.move(a, to: nil, as: "renamed.txt")
        try await laptop.rotateKeys(recoveryKey: recoveryKey)
        #expect(try await laptop.convert().isSettled)

        pds.insertRawRecord(rkey: a.id, before)
        let tree = try await laptop.tree()
        #expect(tree.nodes[a.id] == nil)
        #expect(tree.unreadable[a.id]?.reason == .formerKey)
        // A fresh device, unlocked with the recovery key, doesn't read it either.
        let fresh = try await unlocked("fresh")
        #expect(try await fresh.tree().unreadable[a.id]?.reason == .formerKey)
    }
}

@Suite struct FakePDSLimitTests {
    let pds = FakePDS()

    /// Records over 1 MiB are refused, as the PDS refuses them; so is a blob over its limit.
    @Test func recordsAndBlobsOverTheLimitsAreRefused() async throws {
        let drive = pds.unopened("laptop")
        _ = try await drive.create(encrypted: TestMode.encrypted)
        let big = ["$type": Lexicon.node, "padding": String(repeating: "x", count: 1 << 20)]
        await #expect(throws: XRPCError.self) {
            try await drive.client.putSpaceRecord(
                space: drive.space, repo: drive.owner, collection: Lexicon.node, rkey: "3zzzzzzzzzzz2",
                record: big)
        }
        let limit = try #require(pds.blobLimit)
        await #expect(throws: XRPCError.self) {
            _ = try await drive.client.uploadBlob(Data(count: limit + 1), mimeType: "application/octet-stream")
        }
        _ = try await drive.client.uploadBlob(Data(count: limit), mimeType: "application/octet-stream")
    }
}
