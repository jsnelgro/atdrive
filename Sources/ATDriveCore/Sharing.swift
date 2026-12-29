import Crypto
import Foundation

// Sharing (PLAN.md, "Sharing"): a shared file or folder is a space of its own, of the drive's
// type, under the `memberspace` policy, mounted in its owner's drive where it was. Members, and
// anyone with its link when that's on, mount the same space in their own drives, read-only.

extension Drive {
    /// Makes a new space for a share (or any drive of the owner's other than the home one): the
    /// drive's type, `policy`, and settings in the given mode. An encrypted one gets a new keyring
    /// (its own first key, so its own chunk IDs and chunker seed). Returns it, ready to write.
    static func createSpace(
        client: XRPCClient, owner: String, key: String, encrypted: Bool, policy: SpacePolicy, name: String? = nil,
        file: Bool = false, transfers: TransferOptions = .standard, device: String = DeviceName.current,
        tids: TIDSource = .system
    ) async throws -> Drive {
        let space = try await client.createSpace(type: Lexicon.driveSpace, key: key, policy: policy)
        let keyring = encrypted ? Keyring(DriveKey()) : nil
        let drive = Drive(
            client: client, owner: owner, space: space, transfers: transfers, device: device, tids: tids,
            mode: encrypted ? .encrypted : .plain, keyring: keyring)
        try await drive.writeSettingsIfMissing(
            DriveSettings(driveID: DriveSettings.newDriveID(), name: name, file: file))
        return drive
    }

    /// Writes the settings record, unless there is one (an interrupted share, run again).
    func writeSettingsIfMissing(_ settings: DriveSettings) async throws {
        guard try await settingsRecord() == nil else { return }
        do {
            try await apply([
                .create(
                    collection: Lexicon.settings, rkey: Lexicon.settingsKey, value: try stored(settings, with: keyring))
            ])
        } catch let error as XRPCError where error.error == "RecordAlreadyExists" {}
    }

    /// Gives a share (this drive) a new name, for those who open it (`DriveSettings.name`).
    func rename(to name: String) async throws {
        try await retryingSettingsRaces {
            guard let record = try await settingsRecord(),
                var settings = settings(stored: record.value, keyring: keyring)
            else { throw DriveAccessError.damaged("settings") }
            guard settings.name != name else { return }
            settings.name = name
            settings.generation += 1
            try await applyChangingSettings(
                [
                    .update(
                        collection: Lexicon.settings, rkey: Lexicon.settingsKey,
                        value: try stored(settings, with: keyring))
                ], generation: settings.generation, read: record)
        }
    }

    /// Writes a mount node: `info`'s space appears as `name` in `parent`.
    @discardableResult
    func createMount(
        _ info: MountInfo, named name: String, in parent: String?, id: String? = nil, origin: CopyOrigin? = nil
    ) async throws -> Node {
        try DrivePath.validate(name: name)
        var record = NodeRecord(name: name, parent: parent, kind: .mount)
        record.mount = info
        var write = change(.create, node: id ?? tids.next(), record: record, .created, prev: nil)
        write.record?.transfer = origin?.receipt(version: write.versionID)
        return try await commit(write)!
    }

    /// Retire the old root and publish the new one in one home-space transaction.
    /// Clearing the root receipt ends the operation. Descendant receipts alone can
    /// never start a retry.
    func finishTransfer(removing old: Node, publishing new: Node, in parent: String?, as name: String, sharing: Bool)
        async throws
    {
        var record = new.record
        record.parent = parent
        record.name = name
        record.transfer = nil
        let remove = change(
            .delete, node: old.id, record: nil, sharing ? .shared : .deleted, prev: old.record.version)
        let publish = change(.update, node: new.id, record: record, .moved, prev: new.record.version)
        try await apply(writes(for: remove) + writes(for: publish))
    }

    /// Changes what a mount holds (a new keyring, say), keeping its place and name.
    @discardableResult
    func updateMount(_ node: Node, _ info: MountInfo) async throws -> Node {
        var record = node.record
        record.mount = info
        return try await commit(change(.update, node: node.id, record: record, .edited, prev: node.record.version))!
    }
}

