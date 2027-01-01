import Foundation

// A drive made of several spaces: the home drive, and the spaces mounted in it (shared folders,
// yours and other people's). Each space is its own `Drive`, with its own mode, keys, history and
// change feed; `JoinedDrive` puts them together as one tree, and sends each change to the space it
// belongs in.
//
// Node IDs are strings everywhere (the tree, sync state, the Mac's item identifiers). A home
// node's ID is its record key; a mounted node's is the mount's ID, a slash, then its record key
// in its space (`NodeID`). Record keys never hold a slash, and mounts don't nest, so that's
// unambiguous, and stays the same as long as the mount does.

/// Why sharing, or something it needs, can't happen.
public enum SharingError: Error, Equatable, CustomStringConvertible {
    /// A mount would store a space's keyring where the PDS can read it (a plain drive).
    case keyringWouldBeReadable
    /// Mounts don't nest: nothing inside a mount can be shared, and a mount can't go in another.
    case nested(String)
    /// It's shared already (it's a mount).
    case alreadyShared(String)
    /// The top of the drive can't be shared, only what's in it.
    case cantShareRoot
    /// A plain drive makes plain shares only.
    case encryptedShareFromPlainDrive
    /// Not one of yours: only its owner can change who has it.
    case notYours(String)
    /// Shared with you: its name is its owner's.
    case notYoursToRename(String)
    /// Not shared: no folder of yours there is in a space of its own.
    case notShared(String)
    /// An encrypted share's link has to carry its key (`#…`).
    case linkKeyMissing
    /// The link's key doesn't open the share: wrong, or the link was turned off.
    case linkKeyWrong
    /// The person has no sharing key: they haven't used ATDrive yet.
    case noSharingKey(String)
    /// Their sharing key changed since it was verified, or last wrapped for: check it first.
    case keyChanged(String)
    /// An encrypted share's settings say it isn't encrypted: not something its owner can do.
    case downgraded

    public var description: String {
        switch self {
        case .keyringWouldBeReadable:
            "an unencrypted drive can't hold an encrypted share's keys: the PDS could read them"
        case .nested(let path): "\(path) is inside a shared folder: shared folders can't go inside each other"
        case .alreadyShared(let path): "\(path) is already shared"
        case .cantShareRoot: "the top of the drive can't be shared: share a file or folder in it"
        case .encryptedShareFromPlainDrive:
            "your drive isn't encrypted, so it makes unencrypted shares only (`atdrive encryption on` first)"
        case .notYours(let path): "\(path) was shared with you: only its owner can change who has it"
        case .notYoursToRename(let name): "“\(name)” was shared with you: only its owner can rename it"
        case .notShared(let path): "\(path) isn't shared"
        case .linkKeyMissing: "this link is to an encrypted share, but it's missing its key (the part after #)"
        case .linkKeyWrong: "this link's key doesn't open the share: it's mistyped, or the link was turned off"
        case .noSharingKey(let who):
            "\(who) hasn't set up ATDrive yet, so there's no key to share encrypted files with; send a link instead"
        case .downgraded:
            "this share was encrypted, and its settings now say it isn't: the server may have changed them, so it isn't used"
        case .keyChanged(let who):
            "\(who)'s sharing key changed: compare verification codes (`atdrive verify`) before sharing with them"
        }
    }
}

/// Splits and joins node IDs across spaces (see the top of this file).
public enum NodeID {
    public static func join(_ mount: String?, _ rkey: String) -> String { mount.map { "\($0)/\(rkey)" } ?? rkey }

    /// The mount a node is in (`nil`: the home drive), and its record key there.
    public static func split(_ id: String) -> (mount: String?, rkey: String) {
        guard let slash = id.firstIndex(of: "/") else { return (nil, id) }
        return (String(id[..<slash]), String(id[id.index(after: slash)...]))
    }
}

/// Why a mounted space can't be read right now. Its mount is held: what was synced from it stays,
/// untouched, until it can be read again.
public enum MountProblem: Sendable, Equatable, CustomStringConvertible {
    case access(SpaceAccessProblem)
    /// This device can't open it: an encrypted share whose keys it doesn't have.
    case keys(String)
    /// Couldn't reach it (network trouble, say).
    case unreachable(String)

    public var description: String {
        switch self {
        case .access(let problem): problem.description
        case .keys(let why): why
        case .unreachable(let why): "couldn't reach it: \(why)"
        }
    }

    /// Its owner deleted it: unlike anything else, that's not a reason to keep what was synced
    /// from it (0016, "Space deletion").
    public var isDeletion: Bool { self == .access(.deleted) }
}

/// A space mounted in the drive, as last fetched.
public struct MountState: Sendable {
    public var info: MountInfo
    /// `nil` before it's been read.
    public var snapshot: DriveSnapshot?
    /// Why it couldn't be read the last time, if it couldn't.
    public var problem: MountProblem?
    /// Someone else's space: only they can change it.
    public var readOnly: Bool
    /// Its mode, once known.
    public var mode: DriveMode?

    public var space: String { info.space }
    public var owner: String { info.owner }
    /// What was synced from it stays as it is (see `MountProblem`).
    public var isHeld: Bool { problem.map { !$0.isDeletion } ?? false }
}

/// The Spaces folder (#28): what's in every space the account is in (other apps' data, and
/// spaces shared with it), read-only, at the top of the drive (`spaces.folder`). Not one of
/// ATDrive's spaces: its nodes are made from `SpaceTree`, with IDs under `SpacesFolder.id`
/// (`#spaces/<item ID>`), and their contents come from `SpaceData`. Only the drive changes it: a
/// synced folder puts back what's changed in it (`ReadOnlyFolders`), and Finder can't change it.
public struct SpacesFolder: Sendable {
    /// Its node's ID. `#` is never in a record key, so it's no record's.
    public static let id = "#spaces"

