import Crypto
import Foundation

/// Whether a drive is encrypted. It's a property of the drive, read from how its settings
/// record is stored (`Drive.open`), and it can change (`Drive.enableEncryption`,
/// `Drive.disableEncryption`).
public enum DriveMode: String, Sendable, Equatable, Codable {
    /// Records and file contents are stored as they are: whoever runs the PDS can read them. No
    /// keys, no devices to approve, nothing to lose. The default.
    case plain
    /// Records are sealed and file contents encrypted with keys only the drive's devices hold.
    case encrypted
}

/// Only resolved settings can grant write access. Revalidate this value before
/// sending work prepared across a suspension.
struct WritableDrive: Sendable, Equatable {
    enum Format: Sendable, Equatable {
        case plain
        case encrypted(Keyring)
    }

    let format: Format

    // A capability belongs to one drive and one completed settings read. A later
    // read of the very same format must not reauthorize already abandoned work.
    private let generation: UUID

    fileprivate init(_ format: Format, generation: UUID) {
        self.format = format
        self.generation = generation
    }

    var keyring: Keyring? {
        if case .encrypted(let ring) = format { return ring }
        return nil
    }
}

/// Reading can continue with the last trusted keys during a refresh. Neither
/// a retained read key nor a remembered mode grants write access.
struct DriveKeys: Sendable {
    private struct Encryption: Sendable {
        let keyring: Keyring
        let converting: Bool
        let rotating: Bool
        let retired: Keyring?
        let former: Set<KeyID>

        init(_ keyring: Keyring, settings: DriveSettings) {
            self.keyring = keyring
            converting = settings.converting
            rotating = settings.rotating
            retired = settings.converting || settings.rotating ? settings.retiredKeyring : nil
            former = Set(settings.formerKeys.map(\.id))
        }
    }

    private enum Reading: Sendable {
        case unknown
        case plain(retired: Keyring?)
        case encrypted(Encryption?)
    }

    private enum Access: Sendable {
        case unopened
        case locked
        case refreshing(Reading)
        case rejected(Reading, DriveAccessError)
        case plain(retired: Keyring?)
        case encrypted(Encryption)
        // An unverified downgrade must never switch an unlocked device to plaintext.
        case refusingDowngrade(Encryption)

        var reading: Reading {
            switch self {
            case .unopened: return .unknown
            case .locked: return .encrypted(nil)
            case .refreshing(let prior), .rejected(let prior, _): return prior
            case .plain(let retired): return .plain(retired: retired)
            case .encrypted(let keys), .refusingDowngrade(let keys): return .encrypted(keys)
            }
        }
    }

    private var access: Access
    private var generation = UUID()
    var identity: DeviceIdentity?
    private(set) var deviceRecord: String?
    private(set) var settingsRecord: String?

    /// Normalize the public initializer's compatibility arguments once.
    init(mode: DriveMode? = nil, keyring: Keyring? = nil, identity: DeviceIdentity? = nil) {
        self.identity = identity
        if let keyring {
            access = .encrypted(Encryption(keyring, settings: DriveSettings()))
        } else {
            switch mode {
            case nil: access = .unopened
            case .plain?: access = .plain(retired: nil)
            case .encrypted?: access = .locked
            }
        }
    }

    mutating func openedPlain(_ settings: DriveSettings, as identity: DeviceIdentity?, cid: String?) {
        generation = UUID()
        access = .plain(retired: settings.retiredKeyring)
        self.identity = identity
        settingsRecord = cid
        deviceRecord = nil
    }

    mutating func unlocked(
        _ ring: Keyring, settings: DriveSettings, as identity: DeviceIdentity,
        device: String?, cid: String?
    ) {
        generation = UUID()
        access = .encrypted(Encryption(ring, settings: settings))
        self.identity = identity
        settingsRecord = cid
        deviceRecord = device
    }

    var mode: DriveMode? {
        switch access.reading {
        case .unknown: return nil
        case .plain: return .plain
        case .encrypted: return .encrypted
        }
    }

    private var encryption: Encryption? {
        if case .encrypted(let keys) = access.reading { return keys }
        return nil
    }

    var keyring: Keyring? { encryption?.keyring }
    var converting: Bool { encryption?.converting ?? false }
    var rotating: Bool { encryption?.rotating ?? false }
    var former: Set<KeyID> { encryption?.former ?? [] }
    var retired: Keyring? {
        if case .plain(let retired) = access.reading { return retired }
        return encryption?.retired
    }

    var problem: DriveAccessError? {
        switch access {
        case .refreshing: return .notOpened
        case .rejected(_, let error): return error
        case .refusingDowngrade: return .encryptionRemoved
        case .unopened, .locked, .plain, .encrypted: return nil
        }
    }

    var needsRefresh: Bool {
        if case .refreshing = access { return true }
        return false
    }

    struct Refresh: Sendable {
        fileprivate let generation: UUID
    }

    @discardableResult
    mutating func beginRefresh() -> Refresh {
        generation = UUID()
        access = .refreshing(access.reading)
        return Refresh(generation: generation)
    }

    func requireCurrent(_ refresh: Refresh) throws {
        guard needsRefresh, generation == refresh.generation else { throw DriveAccessError.settingsChanged }
    }

    mutating func reject(_ error: DriveAccessError, sealed: Bool, settings: String, device: String?) {
        settingsRecord = settings
        deviceRecord = device
        if error == .encryptionRemoved, let encryption {
            access = .refusingDowngrade(encryption)
        } else {
            let previous = sealed && mode != .encrypted ? Reading.encrypted(nil) : access.reading
            access = .rejected(previous, error)
        }
    }

    func writable() throws -> WritableDrive {
        switch access {
        case .unopened, .refreshing: throw DriveAccessError.notOpened
        case .locked, .rejected: throw DriveAccessError.locked
        case .plain: return WritableDrive(.plain, generation: generation)
        case .encrypted(let keys), .refusingDowngrade(let keys):
            return WritableDrive(.encrypted(keys.keyring), generation: generation)
        }
    }

    func validate(_ prepared: WritableDrive) throws {
        guard try writable() == prepared else { throw DriveAccessError.settingsChanged }
    }

