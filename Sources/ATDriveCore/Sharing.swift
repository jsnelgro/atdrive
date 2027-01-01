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
        } catch let error as XRPCError where error.error == "RecordAlreadyExists" {
            logFailure(error, during: "Create initial share settings")
        }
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
        _ info: MountInfo, named name: String, in parent: String?
    ) async throws -> Node {
        try DrivePath.validate(name: name)
        let record = NodeRecord(mount: info, in: parent, as: name)
        let write = change(.create, node: tids.next(), record: record, prev: nil)
        return try await commit(write)
    }

    /// Retire the old root and publish the new one in one home-space transaction.
    /// Clearing the root receipt ends the operation. Descendant receipts alone can
    /// never start a retry.
    enum TransferCompletion {
        case share(PublishableShare, ShareStage)
        case unshare(MountInfo)
    }

    func finishTransfer(
        removing old: Node, publishing new: Node, in parent: String?, as name: String, completion: TransferCompletion
    ) async throws {
        let operation = old.isMount ? new.id : new.record.mount.flatMap { XRPCClient.spaceParts($0.space)?.key }
        guard old.isMount != new.isMount, let receipt = new.record.transfer, receipt.source == old.id,
            receipt.writtenVersion == new.record.version, receipt.operation == operation
        else { throw ATDriveError.mountUnavailable(path: old.name, why: "the transfer root changed") }
        let access = try keys.value.writable()
        let kind: Removal
        let recovery: [SpaceWrite]
        switch completion {
        case .share(let ready, let stage):
            guard new.isMount, stage.source == old.id, stage.version == new.record.version,
                ready.snapshot.revision != nil
            else { throw DriveAccessError.damaged("pending share") }
            kind = .shared
            recovery = stage.finish
        case .unshare(let info):
            guard old.isMount, old.record.mount == info else { throw DriveAccessError.damaged("private share") }
            kind = .deleted
            recovery = [try keepPrivate(info, name: name, version: tids.next(), using: access)]
        }
        let record = NodeRecord(publishing: new.record, in: parent, as: old.name)
        let remove = removal(of: old, recordedAs: kind)
        let publish = change(.move, node: new.id, record: record, prev: new.record.version)
        let records = try writes(for: remove, using: access) + writes(for: .write(publish), using: access)
        try await apply(records + recovery, using: access)
    }

    /// Changes what a mount holds (a new keyring, say), keeping its place and name.
    @discardableResult
    func updateMount(_ node: Node, _ info: MountInfo) async throws -> Node {
        var record = node.record
        record.mount = info
        return try await commit(change(.edit, node: node.id, record: record, prev: node.record.version))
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
/// read every live node. Publication also needs a clean history (`PublishableShare`).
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

/// No previous versions, deleted files, unknown history or orphan chunk lists
/// may accompany a staged share. A clean live tree alone says nothing about
/// the history a recipient can download.
struct PublishableShare {
    let snapshot: DriveSnapshot

    init?(_ whole: CompleteSnapshot) {
        let snapshot = whole.snapshot
        guard snapshot.history.unreadable.isEmpty,
            snapshot.history.versions.count == whole.tree.nodes.count,
            Set(snapshot.repo.records.keys).isSubset(of: [
                Lexicon.settings, Lexicon.node, Lexicon.version, Lexicon.chunks,
            ])
        else { return nil }
        var parts = Set<String>()
        for node in whole.tree.nodes.values {
            guard !node.isMount, let id = node.record.version, let version = snapshot.history.versions[id],
                version.record
                    == VersionRecord(
                        node: node.id, change: .created, device: version.record.device, prev: nil,
                        state: node.record, holdsContents: true)
            else { return nil }
            guard node.record.continuationsFrom == nil else { return nil }
            let count = node.record.continuations ?? 0
            guard count >= 0, count <= snapshot.continuations.count else { return nil }
            for index in 0..<count { parts.insert(Lexicon.continuationKey(of: id, index + 1)) }
        }
        guard parts == Set(snapshot.continuations.keys) else { return nil }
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
        do {
            try Task.checkCancellation()
            return try await share(requested, plain: plain, mayRestart: true)
        } catch {
            logFailure(error, during: "Share drive item")
            throw error
        }
    }

    private func share(_ requested: Node, plain: Bool, mayRestart: Bool) async throws -> Node {
        let initial = try await update(nil)
        let path = initial.tree.path(of: requested).description
        guard NodeID.split(requested.id).mount == nil else { throw SharingError.nested(path) }
        guard let node = initial.home.tree.nodes[requested.id] else { throw ATDriveError.notFound(path) }
        guard !node.isMount else { throw SharingError.alreadyShared(path) }
        guard let mode = home.mode else { throw DriveAccessError.notOpened }
        let encrypted = mode == .encrypted && !plain
        let inside = node.isFolder ? initial.home.tree.descendants(of: node.id) : []
        guard !inside.contains(where: \.isMount) else { throw SharingError.nested(path) }
        let parent = initial.home.tree.parent(of: node.id)
        let unavailable = ATDriveError.mountUnavailable(
            path: path, why: "the source or pending share couldn't be verified")
        guard initial.home.verified else { throw unavailable }
        func stage(replacing previous: (Node, ShareStage)? = nil) async throws {
            let space = try await Drive.createSpace(
                client: home.client, owner: owner, key: newShareKey(), encrypted: encrypted,
                policy: .members(publicRead: false), name: node.name, file: !node.isFolder, transfers: home.transfers,
                device: home.device, tids: home.tids)
            try await home.stageShare(space, source: node, in: parent, replacing: previous)
        }
        let snapshot: JoinedSnapshot
        switch ShareStage.lookup(source: node.id, home: initial.home, owner: owner) {
        case .new:
            try await stage()
            snapshot = try await update(initial)
        case .legacy(let info, let old):
            // Upgrade a readable pre-marker transfer before any retirement.
            let access = try home.keys.value.writable()
            let recovery = try home.keepPrivate(info, name: node.name, version: old.version, using: access)
            try await home.apply(old.begin(replacing: nil) + [recovery], using: access)
            snapshot = try await update(initial)
        case .resume: snapshot = initial
        case .unresolved: throw unavailable
        }
        guard snapshot.home.verified,
            case .resume(let mount, let operation) = ShareStage.lookup(
                source: node.id, home: snapshot.home, owner: owner)
        else { throw unavailable }
        guard let target = drive(ofMount: mount.id), let state = snapshot.mounts[mount.id], state.problem == nil,
            let destination = state.snapshot.flatMap(CompleteSnapshot.init),
            target.mode == (encrypted ? .encrypted : .plain), mount.record.transfer?.operation == target.spaceKey,
            mount.record.transfer?.writtenVersion == mount.record.version,
            snapshot.home.tree.nodes[node.id]?.cid == node.cid
        else {
            throw ATDriveError.mountUnavailable(path: path, why: "the pending share changed or couldn't be verified")
        }
        let policy = try await home.client.getSpacePolicy(target.space)
        // A failed restart may already have revoked the superseded stage.
        if policy != .personal {
            guard policy == .members(publicRead: false), try await home.client.listMembers(target.space).isEmpty else {
                throw unavailable
            }
        }
        let source = snapshot.home.tree
        let originals = node.isFolder ? source.descendants(of: node.id) : [node]
        guard !originals.contains(where: \.isMount) else {
            throw ATDriveError.mountUnavailable(path: path, why: "the source changed")
        }
        let plan = try CopyPlan(
            .share(spaceKey: target.spaceKey), existing: Array(destination.tree.nodes.values))
        let retired: [Node]
        switch try Self.resumePlan(
            for: node, originals: originals, previous: plan.previous, home: snapshot.home, destination: destination,
            policy: policy, unavailable: unavailable)
        {
        case .proceed(let kept):
            retired = kept
        case .restart:
            guard mayRestart, let info = mount.record.mount else { throw unavailable }
            // Editing a draft in place could publish stale bytes through its history.
            try await stopSharing(info)
            try await stage(replacing: (mount, operation))
            return try await share(requested, plain: plain, mayRestart: false)
        }
        let roots = (node.isFolder ? source.children(of: node.id) : [node]).map {
            CopyRequest(node: $0, parent: nil, name: $0.name)
        }
        let copies = try await copy(roots, in: source, from: home, to: target, plan: plan)
        guard let saved = CompleteSnapshot(try await target.update(destination.snapshot)),
            let ready = PublishableShare(saved), saved.snapshot.settings == destination.snapshot.settings,
            saved.tree.nodes.count == originals.count + retired.count,
            retired.allSatisfy({ saved.tree.nodes[$0.id]?.cid == $0.cid }),
            Self.verifiedCopies(originals, copies, in: saved.tree),
            let revision = snapshot.home.revision, try await home.latestRevision() == revision
        else {
            throw ATDriveError.mountUnavailable(path: path, why: "the source or its copy changed while sharing")
        }
        if node.isFolder { try await home.delete(originals, recordedAs: .shared) }
        guard let checked = ready.snapshot.revision, try await target.latestRevision() == checked else {
            throw unavailable
        }
        try await home.finishTransfer(
            removing: node, publishing: mount, in: parent, as: node.name, completion: .share(ready, operation))
        return try await current(mount)
    }

    private enum ResumePlan {
        case proceed(retired: [Node])
        case restart
    }

    /// Once any source node has been retired, its staged copy may be the only
    /// surviving version. A stale draft can then neither be published nor restarted.
    private static func resumePlan(
        for node: Node, originals: [Node], previous: [String: Node], home: DriveSnapshot,
        destination: CompleteSnapshot, policy: SpacePolicy, unavailable: ATDriveError
    ) throws -> ResumePlan {
        let source = home.tree
        let live = Set(originals.map(\.id))
        let retired: [Node] = try previous.compactMap { id, copy in
            guard source.unreadable[id] == nil else { throw unavailable }
            guard source.nodes[id] == nil else { return nil }
            guard let last = home.history.versions(of: id).last else { throw unavailable }
            switch last.record.change {
            case .shared where last.record.prev == copy.record.transfer?.sourceRevision: return copy
            case .deleted: return nil
            default: throw unavailable
            }
        }
        // The share plan validated that staged IDs match their source IDs.
        let retiredIDs = Set(retired.map(\.id))
        let unchanged = previous.allSatisfy { id, copy in
            guard let original = source.nodes[id] else { return retiredIDs.contains(id) }
            let parent = source.parent(of: id)
            let expectedParent = id == node.id || parent == node.id ? nil : parent
            return live.contains(id) && CopyPlan.matches(copy, source: original, in: expectedParent, as: original.name)
        }
        let settings = destination.snapshot.settings
        guard policy != .personal, PublishableShare(destination) != nil,
            settings?.name == node.name, settings?.file == (!node.isFolder), unchanged
        else {
            guard retired.isEmpty else { throw unavailable }
            return .restart
        }
        return .proceed(retired: retired)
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
    /// back into the drive as an ordinary file or folder. The private source and its keys
    /// stay recoverable in case an owner device writes after the final revision check.
    public func unshare(_ mount: Node) async throws {
        do {
            try Task.checkCancellation()
            try await revokeAndRestore(mount)
        } catch {
            logFailure(error, during: "Unshare drive item")
            throw error
        }
    }

    private func revokeAndRestore(_ mount: Node) async throws {
        let mount = try await current(mount)
        guard mount.isMount, let info = mount.record.mount else { throw SharingError.notShared(mount.name) }
        guard info.owner == owner else { throw SharingError.notYours(mount.name) }
        try await stopSharing(info)
        guard try homeNode(mount).record.transfer == nil else {
            throw ATDriveError.mountUnavailable(path: mount.name, why: "access revoked, but sharing has not finished")
        }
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
        // Revocation takes priority over inbox cleanup. Changing the policy drops the list,
        // so remember invitees first if available. A retry may already be personal.
        try Task.checkCancellation()
        let invitees: [String]?
        do {
            invitees = try await home.client.listMembers(info.space).map(\.did)
        } catch {
            try checkCancellation(error)
            logFailure(error, during: "List invitees before revoking access")
            invitees = nil
        }
        try Task.checkCancellation()
        try await home.client.updateSpace(info.space, policy: .personal)
        let share = Drive(client: home.client, owner: owner, space: info.space)
        let records = try await shareRecords(share)
        if !records.isEmpty {
            try await share.apply(records.map { .delete(collection: $0.collection, rkey: $0.rkey) })
        }
        if let invitees { try await withdrawInvites(invitees, from: info.space) }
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

    /// Return only confirmed policies and membership. Callers use this to decide when a
    /// share has no remaining readers, so a failed lookup must reach the caller.
    public func ownShares(in snapshot: JoinedSnapshot) async throws -> [OwnShare] {
        try await ownShares(in: snapshot, matching: Set(snapshot.mounts.keys))
    }

    /// A command acting on one item should not depend on unrelated shares being reachable.
    public func ownShares(in snapshot: JoinedSnapshot, matching ids: Set<String>) async throws -> [OwnShare] {
        do {
            try Task.checkCancellation()
            var shares: [OwnShare] = []
            for id in ids.sorted() {
                guard let state = snapshot.mounts[id], !state.readOnly, let mount = snapshot.tree.nodes[id] else {
                    continue
                }
                let path = snapshot.tree.path(of: mount)
                let policy = try await home.client.getSpacePolicy(state.space)
                try Task.checkCancellation()
                let members: [SpaceMember]
                switch policy {
                case .personal: members = []
                case .members:
                    members = try await home.client.listMembers(state.space)
                    try Task.checkCancellation()
                case .other:
                    throw ATDriveError.mountUnavailable(path: path.description, why: "unknown sharing policy")
                }
                shares.append(OwnShare(
                    mount: mount, path: path, space: state.space, mode: state.mode, policy: policy, members: members))
            }
            return shares
        } catch {
            logFailure(error, during: "Read share access")
            throw error
        }
    }

    /// Ends all sharing, for switching the drive's encryption (PLAN.md, "Encrypted and plain
    /// shares"): each share of this account's moves back into the drive and its space becomes
    /// private. Mounts of other people's shares are removed.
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

    /// Account for every source node and recheck both sides before retiring the mount.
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
        // An older share without a kind could be a folder containing one
        // same-named file. Preserve its structure instead of guessing.
        let file = snapshot.sharedFile(of: mount.id)
        let name = Self.unmountingName(mount.name)
        let previous = existing.map { tree.descendants(of: $0.id) } ?? []
        if let existing {
            guard existing.record.transfer?.writtenVersion == existing.record.version,
                existing.isFolder == (file == nil), existing.record.parent == parent
            else {
                throw ATDriveError.mountUnavailable(path: mount.name, why: "the unfinished copy changed")
            }
        }
        func joinedNode(_ node: Node) -> Node {
            Node(id: NodeID.join(mount.id, node.id), cid: node.cid, record: node.record)
        }
        let root: Node
        let copies: [String: Node]
        if let file {
            let plan = try CopyPlan(.returnFile(root: operation, mount: mount.id), existing: pending)
            let request = CopyRequest(node: joinedNode(file), parent: parent, name: name)
            copies = try await copy([request], in: joined, from: share, to: home, plan: plan)
            guard let copied = copies[file.id] else { throw ATDriveError.integrity("missing restored file") }
            root = copied
        } else {
            let plan = try CopyPlan(.returnFolder(root: operation), existing: previous)
            guard plan.previous.keys.allSatisfy({ source.tree.nodes[$0] != nil }) else {
                throw ATDriveError.mountUnavailable(path: mount.name, why: "a copied item left the share")
            }
            if let existing {
                root = existing
            } else {
                let origin = Drive.CopyOrigin(mount, operation: operation, source: mount.id)
                root = try await home.writeCopy(
                    of: .folder, in: parent, as: name, to: .create(id: operation, origin: origin))
            }
            let roots = top.map { CopyRequest(node: joinedNode($0), parent: root.id, name: $0.name) }
            copies = try await copy(roots, in: joined, from: share, to: home, plan: plan)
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
        // deleteSpace has no revision precondition. A late successful edit
        // must stay readable even if it missed this copy.
        guard let info = mount.record.mount else { throw SharingError.notShared(mount.name) }
        try await home.finishTransfer(
            removing: mount, publishing: root, in: parent, as: mount.name, completion: .unshare(info))
    }

    static func unmountingName(_ name: String) -> String { "\(name) (unsharing…)" }
}