    public var settings: SpacesSettings
    /// As last read; `nil` before it's been read.
    public var snapshot: SpaceData.Snapshot?
    /// `snapshot` as files.
    public var tree: SpaceTree?
    /// Why it couldn't be read the last time, if it couldn't. What was read before stays.
    public var problem: String?
    /// When it was last read (or tried).
    public var readAt: Date?

    public init(settings: SpacesSettings) {
        self.settings = settings
    }

    /// Whether a node is the Spaces folder, or in it.
    public static func contains(_ id: String) -> Bool { id == Self.id || NodeID.split(id).mount == Self.id }

    /// The tree item a node in the folder is.
    public func item(_ id: String) -> SpaceTree.Item? {
        guard NodeID.split(id).mount == Self.id else { return nil }
        return tree?.items[NodeID.split(id).rkey]
    }

    /// Its nodes, the folder named `name`: `nil` before it's been read.
    ///
    /// A node's `cid` changes whenever anything shown about it does (contents, name, badge, date),
    /// as that's what Finder's enumerators compare. A folder's date is the newest of what's in
    /// it.
    func nodes(named name: String) -> [Node]? {
        guard let tree else { return nil }
        // Each folder's newest date, from the records and blobs inside it, at any depth.
        var newest: [String: Date] = [:]
        for item in tree.items.values where !item.isFolder {
            guard let date = item.date else { continue }
            var parent = item.parent
            while let id = parent {
                if newest[id].map({ $0 < date }) ?? true { newest[id] = date }
                parent = tree.items[id]?.parent
            }
            if newest[Self.id].map({ $0 < date }) ?? true { newest[Self.id] = date }
        }
        let undated = Date(timeIntervalSince1970: 0)
        func node(_ id: String, _ record: NodeRecord, version: String) -> Node {
            Node(id: id, cid: "\(version)|\(record.name)|\(record.createdAt)", record: record)
        }
        let top = newest[Self.id] ?? undated
        var nodes = [
            node(Self.id, NodeRecord(name: name, parent: nil, kind: .folder, createdAt: top), version: "spaces")
        ]
        for item in tree.items.values {
            let date = (item.isFolder ? newest[item.id] : item.date) ?? undated
            let record = NodeRecord(
                name: item.name, parent: item.parent.map { NodeID.join(Self.id, $0) } ?? Self.id,
                kind: item.isFolder ? .folder : .file, size: item.size, sha256: item.sha256,
                createdAt: date, modifiedAt: date)
            nodes.append(
                node(NodeID.join(Self.id, item.id), record, version: "\(item.contentVersion)|\(item.unreadable ?? "")"))
        }
        return nodes
    }

    /// The folder's name in the drive: as set, or numbered if a folder of yours has it.
    static func name(_ wanted: String, besides home: DriveTree) -> String {
        let taken = Set(home.children(of: nil).map(\.name))
        var name = wanted
        var counter = 2
        while taken.contains(name) {
            name = "\(wanted) (\(counter))"
            counter += 1
        }
        return name
    }
}

/// The drive as last fetched, every space in it: the home drive, and each mount.
public struct JoinedSnapshot: Sendable {
    public private(set) var home: DriveSnapshot
    /// By mount ID.
    public private(set) var mounts: [String: MountState]
    /// The Spaces folder, while it's on (`spaces.enabled`).
    public private(set) var spaces: SpacesFolder?
    /// Every space's files and folders, joined at their mounts, by node ID (`NodeID`).
    public private(set) var tree: DriveTree

    public init(home: DriveSnapshot, mounts: [String: MountState] = [:], spaces: SpacesFolder? = nil) {
        self.home = home
        self.mounts = mounts
        self.spaces = spaces
        tree = Self.join(home.tree, mounts, spaces: spaces)
    }

    /// The home drive's revision: `nil` if it's gone.
    public var revision: String? { home.revision }

