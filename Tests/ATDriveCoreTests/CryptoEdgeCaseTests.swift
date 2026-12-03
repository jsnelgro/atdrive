import Crypto
import Foundation
import Testing

@testable import ATDriveCore

// The primitives at their edges: every truncation, malformed and oversized input, authentic but
// unexpected plaintext, nonce reuse, and the low-order points the PDS could hand a device. The
// rule throughout: anything the PDS could have changed fails as `authenticationFailed` (never a
// crash, never other data); only what the key's holder sealed can fail any other way.

private struct Payload: Codable, Equatable {
    var name: String
    var note: String?
}

private let space = FakePDS.space
private let node = Lexicon.node

private func xor(_ a: Data, _ b: Data) -> Data {
    Data(zip(a, b).map { $0 ^ $1 })
}

/// Every proper prefix of `data`, and `data` with a byte added: what a cut-off download, or a
/// server that pads, would hand over.
private func truncationsAndExtensions(of data: Data) -> [Data] {
    var cuts: [Data] = (0..<data.count).map { Data(data.prefix($0)) }
    cuts.append(data + Data([0]))
    cuts.append(data + data)
    return cuts
}

private func isInvalidKey(_ body: () throws -> Void) -> Bool {
    do {
        try body()
        return false
    } catch DriveCryptoError.invalidKey {
        return true
    } catch {
        return false
    }
}

@Suite struct SealingEdgeCaseTests {
    let keyring = Keyring(DriveKey())

    fileprivate func open(_ sealed: SealedValue, rkey: String = "r") throws -> Payload {
        try keyring.open(sealed, as: Payload.self, space: space, collection: node, rkey: rkey)
    }

    @Test func everyTruncationAndExtensionIsRefused() throws {
        let sealed = try keyring.seal(Payload(name: "a.txt"), space: space, collection: node, rkey: "r")
        for bytes in truncationsAndExtensions(of: sealed.sealed.data) {
            var cut = sealed
            cut.sealed = Bytes(bytes)
            #expect(throws: DriveCryptoError.authenticationFailed) { try open(cut) }
        }
    }

    /// Authentic, so not tampering: a payload this version doesn't understand fails to decode,
    /// which the drive reports as written by a newer version.
    @Test func anAuthenticPayloadOfAnotherShapeIsADecodingError() throws {
        let sealed = try keyring.seal(["something": 1], space: space, collection: node, rkey: "r")
        #expect(throws: DecodingError.self) { try open(sealed) }
    }

    @Test func emptyAndLargeValuesRoundTrip() throws {
        for value in ["", String(repeating: "x", count: 900_000), "名前 🗂️\u{0}\n"] {
            let sealed = try keyring.seal(Payload(name: value), space: space, collection: node, rkey: "r")
            let opened = try open(sealed)
            #expect(opened.name == value)
            // Nothing but the nonce and the tag on top of the JSON.
            let json = try Sealing.encoder.encode(Payload(name: value))
            #expect(sealed.sealed.data.count == 12 + json.count + 16)
        }
        // Not even a payload: an empty JSON string, sealed and opened.
        let empty = try keyring.seal("", space: space, collection: node, rkey: "r")
        let text = try keyring.open(empty, as: String.self, space: space, collection: node, rkey: "r")
        #expect(text.isEmpty)
    }

    /// A random 96-bit nonce per seal: in 20,000 seals of the same value, none repeats.
    @Test func noncesDontRepeat() throws {
        var nonces = Set<Data>()
        for _ in 0..<20_000 {
            let sealed = try keyring.seal(Payload(name: "same"), space: space, collection: node, rkey: "r")
            nonces.insert(sealed.sealed.data.prefix(12))
        }
        #expect(nonces.count == 20_000)
    }