/// A random space key for a share: 128 bits in base32 (26 characters). A plain share's public link
/// has only its address to protect it, so the address mustn't be guessable.
public func newShareKey() -> String {
    Base32.encode(SymmetricKey(size: .bits128).withUnsafeBytes { Array($0) })
}

/// A share of this account's, as `atdrive shares` shows it.
public struct OwnShare: Sendable, Equatable {
    /// The mount, in the joined tree.
    public var mount: Node
    public var path: DrivePath
    public var space: String
    public var mode: DriveMode?
    public var policy: SpacePolicy?
    public var members: [SpaceMember]
    public var hasLink: Bool { if case .members(true, _)? = policy { true } else { false } }
}

/// A space with everything in it accounted for: it matches its signed commit, and this device can
/// read every record. Deleting a space, or relying on a copy in one, takes this instead of a
/// `DriveSnapshot`, so neither can happen with something in it overlooked.
///
/// It's asked of a share's own space, never of the home drive. A record there that can't be read
/// may stay that way for good (a removed device can still write one), and moving something else
/// out of the drive or back into it doesn't touch it.
struct CompleteSnapshot: Sendable {
    let snapshot: DriveSnapshot
    var tree: DriveTree { snapshot.tree }

    init?(_ snapshot: DriveSnapshot) {
        guard snapshot.verified, snapshot.tree.unreadable.isEmpty else { return nil }
        self.snapshot = snapshot
    }
}

extension JoinedDrive {
    /// The name a mount has while its share is being made: its folder still shows under its own.
    static func sharingName(_ name: String) -> String { "\(name) (sharing…)" }

