import Crypto
import Foundation
import Testing

@testable import ATDriveCore

// Property and fuzz tests for everything that reads bytes someone else wrote: the PDS's JSON, the
// headers of space responses, keys and links people paste, and every decrypt path. Each test runs
// a fixed number of random cases from a fixed seed, so a failure is reproducible; for a longer
// run, set ATDRIVE_FUZZ_ITERATIONS (say 200000) and ATDRIVE_FUZZ_SEED (any number).
//
// What each one checks: nothing crashes (a Swift trap would end the test process); what's
// refused is refused with the error it's meant to be; and nothing that was changed is ever taken
// as authentic.

/// SplitMix64: small, fast, and the same everywhere, so a seed reproduces a case.
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum Fuzz {
    static let iterations = ProcessInfo.processInfo.environment["ATDRIVE_FUZZ_ITERATIONS"].flatMap(Int.init) ?? 2000
    static let seed = ProcessInfo.processInfo.environment["ATDRIVE_FUZZ_SEED"].flatMap(UInt64.init) ?? 0xA7D2_17E5

    /// A generator for one test, its seed mixed with the test's name so tests don't share cases.
    static func random(_ test: String = #function) -> SeededRandom {
        SeededRandom(seed: seed ^ UInt64(truncatingIfNeeded: test.utf8.reduce(5381) { ($0 &* 33) &+ Int($1) }))
    }

    static func bytes(_ count: Int, _ random: inout SeededRandom) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &random) })
    }

    /// Text from `alphabet`, up to `length` characters.
    static func text(_ alphabet: String, upTo length: Int, _ random: inout SeededRandom) -> String {
        let characters = Array(alphabet)
        return String(
            (0..<Int.random(in: 0...length, using: &random)).map { _ in characters.randomElement(using: &random)! })
    }

    /// Characters that tend to matter to parsers, and some that don't.
    static let awkward =
        "\0\t\n\r \"#%&'()*+,-./0123456789:;<=>?@AZaz[\\]^_`{|}~\u{7F}\u{80}\u{FF}é€😀\u{FFFD}\u{202E}"

    /// `data`, changed in one of several ways: never the same as before.
    static func mutate(_ data: Data, _ random: inout SeededRandom) -> Data {
        var bytes = [UInt8](data)
        while true {
            var changed = bytes
            switch Int.random(in: 0..<7, using: &random) {
            case 0 where !changed.isEmpty:  // flip a bit
                let index = Int.random(in: 0..<changed.count, using: &random)
                changed[index] ^= 1 << UInt8.random(in: 0..<8, using: &random)
            case 1 where !changed.isEmpty:  // replace a byte
                changed[Int.random(in: 0..<changed.count, using: &random)] = UInt8.random(in: 0...255, using: &random)
            case 2:  // insert bytes
                let at = Int.random(in: 0...changed.count, using: &random)
                changed.insert(contentsOf: Self.bytes(Int.random(in: 1...4, using: &random), &random), at: at)
            case 3 where !changed.isEmpty:  // delete bytes
                let at = Int.random(in: 0..<changed.count, using: &random)
                changed.removeSubrange(at..<min(changed.count, at + Int.random(in: 1...4, using: &random)))
            case 4 where !changed.isEmpty:  // cut short
                changed.removeLast(Int.random(in: 1...changed.count, using: &random))
            case 5 where !changed.isEmpty:  // repeat a piece
                let at = Int.random(in: 0..<changed.count, using: &random)
                let piece = changed[at..<min(changed.count, at + Int.random(in: 1...16, using: &random))]
                changed.insert(contentsOf: piece, at: Int.random(in: 0...changed.count, using: &random))
            default:  // swap two bytes
                guard changed.count >= 2 else { continue }
                changed.swapAt(
                    Int.random(in: 0..<changed.count, using: &random), Int.random(in: 0..<changed.count, using: &random)
                )
            }
            if changed != bytes { return Data(changed) }
        }
    }
}

// MARK: - Parsers

