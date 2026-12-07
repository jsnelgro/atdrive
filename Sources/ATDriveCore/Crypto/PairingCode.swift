import Crypto
import Foundation

/// Short codes a person compares by eye or reads aloud, so the PDS can't swap in a public key of
/// its own: for approving a device (`request`, `approval`), and for verifying another person's
/// sharing key (`verification`).
///
/// **Why not one code over both keys.** Both devices get each other's public key from the PDS.
/// If each showed a code over its own key and the other's (as pairing code v2 did), a PDS could
/// swap both: the approving device sees a key `M2` instead of the new device's, and the new
/// device sees `M1` instead of the approver's. It then needs only `code(A, M2) == code(M1, N)`,
/// with `M1` and `M2` both its own choice: a collision, which takes about the square root of the
/// codes there are (2^27 tries for 16 digits: seconds). The approving device would wrap the
/// drive's keys for `M2`.
///
/// So each code a person compares has a side that the PDS can't choose:
/// - **The request code** is over the new device's key alone (and the drive's space). The new
///   device shows it while it waits; the approving device shows it for the key it's about to
///   wrap for. The PDS would need a key of its own with the same code as a key it didn't
///   choose: a second preimage, `10^digits` tries, while the user waits.
/// - **The approval code** is over the approving device's key and the new device's. The
///   approving device shows it once it has approved; the new device shows it for the key that
///   wrapped the keyring it got. The new device's key is fresh and its own, so again a second
///   preimage.
///
/// A verification code is between two long-lived keys that both come from PDSes, so there is no
/// side the PDS can't choose: it's long enough (40 digits) that a collision is out of reach.
public enum PairingCode {
    static let requestLabel = "atdrive pairing request v3"
    static let approvalLabel = "atdrive pairing approval v3"
    static let verificationLabel = "atdrive sharing key verification v2"

    /// Digits in a request or approval code: 66 bits.
    static let pairingDigits = 20
    /// Digits in a verification code: 132 bits, so a collision takes about 2^66 tries.
    static let verificationDigits = 40

    /// What a device waiting for approval shows, and what the device approving it shows for the
    /// key it's about to wrap the drive's keys for. Over the new device's key and the drive's
    /// space only: nothing the PDS serves the new device goes into it.
    public static func request(for newDevice: Curve25519.KeyAgreement.PublicKey, space: String) -> String {
        code(requestLabel, [Data(space.utf8)], keys: [newDevice.rawRepresentation], digits: pairingDigits)
    }

    /// What the approving device shows once it has approved, and what the new device shows for
    /// the device that wrapped the keyring it got: over both keys, in that order.
    public static func approval(
        from approver: Curve25519.KeyAgreement.PublicKey, for newDevice: Curve25519.KeyAgreement.PublicKey,
        space: String
    ) -> String {
        code(
            approvalLabel, [Data(space.utf8)], keys: [approver.rawRepresentation, newDevice.rawRepresentation],
            digits: pairingDigits)
    }

    /// The code two people compare to verify each other's sharing keys: the same on both sides,
    /// from each account's DID and key, sorted by DID.
    public static func verification(
        _ did: String, _ key: Curve25519.KeyAgreement.PublicKey, and otherDID: String,
        _ otherKey: Curve25519.KeyAgreement.PublicKey
    ) -> String {
        let pairs = [(did, key.rawRepresentation), (otherDID, otherKey.rawRepresentation)].sorted {
            ($0.0, $0.1.hexString) < ($1.0, $1.1.hexString)
        }
        return code(
            verificationLabel, pairs.map { Data($0.0.utf8) }, keys: pairs.map(\.1), digits: verificationDigits)
    }

    /// SHA-256 of the label, each string, and each key, read as digits: every 8 bytes, as a number
    /// modulo 10^10, give 10 digits, shown in groups of 5. Strings end with a zero byte (none can
    /// hold one); keys are 32 bytes.
    static func code(_ label: String, _ strings: [Data], keys: [Data], digits: Int) -> String {
        precondition(digits % 10 == 0 && digits / 10 <= 4)
        var input = Data(label.utf8)
        input.append(0)
        for string in strings {
            input.append(string)
            input.append(0)
        }
        for key in keys { input.append(key) }
        let digest = Array(SHA256.hash(data: input))
        var text = ""
        for block in 0..<(digits / 10) {
            let number =
                digest[(block * 8)..<(block * 8 + 8)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } % 10_000_000_000
            let decimal = String(number)
            text += String(repeating: "0", count: 10 - decimal.count) + decimal
        }
        let characters = Array(text)
        return stride(from: 0, to: characters.count, by: 5).map { String(characters[$0..<$0 + 5]) }
            .joined(separator: " ")
    }
}
