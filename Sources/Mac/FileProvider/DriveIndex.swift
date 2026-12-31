import ATDriveCore
import ATDriveMacSupport
import FileProvider
import Foundation
import os

/// The extension's view of the drive: the latest tree, plus the last few trees by revision so
/// enumerators can report "what changed since revision X" by comparing two snapshots.
///
/// The repo revisions (TIDs that move on every write), the home drive's and each mounted space's,
/// together make the File Provider sync anchor (`JoinedSnapshot.anchor`).
/// The drive is kept current with its change feed (`Drive.update`): one small request when
/// nothing changed, and only what changed otherwise.
actor DriveIndex {
    private var cachedDrive: JoinedDrive?
    /// The drive as last fetched, every record included: the home drive and each mounted space.
    private var snapshot: JoinedSnapshot?
    private var settlement = JoinedDrive.Settlement()
    private(set) var current: View?
    private var history: [(revision: String, tree: DriveTree)] = []
    private let historyLimit = 16

    /// Anchor for a drive nothing has been written to yet.
    static let emptyRevision = "empty"

    private let logger = Logger(subsystem: Log.subsystem, category: "index")
    /// The commit mismatches last logged, so each is logged once.
    private var loggedMismatches: [String: String] = [:]

    /// A login survives token rotation, but not signing in again.
    struct Login: Equatable, Sendable {
        let did: String
        let service: URL
        let binding: Data
    }

    struct Input: Sendable {
        let login: Login
        let settings: SpacesSettings?
        let spotlight: Bool
        let open: @Sendable () async throws -> JoinedDrive

        static func load() throws -> Input {
            guard let store = AppGroup.sessionStore(), let session = try store.load() else {
                throw NSFileProviderError(.notAuthenticated)
            }
            let login = Login(did: session.did, service: session.service, binding: session.oauth.dpopKey)
            return Input(login: login, settings: SpacesShare.settings, spotlight: SpacesShare.spotlight) {
                try await DriveIndex.open(session, store: store)
            }
        }
    }

    /// One listing and the exact context to use for every reply based on it.
    struct View: Sendable {
        let id: UUID
        let accountID: UUID
        let drive: JoinedDrive
        let revision: String
        let tree: DriveTree
        let held: [String: Node]
        let spaces: SpacesFolder?
        let spotlight: Bool

        func item(_ node: Node) -> Item { item(node, parentID: tree.parent(of: node.id)) }
        func item(_ node: Node, parentID: String?) -> Item {
            Item(node: node, parentID: parentID, view: self)
        }
    }

    private let load: @Sendable () throws -> Input
    private let update: @Sendable (JoinedDrive, JoinedSnapshot?) async throws -> JoinedSnapshot
    private var login: Login?
    private var accountID = UUID()

    /// One refresh, which every request waiting for a listing shares.
    private final class Flight {
        /// Why it was cut short, which decides what those waiting for it do.
        enum End {
            /// The drive was written to, or the settings changed: its listing would be old news.
            /// They wait for a new one instead.
            case superseded
            /// There's no one to list the drive for any more: signed out, or the extension is
            /// going. They fail.
            case abandoned
        }

        let id: UUID
        let settings: SpacesSettings?
        let spotlight: Bool
        let task: Task<View, Error>
        /// `nil` unless it was cut short: then the task's own result stands.
        private(set) var end: End?

        init(id: UUID, input: Input, task: Task<View, Error>) {
            self.id = id
            settings = input.settings
            spotlight = input.spotlight
            self.task = task
        }

        func cut(_ end: End) {
            self.end = end
            task.cancel()
        }
    }

    private var flight: Flight?

    init(
        load: @escaping @Sendable () throws -> Input = { try Input.load() },
        update: @escaping @Sendable (JoinedDrive, JoinedSnapshot?) async throws -> JoinedSnapshot = {
            try await $0.update($1)
        }
    ) {
        self.load = load
        self.update = update
    }

    private static func open(_ session: Session, store: SessionStore) async throws -> JoinedDrive {
        guard let devices = AppGroup.deviceStore(), let identity = try devices.load() else {
            throw NSFileProviderError(.notAuthenticated)
        }
        let manager = SessionManager(session, store: store)
        let drive = Drive(
            client: XRPCClient(service: session.service, session: manager), owner: session.did,
            device: identity.name, identity: identity
        ) { updated in try? devices.save(updated) }
        do {
            try await drive.open()
        } catch is DriveAccessError {
            throw NSFileProviderError(.notAuthenticated)
        }
        return JoinedDrive(home: drive, access: SpaceAccess(ownClient: drive.client, resolver: IdentityResolver()))
    }

    private func changeLogin(to next: Login?) {
        guard next != login else { return }
        cutRefresh(.abandoned)
        login = next
        accountID = UUID()
        cachedDrive = nil
        current = nil
        snapshot = nil
        history = []
        settlement = .init()
        seen = nil
        held = HeldItems.load(account: next?.did)
        resend = []
        ignoreTexts = [:]
        loggedMismatches = [:]
    }

    private func input() throws -> Input {
        do {
            let next = try load()
            changeLogin(to: next.login)
            return next
        } catch {
            changeLogin(to: nil)
            throw error
        }
    }

    /// Invalidate outstanding views too, including downloads still in flight.
    func stop() { changeLogin(to: nil) }

    private func cutRefresh(_ end: Flight.End) {
        guard let flight else { return }
        flight.cut(end)
        self.flight = nil
        // update() also fills caches on JoinedDrive itself. A late completion
        // must not mutate the instance used by the next refresh.
        cachedDrive = nil
    }

    /// A refresh may have started either before the write or during it. Neither may be taken for
    /// the drive after it, so both are superseded.
    func write<T: Sendable>(_ view: View, _ operation: () async throws -> T) async throws -> T {
        try requireLogin(view)
        cutRefresh(.superseded)
        defer { if accountID == view.accountID { cutRefresh(.superseded) } }
        let result = try await operation()
        try requireLogin(view)
        return result
    }

    /// The extension reserves a fresh URL for each request. Finder may only receive
    /// that file if the original login still owns the view after the last await.
    func download(_ view: View, to destination: URL, _ operation: () async throws -> Void) async throws {
        try requireLogin(view)
        do {
            try await operation()
            try Task.checkCancellation()
            try requireLogin(view)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    private func requireLogin(_ view: View) throws {
        _ = try input()
        guard view.accountID == accountID else { throw NSFileProviderError(.notAuthenticated) }
    }

    /// The drive as it is now. A write by another request while this one waits doesn't fail it:
    /// it waits for the listing after that. It ends, as a request writes only once it has its
    /// listing, so those under way run out.
    func refresh() async throws -> View {
        _ = try input()
        let account = accountID
        while true {
            try Task.checkCancellation()
            let flight = try joinRefresh()
            // Signed in as someone else while this waited: not whom it asked about.
            guard accountID == account else { throw CancellationError() }
            let result = await flight.task.result
            switch flight.end {
            case .superseded: continue
            case .abandoned:
                _ = try result.get()
                throw CancellationError()
            case nil:
                let view = try result.get()
                guard accountID == account else { throw CancellationError() }
                return view
            }
        }
    }

    func refreshTask() throws -> Task<View, Error> { try joinRefresh().task }

    /// The refresh under way, if it's for what's asked now, or a new one.
    private func joinRefresh() throws -> Flight {
        let input = try input()
        if let flight, flight.settings == input.settings, flight.spotlight == input.spotlight {
            return flight
        }
        cutRefresh(.superseded)
        let id = UUID()
        let started = Flight(id: id, input: input, task: Task { try await fetch(input, id: id) })
        flight = started
        return started
    }

    private func checkOwner(_ id: UUID) throws {
        guard flight?.id == id else { throw CancellationError() }
        let live = try input()
        guard let flight, flight.id == id else { throw CancellationError() }
        guard live.settings == flight.settings, live.spotlight == flight.spotlight else {
            cutRefresh(.superseded)
            throw CancellationError()
        }
    }

    private func fetch(_ input: Input, id: UUID) async throws -> View {
        defer { if flight?.id == id { flight = nil } }
        try checkOwner(id)
        let drive: JoinedDrive
        if let cachedDrive {
            drive = cachedDrive
        } else {
            drive = try await input.open()
            try checkOwner(id)
        }
        drive.showSpaces(input.settings)
        var updated = try await update(drive, snapshot)
        try checkOwner(id)
        try validate(updated, drive: drive)
        let result = try await drive.settleRaces(in: updated, since: settlement)
        try checkOwner(id)
        if !result.races.isEmpty {
            updated = try await update(drive, updated)
            try checkOwner(id)
            try validate(updated, drive: drive)
        }

        cachedDrive = drive
        settlement = result.checked
        logMismatch(updated)
        hold(updated.tree, before: current?.tree)
        snapshot = updated
        var revision = updated.anchor ?? Self.emptyRevision
        if updated.spaces != nil, input.spotlight { revision += " indexed" }
        let view = View(
            id: id, accountID: accountID, drive: drive, revision: revision, tree: updated.tree,
            held: held, spaces: updated.spaces, spotlight: input.spotlight)
        current = view
        history.removeAll { $0.revision == revision }
        history.append((revision, view.tree))
        if history.count > historyLimit { history.removeFirst(history.count - historyLimit) }
        return view
    }

    private func validate(_ updated: JoinedSnapshot, drive: JoinedDrive) throws {
        if let problem = drive.accessProblem,
            problem == .encryptionRemoved || problem == .settingsRolledBack
                || (drive.mode == .encrypted && drive.keyring == nil)
        {
            // Encryption was turned on and this Mac has no keys yet, or the drive's settings
            // can't be believed. Carrying on would write in the wrong form, or show what can't
            // be read as gone. The app sorts it out; then the drive is opened again.
            cachedDrive = nil
            snapshot = nil
            throw NSFileProviderError(.notAuthenticated)
        }
        if updated.revision == nil, let current, current.revision != Self.emptyRevision {
            // Gone since we last saw it (say the server was wiped). Showing it as empty would
            // delete everything here, which may be the only copy left.
            throw NSFileProviderError(.serverUnreachable)
        }
    }

    /// The tree as it was at a revision this extension has seen, if still remembered.
    func tree(at revision: String, for view: View) -> DriveTree? {
        guard accountID == view.accountID else { return nil }
        return history.last { $0.revision == revision }?.tree
    }

    /// The drive, or a shared folder, not matching its signed commit, in the log, once each: the
    /// snapshot notes it (`DriveSnapshot.mismatch`) and carries on, as listing again wouldn't
    /// help.
    private func logMismatch(_ snapshot: JoinedSnapshot) {
        var mismatches = snapshot.home.mismatch.map { ["the drive": String(describing: $0)] } ?? [:]
        for (id, mount) in snapshot.mounts {
            if let mismatch = mount.snapshot?.mismatch {
                mismatches["shared folder \(id)"] = String(describing: mismatch)
            }
        }
        for (what, mismatch) in mismatches.sorted(by: { $0.key < $1.key }) where loggedMismatches[what] != mismatch {
            logger.error("\(what, privacy: .public) doesn't match its commit: \(mismatch, privacy: .public)")
        }
        loggedMismatches = mismatches
    }

    // MARK: What can't be read

    /// Items the drive has but this Mac can't read now (`DriveTree.unreadable`), as this Mac last
    /// could read them, by ID. They stay in Finder as they were, where they were, until they can
    /// be read again: never shown as gone, which would delete their local copies, nor left out
    /// of a full listing (after the extension restarts), which does the same. Kept in the App
    /// Group container, without chunk IDs or keys, so a restart doesn't lose them.
    private var held: [String: Node] = [:]

    /// Notes what's become unreadable since `before` (or since this Mac last listed it), and
    /// forgets what's readable again or gone.
    private func hold(_ tree: DriveTree, before: DriveTree?) {
        var updated = held.filter { tree.unreadable[$0.key] != nil }
        for id in tree.unreadable.keys where updated[id] == nil {
            if let before, let node = before.nodes[id] {
                updated[id] = HeldItems.stripped(node, parent: before.parent(of: id))
            } else if let node = seen?[id] {
                updated[id] = HeldItems.stripped(node, parent: node.record.parent)
            }
        }
        guard updated != held else { return }
        let added = updated.keys.filter { held[$0] == nil }.count
        if added > 0 { logger.notice("\(added, privacy: .public) item(s) can't be read now: kept as they were") }
        held = updated
        HeldItems.save(updated, account: login?.did)
    }

    // MARK: What this Mac has seen

    /// The drive as the system last heard about it: the last tree given to it in full through
    /// the working set, plus what it was told about since by our own replies. A folder deleted
    /// here keeps what changed on the drive after that (`ConflictRules.keptWhenDeleting`).
    /// `nil` until the working set has been listed since the extension started.
    private var seen: [String: Node]?
    /// Items to report as changed the next time the working set is asked for changes, even if
    /// they didn't change: things a delete here didn't remove, so the system puts them back.
    private var resend: Set<String> = []

    /// What can't be read now stays as it was last seen (`held`).
    func markSeen(_ view: View) {
        guard current?.id == view.id else { return }
        let tree = view.tree
        var nodes = tree.nodes
        for (id, node) in held where tree.unreadable[id] != nil { nodes[id] = node }
        seen = nodes
    }

    /// Records an item as the system now knows it (from a reply to one of its requests).
    func noteSeen(_ node: Node, parent: String?, in view: View) {
        guard accountID == view.accountID, seen != nil else { return }
        var record = node.record
        record.parent = parent
        seen?[node.id] = Node(id: node.id, cid: node.cid, record: record)
    }

    func seenTree(in view: View) -> DriveTree? {
        guard accountID == view.accountID else { return nil }
        return seen.map { DriveTree(Array($0.values)) }
    }

    func seenNode(_ id: String, in view: View) -> Node? {
        guard accountID == view.accountID else { return nil }
        return seen?[id]
    }

    func resendNextTime(_ ids: Set<String>, in view: View) {
        guard accountID == view.accountID else { return }
        resend.formUnion(ids)
    }

    func takeResend(in view: View) -> Set<String> {
        guard accountID == view.accountID else { return [] }
        defer { resend = [] }
        return resend
    }

    /// Ignore files' text, by record CID (`isIgnored`).
    private(set) var ignoreTexts: [String: String] = [:]

    func rememberIgnoreText(_ text: String, for cid: String) {
        if ignoreTexts.count > 256 { ignoreTexts = [:] }
        ignoreTexts[cid] = text
    }
}

// MARK: Ignore files

extension DriveIndex {
    /// Whether something new called `name` in `folder` is to stay on this Mac only: ignored by the
    /// ignore files in the drive above it (`.atdriveignore`, `.gitignore`), and config.toml's
    /// `ignore.*` (passed on by the app), as `atdrive sync` would ignore it (`IgnoreRules`).
    /// Something inside a folder that's ignored is ignored too. Throws if an ignore file can't be
    /// read: better to try again later than to upload what it may ignore.
    func isIgnored(_ name: String, isFolder: Bool, in folder: String?, view: View) async throws -> Bool {
        let tree = view.tree
        let settings = IgnoreShare.settings
        var rules = IgnoreRules(settings)
        for place in IgnoreRules.files(for: folder, in: tree, settings: settings) {
            rules.add(
                folder: place.folder, atdriveignore: try await text(of: place.atdriveignore, in: view),
                gitignore: try await text(of: place.gitignore, in: view))
        }
        guard !rules.isEmpty else { return false }
        let above = folder.flatMap { tree.nodes[$0] }.map { tree.path(of: $0).components } ?? []
        var lookup = IgnoreRules.Lookup(rules)
        return lookup.isIgnored(above + [name], isFolder: isFolder)
    }

    /// An ignore file's text, remembered by record CID (which changes when it's edited).
    private func text(of node: Node?, in view: View) async throws -> String? {
        guard let node else { return nil }
        try requireLogin(view)
        let limit = IgnoreRules.maximumFileSize
        guard (node.record.size ?? 0) <= limit else { throw CocoaError(.fileReadTooLarge) }
        if let known = ignoreTexts[node.cid] { return known }
        var data = Data()
        try await view.drive.read(node) { chunk in
            guard chunk.count <= limit - data.count else { throw CocoaError(.fileReadTooLarge) }
            data += chunk
        }
        try requireLogin(view)
        let text = String(decoding: data, as: UTF8.self)
        rememberIgnoreText(text, for: node.cid)
        return text
    }
}

/// Where `DriveIndex.held` is kept: `held-items.json` in the App Group container, for one account.
enum HeldItems {
    private struct Stored: Codable {
        var account: String
        var items: [String: Item]
        struct Item: Codable {
            var cid: String
            var record: NodeRecord
        }
    }

    private static var file: URL? { AppGroup.containerURL?.appendingPathComponent("held-items.json") }

    static func load(account: String?) -> [String: Node] {
        guard let account, let file, let data = try? Data(contentsOf: file),
            let stored = try? JSONDecoder().decode(Stored.self, from: data), stored.account == account
        else { return [:] }
        return stored.items.reduce(into: [:]) {
            $0[$1.key] = Node(id: $1.key, cid: $1.value.cid, record: $1.value.record)
        }
    }

    static func save(_ nodes: [String: Node], account: String?) {
        guard let account, let file else { return }
        guard !nodes.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        let stored = Stored(
            account: account, items: nodes.mapValues { Stored.Item(cid: $0.cid, record: $0.record) })
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// What Finder needs of a node, in the folder it's shown in, and nothing that opens its
    /// contents: no chunks (whose IDs decrypt them), and no keys of a shared folder.
    static func stripped(_ node: Node, parent: String?) -> Node {
        var record = node.record
        record.parent = parent
        record.chunks = nil
        record.continuations = nil
        record.continuationsFrom = nil
        record.mount?.keyring = nil
        record.mount?.linkKey = nil
        return Node(id: node.id, cid: node.cid, record: record)
    }
}

extension NSFileProviderSyncAnchor {
    init(revision: String) { self.init(rawValue: Data(revision.utf8)) }
    var revision: String { String(decoding: rawValue, as: UTF8.self) }
}