@Suite struct ParserFuzzTests {
    /// A random JSON value, `depth` levels at most.
    static func json(_ random: inout SeededRandom, depth: Int = 4) -> JSONValue {
        switch Int.random(in: 0..<(depth > 0 ? 8 : 5), using: &random) {
        case 0: return .null
        case 1: return .bool(Bool.random(using: &random))
        case 2: return .integer(Int64.random(in: .min ... .max, using: &random))
        case 3: return .string(Fuzz.text(Fuzz.awkward, upTo: 12, &random))
        case 4: return .number(Double.random(in: -1e12...1e12, using: &random))
        case 5, 6:
            return .object(
                Dictionary(
                    (0..<Int.random(in: 0...4, using: &random)).map { _ in
                        (Fuzz.text(Fuzz.awkward, upTo: 6, &random), json(&random, depth: depth - 1))
                    }, uniquingKeysWith: { a, _ in a }))
        default: return .array((0..<Int.random(in: 0...4, using: &random)).map { _ in json(&random, depth: depth - 1) })
        }
    }

    /// Every record from the PDS goes through this parser. Random bytes and broken records never
    /// crash it, and whatever it accepts writes out as JSON it reads back the same.
    @Test func jsonNeverCrashesAndRoundTrips() throws {
        var random = Fuzz.random()
        let record = Data(
            #"{"$type":"app.atdrive.node","chunks":[{"$type":"blob","ref":{"$link":"bafk"},"mimeType":"application/octet-stream","size":12}],"sealed":{"keyID":"19a109e328d0060e","sealed":{"$bytes":"AQIDBA"}},"n":-1.5e3,"s":"a\"\\é😀"}"#
                .utf8)
        #expect((try? JSONValue(parsing: record)) != nil)
        for _ in 0..<Fuzz.iterations {
            let input: Data =
                Bool.random(using: &random)
                ? Fuzz.mutate(record, &random) : Fuzz.bytes(Int.random(in: 0...64, using: &random), &random)
            guard let value = try? JSONValue(parsing: input) else { continue }
            let written = value.serialized()
            let reread = try JSONValue(parsing: written)
            #expect(reread.serialized() == written)
        }
    }

    @Test func jsonValuesRoundTrip() throws {
        var random = Fuzz.random()
        for _ in 0..<Fuzz.iterations {
            let value = Self.json(&random)
            let written = value.serialized()
            let reread = try JSONValue(parsing: written)
            #expect(reread.serialized() == written)
            // What Foundation writes and reads agrees with it, for what records use.
            if case .object = value {
                #expect((try? JSONSerialization.jsonObject(with: written)) != nil)
            }
        }
    }

    /// Nesting is capped, so a deep document can't overflow the stack (the File Provider
    /// extension's threads have 512 KiB).
    @Test func deepJSONIsRefused() {
        for open in ["[", "{\"a\":"] {
            let deep = Data(String(repeating: open, count: 100_000).utf8)
            #expect((try? JSONValue(parsing: deep)) == nil)
        }
    }

    @Test func base64() {
        var random = Fuzz.random()
        for _ in 0..<Fuzz.iterations {
            let data = Fuzz.bytes(Int.random(in: 0...48, using: &random), &random)
            #expect(Base64.decode(Base64.encode(data)) == data)
            #expect(Base64.decode(data.base64EncodedString()) == data)
            // Anything at all: decoded or refused, never a crash.
            _ = Base64.decode(Fuzz.text(Fuzz.awkward + "ABCDEFGHIJKLMNOPQRSTUVWXYZ+/=", upTo: 40, &random))
        }
    }

    @Test func base58() {
        var random = Fuzz.random()
        for _ in 0..<Fuzz.iterations {
            var data = Fuzz.bytes(Int.random(in: 0...40, using: &random), &random)
            if Bool.random(using: &random) { data.insert(contentsOf: [0, 0], at: 0) }  // leading zeros
            #expect(Base58.decode(Base58.encode(data)).map { Data($0) } == data)
            _ = Base58.decode(
                Fuzz.text(
                    Fuzz.awkward + "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz", upTo: 60, &random))
        }
    }