    /// Everything that decides how a stored record reads here. A snapshot read under one of
    /// these is stale under another (`Drive.update`).
    var readState: ReadState {
        ReadState(
            mode: mode, keys: keyring?.keys.map(\.id) ?? [], retired: retired?.keys.map(\.id) ?? [],
            converting: converting, rotating: rotating)
    }

    /// Whether records that aren't sealed at all are read. Always on a plain drive; on an
    /// encrypted one only while it's converting, since the PDS could have written them.
    var acceptsUnsealed: Bool { mode != .encrypted || converting }

    /// Whether records sealed with retired keys are read: on a plain drive (they were published),
    /// and on an encrypted one while it's converting or rotating. After that, a removed device
    /// could have written them, with keys it kept.
    var acceptsRetired: Bool { mode != .encrypted || converting || rotating }
}

/// How a device reads a drive's records at some moment: its mode and the keys it holds.
struct ReadState: Sendable, Equatable {
    var mode: DriveMode?
    var keys: [KeyID]
    var retired: [KeyID]
    var converting: Bool
    var rotating: Bool
}

/// A value shared between tasks, behind a lock.
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value { lock.withLock { stored } }

    @discardableResult
    func update<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        try lock.withLock { try body(&stored) }
    }
}

/// Why this device can't open the drive, or a change to its keys and devices can't be made.
public enum DriveAccessError: Error, Equatable, CustomStringConvertible {
    /// The account has no drive. Creating one shows its recovery key, so only `atdrive login`
    /// (or the Mac app's first sign-in) does.
    case noDrive
    /// This device doesn't have the drive's keys: it hasn't asked for them (`pending: false`), or
    /// it's waiting for another device to approve it.
    case notApproved(pending: Bool)
    /// This device's record holds a keyring wrapped by a device it doesn't trust (named as its
    /// record names it). It's ignored: the PDS can wrap a keyring for anyone.
    case untrustedKeyring(sender: String)
    /// This device's record holds a keyring without a key this device has seen before: one made
    /// up, or an old one played back. It's ignored.
    case keyringMissingKeys
    /// Writing needs the drive's keys, and this device hasn't unlocked the drive.
    case locked
    /// The drive hasn't been opened, so it isn't known yet whether it's encrypted.
    case notOpened
    /// The drive's settings say it isn't encrypted any more, but they don't hold the keys this
    /// device had. Its own devices publish them when they turn encryption off; the PDS can't.
    case encryptionRemoved
    /// The drive's settings are older than ones this device has read: an old copy.
    case settingsRolledBack
    /// Another device changed the drive's settings (or its keys) at the same moment, and its
    /// change came first. Nothing was written.
    case settingsChanged
    /// Turning encryption on, on a drive that's encrypted; or off, on one that isn't.
    case alreadyEncrypted
    case notEncrypted
    /// Creating a drive, when the account has one (another device made it first).
    case driveExists
    /// That recovery key doesn't open the drive's recovery record.
    case wrongRecoveryKey
    /// Removing a device that held the drive's keys means wrapping the new keyring for the
    /// recovery key, and only the recovery key itself can do that.
    case recoveryKeyNeeded
    case cannotRemoveThisDevice
    case noSuchDevice(String)
    /// One of the drive's own records (its settings, or the recovery record) can't be read.
    case damaged(String)

    public var description: String {
        switch self {
        case .noDrive:
            "this account has no drive yet: run `atdrive login` to create one"
        case .notApproved(pending: false):
            "this device doesn't have the drive's keys: run `atdrive login` to ask for them, or "
                + "`atdrive encryption unlock` to use the recovery key"
        case .notApproved(pending: true):
            "this device is waiting to be approved: run `atdrive devices approve` on a device that has the "
                + "drive's keys (or `atdrive login` here to compare codes), or `atdrive encryption unlock` to use the "
                + "recovery key"
        case .untrustedKeyring(let sender):
            "ignored the keys wrapped for this device by \(sender): it isn't a device this one trusts. "
                + "Approve this device again (`atdrive login`), or run `atdrive encryption unlock` with the recovery key"
        case .keyringMissingKeys:
            "ignored the keys wrapped for this device: they lack a key it had before (an old copy, or not "
                + "the drive's). Approve this device again (`atdrive login`), or run `atdrive encryption unlock` with the "
                + "recovery key"
        case .locked:
            "this device doesn't have the drive's keys (run `atdrive login`)"
        case .notOpened:
            "the drive hasn't been opened yet"
        case .encryptionRemoved:
            "the drive's settings say it's no longer encrypted, but they don't prove that one of your "
                + "devices turned encryption off: the server may have changed them. Nothing was written. If "
                + "you did turn it off, run `atdrive login` to accept that"
        case .settingsRolledBack:
            "the server returned an older copy of the drive's settings than this device has seen. Nothing "
                + "was written"
        case .settingsChanged:
            "another device changed the drive's settings at the same moment. Nothing was written: try again"
        case .alreadyEncrypted:
            "the drive is already encrypted"
        case .notEncrypted:
            "the drive isn't encrypted, so it has no keys, devices to approve, or recovery key "
                + "(`atdrive encryption on` turns encryption on)"
        case .driveExists:
            "this account already has a drive"
        case .wrongRecoveryKey:
            "that isn't this drive's recovery key"
        case .recoveryKeyNeeded:
            "the drive's new key must be wrapped for the recovery key: enter it, or make a new one"
        case .cannotRemoveThisDevice:
            "this is the device you're using: remove it from another device"
        case .noSuchDevice(let device):
            "no device \(device) in this drive"
        case .damaged(let what):
            "the drive's \(what) can't be read"
        }
    }
}

/// What to say before a device first uses a drive that isn't encrypted (`Drive.plainDriveCheck`).
public struct PlainDriveCheck: Sendable, Equatable {
    /// The drive has device or recovery records, which turning encryption off deletes: it may
    /// be encrypted, and the PDS hiding it.
    public var leftoverKeyRecords: Bool

    /// The question, with why it's asked.
    public var question: String {
        var text =
            "Your drive isn't encrypted: whoever runs your PDS can read it. This device can't check "
            + "that on its own, since the PDS says whether a drive is encrypted. If your drive is "
            + "encrypted, the PDS may be pretending it isn't, to read what this device writes."
        if leftoverKeyRecords {
            text +=
                " It has records left from encryption, which turning encryption off deletes: that's a "
                + "sign it may be encrypted after all."
        }
        return text
    }
}