    /// Where every space is: the home drive's revision, then each mount's (`id=rev`), in order.
    /// It moves whenever any of them does: the Mac's sync anchor. `nil` if the home drive is gone.
    public var anchor: String? {
        guard let revision else { return nil }
        let mounted = mounts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.snapshot?.revision ?? "-")" }
        // The folder's name is in it too: renaming it is a change.
        let folder = spaces.map { ["\(SpacesFolder.id)=\($0.tree?.anchor ?? "-")/\($0.settings.folder)"] } ?? []
        return ([revision] + mounted + folder).joined(separator: " ")
    }
    public var settings: DriveSettings? { home.settings }
    public var listedAt: Date { home.listedAt }

    /// Mounts whose contents are held (see `MountProblem`), by ID.
    public var held: Set<String> { Set(mounts.filter { $0.value.isHeld }.keys) }

    /// Chunks the drive's own spaces already have (their CIDs), for `upload`'s `known`. Blobs are
    /// the account's, so one in any of its spaces needn't be uploaded again.
    public var chunkCIDs: Set<String> {
        mounts.values.filter { !$0.readOnly }.reduce(home.chunkCIDs) { $0.union($1.snapshot?.chunkCIDs ?? []) }
    }

    /// The mount state of the space a node is in (`nil` for the home drive).
    public func mount(of id: String) -> MountState? { NodeID.split(id).mount.flatMap { mounts[$0] } }

    /// The snapshot of the space a path is in, and the path's node there: for history, which is per
    /// space. `nil` for a path in a mount that hasn't been read.
    public func locate(_ path: DrivePath) throws -> (mount: String?, snapshot: DriveSnapshot, node: Node?)? {
        let node = try tree.locate(path)
        guard let node else { return (nil, home, nil) }
        let (mount, rkey) = NodeID.split(node.id)
        guard let mount else { return (nil, home, home.tree.nodes[rkey]) }
        guard let snapshot = mounts[mount]?.snapshot else { return nil }
        return (mount, snapshot, snapshot.tree.nodes[rkey])
    }

    /// The drive as it was at `date`, every space at that moment, joined at today's mounts.
    public func tree(at date: Date) -> DriveTree {
        let homePast = home.tree(at: date)
        var past = mounts
        for (id, state) in mounts {
            if let snapshot = state.snapshot { past[id]?.snapshot = snapshot.replacingTree(snapshot.tree(at: date)) }
        }
        return Self.join(homePast, past, spaces: spaces)
    }

    /// The file a share of one file holds, as its space has it: `nil` for a folder's share.
    public func sharedFile(of mount: String) -> Node? { mounts[mount].flatMap(Self.sharedFile) }

    static func sharedFile(_ state: MountState) -> Node? {
        guard let snapshot = state.snapshot, snapshot.settings?.file == true else { return nil }
        let top = snapshot.tree.children(of: nil)
        guard top.count == 1, let file = top.first, !file.isFolder else { return nil }
        return file
    }

    /// A share of one file as the joined tree shows it: the file, where the mount is, under the
    /// mount's ID and name, with the mount's info. Its `cid` changes when either does.
    static func fileView(mount: Node, file: Node) -> Node {
        var record = file.record
        record.name = mount.name
        record.parent = mount.record.parent
        record.mount = mount.record.mount
        record.createdAt = mount.record.createdAt
        return Node(id: mount.id, cid: "\(mount.cid)+\(file.cid)", record: record)
    }

    /// The name its owner gives a share: the shared file's, or a shared folder's (its settings).
    /// `nil` if it hasn't been read, or the name isn't one a file can have.
    static func ownersName(_ state: MountState) -> String? {
        let name = sharedFile(state)?.name ?? state.snapshot?.settings?.name
        guard let name, (try? DrivePath.validate(name: name)) != nil else { return nil }
        return name
    }

    /// What other people's shares are called in this drive, by mount ID: only their owners name
    /// them, so each is shown under its owner's name for it, numbered if something beside it
    /// has that name (`name (2)`). The name the mount record keeps is used only until the share
    /// has been read. Your own shares are as you named them.
    static func sharedNames(_ home: DriveTree, _ mounts: [String: MountState]) -> [String: String] {
        let named = mounts.compactMap { id, state -> (id: String, name: String)? in
            guard state.readOnly, home.nodes[id] != nil, let name = ownersName(state) else { return nil }
            return (id, name)
        }.sorted { $0.id < $1.id }
        var names: [String: String] = [:]
        var taken: [String?: Set<String>] = [:]
        // Named here, or not shown at all (deleted by their owners): their names aren't taken.
        let free = Set(named.map(\.id)).union(mounts.filter { $0.value.problem?.isDeletion == true }.keys)
        for (id, wanted) in named {
            let parent = home.parent(of: id)
            if taken[parent] == nil {
                taken[parent] = Set(home.children(of: parent).filter { !free.contains($0.id) }.map(\.name))
            }
            var name = wanted
            var counter = 2
            while taken[parent]!.contains(name) {
                name = "\(wanted) (\(counter))"
                counter += 1
            }
            taken[parent]!.insert(name)
            names[id] = name
        }
        return names
    }

    /// A mount under another name: its `cid` changes with the name, so Finder sees the change.
    static func renamed(_ mount: Node, _ name: String?) -> Node {
        guard let name, name != mount.name else { return mount }
        var record = mount.record
        record.name = name
        return Node(id: mount.id, cid: "\(mount.cid)|\(name)", record: record)
    }

    /// The home tree with each mount's tree inside its mount node; a share of one file is that
    /// file (`fileView`), and a share whose space was deleted is gone. A held mount keeps what it
    /// had (read-only, it can't be changed anyway); one that was never read is an unreadable
    /// record, so nothing that came from it is taken for deleted, here or by the Mac. Other
    /// people's shares have their owners' names (`sharedNames`).
    static func join(_ home: DriveTree, _ mounts: [String: MountState], spaces: SpacesFolder? = nil) -> DriveTree {
        let names = sharedNames(home, mounts)
        var nodes: [Node] = []
        var unreadable = Array(home.unreadable.values)
        var folders: [(String, DriveTree)] = []
        var count = home.nodes.count
        // Decide the fate of each mount once, before appending any children.
        // A single-file share replaces the mount itself and has no subtree.
        nodes.reserveCapacity(count)
        for mount in home.nodes.values {
            let id = mount.id
            guard let state = mounts[id] else {
                nodes.append(mount)
                continue
            }
            if state.problem?.isDeletion == true { continue }
            guard let tree = state.snapshot?.tree else {
                if state.isHeld {
                    unreadable.append(UnreadableNode(id: id, cid: mount.cid, reason: .unavailable, value: nil))
                } else {
                    nodes.append(mount)
                }
                continue
            }
            let displayed = renamed(mount, names[id])
            if let file = sharedFile(state) {
                nodes.append(fileView(mount: displayed, file: file))
            } else {
                nodes.append(displayed)
                folders.append((id, tree))
                count += tree.nodes.count
            }
        }
        nodes.reserveCapacity(count)
        if let spaces {
            if let folder = spaces.nodes(named: SpacesFolder.name(spaces.settings.folder, besides: home)) {
                nodes += folder
            } else {
                // Never read: like a share that can't be read, nothing in it is taken for gone.
                unreadable.append(UnreadableNode(id: SpacesFolder.id, cid: "spaces", reason: .unavailable, value: nil))
            }
        }
        for (id, tree) in folders.sorted(by: { $0.0 < $1.0 }) {
            for node in tree.nodes.values {
                var record = node.record
                record.parent = tree.parent(of: node.id).map { NodeID.join(id, $0) } ?? id
                nodes.append(Node(id: NodeID.join(id, node.id), cid: node.cid, record: record))
            }
            unreadable += tree.unreadable.values.map {
                UnreadableNode(id: NodeID.join(id, $0.id), cid: $0.cid, reason: $0.reason, value: $0.value)
            }
        }
        return DriveTree(nodes, unreadable: unreadable)
    }
}

