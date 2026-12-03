import Crypto
import Foundation

// Verification codes for sharing keys (#30). A sharing key is only as trustworthy as the PDS that
// publishes it: a malicious one could put in a key of its own, and receive the keyrings wrapped
// for it. Two people compare a code made from both their keys, over a channel they trust (in
// person, a call); each marks the other as verified, and the key is remembered in their home
// drive (sealed on an encrypted drive), for every one of their devices.

/// A person's sharing key, as verified: `app.atdrive.contact`, rkey = their DID, in the
/// home drive.
public struct VerifiedKey: Codable, Sendable, Equatable {
    public var publicKey: Bytes
    public var verifiedAt: String

    public init(publicKey: Data, verifiedAt: Date = Date()) {
        self.publicKey = Bytes(publicKey)
        self.verifiedAt = Timestamp.format(verifiedAt)
    }
}

extension JoinedDrive {
    /// The code to compare with `did`: 40 digits from both accounts' DIDs and sharing keys, the
    /// same on both sides (`PairingCode.verification`). Throws `noSharingKey` if they have none.
    public func verificationCode(with did: String) async throws -> (code: String, theirs: SharingKeyRecord) {
        let mine = try await ensureSharingKey()
        guard let resolver = access?.resolver,
            let theirs = try await SharingKeyRecord.fetch(did, resolver: resolver, transport: home.client.transport),
            let key = theirs.key
        else { throw SharingError.noSharingKey(did) }
        return (PairingCode.verification(owner, mine.publicKey, and: did, key), theirs)
    }

    /// Remembers `key` as `did`'s verified sharing key: in the home drive, for every device, and
    /// on this one.
    public func markVerified(_ did: String, key: SharingKeyRecord) async throws {
        let value = try home.stored(VerifiedKey(publicKey: key.publicKey.data), collection: Lexicon.contact, rkey: did)
        let exists = try await storedVerifiedKeys()[did] != nil
        try await home.apply([
            exists
                ? .update(collection: Lexicon.contact, rkey: did, value: value)
                : .create(collection: Lexicon.contact, rkey: did, value: value)
        ])
        var remembered = home.identity?.verifiedKeys[home.space] ?? [:]
        remembered[did] = key.publicKey
        home.rememberVerifiedKeys(remembered)
    }

    /// The sharing keys this account verified, by DID: those in the home drive, and those this
    /// device has seen there before. The PDS can't forge a record of one on an encrypted drive,
    /// but it can withhold one; this device then goes by what it saw, so a verified person
    /// doesn't quietly become unverified (and a key swapped for theirs isn't taken unwarned). A
    /// record wins over what this device saw: it's how a newer verification reaches it.
    public func verifiedKeys() async throws -> [String: Data] {
        var keys = (home.identity?.verifiedKeys[home.space] ?? [:]).mapValues(\.data)
        keys.merge(try await storedVerifiedKeys()) { _, stored in stored }
        home.rememberVerifiedKeys(keys.mapValues(Bytes.init))
        return keys
    }

    /// The verified keys as the home drive's records hold them.
    private func storedVerifiedKeys() async throws -> [String: Data] {
        var keys: [String: Data] = [:]
        var cursor: String?
        repeat {
            let page = try await home.client.listRawSpaceRecords(
                space: home.space, repo: owner, collection: Lexicon.contact, cursor: cursor)
            for record in page.records {
                if let verified = home.read(
                    record.value, as: VerifiedKey.self, collection: Lexicon.contact, rkey: record.rkey)
                {
                    keys[record.rkey] = verified.publicKey.data
                }
            }
            cursor = page.records.isEmpty ? nil : page.cursor
        } while cursor != nil
        return keys
    }

    /// Whether `did`'s published sharing key is the one this account verified.
    public func isVerified(_ did: String, key: SharingKeyRecord?) async throws -> Bool {
        guard let key else { return false }
        return try await verifiedKeys()[did] == key.publicKey.data
    }

    /// Gives this account a new sharing key, published at once: after removing a device (which
    /// may have had the old one). Owners of shares this account is in see a changed key, and wrap
    /// their keyrings for the new one once they've checked it.
    @discardableResult
    public func rotateSharingKey() async throws -> SharingKeyPair {
        _ = try await home.updateSettings { $0.sharingKey = nil }
        return try await ensureSharingKey()
    }
}