/// A device record as stored.
public struct DeviceEntry: Sendable, Equatable, Identifiable {
    /// The device's ID: the record key.
    public var id: String
    public var cid: String
    public var record: DeviceRecord

    /// What its record calls it, for messages only (the PDS can change it); its ID once it's
    /// approved, since the record names it no more.
    var displayName: String { record.name.map { "“\($0)”" } ?? "device \(id)" }
}

/// A device in the drive, as `Drive.devices()` lists it.
public struct DeviceInfo: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    /// Its raw public key: the one a pairing code is computed from, and the keyring wrapped for.
    public var publicKey: Bytes
    /// It holds the drive's keys: its record's `member` opens with the drive's current key.
    /// Without the keys to check that, its record says so, which proves nothing.
    public var approved: Bool
    public var isThisDevice: Bool

    var key: Curve25519.KeyAgreement.PublicKey {
        get throws { try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey.data) }
    }
}

/// A keyring wrapped for this device while it waited to be approved (`Drive.arrivedKeyring`).
public struct ArrivedKeyring: Sendable, Equatable {
    /// The device that wrapped it, as the roster that keyring opens names it.
    public var sender: RosterEntry
    /// The approval code over the sender's key and this device's (`PairingCode.approval`): what
    /// the approving device shows once it has approved, if the sender is that device.
    public var code: String
    /// The CID of this device's record, holding it.
    public var cid: String
}

/// The settings record as stored, and the markers beside it (`Drive.applyChangingSettings`).
struct SettingsRecord: Sendable {
    var cid: String
    var value: JSONValue?
    /// The record keys of the markers there were, in the settings collection. `nil`: they
    /// weren't read (`Drive.settingsRecord(markers:)`), so this can't be used to change the
    /// settings.
    var markers: [String]?

    static let markerPrefix = "generation-"
    static func marker(_ generation: Int) -> String { "\(markerPrefix)\(generation)" }
}

/// The drive's key records as stored.
struct KeyRecords {
    var settings: SettingsRecord
    var devices: [String: DeviceEntry]
    var recovery: RecoveryRecord?
    /// There's a recovery record, whether or not it reads as one.
    var recoveryStored = false

    /// What a sender's device record calls it, for messages only: the PDS can change it.
    func name(of sender: Bytes) -> String {
        devices.values.first { $0.record.publicKey == sender }.map { $0.displayName } ?? "an unknown device"
    }
}

/// Whether a device takes a keyring wrapped for it.
///
/// Anyone, the PDS included, can wrap a keyring for a device's public key, and HPKE's auth mode
/// says who did. A device that took any keyring would seal new records with whatever key the PDS
/// handed it. So it takes one only:
/// - wrapped by itself (when it created the drive, unlocked it with the recovery key, or rotated
///   the keyring);
/// - for its first keyring, wrapped by the device that approved it, whose pairing code the user
///   compared (`DeviceTrust.approver`);
/// - after that, wrapped by a device in the drive's roster (`Drive.roster`). The roster is read
///   with the keyring itself, which proves nothing alone, so that keyring must also hold every
///   key this device accepted before (`DeviceTrust.knownKeys`): only a device given the keys can
///   make one.
///
/// And never one that lacks a key it accepted before, whoever wrapped it: that's an old keyring
/// played back, which would have it seal new records with a key a removed device holds. The one
/// exception is a key the drive's settings, sealed with the new keyring, name as one it had
/// (`DriveSettings.retiredKeys`, `formerKeys`): its keys were replaced (`Drive.rotateKeys`). Only
/// a device that was given the keys since can name them, so a removed one can't use this to
/// hand over a keyring of its own to a device that has seen it removed.
enum KeyTrust {
    enum Decision: Equatable {
        case accept
        case missingKnownKey
        case unknownSender
    }

    static func check(
        _ wrapped: WrappedKeyring, keyring: Keyring, device: DeviceIdentity, space: String,
        replaced: Set<String> = [], roster: (Keyring) -> [RosterEntry]?
    ) -> Decision {
        let trust = device.trust[space] ?? DeviceTrust()
        let held = Set(keyring.keys.map(\.fingerprint)).union(replaced)
        guard trust.knownKeys.allSatisfy(held.contains) else { return .missingKnownKey }
        let sender = wrapped.sender.data
        if sender == device.publicKey.rawRepresentation { return .accept }
        if trust.knownKeys.isEmpty { return trust.approver?.data == sender ? .accept : .unknownSender }
        return roster(keyring)?.contains { $0.publicKey.data == sender } == true ? .accept : .unknownSender
    }
}

extension DeviceIdentity {
    /// This device as the roster lists it.
    var rosterEntry: RosterEntry { RosterEntry(id: id, name: name, publicKey: publicKeyBytes) }
}

/// The drive's mode, keys and devices: creating a drive, opening it on a device, approving and
/// removing devices, and the recovery key. Turning encryption on and off is in
/// `Encryption.swift`. See PLAN.md, "Encryption".
extension Drive {
    // MARK: Creating

    /// Creates the drive. Plain by default: its settings, and nothing else.
    ///
    /// Encrypted: a new drive key, this device's record (the keyring wrapped by itself, and its
    /// membership), the keyring wrapped with a new recovery key, and the settings, sealed. All in
    /// one transaction, and the drive is unlocked afterwards. It returns the recovery key, to
    /// show once. With every device lost, it's the only way back in, so only places that can show
    /// it create an encrypted drive (`atdrive login`, the Mac app's first sign-in, when asked to),
    /// never a background sync.
    ///
    /// Throws `DriveAccessError.driveExists` if the account has a drive already.
    @discardableResult
    public func create(encrypted: Bool = false) async throws -> RecoveryKey? {
        try await create(encrypted: encrypted, key: DriveKey())
    }