    /// A `did:key` from a DID document or a response header: a P-256 key, or nothing.
    @Test func didKeys() {
        var random = Fuzz.random()
        let valid = P256DIDKey.multikey(P256.KeyAgreement.PrivateKey().publicKey)
        #expect(P256DIDKey.publicKey(valid) != nil)
        #expect(P256DIDKey.publicKey("did:key:" + valid) != nil)
        for _ in 0..<Fuzz.iterations {
            let mutated = String(decoding: Fuzz.mutate(Data(valid.utf8), &random), as: UTF8.self)
            if let key = P256DIDKey.publicKey(mutated) {
                // Only another spelling of a valid key gets through, and it's a real point.
                #expect(P256DIDKey.multikey(key).hasPrefix("z"))
            }
        }
    }

    static func item(_ random: inout SeededRandom) -> StructuredField.Item {
        switch Int.random(in: 0..<5, using: &random) {
        case 0: .integer(Int.random(in: -999_999_999_999_999...999_999_999_999_999, using: &random))
        case 1: .string(Fuzz.text(" !\"#$%&'()*+,-./09:;<=>?@AZ[\\]^_`az{|}~", upTo: 10, &random))
        case 2: .token(Fuzz.text("a", upTo: 0, &random) + "t" + Fuzz.text("abc:/*!#$%&'+-.^_`|~09", upTo: 8, &random))
        case 3: .boolean(Bool.random(using: &random))
        default: .bytes(Fuzz.bytes(Int.random(in: 0...12, using: &random), &random))
        }
    }

    static func key(_ random: inout SeededRandom) -> String {
        "k" + Fuzz.text("abcz09_-.*", upTo: 5, &random)
    }

    static func parameters(_ random: inout SeededRandom) -> [(String, StructuredField.Item)] {
        var seen: Set<String> = []
        return (0..<Int.random(in: 0...2, using: &random)).compactMap { _ in
            let key = key(&random)
            return seen.insert(key).inserted ? (key, item(&random)) : nil
        }
    }

    /// The headers of a space response (`Signature-Input`, `Atproto-Space-Commit`), which the
    /// MAC check reads: random text never crashes the parser, and any dictionary it writes, it
    /// reads back.
    @Test func structuredFields() {
        var random = Fuzz.random()
        let sample =
            #"sig1=("atproto-space-commit";sf);created=1700000000;keyid="did:key:zDn";tag="atproto-space-commit", x=?0, y=:AQID:"#
        #expect(StructuredField.parseDictionary(sample) != nil)
        for _ in 0..<Fuzz.iterations {
            _ = StructuredField.parseDictionary(
                String(decoding: Fuzz.mutate(Data(sample.utf8), &random), as: UTF8.self))
            _ = StructuredField.parseDictionary(Fuzz.text(Fuzz.awkward, upTo: 30, &random))

            var seen: Set<String> = []
            let dictionary: StructuredField.Dictionary = (0..<Int.random(in: 1...4, using: &random)).compactMap { _ in
                let key = Self.key(&random)
                guard seen.insert(key).inserted else { return nil }
                let isList = Bool.random(using: &random)
                // A lone item's parameters are the member's (`parameters`), so it has none of its own.
                let items = (0..<(isList ? Int.random(in: 0...3, using: &random) : 1)).map { _ in
                    (Self.item(&random), isList ? Self.parameters(&random) : [])
                }
                return (key, StructuredField.Member(items: items, isList: isList, parameters: Self.parameters(&random)))
            }
            let text = StructuredField.serialize(dictionary)
            let parsed = StructuredField.parseDictionary(text)
            #expect(parsed.map(StructuredField.serialize) == text, "\(text)")
        }
    }

    /// Recovery keys as typed: never a crash, only `invalidRecoveryKey` or `recoveryKeyTypo`.
    @Test func recoveryKeyText() {
        var random = Fuzz.random()
        let formatted = RecoveryKey().formatted
        for _ in 0..<Fuzz.iterations {
            let text =
                Bool.random(using: &random)
                ? String(decoding: Fuzz.mutate(Data(formatted.utf8), &random), as: UTF8.self)
                : Fuzz.text(Fuzz.awkward + "0123456789ABCDEFGHJKMNPQRSTVWXYZ- ", upTo: 70, &random)
            do {
                _ = try RecoveryKey(parsing: text)
            } catch let error as DriveCryptoError {
                switch error {
                case .invalidRecoveryKey, .recoveryKeyTypo: break
                default: Issue.record("unexpected \(error)")
                }
            } catch {
                Issue.record("unexpected \(error)")
            }
        }
    }