    /// Moves a file or folder into a space of its own, so it can be shared, and mounts that space
    /// where it was (PLAN.md, "Sharing a folder"). Nothing is shared with anyone yet: no members,
    /// no link. Returns the mount.
    ///
    /// The share takes the drive's mode; `plain` makes a plain one from an encrypted drive
    /// (its files are decrypted and uploaded again). A plain drive makes plain shares only.
    ///
    /// The private mount records the source ID and operation. Its display name
    /// can collide with any user's file or mount and is never evidence of ownership.
    ///
    /// Only what this device can read moves. A record it can't read stays in the home drive,
    /// private, even if it turns out to belong in the folder.
    @discardableResult
    public func share(_ requested: Node, plain: Bool = false) async throws -> Node {
        var snapshot = try await update(nil)
        let path = snapshot.tree.path(of: requested).description
        guard NodeID.split(requested.id).mount == nil else { throw SharingError.nested(path) }
        guard let node = snapshot.home.tree.nodes[requested.id] else { throw ATDriveError.notFound(path) }
        guard !node.isMount else { throw SharingError.alreadyShared(path) }
        guard home.mode != nil else { throw DriveAccessError.notOpened }
        let encrypted = home.mode == .encrypted && !plain
        let inside = node.isFolder ? snapshot.home.tree.descendants(of: node.id) : []
        guard !inside.contains(where: \.isMount) else { throw SharingError.nested(path) }
        let parent = snapshot.home.tree.parent(of: node.id)
        let pending = snapshot.home.tree.nodes.values.filter {
            $0.isMount && $0.record.mount?.owner == owner && $0.record.transfer?.source == node.id
        }
        guard pending.count <= 1, snapshot.home.verified else {
            throw ATDriveError.mountUnavailable(path: path, why: "the source or pending share couldn't be verified")
        }
        let mount: Node
        if let found = pending.first {
            mount = found
        } else {
            let space = try await Drive.createSpace(
                client: home.client, owner: owner, key: newShareKey(), encrypted: encrypted,
                policy: .members(publicRead: false), name: node.name, file: !node.isFolder, transfers: home.transfers,
                device: home.device, tids: home.tids)
            mount = try await home.createMount(
                MountInfo(space: space.space, keyring: space.keyring), named: Self.sharingName(node.name), in: parent,
                origin: Drive.CopyOrigin(node, operation: space.spaceKey))
            snapshot = try await update(snapshot)
        }
        guard let target = drive(ofMount: mount.id), let state = snapshot.mounts[mount.id], state.problem == nil,
            let destination = state.snapshot.flatMap(CompleteSnapshot.init),
            target.mode == (encrypted ? .encrypted : .plain), mount.record.transfer?.operation == target.spaceKey,
            mount.record.transfer?.writtenVersion == mount.record.version,
            snapshot.home.tree.nodes[mount.id]?.cid == mount.cid,
            snapshot.home.tree.nodes[node.id]?.cid == node.cid
        else {
            throw ATDriveError.mountUnavailable(path: path, why: "the pending share changed or couldn't be verified")
        }
        let source = snapshot.home.tree
        let originals = node.isFolder ? source.descendants(of: node.id) : [node]
        guard !originals.contains(where: \.isMount) else {
            throw ATDriveError.mountUnavailable(path: path, why: "the source changed")
        }
        let plan = try CopyPlan(
            operation: target.spaceKey, keepIDs: true, existing: Array(destination.tree.nodes.values))
        // A delete batch may have succeeded just before an interruption. Keep
        // those exact copies, but never publish a stale copy of a moved/deleted file.
        let live = Set(originals.map(\.id))
        let retired = plan.previous.filter { !live.contains($0.key) }
        for (id, copy) in retired {
            guard source.nodes[id] == nil, let last = snapshot.home.history.versions(of: id).last,
                last.record.change == .shared, last.record.prev == copy.record.transfer?.sourceRevision
            else {
                throw ATDriveError.mountUnavailable(path: path, why: "a copied item left the source folder")
            }
        }
        var copies: [String: Node] = [:]
        for item in node.isFolder ? source.children(of: node.id) : [node] {
            _ = try await copy(item, in: source, from: home, to: target, parent: nil, as: item.name, plan: plan) {
                id, written in copies[id] = written
            }
        }
        guard let saved = CompleteSnapshot(try await target.update(destination.snapshot)), snapshot.home.verified,
            saved.tree.nodes.count == originals.count + retired.count,
            retired.values.allSatisfy({ saved.tree.nodes[$0.id]?.cid == $0.cid }),
            Self.verifiedCopies(originals, copies, in: saved.tree),
            let revision = snapshot.home.revision, try await home.latestRevision() == revision
        else {
            throw ATDriveError.mountUnavailable(path: path, why: "the source or its copy changed while sharing")
        }
        if node.isFolder { try await home.delete(originals, recordedAs: .shared) }
        try await home.finishTransfer(removing: node, publishing: mount, in: parent, as: node.name, sharing: true)
        return try await current(mount)
    }

    private static func verifiedCopies(_ originals: [Node], _ copies: [String: Node], in tree: DriveTree) -> Bool {
        originals.allSatisfy { original in
            guard let copy = copies[original.id], let saved = tree.nodes[copy.id] else { return false }
            return saved.cid == copy.cid && saved.record.kind == original.record.kind
                && saved.record.size == original.record.size && saved.record.sha256 == original.record.sha256
        }
    }

    /// Stops sharing a share of this account's. Nobody else can read it from that moment (the
    /// space goes back to `personalspace`, its member and link records deleted); then it moves
    /// back into the drive, where it is, an ordinary file or folder again, and its space is
    /// deleted (so those who had it see it gone). Run again, it finishes an interrupted one.
    public func unshare(_ mount: Node) async throws {
        let mount = try await current(mount)
        guard mount.isMount, let info = mount.record.mount else { throw SharingError.notShared(mount.name) }
        guard info.owner == owner else { throw SharingError.notYours(mount.name) }
        try await stopSharing(info)
        let snapshot = try await update(latestSnapshot)
        guard let state = snapshot.mounts[mount.id], state.problem == nil, state.space == info.space,
            let share = drive(ofMount: mount.id), share.space == info.space, let source = state.snapshot,
            let stored = snapshot.home.tree.nodes[mount.id]
        else {
            throw ATDriveError.mountUnavailable(
                path: mount.name, why: snapshot.mounts[mount.id]?.problem?.description ?? "it can't be read")
        }
        guard snapshot.home.verified, let whole = CompleteSnapshot(source), source.settings != nil,
            source.settings?.file != true || snapshot.sharedFile(of: mount.id) != nil
        else {
            throw ATDriveError.mountUnavailable(
                path: stored.name, why: "some records could not be verified or read. The private space was kept")
        }
        try await unmount(stored, share: share, source: whole, snapshot: snapshot)
    }