    /// What a repeated nonce would give away: with one key and one nonce, the XOR of two
    /// ciphertexts is the XOR of the plaintexts. Sealing never does that.
    @Test func aRepeatedNonceWouldLeakTheXOROfThePlaintextsAndSealingNeverRepeatsOne() throws {
        let (a, b) = (Payload(name: "attack at dawn"), Payload(name: "attack at dusk"))
        let (plainA, plainB) = (try Sealing.encoder.encode(a), try Sealing.encoder.encode(b))
        #expect(plainA.count == plainB.count)
        func body(_ sealed: SealedValue) -> Data { sealed.sealed.data.dropFirst(12).dropLast(16) }

        // The hazard, made on purpose with the known-answer API.
        let nonce = AES.GCM.Nonce()
        let key = keyring.current
        let reusedA = try key.seal(a, space: space, collection: node, rkey: "r", nonce: nonce)
        let reusedB = try key.seal(b, space: space, collection: node, rkey: "r", nonce: nonce)
        #expect(xor(body(reusedA), body(reusedB)) == xor(plainA, plainB))

        // The real API: no such relation.
        let sealedA = try keyring.seal(a, space: space, collection: node, rkey: "r")
        let sealedB = try keyring.seal(b, space: space, collection: node, rkey: "r")
        #expect(xor(body(sealedA), body(sealedB)) != xor(plainA, plainB))
    }

    @Test func opensFromASliceThatDoesntStartAtZero() throws {
        let sealed = try keyring.seal(Payload(name: "a.txt"), space: space, collection: node, rkey: "r")
        let padded = Data(repeating: 0xAA, count: 7) + sealed.sealed.data
        var sliced = sealed
        sliced.sealed = Bytes(padded.dropFirst(7))
        #expect(sliced.sealed.data.startIndex == 7)
        let opened = try open(sliced)
        #expect(opened == Payload(name: "a.txt"))
    }

    /// The associated data ends each part with a zero byte, so empty parts can't be shifted
    /// between fields either.
    @Test func emptyCollectionsAndKeysDontShareAssociatedData() throws {
        let pairs = [("", "x"), ("x", ""), ("", "")]
        let data = pairs.map { Sealing.associatedData(space: space, collection: $0.0, rkey: $0.1) }
        #expect(Set(data).count == pairs.count)
        let sealed = try keyring.seal(Payload(name: "a"), space: space, collection: "", rkey: "x")
        #expect(throws: DriveCryptoError.authenticationFailed) {
            try keyring.open(sealed, as: Payload.self, space: space, collection: "x", rkey: "")
        }
        #expect(throws: DriveCryptoError.authenticationFailed) {
            try keyring.open(sealed, as: Payload.self, space: "", collection: "", rkey: "x")
        }
    }

    @Test func malformedSealedValuesDontDecode() throws {
        let id = keyring.current.id.rawValue
        let malformed = [
            #"{"sealed":{"$bytes":"AAAA"}}"#,  // no key ID
            #"{"keyID":"\#(id)"}"#,  // nothing sealed
            #"{"keyID":"\#(id)","sealed":"AAAA"}"#,  // not $bytes
            #"{"keyID":"\#(id)","sealed":{"$bytes":"not base64!"}}"#,
            #"{"keyID":"\#(id)","sealed":{"$bytes":"A"}}"#,  // a length base64 can't have
            #"{"keyID":7,"sealed":{"$bytes":"AAAA"}}"#,
        ]
        for json in malformed {
            #expect(throws: DecodingError.self, "\(json)") {
                try JSONDecoder().decode(SealedValue.self, from: Data(json.utf8))
            }
        }
    }
}

@Suite struct ChunkEdgeCaseTests {
    let key = DriveKey()

    /// The fixed nonce is safe only because no two different chunks share a key. If they did,
    /// the XOR of their ciphertexts would be the XOR of their contents.
    @Test func theFixedNonceNeverMeetsTheSameKeyTwice() {
        let a = Data("the first chunk, 32 bytes long!!".utf8)
        let b = Data("the other chunk, 32 bytes long!!".utf8)
        let (chunkA, chunkB) = (key.encryptChunk(a), key.encryptChunk(b))
        #expect(chunkA.id != chunkB.id)
        #expect(xor(chunkA.ciphertext.prefix(a.count), chunkB.ciphertext.prefix(b.count)) != xor(a, b))
        // The same contents do encrypt the same way: that's the point of convergence.
        #expect(key.encryptChunk(a) == chunkA)
    }