extension DriveSnapshot {
    /// The same, with another tree: for a point in the past.
    func replacingTree(_ tree: DriveTree) -> DriveSnapshot {
        var copy = self
        copy.setTree(tree)
        return copy
    }
}

/// The home drive and the spaces mounted in it, as one drive. Reading joins their trees
/// (`JoinedSnapshot`); writing goes to the space a node is in. Other people's spaces are read
/// with a credential (`SpaceAccess`) and are read-only.
public final class JoinedDrive: Sendable {
    public let home: Drive
    /// How other accounts' spaces are read; `nil`: they can't be (they're held).
    public let access: SpaceAccess?
    let opened = Locked<[String: Opened]>([:])
    /// What `pendingShares` last read of the inbox, so the next call reads only what changed.
    let inboxState = Locked<InboxState?>(nil)
    /// The last snapshot `update` made: where writes find the nodes they move or delete.
    private let latest = Locked<JoinedSnapshot?>(nil)
    var latestSnapshot: JoinedSnapshot? { latest.value }
    /// What the Spaces folder shows; `nil` while it's off.
    private let spacesSettings: Locked<SpacesSettings?>
    /// Reads it, once it's on.
    private let spaceData = Locked<SpaceData?>(nil)
    /// Reading every space costs a request or two each: `update`s that come within this long of
    /// one that read them use what it read.
    public static let spacesReuse: TimeInterval = 5

    struct Opened: Sendable {
        var info: MountInfo
        var drive: Drive
        var readOnly: Bool
    }

    /// `spaces`: what the Spaces folder shows (`LocalConfig.spaces`); `nil` while it's off.
    public init(home: Drive, access: SpaceAccess?, spaces: SpacesSettings? = nil) {
        self.home = home
        self.access = access
        spacesSettings = Locked(spaces)
    }

    /// Turns the Spaces folder on (with what it shows) or off (`nil`), from the next `update`.
    public func showSpaces(_ settings: SpacesSettings?) {
        spacesSettings.update { $0 = settings }
    }

    public var owner: String { home.owner }
    public var space: String { home.space }
    public var client: XRPCClient { home.client }
    public var mode: DriveMode? { home.mode }
    public var keyring: Keyring? { home.keyring }
    public var identity: DeviceIdentity? { home.identity }
    public var accessProblem: DriveAccessError? { home.accessProblem }

    // MARK: Reading

    /// Brings every space up to date: the home drive, then each mount in it. A mount that can't
    /// be read keeps what it had, and says why (`MountState.problem`).
    public func update(_ snapshot: JoinedSnapshot?, now: Date = Date()) async throws -> JoinedSnapshot {
        let home = try await self.home.update(snapshot?.home, now: now)
        var mounts: [String: MountState] = [:]
        let mountNodes = home.tree.nodes.values.filter(\.isMount).sorted { $0.id < $1.id }
        let sharingKeys = home.settings?.sharingKeyPair(encrypted: self.home.mode == .encrypted)
        for node in mountNodes {
            guard let info = node.record.mount else { continue }
            let previous = snapshot?.mounts[node.id].flatMap { $0.space == info.space ? $0 : nil }
            try Task.checkCancellation()
            mounts[node.id] = try await updateMount(
                node.id, info: info, previous: previous, sharingKeys: sharingKeys, now: now)
        }
        opened.update { $0 = $0.filter { mounts[$0.key] != nil } }
        let spaces = try await updateSpaces(snapshot?.spaces)
        try Task.checkCancellation()
        let joined = JoinedSnapshot(home: home, mounts: mounts, spaces: spaces)
        latest.update { $0 = joined }
        return joined
    }

    /// The Spaces folder now: read again, unless it just was. If it can't be, what was read
    /// before stays, with why.
    private func updateSpaces(_ previous: SpacesFolder?) async throws -> SpacesFolder? {
        guard let settings = spacesSettings.value, let access else { return nil }
        var folder = previous ?? SpacesFolder(settings: settings)
        if folder.settings == settings, let readAt = folder.readAt, Date().timeIntervalSince(readAt) < Self.spacesReuse
        {
            return folder
        }
        folder.settings = settings
        let data = spaceData.update { existing in
            if let existing { return existing }
            let made = SpaceData(client: home.client, account: owner, access: access)
            existing = made
            return made
        }
        do {
            let read = try await data.update(folder.snapshot, settings: settings)
            folder.snapshot = read
            folder.tree = read.tree
            folder.problem = nil
        } catch {
            try checkCancellation(error)
            logFailure(error, during: "Refresh Spaces folder")
            folder.problem = String(describing: error)
        }
        folder.readAt = Date()
        return folder
    }