    /// Nobody but its owner can read a space of this account's any more: `personalspace` (which
    /// drops members and `publicRead`), its member and link records gone, and its invites taken
    /// back.
    func stopSharing(_ info: MountInfo) async throws {
        // Who has it, for taking their invites back: the member list goes with the policy.
        let members = (try? await home.client.listMembers(info.space)) ?? []
        try await home.client.updateSpace(info.space, policy: .personal)
        await withdrawInvites(members.map(\.did), from: info.space)
        let share = Drive(client: home.client, owner: owner, space: info.space)
        let records = try await shareRecords(share)
        if !records.isEmpty {
            try await share.apply(records.map { .delete(collection: $0.collection, rkey: $0.rkey) })
        }
    }

    /// The member and link records in a share.
    func shareRecords(_ share: Drive) async throws -> [(collection: String, rkey: String)] {
        var found: [(String, String)] = []
        for collection in [Lexicon.member, Lexicon.link] {
            let rkeys = try await share.client.listSpaceRecordKeys(
                space: share.space, repo: share.owner, collection: collection)
            found += rkeys.map { (collection, $0) }
        }
        return found
    }

    /// An encrypted share of this account's gets a new key: what's written from now on is sealed
    /// with it. Stored in the mount (sealed in the drive); members and the link get it from their
    /// records, which `Sharing` rewrites.
    @discardableResult
    func rotateKey(of mount: Node) async throws -> Keyring? {
        let mount = try await current(mount)
        guard let info = mount.record.mount, var keyring = info.spaceKeyring else { return nil }
        _ = keyring.rotate()
        let local = try homeNode(mount)
        _ = try await home.updateMount(local, info.with(keyring))
        opened.update { $0[mount.id] = nil }
        _ = try await update(nil)
        return keyring
    }

    /// A mount as the home drive has it.
    func homeNode(_ node: Node) throws -> Node {
        guard NodeID.split(node.id).mount == nil else { throw SharingError.nested(node.name) }
        guard node.isMount, node.record.kind != .mount else { return node }
        // A share of one file, as the joined tree shows it: the mount as the home drive has it.
        guard let stored = latestSnapshot?.home.tree.nodes[node.id] else { throw ATDriveError.notFound(node.name) }
        return stored
    }

    /// The drive of a share of this account's, opened.
    func drive(forShare mount: Node) async throws -> Drive {
        if let drive = drive(ofMount: mount.id) { return drive }
        _ = try await update(nil)
        guard let drive = drive(ofMount: mount.id) else {
            throw ATDriveError.mountUnavailable(path: mount.name, why: "it can't be read")
        }
        return drive
    }

    /// This account's shares, with their members and whether they have a link.
    public func ownShares(in snapshot: JoinedSnapshot) async throws -> [OwnShare] {
        var shares: [OwnShare] = []
        for (id, state) in snapshot.mounts.sorted(by: { $0.key < $1.key }) where !state.readOnly {
            guard let mount = snapshot.tree.nodes[id] else { continue }
            let policy = try? await home.client.getSpacePolicy(state.space)
            var members: [SpaceMember] = []
            if case .members? = policy { members = (try? await home.client.listMembers(state.space)) ?? [] }
            shares.append(
                OwnShare(
                    mount: mount, path: snapshot.tree.path(of: mount), space: state.space, mode: state.mode,
                    policy: policy, members: members))
        }
        return shares
    }