    /// The PDS can hash a file it already has; that hash doesn't decrypt the chunk, so it can't
    /// confirm the guess.
    @Test func anUnkeyedHashOfTheContentsDoesntDecrypt() throws {
        let contents = Data("a file the server already knows".utf8)
        let chunk = key.encryptChunk(contents)
        let guesses = [
            Data(SHA256.hash(data: contents)),
            Data(HMAC<SHA256>.authenticationCode(for: contents, using: SymmetricKey(data: Data(count: 32)))),
        ]
        for guess in guesses {
            let id = try ChunkID(rawValue: guess)
            #expect(id != chunk.id)
            #expect(throws: DriveCryptoError.authenticationFailed) { try id.decrypt(chunk.ciphertext) }
        }
    }

    @Test func everyTruncationAndExtensionIsRefused() {
        let chunk = key.encryptChunk(Data(repeating: 7, count: 40))
        for bytes in truncationsAndExtensions(of: chunk.ciphertext) {
            #expect(throws: DriveCryptoError.authenticationFailed) { try chunk.id.decrypt(bytes) }
        }
    }

    @Test func decryptsFromASliceThatDoesntStartAtZero() throws {
        let plaintext = Data("contents".utf8)
        let chunk = key.encryptChunk(plaintext)
        let slice = (Data(repeating: 1, count: 13) + chunk.ciphertext + Data(repeating: 2, count: 5))
            .dropFirst(13).dropLast(5)
        #expect(slice.startIndex == 13)
        let decrypted = try chunk.id.decrypt(slice)
        #expect(decrypted == plaintext)
    }

    /// Around the AES block size and the tag's length.
    @Test func sizesAroundTheBlockAndTagLengths() throws {
        for size in [1, 15, 16, 17, 31, 32, 33] {
            let plaintext = Data((0..<size).map { UInt8($0) })
            let chunk = key.encryptChunk(plaintext)
            #expect(chunk.ciphertext.count == size + 16)
            let decrypted = try chunk.id.decrypt(chunk.ciphertext)
            #expect(decrypted == plaintext)
        }
    }

    /// One byte over the largest chunk the chunker cuts, and the encryption doesn't care.
    @Test func theLargestChunkAndMore() throws {
        let plaintext = Data(repeating: 0x5A, count: Chunker.Configuration.standard.maxSize + 1)
        let chunk = key.encryptChunk(plaintext)
        let decrypted = try chunk.id.decrypt(chunk.ciphertext)
        #expect(decrypted == plaintext)
    }
}

@Suite struct KeyringEdgeCaseTests {
    @Test func rawRepresentationsOfTheWrongLengthAreRefused() {
        for count in [0, 1, 31, 33, 63, 65] {
            #expect(isInvalidKey { _ = try Keyring(rawRepresentation: Data(count: count)) }, "\(count) bytes")
        }
        #expect(isInvalidKey { _ = try DriveKey(rawRepresentation: Data(count: 31)) })
    }

    /// The order is what says which key is current, and it survives being wrapped.
    @Test func theOrderSurvivesTheRawRepresentation() throws {
        var keyring = Keyring(DriveKey())
        for _ in 0..<5 { keyring.rotate() }
        let restored = try Keyring(rawRepresentation: keyring.rawRepresentation)
        #expect(restored == keyring && restored.current == keyring.current)
        let reversed = try Keyring(keyring.keys.reversed())
        #expect(reversed.current == keyring.keys[0])
    }

    @Test func rotatingNeverRepeatsAKey() {
        var keyring = Keyring(DriveKey())
        for _ in 0..<200 { keyring.rotate() }
        #expect(Set(keyring.keys.map(\.id)).count == 201)
        #expect(Set(keyring.keys.map(\.fingerprint)).count == 201)
    }