    /// Every one-character typo in a recovery key is caught (not just almost all: the checksum
    /// is 24 bits, and these keys are fixed, so this is checked exhaustively for them).
    @Test func everySingleTypoIsCaught() throws {
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        for seed in 0..<3 {
            let key = try RecoveryKey(rawRepresentation: Data(SHA256.hash(data: Data([UInt8(seed)]))))
            let characters = Array(key.formatted)
            for index in characters.indices where characters[index] != "-" {
                for replacement in alphabet where replacement != characters[index] {
                    var typo = characters
                    typo[index] = replacement
                    #expect(throws: DriveCryptoError.self) { try RecoveryKey(parsing: String(typo)) }
                }
            }
            // Two neighbours swapped.
            for index in characters.indices.dropLast()
            where characters[index] != "-" && characters[index + 1] != "-" && characters[index] != characters[index + 1]
            {
                var typo = characters
                typo.swapAt(index, index + 1)
                #expect(throws: DriveCryptoError.self) { try RecoveryKey(parsing: String(typo)) }
            }
        }
    }

    /// Links people paste, and space addresses: parsed or refused, never a crash; and an address
    /// with anything but the characters DIDs, NSIDs and keys use is refused, so the zero byte
    /// that ends each part of sealing's associated data can't be in one.
    @Test func linksAndSpaceAddresses() throws {
        var random = Fuzz.random()
        let link = ShareLinkAddress(
            space: XRPCClient.spaceURI(authority: "did:plc:abc", type: Lexicon.driveSpace, key: "k3"),
            key: Data(repeating: 7, count: 32))
        #expect(try ShareLinkAddress(parsing: link.description) == link)
        for _ in 0..<Fuzz.iterations {
            let text = String(decoding: Fuzz.mutate(Data(link.description.utf8), &random), as: UTF8.self)
            if let parsed = try? ShareLinkAddress(parsing: text) {
                #expect(XRPCClient.spaceParts(parsed.space) != nil)
                #expect(!parsed.space.utf8.contains(0))
                if let key = parsed.key { #expect(key.count == 32) }
            }
            let address = Fuzz.text(Fuzz.awkward + "at:/space", upTo: 40, &random)
            if let parts = XRPCClient.spaceParts(address) {
                for part in [parts.authority, parts.type, parts.key] {
                    #expect(part.unicodeScalars.allSatisfy { $0.isASCII && $0.value > 0x20 && $0.value < 0x7F })
                }
            }
        }
        for bad in [
            "at://did:plc:a/space/t/k\0x", "at://did:plc:a/space/t/k%00", "at:space/did:plc:a/t/k k",
            "at://did:plc:a\n/space/t/k",
        ] {
            #expect(XRPCClient.spaceParts(bad) == nil)
        }
        #expect(throws: (any Error).self) {
            try ShareLinkAddress(parsing: "atdrive://open?at=at%3A%2F%2Fdid%3Aplc%3Aa%2Fspace%2Ft%2Fk%00")
        }
    }
}

// MARK: - Decrypting

@Suite struct DecryptFuzzTests {
    let key = DriveKey()
    let space = FakePDS.space

    struct Payload: Codable, Equatable {
        var name: String
        var size: Int
    }