    /// What a file in the Spaces folder holds.
    private func spacesContents(_ node: Node) async throws -> Data {
        guard let item = latest.value?.spaces?.item(node.id), let data = spaceData.value else {
            throw ATDriveError.notFound(node.name)
        }
        return try await data.contents(of: item)
    }

    /// The whole drive, every space, fetched from scratch.
    public func tree() async throws -> DriveTree { try await update(nil).tree }

    private func updateMount(
        _ id: String, info: MountInfo, previous: MountState?, sharingKeys: SharingKeyPair?, now: Date
    ) async throws -> MountState {
        let readOnly = info.owner != owner
        var state = previous ?? MountState(info: info, readOnly: readOnly)
        state.info = info
        state.readOnly = readOnly
        let started = Date()
        do {
            var drive = try await open(id, info, sharingKeys: sharingKeys)
            var snapshot = try await drive.update(state.snapshot, now: now)
            if readOnly, drive.mode == .encrypted,
                snapshot.tree.unreadable.values.contains(where: { $0.reason == .missingKey })
            {
                // Sealed with a key this device doesn't have yet: its owner added one (after
                // removing someone, say). The keyring is fetched again.
                opened.update { $0[id] = nil }
                drive = try await open(id, info, sharingKeys: sharingKeys)
                snapshot = try await drive.update(nil, now: now)
            }
            if readOnly, let credentials = drive.client.credentials,
                snapshot.revision == nil || snapshot.revision != state.snapshot?.revision
            {
                // Something new, or nothing at all: taken only if the host still lets this reader
                // in. A credential isn't revoked when its holder is removed, the link is turned
                // off or the space is deleted; it reads until it expires (up to 10 minutes). So
                // the host is asked again (`SpaceDeleted`, `SpaceNotFound`), unless it said yes
                // during this update.
                try await credentials.confirm(since: started)
            }
            state.mode = drive.mode
            if readOnly, let mismatch = snapshot.mismatch {
                // Read with a credential, the MAC'd commit is what vouches for the records.
                state.problem = .unreachable("its records don't match its signed commit (\(mismatch))")
                return state
            }
            guard snapshot.revision != nil else {
                // No repo: the space is gone, or (with a credential) it says nothing. Never empty.
                state.problem = .access(.notShared)
                opened.update { $0[id] = nil }
                return state
            }
            state.snapshot = snapshot
            state.problem = nil
        } catch {
            try checkCancellation(error)
            logFailure(error, during: "Refresh mounted space")
            opened.update { $0[id] = nil }
            if let access = SpaceAccessProblem(error) {
                state.problem = .access(access)
                if access == .deleted { state.snapshot = nil }
            } else if let keys = error as? DriveAccessError {
                state.problem = .keys(keys.description)
            } else if let sharing = error as? SharingError {
                state.problem = .keys(sharing.description)
            } else {
                state.problem = .unreachable("\(error)")
            }
        }
        return state
    }