    /// Nothing public is the key, or a subkey: the ID, the fingerprint and each purpose's subkey
    /// are all different bytes.
    @Test func derivedValuesDontRevealTheKey() {
        let key = DriveKey()
        let raw = key.rawRepresentation
        let derived = DriveKey.Purpose.allCases.map { key.subkey($0).withUnsafeBytes { Data($0) } }
        #expect(!derived.contains(raw))
        let hexKey = raw.hexString
        #expect(!hexKey.hasPrefix(key.id.rawValue) && key.fingerprint != hexKey)
        #expect(key.fingerprint != key.subkey(.recordSealing).withUnsafeBytes { Data($0) }.hexString)
    }

    /// Wrapped by whoever holds the recovery key, so authentic, but not a keyring: an invalid key,
    /// not tampering.
    @Test func anAuthenticRecoveryWrapOfTheWrongLengthIsAnInvalidKey() throws {
        let recoveryKey = RecoveryKey()
        for count in [0, 33] {
            let box = try AES.GCM.seal(
                Data(count: count), using: recoveryKey.wrappingKey, authenticating: KeyWrapping.info(space: space))
            let wrapped = RecoveryWrappedKeyring(sealed: Bytes(box.combined!))
            #expect(isInvalidKey { _ = try Keyring(unwrapping: wrapped, with: recoveryKey, space: space) })
        }
    }

    @Test func everyTruncationOfARecoveryWrapIsRefused() throws {
        let recoveryKey = RecoveryKey()
        let wrapped = try Keyring(DriveKey()).wrapped(for: recoveryKey, space: space)
        for bytes in truncationsAndExtensions(of: wrapped.sealed.data) {
            #expect(throws: DriveCryptoError.authenticationFailed) {
                try Keyring(unwrapping: RecoveryWrappedKeyring(sealed: Bytes(bytes)), with: recoveryKey, space: space)
            }
        }
    }

    @Test func wrappingTwiceNeverRepeatsANonceOrAnEphemeralKey() throws {
        let keyring = Keyring(DriveKey())
        let recoveryKey = RecoveryKey()
        let device = Curve25519.KeyAgreement.PrivateKey()
        var nonces = Set<Data>()
        var ephemeral = Set<Data>()
        for _ in 0..<500 {
            nonces.insert(try keyring.wrapped(for: recoveryKey, space: space).sealed.data.prefix(12))
            ephemeral.insert(
                try keyring.wrapped(for: device.publicKey, from: device, space: space).encapsulatedKey.data)
        }
        #expect(nonces.count == 500 && ephemeral.count == 500)
    }
}

@Suite struct DeviceWrapEdgeCaseTests {
    let device = Curve25519.KeyAgreement.PrivateKey()
    let approver = Curve25519.KeyAgreement.PrivateKey()
    let keyring = Keyring(DriveKey())

    func unwrap(_ wrapped: WrappedKeyring) throws -> Keyring {
        try Keyring(unwrapping: wrapped, with: device, space: space)
    }

    @Test func truncatedOrMisshapenPartsAreRefused() throws {
        let wrapped = try keyring.wrapped(for: device.publicKey, from: approver, space: space)
        for bytes in truncationsAndExtensions(of: wrapped.ciphertext.data) {
            var cut = wrapped
            cut.ciphertext = Bytes(bytes)
            #expect(throws: DriveCryptoError.authenticationFailed) { try unwrap(cut) }
        }
        for bytes in [Data(), Data(count: 31), wrapped.encapsulatedKey.data + Data([0])] {
            var cut = wrapped
            cut.encapsulatedKey = Bytes(bytes)
            #expect(throws: DriveCryptoError.authenticationFailed) { try unwrap(cut) }
        }
        for bytes in [Data(), Data(count: 31), wrapped.sender.data + Data([0])] {
            var cut = wrapped
            cut.sender = Bytes(bytes)
            #expect(throws: DriveCryptoError.authenticationFailed) { try unwrap(cut) }
        }
    }