    /// A sealed value changed in any way doesn't open: tampered (or another key's), never a
    /// value.
    @Test func sealedValues() throws {
        var random = Fuzz.random()
        for _ in 0..<Fuzz.iterations {
            let payload = Payload(
                name: Fuzz.text(Fuzz.awkward, upTo: 20, &random), size: Int.random(in: 0...1 << 40, using: &random))
            let sealed = try key.seal(payload, space: space, collection: "app.atdrive.node", rkey: "r")
            #expect(
                try key.open(sealed, as: Payload.self, space: space, collection: "app.atdrive.node", rkey: "r")
                    == payload)
            var changed = sealed
            changed.sealed = Bytes(Fuzz.mutate(sealed.sealed.data, &random))
            #expect(throws: DriveCryptoError.authenticationFailed) {
                try key.open(changed, as: Payload.self, space: space, collection: "app.atdrive.node", rkey: "r")
            }
            // The same bytes for another record: a random rkey, collection or space.
            let rkey = Fuzz.text("abcdefghijklmnopqrstuvwxyz234567-_:~.", upTo: 13, &random)
            if rkey != "r" {
                #expect(throws: DriveCryptoError.authenticationFailed) {
                    try key.open(sealed, as: Payload.self, space: space, collection: "app.atdrive.node", rkey: rkey)
                }
            }
            changed = sealed
            changed.keyID = KeyID(rawValue: Fuzz.text("0123456789abcdef", upTo: 16, &random))
            if changed.keyID != key.id {
                #expect(throws: DriveCryptoError.unknownKeyID(changed.keyID)) {
                    try key.open(changed, as: Payload.self, space: space, collection: "app.atdrive.node", rkey: "r")
                }
            }
        }
    }

    /// A chunk changed in any way, or bytes made up, don't decrypt; and nothing is handed over
    /// for them.
    @Test func chunks() throws {
        var random = Fuzz.random()
        for _ in 0..<Fuzz.iterations {
            let plaintext = Fuzz.bytes(Int.random(in: 0...200, using: &random), &random)
            let chunk = key.encryptChunk(plaintext)
            #expect(try chunk.id.decrypt(chunk.ciphertext) == plaintext)
            #expect(throws: DriveCryptoError.authenticationFailed) {
                try chunk.id.decrypt(Fuzz.mutate(chunk.ciphertext, &random))
            }
            let made = Fuzz.bytes(Int.random(in: 0...64, using: &random), &random)
            #expect(throws: DriveCryptoError.authenticationFailed) { try chunk.id.decrypt(made) }
            // As a slice that doesn't start at 0, as a blob read from a larger buffer would be.
            let padded = Data([1, 2, 3]) + chunk.ciphertext
            #expect(try chunk.id.decrypt(padded[3...]) == plaintext)
        }
    }

    /// A keyring wrap changed in any of its three parts doesn't unwrap; random keys and bytes
    /// don't either, and never crash the X25519 or HPKE code underneath.
    @Test func deviceWraps() throws {
        var random = Fuzz.random()
        let device = Curve25519.KeyAgreement.PrivateKey()
        let sender = Curve25519.KeyAgreement.PrivateKey()
        let keyring = try Keyring([DriveKey(), DriveKey()])
        let wrapped = try keyring.wrapped(for: device.publicKey, from: sender, space: space)
        for _ in 0..<(Fuzz.iterations / 4) {
            var changed = wrapped
            switch Int.random(in: 0..<4, using: &random) {
            case 0: changed.sender = Bytes(Fuzz.mutate(wrapped.sender.data, &random))
            case 1: changed.encapsulatedKey = Bytes(Fuzz.mutate(wrapped.encapsulatedKey.data, &random))
            case 2: changed.ciphertext = Bytes(Fuzz.mutate(wrapped.ciphertext.data, &random))
            default:
                changed = WrappedKeyring(
                    sender: Bytes(Fuzz.bytes(32, &random)), encapsulatedKey: Bytes(Fuzz.bytes(32, &random)),
                    ciphertext: Bytes(Fuzz.bytes(Int.random(in: 0...80, using: &random), &random)))
            }
            #expect(throws: DriveCryptoError.authenticationFailed) {
                try Keyring(unwrapping: changed, with: device, space: space)
            }
        }
    }

    /// The recovery wrap and a link's wrap: AES-GCM under a derived key, with the space as
    /// associated data. Changed, or for another space, they don't open.
    @Test func recoveryAndLinkWraps() async throws {
        var random = Fuzz.random()
        let recoveryKey = RecoveryKey()
        let keyring = try Keyring([DriveKey(), DriveKey()])
        let wrapped = try keyring.wrapped(for: recoveryKey, space: space)
        for _ in 0..<Fuzz.iterations {
            let changed = RecoveryWrappedKeyring(sealed: Bytes(Fuzz.mutate(wrapped.sealed.data, &random)))
            #expect(throws: DriveCryptoError.authenticationFailed) {
                try Keyring(unwrapping: changed, with: recoveryKey, space: space)
            }
        }
        let other = XRPCClient.spaceURI(authority: "did:plc:other", type: Lexicon.driveSpace, key: "default")
        #expect(throws: DriveCryptoError.authenticationFailed) {
            try Keyring(unwrapping: wrapped, with: recoveryKey, space: other)
        }

        let linkKey = ShareLink.newKey()
        let record = try ShareLink.record(for: keyring, linkKey: linkKey, space: space)
        let sealed = try #require(record["keyring"]?["$bytes"]?.string.flatMap(Base64.decode))
        for _ in 0..<Fuzz.iterations {
            let changed = Fuzz.mutate(sealed, &random)
            let box = try? AES.GCM.SealedBox(combined: changed)
            let opened = box.flatMap {
                try? AES.GCM.open(
                    $0, using: ShareLink.wrappingKey(linkKey), authenticating: KeyWrapping.info(space: space))
            }
            #expect(opened == nil)
        }
    }

    /// Keyring plaintext of any length: whole keys or an error, never a crash or a partial key.
    @Test func keyringPlaintext() {
        var random = Fuzz.random()
        for _ in 0..<Fuzz.iterations {
            let raw = Fuzz.bytes(Int.random(in: 0...200, using: &random), &random)
            if let keyring = try? Keyring(rawRepresentation: raw) {
                #expect(raw.count % 32 == 0 && !raw.isEmpty)
                #expect(keyring.keys.count <= raw.count / 32)
            } else {
                #expect(raw.count % 32 != 0 || raw.isEmpty)
            }
        }
    }
}