    /// The `Drive` for a mounted space, opened: its mode from its settings, and an encrypted one's
    /// keys from the mount (yours), or else from its link or member record (`keyring(for:)`).
    func open(_ id: String, _ info: MountInfo, sharingKeys: SharingKeyPair?) async throws -> Drive {
        if let opened = opened.value[id], opened.info == info { return opened.drive }
        let readOnly = info.owner != owner
        let client: XRPCClient
        if readOnly {
            guard let access else { throw MountUnavailable() }
            client = try await access.credentials(for: info.space).client
        } else {
            client = home.client
        }
        let probe = Drive(client: client, owner: info.owner, space: info.space)
        guard let settings = try await probe.settingsRecord(markers: false) else {
            throw XRPCError(
                method: "com.atproto.space.listRecords", status: 400, body: Data(#"{"error":"SpaceNotFound"}"#.utf8))
        }
        let encrypted = settings.value.flatMap(SealedRecord.init) != nil
        if !encrypted, info.mustBeEncrypted {
            // An encrypted share whose settings now read plain: the PDS changed them. Writing
            // or reading it as plain would leak, or take the PDS's records for the owner's.
            throw SharingError.downgraded
        }
        var keyring: Keyring?
        if encrypted {
            if let own = info.spaceKeyring {
                keyring = own
            } else {
                keyring = try await self.keyring(for: info, client: client, sharingKeys: sharingKeys)
            }
        }
        let drive = Drive(
            client: client, owner: info.owner, space: info.space, transfers: home.transfers, device: home.device,
            tids: home.tids, identity: home.identity, mode: encrypted ? .encrypted : .plain, keyring: keyring)
        opened.update { $0[id] = Opened(info: info, drive: drive, readOnly: readOnly) }
        return drive
    }

    /// An encrypted share's keyring, for a mount that doesn't hold it: from its link record, with
    /// the link key in the mount. (Member records are read in `Sharing.swift`.)
    func keyring(for info: MountInfo, client: XRPCClient, sharingKeys: SharingKeyPair?) async throws -> Keyring {
        if let linkKey = info.linkKey {
            return try await ShareLink.keyring(
                space: info.space, owner: info.owner, linkKey: linkKey.data, client: client)
        }
        guard let sharingKeys else { throw SharingError.linkKeyMissing }
        let verified: Data?
        do {
            verified = try await verifiedKeys()[info.owner]
        } catch {
            try checkCancellation(error)
            logFailure(error, during: "Read verified owner key")
            verified = nil
        }
        return try await MemberKeys.keyring(
            space: info.space, owner: info.owner, me: owner, keys: sharingKeys, client: client,
            resolver: access?.resolver, verifiedOwnerKey: verified)
    }

    struct MountUnavailable: Error, CustomStringConvertible {
        var description: String { "other people's shares can't be read here" }
    }

    // MARK: Writing

    /// Where a new child of `parent` goes: its space's drive and its parent there.
    private func place(_ parent: String?, path: @autoclosure () -> String) throws -> (Drive, String?, mount: String?) {
        guard let parent else { return (home, nil, nil) }
        if SpacesFolder.contains(parent) { throw ATDriveError.inSpaces(path: path()) }
        let (mount, rkey) = NodeID.split(parent)
        if let mount { return (try writable(mount, path: path()), rkey, mount) }
        if let opened = opened.value[parent] {
            guard !opened.readOnly else { throw ATDriveError.readOnly(path: path(), owner: opened.info.owner) }
            return (opened.drive, nil, parent)
        }
        if let state = latest.value?.mounts[parent] {
            if state.readOnly { throw ATDriveError.readOnly(path: path(), owner: state.owner) }
            throw ATDriveError.mountUnavailable(path: path(), why: state.problem?.description ?? "it can't be read")
        }
        return (home, parent, nil)
    }

    func writable(_ mount: String, path: String) throws -> Drive {
        if let opened = opened.value[mount] {
            guard !opened.readOnly else { throw ATDriveError.readOnly(path: path, owner: opened.info.owner) }
            return opened.drive
        }
        let state = latest.value?.mounts[mount]
        if let state, state.readOnly { throw ATDriveError.readOnly(path: path, owner: state.owner) }
        throw ATDriveError.mountUnavailable(path: path, why: state?.problem?.description ?? "it can't be read")
    }

    /// The drive a node is in, and the node as that drive knows it. A share of one file is its
    /// mount, in the home drive (`content` has the file).
    private func local(_ node: Node, writing: Bool) throws -> (Drive, Node, mount: String?) {
        if SpacesFolder.contains(node.id) { throw ATDriveError.inSpaces(path: node.name) }
        let (mount, rkey) = NodeID.split(node.id)
        guard let mount else { return (home, try homeNode(node), nil) }
        let drive = try self.drive(of: mount, path: node.name, writing: writing)
        var record = node.record
        if record.parent == mount {
            record.parent = nil
        } else if let parent = record.parent {
            record.parent = NodeID.split(parent).rkey
        }
        return (drive, Node(id: rkey, cid: node.cid, record: record), mount)
    }

    /// A mount as the joined tree shows it: a share of one file as the file.
    func view(of mount: Node) -> Node {
        guard mount.record.kind == .mount, let file = latest.value?.sharedFile(of: mount.id) else { return mount }
        return JoinedSnapshot.fileView(mount: mount, file: file)
    }

    /// Where a node's contents are: for a share of one file, the file in its space.
    private func content(_ node: Node, writing: Bool) throws -> (Drive, Node, mount: String?) {
        guard node.isMount, !node.isFolder, NodeID.split(node.id).mount == nil else {
            return try local(node, writing: writing)
        }
        let drive = try self.drive(of: node.id, path: node.name, writing: writing)
        guard let file = latest.value?.sharedFile(of: node.id) else {
            throw ATDriveError.mountUnavailable(path: node.name, why: "it can't be read")
        }
        return (drive, file, node.id)
    }

    private func drive(of mount: String, path: String, writing: Bool) throws -> Drive {
        if writing { return try writable(mount, path: path) }
        guard let opened = opened.value[mount] else {
            throw ATDriveError.mountUnavailable(
                path: path, why: latest.value?.mounts[mount]?.problem?.description ?? "it can't be read")
        }
        return opened.drive
    }

    func global(_ node: Node, in mount: String?) -> Node {
        guard let mount else { return node }
        var record = node.record
        record.parent = record.parent.map { NodeID.join(mount, $0) } ?? mount
        return Node(id: NodeID.join(mount, node.id), cid: node.cid, record: record)
    }

    @discardableResult
    public func createFolder(named name: String, in parent: String?) async throws -> Node {
        let (drive, local, mount) = try place(parent, path: name)
        return global(try await drive.createFolder(named: name, in: local), in: mount)
    }

    /// Uploads a file into `parent`'s space (see `Drive.upload`). Replacing a file in another
    /// space (it moved there too) uploads it there, and deletes the old one.
    @discardableResult
    public func upload(
        _ file: URL, as name: String, in parent: String?, replacing existing: Node? = nil, modified: Date? = nil,
        known: Set<String> = [], progress: Drive.Progress? = nil
    ) async throws -> Node {
        if let existing, existing.isMount, !existing.isFolder {
            return try await uploadShared(
                file, as: name, in: parent, replacing: existing, modified: modified, known: known, progress: progress)
        }
        let (drive, localParent, mount) = try place(parent, path: name)
        var replacing: Node?
        var stale: Node?
        if let existing {
            let (existingDrive, node, _) = try local(existing, writing: true)
            if existingDrive === drive { replacing = node } else { stale = existing }
        }
        let written = try await drive.upload(
            file, as: name, in: localParent, replacing: replacing, modified: modified, known: known, progress: progress)
        if let stale { try await delete([stale]) }
        return global(written, in: mount)
    }

    /// New contents for a share of one file: they go to the file in its space (keeping its name
    /// there), and the share is moved or renamed if `parent` or `name` say so.
    private func uploadShared(
        _ file: URL, as name: String, in parent: String?, replacing existing: Node, modified: Date?,
        known: Set<String>, progress: Drive.Progress?
    ) async throws -> Node {
        let (drive, inner, _) = try content(existing, writing: true)
        let written = try await drive.upload(
            file, as: inner.name, in: nil, replacing: inner, modified: modified, known: known, progress: progress)
        var mount = try homeNode(existing)
        if parent != existing.record.parent || name != existing.name {
            mount = try await home.move(mount, to: parent, as: name)
        }
        return JoinedSnapshot.fileView(mount: mount, file: written)
    }

    /// Renames and/or moves a node. Within a space it's a move; between two (into or out of a
    /// shared folder of yours) it's a copy, then a delete, and it gets a new ID.
    ///
    /// Someone else's share can go anywhere in this drive, but keeps its name: its owner's
    /// (`JoinedSnapshot.sharedNames`). Renaming a share of yours renames it for everyone who has
    /// it.
    @discardableResult
    public func move(_ node: Node, to parent: String?, as name: String) async throws -> Node {
        do {
            return try await move(node, to: parent, as: name, scope: .allowCopy)
        } catch {
            logFailure(error, during: "Move drive node")
            throw error
        }
    }

    /// Sync handles each child independently. It must never recursively publish a source tree.
    func moveWithinSpace(_ node: Node, to parent: String?, as name: String) async throws -> Node {
        try await move(node, to: parent, as: name, scope: .sameSpace)
    }

    private enum MoveScope { case sameSpace, allowCopy }

    private func move(_ node: Node, to parent: String?, as name: String, scope: MoveScope) async throws -> Node {
        try Task.checkCancellation()
        if node.isMount, let info = node.record.mount, info.owner != owner {
            let shown = latest.value?.tree.nodes[node.id]?.name ?? node.name
            guard name == shown else { throw SharingError.notYoursToRename(shown) }
        }
        let (source, local, _) = try self.local(node, writing: true)
        let (target, localParent, targetMount) = try place(parent, path: name)
        if source === target {
            let moved = global(try await source.move(local, to: localParent, as: name), in: targetMount)
            if node.isMount, node.record.mount?.owner == owner { await nameShare(node.id, name) }
            return node.isMount ? view(of: moved) : moved
        }
        guard case .allowCopy = scope else { throw ATDriveError.integrity("a sync move cannot cross spaces") }
        guard !node.isMount else { throw SharingError.nested(name) }
        let tree = node.isFolder ? (latest.value?.tree ?? DriveTree([])) : DriveTree([node])
        let inside = node.isFolder ? tree.descendants(of: node.id) : []
        guard !inside.contains(where: \.isMount) else { throw SharingError.nested(name) }
        let doomed = try (inside + [node]).map { try self.local($0, writing: true).1 }
        let root = CopyRequest(node: node, parent: localParent, name: name)
        let copies = try await copy([root], in: tree, from: source, to: target, plan: .move)
        guard let copied = copies[local.id] else { throw ATDriveError.integrity("missing moved root") }
        try await source.delete(doomed)
        return global(copied, in: targetMount)
    }

    /// A share of this account's gets `name` in its space too, so everyone who has it sees it
    /// under that name: the shared file's name, or a shared folder's (in its settings). If the
    /// share can't be written now, they see the old name until it's renamed again.
    private func nameShare(_ mount: String, _ name: String) async {
        guard !Task.isCancelled, let share = opened.value[mount]?.drive, let state = latest.value?.mounts[mount],
            let snapshot = state.snapshot, !state.readOnly
        else { return }
        do {
            if let file = JoinedSnapshot.sharedFile(state) {
                guard file.name != name else { return }
                try await share.move(file, to: nil, as: name)
            } else if snapshot.settings?.name != name {
                try await share.rename(to: name)
            }
        } catch {
            // The mount move has committed. Retrying it cannot fix the secondary rename.
            logFailure(error, during: "Rename share after moving mount")
        }
    }

    struct CopyRequest {
        let node: Node
        let parent: String?
        let name: String
    }

    /// Return a complete index only after every write succeeds. Keep traversal state
    /// local to this pass, never in a caller's callback or across retries.
    func copy(
        _ roots: [CopyRequest], in tree: DriveTree, from source: Drive, to target: Drive, plan: CopyPlan
    ) async throws -> [String: Node] {
        var pending = Array(roots.reversed())
        var copies: [String: Node] = [:]
        while let request = pending.popLast() {
            try Task.checkCancellation()
            let original = try local(request.node, writing: false).1
            let decision = try plan.decide(original, in: request.parent, as: request.name)
            let written = try await target.perform(decision, copying: original, from: source, at: request)
            copies[original.id] = written
            if request.node.isFolder {
                let children = tree.children(of: request.node.id)
                pending.append(contentsOf: children.reversed().lazy.map {
                    CopyRequest(node: $0, parent: written.id, name: $0.name)
                })
            }
        }
        return copies
    }

    @discardableResult
    public func restore(_ node: Node) async throws -> Node {
        let (drive, local, mount) = try self.local(node, writing: true)
        return global(try await drive.restore(local), in: mount)
    }

    /// Deletes nodes, each in its space. A mount's deletion removes the mount only: the space and
    /// what's in it stay (so anything inside a mount deleted with it is left alone).
    public func delete(_ nodes: [Node]) async throws {
        let mounts = Set(nodes.filter(\.isMount).map(\.id))
        // A share of yours deleted stops being shared (it stays restorable from the trash, and
        // unshared): otherwise nothing would list it, and its link would go on working.
        for node in nodes where node.isMount && node.record.mount?.owner == owner {
            if let info = node.record.mount { try await stopSharing(info) }
        }
        var bySpace: [String?: (Drive, [Node])] = [:]
        for node in nodes {
            if let mount = NodeID.split(node.id).mount, mounts.contains(mount) { continue }
            let (drive, local, mount) = try self.local(node, writing: true)
            bySpace[mount, default: (drive, [])].1.append(local)
        }
        for (_, (drive, nodes)) in bySpace.sorted(by: { ($0.key ?? "") < ($1.key ?? "") }) {
            try await drive.delete(nodes)
        }
    }

    public func read(
        _ node: Node, previous: URL? = nil, progress: Drive.Progress? = nil, into write: (Data) throws -> Void
    )
        async throws
    {
        if SpacesFolder.contains(node.id) { return try write(try await spacesContents(node)) }
        let (drive, local, _) = try content(node, writing: false)
        try await drive.read(local, previous: previous, progress: progress, into: write)
    }

    public func download(_ node: Node, to destination: URL, previous: URL? = nil, progress: Drive.Progress? = nil)
        async throws
    {
        if SpacesFolder.contains(node.id) {
            try await spacesContents(node).write(to: destination, options: .atomic)
            return
        }
        let (drive, local, _) = try content(node, writing: false)
        try await drive.download(local, to: destination, previous: previous, progress: progress)
    }

    public func isUnchanged(_ file: URL, comparedTo node: Node) throws -> Bool {
        try home.isUnchanged(file, comparedTo: node)
    }

    // MARK: History, per space

    /// Settles races in every space this account writes (see `Drive.settleRaces`).
    public func settleRaces(in snapshot: JoinedSnapshot, now: Date = Date()) async throws -> [Drive.SettledRace] {
        try await settleRaces(in: snapshot, since: Settlement(), now: now).races
    }

    /// Only revisions actually examined. A read after a repair can already
    /// contain an unrelated writer's next change.
    public struct Settlement: Sendable {
        fileprivate var revisions: [String: String] = [:]
        public init() {}
    }

    /// Both Finder and folder sync use this after a fetch. Rebuild the cursor
    /// from writable, available spaces so a returning mount gets checked again.
    public func settleRaces(in snapshot: JoinedSnapshot, since previous: Settlement, now: Date = Date())
        async throws -> (checked: Settlement, races: [Drive.SettledRace])
    {
        var checked = Settlement()
        var settled: [Drive.SettledRace] = []
        guard let revision = snapshot.revision else { return (checked, settled) }
        if previous.revisions[home.space] != revision {
            settled = try await home.settleRaces(in: snapshot.home, now: now)
        }
        checked.revisions[home.space] = revision
        for (id, state) in snapshot.mounts.sorted(by: { $0.key < $1.key }) where !state.readOnly && state.problem == nil
        {
            guard let mounted = state.snapshot, let revision = mounted.revision,
                let opened = opened.value[id], !opened.readOnly, opened.info.space == state.space,
                checked.revisions[state.space] == nil
            else { continue }
            if previous.revisions[state.space] != revision {
                settled += try await opened.drive.settleRaces(in: mounted, now: now).map { race in
                    var race = race
                    race.node = NodeID.join(id, race.node)
                    race.written = global(race.written, in: id)
                    return race
                }
            }
            checked.revisions[state.space] = revision
        }
        return (checked, settled)
    }

    /// Prunes the history of every space this account writes (see `Drive.prune`).
    public func prune(_ snapshot: JoinedSnapshot, now: Date = Date()) async throws -> Int {
        var pruned = try await home.prune(snapshot.home, now: now)
        for (id, state) in snapshot.mounts.sorted(by: { $0.key < $1.key }) where !state.readOnly && state.problem == nil
        {
            guard let mounted = state.snapshot, let drive = opened.value[id]?.drive else { continue }
            pruned += try await drive.prune(mounted, now: now)
        }
        return pruned
    }

    /// Mounts `info`'s space in the home drive, as `name` in `parent` (a home folder: mounts
    /// don't nest). Returns the mount node.
    @discardableResult
    public func mount(_ info: MountInfo, named name: String, in parent: String?) async throws -> Node {
        if let parent, SpacesFolder.contains(parent) { throw ATDriveError.inSpaces(path: name) }
        if let parent,
            NodeID.split(parent).mount != nil || opened.value[parent] != nil
                || latest.value?.mounts[parent] != nil
        {
            throw SharingError.nested(name)
        }
        return try await home.createMount(info, named: name, in: parent)
    }

    /// The drive of a mount, opened (for history and sharing commands).
    public func drive(ofMount id: String) -> Drive? { opened.value[id]?.drive }

    /// The drive a node is in, and its record key there.
    public func space(of id: String) -> (drive: Drive, rkey: String)? {
        let (mount, rkey) = NodeID.split(id)
        guard let mount else { return (home, rkey) }
        return opened.value[mount].map { ($0.drive, rkey) }
    }
}

private extension Drive {
    func perform(
        _ decision: CopyPlan.Decision, copying original: Node, from source: Drive, at request: JoinedDrive.CopyRequest
    ) async throws -> Node {
        let write: CopyPlan.Write
        switch decision {
        case .reuse(let previous): return previous
        case .write(let destination): write = destination
        case .allocateChild(let origin): write = .create(id: tids.next(), origin: origin)
        }
        return try await writeCopy(
            of: .node(original, from: source), in: request.parent, as: request.name, to: write)
    }
}