    /// Wrapped by a device (so authentic), but not a keyring.
    @Test func anAuthenticWrapOfTheWrongLengthIsAnInvalidKey() throws {
        for count in [0, 33] {
            var sender = try HPKE.Sender(
                recipientKey: device.publicKey, ciphersuite: KeyWrapping.ciphersuite,
                info: KeyWrapping.info(space: space), authenticatedBy: approver)
            let ciphertext = try sender.seal(Data(count: count))
            let wrapped = WrappedKeyring(
                sender: Bytes(approver.publicKey.rawRepresentation), encapsulatedKey: Bytes(sender.encapsulatedKey),
                ciphertext: Bytes(ciphertext))
            #expect(isInvalidKey { _ = try unwrap(wrapped) })
        }
    }

    /// HPKE's auth mode, written out (RFC 9180, 5.1 and 4.1), from Diffie-Hellman outputs the
    /// caller chooses. Checked against swift-crypto's own below, so the forgery after it is the
    /// real thing.
    static func authModeSeal(
        _ plaintext: Data, dh: Data, enc: Data, recipient: Data, sender: Data, info: Data
    ) throws -> Data {
        func uint16(_ value: Int) -> Data { Data([UInt8(value >> 8), UInt8(value & 0xFF)]) }
        let kemID = Data("KEM".utf8) + uint16(0x0020)
        let suiteID = Data("HPKE".utf8) + uint16(0x0020) + uint16(0x0001) + uint16(0x0002)
        func extract(_ id: Data, salt: Data, _ label: String, _ ikm: Data) -> Data {
            Data(
                HKDF<SHA256>.extract(
                    inputKeyMaterial: SymmetricKey(data: Data("HPKE-v1".utf8) + id + Data(label.utf8) + ikm),
                    salt: salt))
        }
        func expand(_ id: Data, _ prk: Data, _ label: String, _ info: Data, _ length: Int) -> Data {
            HKDF<SHA256>.expand(
                pseudoRandomKey: SymmetricKey(data: prk),
                info: uint16(length) + Data("HPKE-v1".utf8) + id + Data(label.utf8) + info, outputByteCount: length
            ).withUnsafeBytes { Data($0) }
        }
        let eaePRK = extract(kemID, salt: Data(), "eae_prk", dh)
        let sharedSecret = expand(kemID, eaePRK, "shared_secret", enc + recipient + sender, 32)
        let context =
            Data([0x02])  // mode_auth
            + extract(suiteID, salt: Data(), "psk_id_hash", Data()) + extract(suiteID, salt: Data(), "info_hash", info)
        let secret = extract(suiteID, salt: sharedSecret, "secret", Data())
        let key = expand(suiteID, secret, "key", context, 32)
        let nonce = expand(suiteID, secret, "base_nonce", context, 12)
        let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: nonce))
        return box.ciphertext + box.tag
    }

    @Test func theHandWrittenAuthModeMatchesSwiftCrypto() throws {
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let dh = try [
            ephemeral.sharedSecretFromKeyAgreement(with: device.publicKey),
            approver.sharedSecretFromKeyAgreement(with: device.publicKey),
        ].reduce(into: Data()) { data, secret in secret.withUnsafeBytes { data.append(contentsOf: $0) } }
        let ciphertext = try Self.authModeSeal(
            keyring.rawRepresentation, dh: dh, enc: ephemeral.publicKey.rawRepresentation,
            recipient: device.publicKey.rawRepresentation, sender: approver.publicKey.rawRepresentation,
            info: KeyWrapping.info(space: space))
        let wrapped = WrappedKeyring(
            sender: Bytes(approver.publicKey.rawRepresentation),
            encapsulatedKey: Bytes(ephemeral.publicKey.rawRepresentation), ciphertext: Bytes(ciphertext))
        let unwrapped = try unwrap(wrapped)
        #expect(unwrapped == keyring)
    }

    /// X25519 with a low-order point gives all zeros, whatever the private key. A PDS that put
    /// such points in a device record as both the sender and the ephemeral key would know every
    /// secret in the wrap, and could hand a device a keyring of its own. It must be refused.
    /// (Devices also only trust senders they've compared pairing codes with; this is the layer
    /// underneath.)
    @Test func lowOrderPointsAreRefused() throws {
        let lowOrder: [Data] = [
            Data(count: 32),  // 0
            Data([1] + [UInt8](repeating: 0, count: 31)),  // 1
            Data(  // a point of order 8
                [
                    0xe0, 0xeb, 0x7a, 0x7c, 0x3b, 0x41, 0xb8, 0xae, 0x16, 0x56, 0xe3, 0xfa, 0xf1, 0x9f, 0xc4, 0x6a,
                    0xda, 0x09, 0x8d, 0xeb, 0x9c, 0x32, 0xb1, 0xfd, 0x86, 0x62, 0x05, 0x16, 0x5f, 0x49, 0xb8, 0x00,
                ]),
            Data(  // the other one
                [
                    0x5f, 0x9c, 0x95, 0xbc, 0xa3, 0x50, 0x8c, 0x24, 0xb1, 0xd0, 0xb1, 0x55, 0x9c, 0x83, 0xef, 0x5b,
                    0x04, 0x44, 0x5c, 0xc4, 0x58, 0x1c, 0x8e, 0x86, 0xd8, 0x22, 0x4e, 0xdd, 0xd0, 0x9f, 0x11, 0x57,
                ]),
            // Encodings that aren't reduced mod p = 2^255 - 19: p - 1, p and p + 1.
            Data([0xec] + [UInt8](repeating: 0xff, count: 30) + [0x7f]),
            Data([0xed] + [UInt8](repeating: 0xff, count: 30) + [0x7f]),
            Data([0xee] + [UInt8](repeating: 0xff, count: 30) + [0x7f]),
        ]
        let forgedKeyring = Keyring(DriveKey())
        for point in lowOrder {
            let ciphertext = try Self.authModeSeal(
                forgedKeyring.rawRepresentation, dh: Data(count: 64), enc: point,
                recipient: device.publicKey.rawRepresentation, sender: point, info: KeyWrapping.info(space: space))
            let forged = WrappedKeyring(
                sender: Bytes(point), encapsulatedKey: Bytes(point), ciphertext: Bytes(ciphertext))
            #expect(throws: DriveCryptoError.authenticationFailed) { try unwrap(forged) }
            // Nor is a keyring wrapped for such a "device": anyone could unwrap it.
            let fake = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: point)
            #expect(isInvalidKey { _ = try keyring.wrapped(for: fake, from: approver, space: space) })
        }
    }
}