    /// `create(encrypted:)` with the drive key given, so a test can fix it: the key seeds the
    /// chunker, and a fixed one cuts the same file the same way every run. Ignored for a plain drive.
    @discardableResult
    func create(encrypted: Bool, key: DriveKey) async throws -> RecoveryKey? {
        do {
            _ = try await client.createPersonalSpace(type: Lexicon.driveSpace, key: spaceKey)
        } catch let error as XRPCError where error.error == "SpaceAlreadyExists" {}
        let settings = DriveSettings()
        var writes: [SpaceWrite] = []
        var keys: (keyring: Keyring, recovery: RecoveryKey, me: DeviceIdentity)?
        if encrypted {
            guard let me = identity else { throw DriveAccessError.notApproved(pending: false) }
            let keyring = Keyring(key)
            let recoveryKey = RecoveryKey()
            keys = (keyring, recoveryKey, me)
            writes = try keyWrites(keyring: keyring, recoveryKey: recoveryKey, me: me, existing: nil)
        }
        writes.insert(
            .create(
                collection: Lexicon.settings, rkey: Lexicon.settingsKey,
                value: try stored(settings, with: keys?.keyring)), at: 0)
        let cids: [String?]
        do {
            cids = try await client.applySpaceWrites(space: space, repo: owner, writes: writes)
        } catch let error as XRPCError where error.error == "RecordAlreadyExists" {
            throw DriveAccessError.driveExists
        }
        if let keys {
            accept(keys.keyring, as: keys.me, settings: settings, deviceRecord: cids[2], settingsRecord: cids[0])
        } else {
            becomePlain(settings, settingsRecord: cids[0])
            // The user chose a plain drive: nothing to ask about it.
            confirmPlain()
        }
        return keys?.recovery
    }

    /// The writes that give an encrypted drive its key records: the keyring wrapped with the
    /// recovery key, then this device's record. `existing` are the drive's key records, if it
    /// has had any: the ones left from before are replaced or deleted.
    func keyWrites(keyring: Keyring, recoveryKey: RecoveryKey, me: DeviceIdentity, existing: KeyRecords?) throws
        -> [SpaceWrite]
    {
        let recovery = try JSONValue(
            encoding: RecoveryRecord(keyring: try keyring.wrapped(for: recoveryKey, space: space)))
        let mine = try JSONValue(encoding: try deviceRecord(for: me.rosterEntry, keyring: keyring, from: me))
        var writes: [SpaceWrite] = [
            existing?.recovery == nil
                ? .create(collection: Lexicon.device, rkey: Lexicon.recoveryKey, value: recovery)
                : .update(collection: Lexicon.device, rkey: Lexicon.recoveryKey, value: recovery),
            existing?.devices[me.id] == nil
                ? .create(collection: Lexicon.device, rkey: me.id, value: mine)
                : .update(collection: Lexicon.device, rkey: me.id, value: mine),
        ]
        for id in (existing?.devices.keys.sorted() ?? []) where id != me.id {
            writes.append(.delete(collection: Lexicon.device, rkey: id))
        }
        return writes
    }

