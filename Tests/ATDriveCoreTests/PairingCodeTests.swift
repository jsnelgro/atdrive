import Crypto
import Foundation
import Testing

@testable import ATDriveCore

/// Pairing and verification codes: their shape, what goes into each, and why they're shaped that
/// way (see `PairingCode`).
@Suite struct PairingCodeTests {
    let space = FakePDS.space

    /// Deterministic key pairs, so the searches below always take the same path.
    static func key(_ seed: String, _ index: Int) -> Curve25519.KeyAgreement.PrivateKey {
        try! Curve25519.KeyAgreement.PrivateKey(
            rawRepresentation: Data(SHA256.hash(data: Data("\(seed) \(index)".utf8))))
    }

    /// Pairing code v2, as it was: SHA-256 of a label and both keys, sorted, the same on both
    /// sides; here cut to its first `digits` digits, so a search finishes in a test.
    static func v2(_ a: Curve25519.KeyAgreement.PublicKey, _ b: Curve25519.KeyAgreement.PublicKey, digits: Int)
        -> String
    {
        let keys = [a.rawRepresentation, b.rawRepresentation].sorted { $0.lexicographicallyPrecedes($1) }
        let digest = SHA256.hash(data: Data("atdrive pairing code v2".utf8) + keys[0] + keys[1])
        let number = digest.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } % 10_000_000_000_000_000
        let text = String(number)
        return String((String(repeating: "0", count: 16 - text.count) + text).prefix(digits))
    }

    static func digits(_ code: String, _ count: Int) -> String { String(code.filter(\.isNumber).prefix(count)) }

    @Test func shapes() {
        let device = Self.key("device", 0).publicKey
        let approver = Self.key("approver", 0).publicKey
        #expect(PairingCode.request(for: device, space: space).wholeMatch(of: /\d{5}( \d{5}){3}/) != nil)
        #expect(
            PairingCode.approval(from: approver, for: device, space: space).wholeMatch(of: /\d{5}( \d{5}){3}/) != nil)
        #expect(
            PairingCode.verification("did:plc:a", device, and: "did:plc:b", approver)
                .wholeMatch(of: /\d{5}( \d{5}){7}/) != nil)
    }

    /// Each code changes with everything that goes into it, and with nothing else.
    @Test func whatGoesIntoEachCode() throws {
        let device = Self.key("device", 0).publicKey
        let approver = Self.key("approver", 0).publicKey
        let other = Self.key("other", 0).publicKey
        let otherSpace = XRPCClient.spaceURI(authority: "did:plc:other", type: Lexicon.driveSpace, key: "default")

        let request = PairingCode.request(for: device, space: space)
        let sameKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: device.rawRepresentation)
        #expect(PairingCode.request(for: sameKey, space: space) == request)
        #expect(PairingCode.request(for: other, space: space) != request)
        #expect(PairingCode.request(for: device, space: otherSpace) != request)

        let approval = PairingCode.approval(from: approver, for: device, space: space)
        #expect(approval != request)
        #expect(PairingCode.approval(from: other, for: device, space: space) != approval)
        #expect(PairingCode.approval(from: approver, for: other, space: space) != approval)
        #expect(PairingCode.approval(from: approver, for: device, space: otherSpace) != approval)
        // Roles aren't interchangeable: the approver's key goes first.
        #expect(PairingCode.approval(from: device, for: approver, space: space) != approval)

        let verification = PairingCode.verification("did:plc:a", device, and: "did:plc:b", approver)
        #expect(PairingCode.verification("did:plc:b", approver, and: "did:plc:a", device) == verification)
        #expect(PairingCode.verification("did:plc:a", other, and: "did:plc:b", approver) != verification)
        #expect(PairingCode.verification("did:plc:a", device, and: "did:plc:b", other) != verification)
        // Whose key is whose counts: swapping the keys between the DIDs changes it.
        #expect(PairingCode.verification("did:plc:a", approver, and: "did:plc:b", device) != verification)
        #expect(PairingCode.verification("did:plc:a", device, and: "did:plc:c", approver) != verification)
    }

    /// The digits are spread evenly: over many keys, each digit of each position turns up about
    /// as often as the others (a code biased towards some digits would be easier to match).
    @Test func digitsAreEven() {
        var counts = Array(repeating: Array(repeating: 0, count: 10), count: 20)
        let samples = 2000
        for index in 0..<samples {
            let code = PairingCode.request(for: Self.key("spread", index).publicKey, space: space)
            for (position, character) in code.filter(\.isNumber).enumerated() {
                counts[position][Int(String(character))!] += 1
            }
        }
        // 200 expected per digit; a fair digit lands within ±70 of that all but ~1 in 10^6 times.
        for position in counts { #expect(position.allSatisfy { (130...270).contains($0) }) }
    }

    /// Why v2 was replaced: when the PDS swaps both keys, it needs `v2(A, M2) == v2(M1, N)` with
    /// `M1` and `M2` its own, which is a collision: about `sqrt(10^digits)` keys on each side.
    /// Here with codes cut to 6 digits, 2,000 keys a side find several (16 digits take about
    /// 10^8 a side: seconds on a server). The same keys don't get anywhere against v3's request
    /// code, which they'd have to hit exactly: one chance in 10^6 each.
    @Test func theOldCodeFellToABirthdayAttack() {
        let digits = 6
        let approver = Self.key("approver", 0).publicKey
        let newDevice = Self.key("new device", 0).publicKey
        let tries = 2000

        // What the laptop would show for each M2, and the phone for each M1.
        var shownByApprover: [String: Int] = [:]
        for index in 0..<tries {
            shownByApprover[Self.v2(approver, Self.key("m2", index).publicKey, digits: digits)] = index
        }
        var collisions = 0
        for index in 0..<tries
        where shownByApprover[Self.v2(Self.key("m1", index).publicKey, newDevice, digits: digits)] != nil {
            collisions += 1
        }
        #expect(collisions >= 1)

        // v3: what the new device shows depends on its key alone, so the PDS's keys have to hit it.
        let target = Self.digits(PairingCode.request(for: newDevice, space: space), digits)
        let hits = (0..<(2 * tries)).filter {
            Self.digits(PairingCode.request(for: Self.key("m2", $0).publicKey, space: space), digits) == target
        }
        #expect(hits.isEmpty)
    }
}