// MARK: - Records as the PDS serves them

@Suite struct StoredRecordFuzzTests {
    let pds = FakePDS()
    let drive: Drive
    let record: NodeRecord
    let stored: JSONValue

    init() throws {
        let keyring = Keyring(DriveKey())
        drive = pds.device("fuzz", keyring: keyring)
        let chunks = (0..<3).map { index in
            let chunk = keyring.current.encryptChunk(Data("chunk \(index)".utf8))
            return ChunkRef(
                blob: BlobRef(
                    cid: CID.forBlob(chunk.ciphertext), mimeType: "application/octet-stream",
                    size: chunk.ciphertext.count),
                id: chunk.id, key: keyring.keys[0].id)
        }
        var record = NodeRecord(
            name: "notes.txt", parent: nil, kind: .file, size: 21, sha256: String(repeating: "ab", count: 32),
            chunks: chunks)
        record.createdAt = "2026-12-01T00:00:00.000Z"
        self.record = record
        stored = try drive.stored(record, id: "3kabc")
    }

    /// One random change somewhere in a JSON value: a field dropped, replaced or added, or one
    /// of its strings changed.
    static func mutate(_ value: JSONValue, _ random: inout SeededRandom, depth: Int = 0) -> JSONValue {
        switch value {
        case .object(var object) where !object.isEmpty && (depth == 0 || Bool.random(using: &random)):
            let key = object.keys.sorted().randomElement(using: &random)!
            switch Int.random(in: 0..<4, using: &random) {
            case 0: object[key] = nil
            case 1: object[key] = ParserFuzzTests.json(&random, depth: 2)
            case 2:
                object[Fuzz.text("abcdefghijklmnopqrstuvwxyz$", upTo: 8, &random)] = ParserFuzzTests.json(
                    &random, depth: 1)
            default: object[key] = mutate(object[key]!, &random, depth: depth + 1)
            }
            return .object(object)
        case .array(var array) where !array.isEmpty:
            let index = Int.random(in: 0..<array.count, using: &random)
            switch Int.random(in: 0..<3, using: &random) {
            case 0: array.remove(at: index)
            case 1: array.insert(array[index], at: index)
            default: array[index] = mutate(array[index], &random, depth: depth + 1)
            }
            return .array(array)
        case .string(let string):
            return .string(String(decoding: Fuzz.mutate(Data(string.utf8), &random), as: UTF8.self))
        default:
            return ParserFuzzTests.json(&random, depth: 1)
        }
    }