    /// Ends all sharing, for switching the drive's encryption (PLAN.md, "Encrypted and plain
    /// shares"): each share of this account's moves back into the drive, where it was, and its
    /// space is deleted (members and link holders are told so); mounts of other people's shares
    /// are removed. Then everything converts with the drive, and no keyring is left behind.
    /// Returns the paths of the shares that ended.
    @discardableResult
    public func endSharing() async throws -> [String] {
        var snapshot = try await update(nil)
        var ended: [String] = []
        for (id, state) in snapshot.mounts.sorted(by: { $0.key < $1.key }) {
            guard let mount = snapshot.tree.nodes[id] else { continue }
            let path = snapshot.tree.path(of: mount).description
            if state.readOnly {
                try await home.delete([try homeNode(mount)])
            } else {
                // Revoke access even if an incomplete copy has to stay private for a retry.
                try await unshare(mount)
            }
            ended.append(path)
            snapshot = try await update(snapshot)
        }
        return ended
    }

    /// Account for every source node and recheck both sides before removing the space.
    private func unmount(_ mount: Node, share: Drive, source: CompleteSnapshot, snapshot: JoinedSnapshot)
        async throws
    {
        let joined = snapshot.tree
        let parent = joined.parent(of: mount.id)
        let tree = snapshot.home.tree
        let pending = tree.nodes.values.filter {
            !$0.isMount && $0.record.transfer?.operation == $0.id && $0.record.transfer?.source == mount.id
        }
        guard pending.count <= 1 else {
            throw ATDriveError.mountUnavailable(path: mount.name, why: "multiple unfinished copies")
        }
        let existing = pending.first
        let operation = existing?.id ?? home.tids.next()
        let top = source.tree.children(of: nil)
        let legacy = top.first.flatMap { top.count == 1 && !$0.isFolder && $0.name == mount.name ? $0 : nil }
        let file = snapshot.sharedFile(of: mount.id) ?? legacy
        let name = Self.unmountingName(mount.name)
        let previous = existing.map { tree.descendants(of: $0.id) } ?? []
        if let existing {
            guard existing.record.transfer?.writtenVersion == existing.record.version,
                existing.isFolder == (file == nil), existing.record.parent == parent
            else {
                throw ATDriveError.mountUnavailable(path: mount.name, why: "the unfinished copy changed")
            }
        }
        let plan = try CopyPlan(
            operation: operation, keepIDs: false, existing: file == nil ? previous : pending)
        if file == nil, !plan.previous.keys.allSatisfy({ source.tree.nodes[$0] != nil }) {
            throw ATDriveError.mountUnavailable(path: mount.name, why: "a copied item left the share")
        }
        var copies: [String: Node] = [:]
        func copyBack(_ node: Node, into folder: String?, as name: String) async throws -> Node {
            let global = Node(id: NodeID.join(mount.id, node.id), cid: node.cid, record: node.record)
            return try await copy(
                global, in: joined, from: share, to: home, parent: folder, as: name, plan: plan,
                fileMount: file == nil ? nil : mount.id
            ) { id, written in copies[id] = written }
        }
        let root: Node
        if let file {
            root = try await copyBack(file, into: parent, as: name)
        } else {
            if let existing {
                root = existing
            } else {
                root = try await home.writeCopy(
                    of: NodeRecord(name: name, parent: parent, kind: .folder), id: operation, in: parent, as: name,
                    origin: Drive.CopyOrigin(mount, operation: operation))
            }
            for child in top {
                _ = try await copyBack(child, into: root.id, as: child.name)
            }
        }

        let destination = try await home.update(snapshot.home)
        guard destination.verified,
            destination.tree.nodes[root.id]?.cid == root.cid,
            destination.tree.descendants(of: root.id).count == (file == nil ? copies.count : 0),
            Self.verifiedCopies(Array(source.tree.nodes.values), copies, in: destination.tree),
            destination.tree.nodes[mount.id]?.cid == mount.cid,
            let revision = source.snapshot.revision, try await share.latestRevision() == revision
        else {
            throw ATDriveError.mountUnavailable(
                path: mount.name, why: "the share or its copy changed during unsharing. The private space was kept")
        }
        try await home.finishTransfer(removing: mount, publishing: root, in: parent, as: mount.name, sharing: false)
        try await home.client.deleteSpace(share.space)
    }

    static func unmountingName(_ name: String) -> String { "\(name) (unsharing…)" }
}