@Suite struct RecoveryKeyEdgeCaseTests {
    /// Keys whose text is all one character, or nearly: nothing special about them.
    @Test func extremeKeysRoundTrip() throws {
        for byte: UInt8 in [0x00, 0xFF] {
            let key = try RecoveryKey(rawRepresentation: Data(repeating: byte, count: 32))
            #expect(try RecoveryKey(parsing: key.formatted) == key)
            let keyring = Keyring(DriveKey())
            let wrapped = try keyring.wrapped(for: key, space: space)
            #expect(try Keyring(unwrapping: wrapped, with: key, space: space) == keyring)
        }
    }

    /// Two recovery keys never wrap with the same key, even ones a bit apart.
    @Test func neighbouringKeysDontOpenEachOthersWraps() throws {
        var raw = Data(repeating: 0x42, count: 32)
        let key = try RecoveryKey(rawRepresentation: raw)
        raw[31] ^= 1
        let neighbour = try RecoveryKey(rawRepresentation: raw)
        let wrapped = try Keyring(DriveKey()).wrapped(for: key, space: space)
        #expect(throws: DriveCryptoError.authenticationFailed) {
            try Keyring(unwrapping: wrapped, with: neighbour, space: space)
        }
    }

    @Test func parsingNeverCrashesOnOddInput() {
        let text = RecoveryKey().formatted
        let odd = [
            String(repeating: "0", count: 56), String(repeating: "Z", count: 56), String(repeating: "-", count: 200),
            text + text, text.replacingOccurrences(of: "-", with: "\u{200B}"), "🔑" + text,
            String(repeating: "A", count: 10_000),
        ]
        for input in odd {
            #expect(throws: DriveCryptoError.self, "\(input.prefix(20))") { try RecoveryKey(parsing: input) }
        }
    }
}