    /// The PDS changes a sealed node record any way it likes. It never crashes the reader. If
    /// it's still read, everything sealed is as written: only the blob refs beside it can differ,
    /// and those are checked by downloading (each chunk's CID, then its decryption under its
    /// sealed ID, then the file's SHA-256).
    @Test func changedNodeRecords() throws {
        var random = Fuzz.random()
        var readable = 0
        for _ in 0..<Fuzz.iterations {
            let changed = Self.mutate(stored, &random)
            switch drive.readNode(id: "3kabc", cid: "cid", value: changed) {
            case .unreadable: break
            case .readable(let node):
                readable += 1
                var read = node.record
                var expected = record
                #expect(read.chunks?.map(\.id) == expected.chunks?.map(\.id))
                #expect(read.chunks?.map(\.key) == expected.chunks?.map(\.key))
                read.chunks = nil
                expected.chunks = nil
                #expect(read == expected)
                // The sealed part reads as the same bytes and key ID (base64 has spellings that
                // decode alike, and extra fields are ignored).
                #expect(SealedRecord(changed)?.sealed == SealedRecord(stored)?.sealed)
            }
        }
        // Changes that leave it readable exist (an extra field, the blob refs' details), so the
        // check above does run.
        #expect(readable > 0)
        // Read as another record, it doesn't open.
        guard case .unreadable(let other) = drive.readNode(id: "3kabd", cid: "cid", value: stored) else {
            Issue.record("a record read as another")
            return
        }
        #expect(other.reason == .tampered)
    }

    /// Random JSON as a record: unreadable, never a crash; and never readable on an encrypted
    /// drive that isn't converting (it isn't sealed with the drive's keys).
    @Test func madeUpRecords() {
        var random = Fuzz.random()
        for _ in 0..<Fuzz.iterations {
            var value = ParserFuzzTests.json(&random, depth: 3)
            if Bool.random(using: &random), case .object(var object) = value {
                object["$type"] = .string(Lexicon.node)
                object["name"] = .string("x")
                object["kind"] = .string("file")
                object["createdAt"] = .string("2026-12-01T00:00:00.000Z")
                value = .object(object)
            }
            if case .readable = drive.readNode(id: "3kabc", cid: "cid", value: value) {
                Issue.record("a record not sealed with the drive's keys was read: \(value)")
            }
            if case .readable = drive.readVersion(id: "3kabc", cid: "cid", value: value) {
                Issue.record("a version not sealed with the drive's keys was read: \(value)")
            }
            #expect(drive.readSettings(value) == nil)
        }
    }

    /// Device and recovery records, and member records of shares, decode or don't, from
    /// anything: never a crash.
    @Test func keyRecords() throws {
        var random = Fuzz.random()
        let device = Curve25519.KeyAgreement.PrivateKey()
        let keyring = drive.keyring!
        var record = DeviceRecord(name: "phone", publicKey: Bytes(device.publicKey.rawRepresentation))
        record.keyring = try keyring.wrapped(for: device.publicKey, from: device, space: drive.space)
        record.member = try keyring.seal(
            RosterEntry(id: "3kdev", name: "phone", publicKey: record.publicKey), space: drive.space,
            collection: Lexicon.device, rkey: "3kdev")
        let value = try JSONValue(encoding: record)
        for _ in 0..<Fuzz.iterations {
            let changed = Self.mutate(value, &random)
            guard let decoded = try? changed.decode(as: DeviceRecord.self) else { continue }
            if let wrapped = decoded.keyring, wrapped != record.keyring {
                #expect(throws: DriveCryptoError.self) {
                    try Keyring(unwrapping: wrapped, with: device, space: drive.space)
                }
            }
            if let member = decoded.member, member != record.member {
                #expect(throws: DriveCryptoError.self) {
                    try keyring.open(
                        member, as: RosterEntry.self, space: drive.space, collection: Lexicon.device, rkey: "3kdev")
                }
            }
        }
    }
}