    /// A device's record holding `keyring`, wrapped for it by `sender`, and its membership sealed
    /// with the keyring's current key.
    func deviceRecord(
        for member: RosterEntry, keyring: Keyring, from sender: DeviceIdentity, existing: DeviceRecord? = nil
    ) throws -> DeviceRecord {
        let publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: member.publicKey.data)
        var record = existing ?? DeviceRecord(name: nil, publicKey: member.publicKey)
        // Its name is in `member`, sealed.
        record.name = nil
        record.publicKey = member.publicKey
        record.keyring = try keyring.wrapped(for: publicKey, from: sender.privateKey, space: space)
        record.member = try keyring.seal(member, space: space, collection: Lexicon.device, rkey: member.id)
        if member.id != sender.id { record.approvedBy = sender.id }
        return record
    }

    /// The devices approved to hold the drive's keys, as `keyring` proves them: those whose
    /// record's `member` opens with its current key, for that record, and names the record's own
    /// public key. The PDS can't add one, change one, or bring back one from before the keys last
    /// changed (removing a device changes them). It can drop one, which only locks a device out.
    func roster(_ records: KeyRecords, keyring: Keyring) -> [RosterEntry] {
        records.devices.values.compactMap { entry -> RosterEntry? in
            guard let sealed = entry.record.member, sealed.keyID == keyring.current.id,
                let member = try? keyring.current.open(
                    sealed, as: RosterEntry.self, space: space, collection: Lexicon.device, rkey: entry.id),
                member.id == entry.id, member.publicKey == entry.record.publicKey
            else { return nil }
            return member
        }.sorted { $0.id < $1.id }
    }

    // MARK: Opening

    /// Opens the drive on this device: reads whether it's encrypted and, if it is, unwraps the
    /// keyring from this device's record. From then on the drive can be written to, in the form
    /// it's in. Returns the mode.
    ///
    /// The mode is how the settings record is stored. Sealed: the drive is encrypted, and this
    /// throws `DriveAccessError` if this device hasn't been approved, or its keyring isn't one it
    /// can trust (`KeyTrust`). Plain: the drive isn't encrypted. If this device held the drive's
    /// keys, it believes that only if the settings publish them (`DriveSettings.retiredKeys`):
    /// the drive's devices do that when they turn encryption off, and the PDS, which never had
    /// the keys, can't. Otherwise this throws `encryptionRemoved`, and nothing changes.
    @discardableResult
    public func open() async throws -> DriveMode {
        let refresh = keys.update { $0.beginRefresh() }
        guard let records = try await keyRecords(markers: false) else { throw DriveAccessError.noDrive }
        return try open(records, for: refresh)
    }

    // Check ownership and install the result in the same critical section. A late
    // read must neither grant access nor reject a newer, successful read.
    private func open(_ records: KeyRecords, for refresh: DriveKeys.Refresh) throws -> DriveMode {
        try Task.checkCancellation()
        let (mode, changed) = try keys.update { state -> (DriveMode, DeviceIdentity?) in
            try state.requireCurrent(refresh)
            let previous = state.identity
            let sealed = SealedRecord.isSealed(records.settings.value)
            do {
                if sealed {
                    guard let me = previous else { throw DriveAccessError.notApproved(pending: false) }
                    let (ring, settings, device) = try unlock(records, as: me)
                    state.unlocked(
                        ring, settings: settings, as: trusted(me, ring, settings),
                        device: device, cid: records.settings.cid)
                } else {
                    guard let settings = settings(stored: records.settings.value, keyring: nil) else {
                        throw DriveAccessError.damaged("settings")
                    }
                    if let trust = previous?.trust[space], !trust.knownKeys.isEmpty {
                        let published = Set(settings.retiredKeyring?.keys.map(\.fingerprint) ?? [])
                        guard trust.knownKeys.allSatisfy(published.contains) else {
                            throw DriveAccessError.encryptionRemoved
                        }
                    }
                    state.openedPlain(settings, as: plainIdentity(previous), cid: records.settings.cid)
                }
                return (sealed ? .encrypted : .plain, state.identity != previous ? state.identity : nil)
            } catch let error as DriveAccessError {
                let device = previous.flatMap { records.devices[$0.id] }
                state.reject(error, sealed: sealed, settings: records.settings.cid, device: device?.cid)
                throw error
            }
        }
        if let changed { saveIdentity?(changed) }
        return mode
    }

    /// Validate the settings and roster without mutating the drive.
    private func unlock(_ records: KeyRecords, as me: DeviceIdentity) throws -> (Keyring, DriveSettings, String) {
        guard let entry = records.devices[me.id], entry.record.publicKey == me.publicKeyBytes else {
            throw DriveAccessError.notApproved(pending: false)
        }
        guard let wrapped = entry.record.keyring else { throw DriveAccessError.notApproved(pending: true) }
        guard let keyring = try? Keyring(unwrapping: wrapped, with: me.privateKey, space: space) else {
            throw DriveAccessError.untrustedKeyring(sender: records.name(of: wrapped.sender))
        }
        let settings = settings(stored: records.settings.value, keyring: keyring)
        let roster = { (keyring: Keyring) in self.roster(records, keyring: keyring) }
        switch KeyTrust.check(
            wrapped, keyring: keyring, device: me, space: space, replaced: settings?.pastKeyFingerprints ?? [],
            roster: roster)
        {
        case .accept: break
        case .missingKnownKey: throw DriveAccessError.keyringMissingKeys
        case .unknownSender: throw DriveAccessError.untrustedKeyring(sender: records.name(of: wrapped.sender))
        }
        // A keyring that doesn't open the settings isn't this drive's (any more).
        guard let settings else { throw DriveAccessError.untrustedKeyring(sender: records.name(of: wrapped.sender)) }
        if let seen = me.trust[space]?.settingsGeneration, settings.generation < seen {
            throw DriveAccessError.settingsRolledBack
        }
        return (keyring, settings, entry.cid)
    }

    /// After an update: if the settings record or this device's record changed since the drive
    /// was opened (encryption turned on or off, or another device changed the keys), opens it
    /// again. A known access problem can be shown alongside unreadable records. An
    /// incomplete read must propagate so the next update retries the same change.
    func refreshKeys(seeing snapshot: DriveSnapshot) async throws {
        let before = keys.value
        // Only a drive that was opened follows changes: one told its mode or keys outright
        // (tests do that) keeps them.
        guard before.mode != nil, before.settingsRecord != nil, snapshot.revision != nil else { return }
        let settings = snapshot.repo.cid(Lexicon.settings, Lexicon.settingsKey)
        let device = before.identity.flatMap { snapshot.repo.cid(Lexicon.device, $0.id) }
        guard before.needsRefresh || settings != before.settingsRecord || device != before.deviceRecord else { return }
        let refresh = keys.update { $0.beginRefresh() }
        // A wiped repo still has a revision. Return its empty snapshot so sync can
        // recognize the missing drive, keeping writes blocked until settings return.
        guard settings != nil else { return }
        guard let records = try await keyRecords(markers: false) else { throw DriveAccessError.noDrive }
        do {
            _ = try open(records, for: refresh)
        } catch DriveAccessError.settingsChanged {
            throw DriveAccessError.settingsChanged
        } catch is DriveAccessError {
            // open recorded the access problem and the CIDs it actually inspected.
        }
    }

    /// Believes the drive stopped being encrypted although its settings don't prove it
    /// (`DriveAccessError.encryptionRemoved`): forgets what this device trusted about its keys,
    /// and opens it again. The user's call, since it's what a PDS stripping the encryption would
    /// look like.
    public func acceptEncryptionRemoved() async throws {
        if var me = identity, me.trust[space] != nil {
            me.trust[space] = nil
            keys.update { $0.identity = me }
            saveIdentity?(me)
        }
        try await open()
    }

    /// A refresh in progress or the last rejected settings change.
    public var accessProblem: DriveAccessError? { keys.value.problem }

    /// Test devices can share an already unlocked keyring.
    func use(_ keyring: Keyring) {
        keys.update { $0 = DriveKeys(keyring: keyring, identity: $0.identity) }
    }

    /// Uses `keyring` from now on, as unwrapped from this device's record at `deviceRecord`, on
    /// an encrypted drive with these settings, and remembers its keys (saving the identity if
    /// that changed what it trusts).
    func accept(
        _ keyring: Keyring, as identity: DeviceIdentity, settings: DriveSettings, deviceRecord: String?,
        settingsRecord: String?
    ) {
        let updated = trusted(identity, keyring, settings)
        keys.update {
            $0.unlocked(keyring, settings: settings, as: updated, device: deviceRecord, cid: settingsRecord)
        }
        if updated != identity { saveIdentity?(updated) }
    }

    private func trusted(_ identity: DeviceIdentity, _ keyring: Keyring, _ settings: DriveSettings) -> DeviceIdentity {
        var updated = identity
        var trust = (identity.trust[space] ?? DeviceTrust()).accepting(keyring)
        trust.settingsGeneration = max(trust.settingsGeneration ?? 0, settings.generation)
        updated.trust[space] = trust
        return updated
    }

    /// Treats the drive as plain from now on: no keyring, and nothing this device trusted about
    /// its keys (if it's encrypted again, that starts over).
    func becomePlain(_ settings: DriveSettings, settingsRecord: String?) {
        let changed = keys.update { state -> DeviceIdentity? in
            let previous = state.identity
            let updated = plainIdentity(previous)
            state.openedPlain(settings, as: updated, cid: settingsRecord)
            return updated != previous ? updated : nil
        }
        if let changed { saveIdentity?(changed) }
    }

    private func plainIdentity(_ previous: DeviceIdentity?) -> DeviceIdentity? {
        guard var identity = previous, identity.trust.removeValue(forKey: space) != nil else { return previous }
        if !identity.confirmedPlain.contains(space) { identity.confirmedPlain.append(space) }
        return identity
    }

    // MARK: First contact with a plain drive

    /// Whether to ask the user if they expect this drive not to be encrypted (#35): `nil` if
    /// there's nothing to ask (it's encrypted, or they said so before on this device, or this
    /// device saw encryption turned off). Open the drive first.
    ///
    /// A device that never held the drive's keys can't tell an encrypted drive from a plain one
    /// on its own: whether it's encrypted is how the PDS serves the settings record, and a PDS
    /// could serve plain settings to a new device to read what it writes. The user knows. Ask
    /// when a device first opens the drive (`atdrive login`, the Mac app's sign-in), and
    /// remember the answer (`confirmPlain`).
    public func plainDriveCheck() async throws -> PlainDriveCheck? {
        guard mode == .plain, identity?.confirmedPlain.contains(space) != true else { return nil }
        let records = try await keyRecords(markers: false)
        return PlainDriveCheck(
            leftoverKeyRecords: !(records?.devices.isEmpty ?? true) || records?.recoveryStored == true)
    }

    /// Remembers on this device the sharing keys this account verified, by DID
    /// (`DeviceIdentity.verifiedKeys`).
    func rememberVerifiedKeys(_ keys: [String: Bytes]) {
        guard var identity, identity.verifiedKeys[space] ?? [:] != keys else { return }
        identity.verifiedKeys[space] = keys
        self.keys.update { $0.identity = identity }
        saveIdentity?(identity)
    }

    /// The user expects this drive not to be encrypted: `plainDriveCheck` won't ask again on this
    /// device. Needs the device's identity, where it's kept.
    public func confirmPlain() {
        guard var identity, !identity.confirmedPlain.contains(space) else { return }
        identity.confirmedPlain.append(space)
        keys.update { $0.identity = identity }
        saveIdentity?(identity)
    }

    /// The drive's key records, on an encrypted drive this device has the keys of, read just now.
    private func unlockedRecords() async throws -> (me: DeviceIdentity, keyring: Keyring, records: KeyRecords) {
        guard try await open() == .encrypted else { throw DriveAccessError.notEncrypted }
        guard let me = identity else { throw DriveAccessError.notApproved(pending: false) }
        guard let keyring else { throw DriveAccessError.locked }
        guard let records = try await keyRecords() else { throw DriveAccessError.noDrive }
        // Changed since `open`: the keyring may not be theirs.
        guard records.settings.cid == keys.value.settingsRecord else { throw DriveAccessError.settingsChanged }
        return (me, keyring, records)
    }

    /// The key records of a drive that's encrypted, whether or not this device has its keys.
    private func encryptedRecords() async throws -> KeyRecords {
        guard let records = try await keyRecords() else { throw DriveAccessError.noDrive }
        guard SealedRecord.isSealed(records.settings.value) else { throw DriveAccessError.notEncrypted }
        return records
    }

    // MARK: Joining

    /// Asks for the drive's keys: writes this device's record, with its public key and no
    /// keyring, for a device that has them to approve (`approve`). What this device trusts in the
    /// drive starts over.
    public func requestAccess() async throws {
        guard var me = identity else { throw DriveAccessError.notApproved(pending: false) }
        _ = try await encryptedRecords()
        let record = DeviceRecord(name: me.name, publicKey: me.publicKeyBytes)
        do {
            try await client.putSpaceRecord(
                space: space, repo: owner, collection: Lexicon.device, rkey: me.id, record: record)
        } catch let error as XRPCError where Self.isMissing(error) {
            throw DriveAccessError.noDrive
        }
        me.trust[space] = nil
        keys.update { $0 = DriveKeys(mode: .encrypted, identity: me) }
        saveIdentity?(me)
    }

    /// A keyring wrapped for this device while it waited, and who wrapped it; `nil` while none
    /// has arrived.
    ///
    /// The sender must be in the drive's roster, as that keyring opens it. That alone proves
    /// nothing (whoever made the keyring made that roster), so the user then compares the
    /// pairing code (`code`) with what the approving device showed, and only then does
    /// `accept(_:)` take it. A keyring from a sender not in that roster is ignored, and throws
    /// `DriveAccessError.untrustedKeyring`.
    public func arrivedKeyring() async throws -> ArrivedKeyring? {
        guard let me = identity else { throw DriveAccessError.notApproved(pending: false) }
        let records = try await encryptedRecords()
        guard let entry = records.devices[me.id], entry.record.publicKey == me.publicKeyBytes else {
            throw DriveAccessError.notApproved(pending: false)
        }
        guard let wrapped = entry.record.keyring else { return nil }
        guard let keyring = try? Keyring(unwrapping: wrapped, with: me.privateKey, space: space),
            let sender = roster(records, keyring: keyring).first(where: { $0.publicKey == wrapped.sender }),
            let senderKey = try? wrapped.senderKey
        else { throw DriveAccessError.untrustedKeyring(sender: records.name(of: wrapped.sender)) }
        return ArrivedKeyring(
            sender: sender, code: PairingCode.approval(from: senderKey, for: me.publicKey, space: space),
            cid: entry.cid)
    }

    /// Takes a keyring that arrived for this device (`arrivedKeyring`), once the user has
    /// confirmed its sender's pairing code: that device becomes the approver this one trusts for
    /// its first keyring, and the drive is unlocked with it.
    public func accept(_ arrived: ArrivedKeyring) async throws {
        guard var me = identity else { throw DriveAccessError.notApproved(pending: false) }
        me.trust[space] = DeviceTrust(approver: arrived.sender.publicKey)
        keys.update { $0.identity = me }
        saveIdentity?(me)
        try await open()
    }

    /// Sets this device up with the recovery key: unwraps the keyring from the recovery record,
    /// and writes this device's record with the keyring wrapped by itself, and its membership.
    /// Throws `DriveAccessError.wrongRecoveryKey` if the key doesn't open the recovery record.
    public func unlock(recoveryKey: RecoveryKey) async throws {
        guard let me = identity else { throw DriveAccessError.notApproved(pending: false) }
        let records = try await encryptedRecords()
        guard let recovery = records.recovery else { throw DriveAccessError.damaged("recovery record") }
        guard let keyring = try? Keyring(unwrapping: recovery.keyring, with: recoveryKey, space: space) else {
            throw DriveAccessError.wrongRecoveryKey
        }
        guard let settings = settings(stored: records.settings.value, keyring: keyring) else {
            throw DriveAccessError.damaged("settings")
        }
        let record = try JSONValue(encoding: try deviceRecord(for: me.rosterEntry, keyring: keyring, from: me))
        let cids = try await apply([
            records.devices[me.id] == nil
                ? .create(collection: Lexicon.device, rkey: me.id, value: record)
                : .update(collection: Lexicon.device, rkey: me.id, value: record)
        ])
        // The recovery key is the last word: what this device trusted before doesn't matter.
        var fresh = me
        fresh.trust[space] = nil
        accept(keyring, as: fresh, settings: settings, deviceRecord: cids[0], settingsRecord: records.settings.cid)
    }

    // MARK: Pairing codes

    /// The code this device shows while it waits to be approved (`PairingCode.request`). Made
    /// from its own key alone: nothing the PDS serves goes into it.
    public var requestCode: String? {
        identity.map { PairingCode.request(for: $0.publicKey, space: space) }
    }

    /// The code to compare with what `device` shows while it waits, before approving it: over the
    /// key this device would wrap the drive's keys for.
    public func requestCode(for device: DeviceInfo) throws -> String {
        PairingCode.request(for: try device.key, space: space)
    }

    /// The code to show once `device` is approved, for it to compare with the code of the
    /// keyring it got (`ArrivedKeyring.code`).
    public func approvalCode(for device: DeviceInfo) throws -> String {
        guard let me = identity else { throw DriveAccessError.notApproved(pending: false) }
        return PairingCode.approval(from: me.publicKey, for: try device.key, space: space)
    }

    // MARK: Devices

    /// The drive's devices: those in its roster, and those asking to join. Approved means in the
    /// roster when this device can read it; until then, it's only what each record says. Throws
    /// `DriveAccessError.notEncrypted` on a plain drive, which has none.
    public func devices() async throws -> [DeviceInfo] {
        let records = try await encryptedRecords()
        let me = identity?.id
        let roster = keyring.map { self.roster(records, keyring: $0) }
        return records.devices.values.map { entry in
            let member = roster?.first { $0.id == entry.id }
            return DeviceInfo(
                id: entry.id, name: member?.name ?? entry.record.name ?? "device \(entry.id)",
                publicKey: entry.record.publicKey,
                approved: roster == nil ? entry.record.keyring != nil : member != nil, isThisDevice: entry.id == me)
        }.sorted { ($0.approved ? 0 : 1, $0.name, $0.id) < ($1.approved ? 0 : 1, $1.name, $1.id) }
    }

    /// Gives a waiting device the drive's keys: wraps the keyring for its public key, from this
    /// device, and seals its membership, in its own record. Nothing else is written, so two
    /// devices approving different devices at once both succeed.
    ///
    /// Pass the device as listed when its pairing code was shown and the user confirmed it
    /// matches: its key is the one compared, so it's the one used, whatever the record says now.
    public func approve(_ device: DeviceInfo) async throws {
        try await retryingSettingsRaces { try await approveOnce(device) }
    }

    private func approveOnce(_ device: DeviceInfo) async throws {
        let (me, keyring, records) = try await unlockedRecords()
        let existing = records.devices[device.id]
        let member = RosterEntry(id: device.id, name: device.name, publicKey: device.publicKey)
        let value = try JSONValue(
            encoding: try deviceRecord(for: member, keyring: keyring, from: me, existing: existing?.record))
        try await apply([
            existing == nil
                ? .create(collection: Lexicon.device, rkey: device.id, value: value)
                : .update(collection: Lexicon.device, rkey: device.id, value: value)
        ])
    }

    /// Removes a device: deletes its record. If it held the drive's keys, they're replaced
    /// (`rotateKeys`), and it's left out of the devices the new keyring is wrapped for. Returns
    /// whether the keys were replaced: then run `convert` to seal what's there again, after which
    /// nothing the removed device kept opens anything in the drive.
    ///
    /// A device approved at the same moment by another device isn't in the roster this one read,
    /// so it's left with the old keys: it shows as not approved, and has to be approved again.
    /// That fails safe, rather than losing the removal.
    ///
    /// The removed device keeps what it downloaded, and its account session: until that's signed
    /// out on the PDS, it can delete records, and what it writes until `convert` is done is
    /// still read.
    ///
    /// Two devices changing the keys at once (removing devices, `rotateKeys`): the one that comes
    /// second reads the drive again and replaces the keys the first one made.
    @discardableResult
    public func remove(_ id: String, recoveryKey: RecoveryKey?) async throws -> Bool {
        try await retryingSettingsRaces { try await removeOnce(id, recoveryKey: recoveryKey) }
    }

    private func removeOnce(_ id: String, recoveryKey: RecoveryKey?) async throws -> Bool {
        let (me, keyring, records) = try await unlockedRecords()
        guard id != me.id else { throw DriveAccessError.cannotRemoveThisDevice }
        let heldKeys =
            roster(records, keyring: keyring).contains { $0.id == id } || records.devices[id]?.record.keyring != nil
        guard heldKeys else {
            guard records.devices[id] != nil else { throw DriveAccessError.noSuchDevice(id) }
            try await apply([.delete(collection: Lexicon.device, rkey: id)])
            return false
        }
        guard let recoveryKey else { throw DriveAccessError.recoveryKeyNeeded }
        try await rotate(keyring, records: records, me: me, removing: id, recoveryKey: recoveryKey)
        return true
    }

    /// Replaces the drive's keys with a new one, for every device in the roster and for
    /// `recoveryKey` (the current one, or a new one to replace it: wrapping for the recovery key
    /// needs the key itself). The old keys become retired (`DriveSettings.retiredKeys`) and the
    /// drive `rotating`: what's sealed with them still reads, until `convert` has sealed every
    /// record again and stored every file's contents again, history included. Then the old keys
    /// are dropped, and a record sealed with one is refused (`UnreadableNode.Reason.formerKey`).
    /// All in one transaction.
    ///
    /// Shared folders are spaces of their own, with their own keys, and are left as they are.
    public func rotateKeys(recoveryKey: RecoveryKey) async throws {
        try await retryingSettingsRaces {
            let (me, keyring, records) = try await unlockedRecords()
            try await rotate(keyring, records: records, me: me, removing: nil, recoveryKey: recoveryKey)
        }
    }

    private func rotate(
        _ keyring: Keyring, records: KeyRecords, me: DeviceIdentity, removing removed: String?,
        recoveryKey: RecoveryKey
    ) async throws {
        guard var settings = settings(stored: records.settings.value, keyring: keyring) else {
            throw DriveAccessError.damaged("settings")
        }
        var members = roster(records, keyring: keyring)
        members.removeAll { $0.id == removed }
        if !members.contains(where: { $0.id == me.id }) { members.append(me.rosterEntry) }
        let fresh = Keyring(DriveKey())
        for key in keyring.keys.map({ Bytes($0.rawRepresentation) }) where !settings.retiredKeys.contains(key) {
            settings.retiredKeys.append(key)
        }
        settings.rotating = true
        settings.generation += 1
        let read = records.settings

        var writes: [SpaceWrite] = []
        if let removed, records.devices[removed] != nil {
            writes.append(.delete(collection: Lexicon.device, rkey: removed))
        }
        var mine = 0
        for member in members {
            let existing = records.devices[member.id]
            let value = try JSONValue(
                encoding: try deviceRecord(for: member, keyring: fresh, from: me, existing: existing?.record))
            if member.id == me.id { mine = writes.count }
            writes.append(
                existing == nil
                    ? .create(collection: Lexicon.device, rkey: member.id, value: value)
                    : .update(collection: Lexicon.device, rkey: member.id, value: value))
        }
        let recovery = try JSONValue(
            encoding: RecoveryRecord(keyring: try fresh.wrapped(for: recoveryKey, space: space)))
        writes.append(
            records.recovery == nil
                ? .create(collection: Lexicon.device, rkey: Lexicon.recoveryKey, value: recovery)
                : .update(collection: Lexicon.device, rkey: Lexicon.recoveryKey, value: recovery))
        let settingsWrite = writes.count
        writes.append(
            .update(collection: Lexicon.settings, rkey: Lexicon.settingsKey, value: try stored(settings, with: fresh)))
        let cids = try await applyChangingSettings(writes, generation: settings.generation, read: read)
        accept(fresh, as: me, settings: settings, deviceRecord: cids[mine], settingsRecord: cids[settingsWrite])
    }

    // MARK: The recovery key

    /// Whether `key` is the drive's recovery key: it opens the recovery record.
    public func isRecoveryKey(_ key: RecoveryKey) async throws -> Bool {
        let records = try await encryptedRecords()
        guard let recovery = records.recovery else { return false }
        return (try? Keyring(unwrapping: recovery.keyring, with: key, space: space)) != nil
    }

    /// Wraps the keyring with a new recovery key, replacing the old one, which stops working.
    /// Returns the new key, to show once (or make it first, and show it before it's in effect).
    ///
    /// It counts as a change to the settings (they're written again, unchanged but for their
    /// `generation`), so it can't land on top of another device replacing the keys, which would
    /// leave the recovery key with the old ones.
    @discardableResult
    public func replaceRecoveryKey(with recoveryKey: RecoveryKey = RecoveryKey()) async throws -> RecoveryKey {
        try await retryingSettingsRaces {
            let (me, keyring, records) = try await unlockedRecords()
            guard var settings = settings(stored: records.settings.value, keyring: keyring) else {
                throw DriveAccessError.damaged("settings")
            }
            settings.generation += 1
            let recovery = try JSONValue(
                encoding: RecoveryRecord(keyring: try keyring.wrapped(for: recoveryKey, space: space)))
            let cids = try await applyChangingSettings(
                [
                    .update(
                        collection: Lexicon.settings, rkey: Lexicon.settingsKey,
                        value: try stored(settings, with: keyring)),
                    !records.recoveryStored
                        ? .create(collection: Lexicon.device, rkey: Lexicon.recoveryKey, value: recovery)
                        : .update(collection: Lexicon.device, rkey: Lexicon.recoveryKey, value: recovery),
                ], generation: settings.generation, read: records.settings)
            accept(keyring, as: me, settings: settings, deviceRecord: keys.value.deviceRecord, settingsRecord: cids[0])
            return recoveryKey
        }
    }

    // MARK: Records

    /// The settings record, every device record and the recovery record, as stored; `nil` if
    /// the drive doesn't exist (it has no settings). `markers`: as `settingsRecord(markers:)`.
    func keyRecords(markers: Bool = true) async throws -> KeyRecords? {
        guard let settings = try await settingsRecord(markers: markers) else { return nil }
        var devices: [String: DeviceEntry] = [:]
        var recovery: RecoveryRecord?
        var recoveryStored = false
        var cursor: String?
        repeat {
            let page: XRPCClient.SpaceRecordPage<JSONValue>
            do {
                page = try await client.listRawSpaceRecords(
                    space: space, repo: owner, collection: Lexicon.device, cursor: cursor)
            } catch let error as XRPCError where Self.isMissing(error) {
                return nil
            }
            for item in page.records {
                guard let value = item.value else { continue }
                if item.rkey == Lexicon.recoveryKey {
                    recoveryStored = true
                    recovery = try? value.decode(as: RecoveryRecord.self)
                } else if let record = try? value.decode(as: DeviceRecord.self) {
                    devices[item.rkey] = DeviceEntry(id: item.rkey, cid: item.cid, record: record)
                }
            }
            cursor = page.records.isEmpty ? nil : page.cursor
        } while cursor != nil
        return KeyRecords(settings: settings, devices: devices, recovery: recovery, recoveryStored: recoveryStored)
    }
}
