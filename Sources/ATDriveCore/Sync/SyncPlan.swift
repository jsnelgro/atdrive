import Foundation

/// A file or folder as one side of the sync (the folder, the drive, or the last sync) sees it.
/// Everything is keyed by node ID; a thing only the folder has gets a temporary ID, `+<path>`
/// (record keys never contain `+`).
struct SyncEntry: Equatable {
    struct Location: Hashable {
        let parent: String?
        let name: String
    }

    enum Contents: Equatable {
        case folder
        case file(sha256: String?)
    }

    let parent: String?
    let name: String
    let contents: Contents

    var isFolder: Bool { contents == .folder }

    var sha256: String? {
        guard case .file(let digest) = contents else { return nil }
        return digest
    }

    var location: Location { Location(parent: parent, name: name) }

    func under(_ parent: String?) -> Self {
        at(Location(parent: parent, name: name))
    }

    func at(_ location: Location) -> SyncEntry {
        SyncEntry(parent: location.parent, name: location.name, contents: contents)
    }

    func with(sha256: String?) -> SyncEntry {
        isFolder ? self : SyncEntry(parent: parent, name: name, contents: .file(sha256: sha256))
    }
}

func temporaryID(_ path: String) -> String { "+" + path }

/// The last sync's view, with each item's path in the folder.
struct SyncBase {
    let items: [String: SyncState.Item]
    let entries: [String: SyncEntry]
    let paths: [String: String]

    /// Keeps only items whose folders are all known (anything else is treated as new on both
    /// sides, and matched up again by path and contents), and that aren't ignored: something
    /// ignored now is left alone on both sides, and dropped from the saved state. If it stops
    /// being ignored, it's new on both sides, and paired up again.
    init(_ saved: [String: SyncState.Item], ignore: IgnoreRules = IgnoreRules(.none)) {
        var paths: [String: String?] = [:]
        func path(_ id: String, depth: Int = 0) -> String? {
            if let known = paths[id] { return known }
            guard depth < 4096, let item = saved[id] else { return nil }
            var result: String? = item.name
            if let parent = item.parent {
                result =
                    saved[parent]?.folder == true ? path(parent, depth: depth + 1).map { "\($0)/\(item.name)" } : nil
            }
            // Its folders were checked on the way (an ignored one has no path).
            if let found = result {
                let components = found.split(separator: "/").map(String.init)
                if SyncIgnore.isIgnored(path: components) || ignore.matches(components, isFolder: item.folder) {
                    result = nil
                }
            }
            paths[id] = .some(result)
            return result
        }
        var kept: [String: String] = [:]
        for id in saved.keys {
            if let found = path(id) { kept[id] = found }
        }
        items = saved.filter { kept[$0.key] != nil }
        entries = items.mapValues {
            SyncEntry(parent: $0.parent, name: $0.name, contents: $0.folder ? .folder : .file(sha256: $0.sha256))
        }
        self.paths = kept
    }
}

/// The folder now, keyed like the last sync: things still at their old path keep their ID, and
/// so do things that moved (found by inode, or by contents for files copied and deleted).
struct LocalView {
    struct Item {
        enum Source { case scanned, saved }

        let entry: SyncEntry
        let path: String
        let stat: FileStat
        /// A saved entry stands in for a path we couldn't scan. It can't authorize a write.
        let source: Source

        func under(_ parent: String?) -> Self {
            Self(entry: entry.under(parent), path: path, stat: stat, source: source)
        }
    }

    /// Only a complete scan can authorize remote deletions. A settling scan also needs a retry.
    enum Status { case complete, incomplete, settling }

    let items: [String: Item]
    let status: Status
    /// Concurrent changes not yet seen locally stay in the source space.
    let sourceEdits: Set<String>
    let skipped: [String]
    /// Every folder (absolute paths), for the watcher.
    let folders: [String]
}

extension LocalView {
    private struct Inode: Hashable {
        let device: UInt64
        let inode: UInt64

        init(_ stat: FileStat) {
            device = stat.device
            inode = stat.inode
        }
    }

    /// Match path first, then a rename with the same inode. Each saved ID can be claimed once.
    private static func matches(
        _ scan: FolderScan, base: SyncBase, preserving hidden: Set<String>
    ) -> [String: String] {
        let byPath = Dictionary(base.paths.map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let samePath = byPath.filter { path, id in
            guard let item = scan.items[path] else { return false }
            return base.items[id]?.folder == item.isFolder
        }
        let missing = Set(base.items.keys).subtracting(samePath.values).subtracting(hidden)
        let candidates = missing.sorted().compactMap { id in base.items[id].map { (Inode($0.stat), id) } }
        var available = Dictionary(candidates, uniquingKeysWith: { first, _ in first })
        var matched = samePath
        for (path, item) in scan.items.sorted(by: { $0.key < $1.key }) where samePath[path] == nil {
            let key = Inode(item.stat)
            guard let id = available[key], let saved = base.items[id], saved.folder == item.isFolder else { continue }
            if !item.isFolder, saved.stat.size != item.stat.size || saved.stat.modified != item.stat.modified {
                continue
            }
            matched[path] = available.removeValue(forKey: key)
        }
        return matched
    }

    private enum Contents: Equatable {
        case ready(String)
        case settling
        case unreadable

        static func read(
            _ path: String, stat: FileStat, saved: SyncState.Item?, now: Int64, settle: Int64
        ) -> Self {
            // An old file record can lack a digest. A matching stat alone cannot prove its contents.
            if let saved, saved.stat == stat, let digest = saved.sha256 { return .ready(digest) }
            let age = now - stat.changed
            guard age >= settle || age < -settle else { return .settling }
            let result = Result { try LocalFS.sha256(path) }
            switch result.logged("hash scanned file") {
            case .success(let digest): return .ready(digest)
            case .failure: return .unreadable
            }
        }
    }

    /// A file copied to another disk and deleted may have a new inode. Only match verified bytes.
    private static func copiedFiles(
        _ contents: [String: Contents], unmatched: Set<String>, matched: [String: String], base: SyncBase
    ) -> [String: String] {
        guard !unmatched.isEmpty else { return [:] }
        let candidates = unmatched.sorted().compactMap { id in base.items[id]?.sha256.map { ($0, id) } }
        var available = Dictionary(candidates, uniquingKeysWith: { _, last in last })
        var copied: [String: String] = [:]
        for path in contents.keys.sorted() where matched[path] == nil {
            guard case .ready(let digest) = contents[path] else { continue }
            copied[path] = available.removeValue(forKey: digest)
        }
        return copied
    }

    init(scan: FolderScan, base: SyncBase, root: String, now: Date = Date(), settle: TimeInterval) throws {
        // A hard link outside an unreadable folder must not claim a hidden file as a move.
        let hidden = base.paths.filter { _, path in
            scan.unreadable.contains { path != $0 && path.isWithin($0) }
        }
        let hiddenIDs = Set(hidden.keys)
        let matched = Self.matches(scan, base: base, preserving: hiddenIDs)
        let missing = Set(base.items.keys).subtracting(matched.values).subtracting(hiddenIDs)
        let nowNanos = Int64(now.timeIntervalSince1970 * 1_000_000_000)
        let settleNanos = Int64(settle * 1_000_000_000)
        let files = scan.items.compactMap { path, item -> (String, Contents)? in
            guard !item.isFolder else { return nil }
            let saved = matched[path].flatMap { base.items[$0] }
            let result = Contents.read(
                "\(root)/\(path)", stat: item.stat, saved: saved, now: nowNanos, settle: settleNanos)
            return (path, result)
        }
        let contents = Dictionary(uniqueKeysWithValues: files)
        let copied = Self.copiedFiles(contents, unmatched: missing, matched: matched, base: base)
        func id(at path: String) -> String { matched[path] ?? copied[path] ?? temporaryID(path) }

        let preserved = hidden.compactMap { id, path -> (String, Item)? in
            guard let entry = base.entries[id], let saved = base.items[id] else { return nil }
            return (id, Item(entry: entry, path: path, stat: saved.stat, source: .saved))
        }
        let observed = scan.items.lazy.compactMap { path, item -> (String, Item)? in
            let key = id(at: path)
            let source: Item.Source
            let value: SyncEntry.Contents
            switch contents[path] {
            case nil: (source, value) = (.scanned, .folder)
            case .ready(let hash): (source, value) = (.scanned, .file(sha256: hash))
            case .settling, .unreadable:
                guard let saved = base.items[key] else { return nil }
                (source, value) = (.saved, .file(sha256: saved.sha256))
            }
            let parent = path.parentPath
            let entry = SyncEntry(
                parent: parent.isEmpty ? nil : id(at: parent),
                name: String(path.split(separator: "/").last!), contents: value)
            return (key, Item(entry: entry, path: path, stat: item.stat, source: source))
        }
        let indexed = try Dictionary(uniqueKeysWithValues: preserved).merging(observed) { _, _ in
            throw ATDriveError.integrity("duplicate item in folder scan")
        }
        let settling = contents.values.contains(.settling)
        let incomplete = !scan.unreadable.isEmpty || contents.values.contains(.unreadable)
        self.init(
            items: indexed,
            status: settling ? .settling : (incomplete ? .incomplete : .complete),
            sourceEdits: [], skipped: scan.skipped,
            folders: [root] + scan.items.compactMap { $0.value.isFolder ? "\(root)/\($0.key)" : nil })
    }

    func differs(from base: SyncBase) -> Bool {
        items.count != base.entries.count || items.contains { base.entries[$0.key] != $0.value.entry }
    }
}

/// The drive now, minus anything ignored (built in, or by the folder's ignore rules).
struct RemoteView {
    let tree: DriveTree
    let entries: [String: SyncEntry]
    /// On the drive, but not something the sync can know: records this device can't read, and
    /// things inside one the last sync didn't have as a folder (there's nowhere here to put
    /// them). They're left alone on both sides, never taken for deletions.
    let unknown: Set<String>

    /// `held`: mounts that can't be read right now (`JoinedSnapshot.held`). Whatever was synced
    /// from one is unknown: left alone, never taken for deleted.
    init(_ tree: DriveTree, base: SyncBase, held: Set<String> = [], ignore: IgnoreRules = IgnoreRules(.none)) {
        self.tree = tree
        var ignored = IgnoreRules.Lookup(ignore)
        var entries: [String: SyncEntry] = [:]
        var unknown = Set(tree.unreadable.keys)
        for id in base.entries.keys {
            // In a mount that can't be read, or whose own record can't be: nothing to go by.
            if let mount = NodeID.split(id).mount, held.contains(mount) || tree.unreadable[mount] != nil {
                unknown.insert(id)
            }
        }
        for node in tree.nodes.values {
            var path = tree.path(of: node).components
            if let container = tree.unreadableContainer(of: node.id) {
                guard base.entries[container]?.isFolder == true, let place = base.paths[container] else {
                    unknown.insert(node.id)
                    continue
                }
                path = place.split(separator: "/").map(String.init) + path
            }
            guard !SyncIgnore.isIgnored(path: path), !ignored.isIgnored(path, isFolder: node.isFolder) else { continue }
            entries[node.id] = SyncEntry(
                parent: tree.parent(of: node.id), name: node.name,
                contents: node.isFolder ? .folder : .file(sha256: node.record.sha256))
        }
        self.entries = entries
        self.unknown = unknown
    }
}

/// Folders only the drive can change: other people's shares, and Spaces, by mount ID. In one,
/// the drive's version always wins: what changed here is undone at the next sync, so the folder
/// shows what's really there. `keepsCopies`: whether what was edited or added here is first kept
/// as a copy at the top of the drive (a share, where it may be someone's work), or just undone
/// (Spaces). `locked`: mounts whose own folder can't be renamed or moved either (Spaces, which
/// isn't a record of yours). `named`: mounts that can be moved (or removed), but whose name (and,
/// for a shared file, contents) is the drive's: other people's shares.
struct ReadOnlyFolders {
    let keepsCopies: [String: Bool]
    let locked: Set<String>
    let named: Set<String>

    init(snapshot: JoinedSnapshot) {
        let shared = snapshot.mounts.filter { $0.value.readOnly && !$0.value.isHeld }
        let spaces: Set<String> = snapshot.spaces == nil ? [] : [SpacesFolder.id]
        named = Set(shared.keys)
        locked = spaces
        keepsCopies = shared.mapValues { _ in true }.merging(
            Dictionary(uniqueKeysWithValues: spaces.map { ($0, false) }), uniquingKeysWith: { _, value in value })
    }

    init(keepsCopies: [String: Bool] = [:], locked: Set<String> = [], named: Set<String> = []) {
        self.keepsCopies = keepsCopies
        self.locked = locked
        self.named = named
    }

    /// The read-only mount a node on the drive is inside (or is, if it's locked), if any.
    func mount(of id: String) -> String? {
        if locked.contains(id) { return id }
        guard let mount = NodeID.split(id).mount, keepsCopies[mount] != nil else { return nil }
        return mount
    }

    /// The read-only mount something put in `folder` would be inside, if any: following new
    /// folders made here (temporary IDs) up through `local`.
    func mount(containing folder: String?, local: [String: LocalView.Item]) -> String? {
        var current = folder
        var depth = 0
        while let id = current, depth < 4096 {
            if keepsCopies[id] != nil { return id }
            if let mount = mount(of: id) { return mount }
            guard id.hasPrefix("+") else { return nil }
            current = local[id]?.entry.parent
            depth += 1
        }
        return nil
    }
}

/// What the folder and the drive should both look like after this sync, worked out from the
/// last sync's view and each side's changes since, by `ConflictRules` (the same rules the Mac
/// app follows). Per item, it asks those rules about contents, location and deletions; across
/// items, it keeps folders that something kept is in, and gives each name in a folder to one
/// item (the one already on the drive; identical ones are paired up). In a read-only folder
/// (`ReadOnlyFolders`) the drive's version wins outright.
struct SyncPlan {
    /// By node ID, or a temporary ID for things the drive doesn't have yet.
    private(set) var merged: [String: SyncEntry] = [:]
    /// Which file or folder in the folder (by local ID) becomes each merged item. Missing for
    /// things to download or create here.
    private(set) var localSource: [String: String] = [:]
    /// Conflicted copies (merged ID) → the item they were split from. The local file keeps
    /// its place until the drive's version is downloaded, then becomes the copy.
    private(set) var splitFrom: [String: String] = [:]
    /// Renamed because of a name clash (merged ID → name before).
    private(set) var renamed: [String: String] = [:]
    /// Left exactly as they are, here, on the drive and in the saved state: things last synced
    /// that the drive now has but this device can't read (`RemoteView.unknown`). Merged as they
    /// are here (or were), so what's inside them keeps its place.
    private(set) var held: Set<String> = []
    /// Changed here inside a read-only folder (or moved into one), and put back as the drive has
    /// it.
    private(set) var undone: Set<String> = []
    /// Taken out of a read-only folder to the top of the drive (merged ID → its path here).
    private(set) var movedOut: [String: String] = [:]

    init(
        base: [String: SyncEntry], local: LocalView, remote: [String: SyncEntry], unknown: Set<String> = [],
        readOnly: ReadOnlyFolders = ReadOnlyFolders(), keepingFolders: Set<String> = []
    ) {
        var candidates: [String: (entry: SyncEntry, local: Bool)] = [:]
        var remap: [String: String] = [:]
        // A fresh ID for something that has to be created again on the drive.
        func renewed(_ id: String) -> String { temporaryID(local.items[id]!.path) }
        // Taken out of a read-only folder to the top of the drive: what's here (`localID`), as
        // `id`, under a conflicted copy's name if `conflicted`.
        var outNames: Set<String> = []
        func keepAtTop(_ id: String, from localID: String, conflicted: Bool) {
            let here = local.items[localID]!.entry
            let name = conflicted ? ConflictName.make(for: here.name) { outNames.contains($0) } : here.name
            outNames.insert(name)
            add(id, here.at(.init(parent: nil, name: name)), from: localID)
            movedOut[id] = local.items[localID]?.path
        }

        for id in Set(base.keys).union(local.items.keys).union(remote.keys).sorted() {
            if unknown.contains(id) {
                // Can't tell what happened to it on the drive: not a deletion, and nothing
                // here may replace it there. Its saved state stays as it was, so whatever
                // changed here is still noticed once it can be read.
                if let before = base[id] {
                    held.insert(id)
                    if let here = local.items[id]?.entry {
                        add(id, here, from: id)
                    } else {
                        add(id, before)
                    }
                }
                continue
            }
            if let mount = readOnly.mount(of: id) {
                // Read-only: the drive's version stands, wherever and whatever it is here.
                let keep = readOnly.keepsCopies[mount] == true
                let here = local.items[id]?.entry
                let editedHere = here.map { !$0.isFolder && $0.sha256 != base[id]?.sha256 } ?? false
                if let there = remote[id] {
                    if keep, editedHere, let here, here.sha256 != there.sha256 {
                        // Someone's edit: the local file becomes a copy at the top of the drive
                        // once the drive's version is downloaded in its place.
                        add(id, there)
                        let copy = renewed(id)
                        keepAtTop(copy, from: id, conflicted: true)
                        splitFrom[copy] = id
                    } else {
                        add(id, there, from: here == nil ? nil : id)
                    }
                    if here == nil || here?.location != there.location || here?.sha256 != there.sha256 {
                        undone.insert(id)
                    }
                } else if keep, editedHere {
                    // Deleted on the drive, edited here: the edit is kept, at the top.
                    keepAtTop(renewed(id), from: id, conflicted: true)
                }
                continue
            }
            if base[id] == nil, remote[id] == nil, let here = local.items[id]?.entry,
                let mount = readOnly.mount(containing: here.parent, local: local.items)
            {
                // New here, in a read-only folder: a share keeps it at the top of the drive
                // (just the outermost new thing; what's inside comes along); otherwise it goes.
                guard readOnly.keepsCopies[mount] == true else { continue }
                if readOnly.mount(containing: here.parent, local: [:]) != nil {
                    keepAtTop(id, from: id, conflicted: false)
                } else {
                    add(id, here, from: id)
                }
                continue
            }
            switch (base[id], local.items[id]?.entry, remote[id]) {
            case (nil, let here?, _):
                add(id, here, from: id)
            case (nil, nil, let there?):
                add(id, there)
            case (_, nil, nil):
                continue
            case (let before?, let here?, nil):  // deleted from the drive
                if here.isFolder {
                    candidates[id] = (here, true)
                } else if !ConflictRules.deleteStands(base: before.sha256, other: here.sha256) {
                    add(renewed(id), here, from: id)  // edited here: kept
                }
            case (let before?, nil, let there?):  // deleted here
                if there.isFolder {
                    if keepingFolders.contains(id) {
                        add(id, there)
                    } else {
                        candidates[id] = (there, false)
                    }
                } else if !ConflictRules.deleteStands(base: before.sha256, other: there.sha256) {
                    add(id, there)  // edited on the drive: kept
                }
            case (let before?, let here?, let there?):
                let proposed = local.sourceEdits.contains(id) ? there.location : ConflictRules.location(
                    base: before.location, local: here.location, remote: there.location)
                let disallowedMove = proposed != there.location
                    && readOnly.mount(containing: proposed.parent, local: local.items) != nil
                let allowed = disallowedMove ? there.location : proposed
                let fixedName = readOnly.named.contains(id) && allowed.name != there.name
                let location = fixedName ? SyncEntry.Location(parent: allowed.parent, name: there.name) : allowed
                if disallowedMove || fixedName { undone.insert(id) }
                if readOnly.named.contains(id), !there.isFolder {
                    // A file shared with this account: its contents are its owner's too. An edit
                    // here is kept as a copy at the top of the drive, and the owner's comes back.
                    if here.sha256 != before.sha256, here.sha256 != there.sha256 {
                        add(id, there.at(location))
                        let copy = renewed(id)
                        keepAtTop(copy, from: id, conflicted: true)
                        splitFrom[copy] = id
                    } else {
                        add(id, here.at(location).with(sha256: there.sha256), from: id)
                    }
                    if here.sha256 != there.sha256 { undone.insert(id) }
                    continue
                }
                switch ConflictRules.contents(base: before.sha256, local: here.sha256, remote: there.sha256) {
                case .local:
                    add(id, here.at(location), from: id)
                case .remote:
                    add(id, here.at(location).with(sha256: there.sha256), from: id)
                case .conflict:
                    add(id, there.at(location))
                    let copy = renewed(id)
                    add(copy, here.at(location), from: id)  // renamed below: it clashes with `id`
                    splitFrom[copy] = id
                }
            }
        }

        // Folders deleted on one side survive if something that survives is inside them.
        var changed = true
        while changed {
            changed = false
            let needed = Set(merged.values.compactMap(\.parent))
            for (id, candidate) in candidates.sorted(by: { $0.key < $1.key }) where needed.contains(id) {
                candidates[id] = nil
                changed = true
                if candidate.local {  // gone from the drive: create it again
                    let fresh = renewed(id)
                    add(fresh, candidate.entry, from: id)
                    remap[id] = fresh
                } else {
                    add(id, candidate.entry)
                }
            }
        }
        let folders = Set(merged.compactMap { $0.value.isFolder ? $0.key : nil })
        merged = merged.mapValues { entry in
            guard let parent = entry.parent else { return entry }
            let destination = remap[parent] ?? parent
            return entry.under(folders.contains(destination) ? destination : nil)
        }

        // Moves on both sides can make a folder end up inside itself: lift one to the top.
        for id in merged.keys.sorted() {
            var seen: Set<String> = [id]
            var current = merged[id]?.parent
            while let folder = current {
                if !seen.insert(folder).inserted {
                    merged[folder] = merged[folder]?.under(nil)
                    break
                }
                current = merged[folder]?.parent
            }
        }

        resolveNameClashes(local: local, remote: remote, fixedNames: readOnly.named)
    }

    private mutating func add(_ id: String, _ entry: SyncEntry, from localID: String? = nil) {
        merged[id] = entry
        if let localID { localSource[id] = localID }
    }

    /// One name per folder: top-down, so folders matched up are merged before their contents.
    /// `fixedNames`: things whose name only the drive changes (other people's shares).
    private mutating func resolveNameClashes(local: LocalView, remote: [String: SyncEntry], fixedNames: Set<String>) {
        var children: [String?: [String]] = [:]
        for (id, entry) in merged { children[entry.parent, default: []].append(id) }

        func isOnDrive(_ id: String) -> Bool { remote[id]?.location == merged[id]?.location }
        func isHere(_ id: String) -> Bool {
            guard splitFrom[id] == nil, let localID = localSource[id], let here = local.items[localID]?.entry,
                let entry = merged[id]
            else { return false }
            return here.name == entry.name && here.parent == entry.parent.flatMap { localSource[$0] }
        }
        // `other`, which is only here, is the same thing as `keeper`, which is only on the drive.
        func isSame(_ other: String, as keeper: String) -> Bool {
            guard let a = merged[other], let b = merged[keeper], localSource[keeper] == nil, remote[keeper] != nil,
                remote[other] == nil, localSource[other] != nil, a.isFolder == b.isFolder
            else { return false }
            return a.isFolder || a.sha256 == b.sha256
        }

        var queue: [String?] = [nil]
        while !queue.isEmpty {
            let folder = queue.removeFirst()
            let groups = Dictionary(grouping: children[folder] ?? [], by: { merged[$0]!.name })
            for (name, group) in groups.sorted(by: { $0.key < $1.key }) where group.count > 1 {
                // Something held, or someone else's share, can't be renamed: the others make way.
                func score(_ id: String) -> Int {
                    held.contains(id) || fixedNames.contains(id) ? 4 : (isOnDrive(id) ? 2 : 0) + (isHere(id) ? 1 : 0)
                }
                let ordered = group.sorted { score($0) != score($1) ? score($0) > score($1) : $0 < $1 }
                for other in ordered.dropFirst() {
                    let siblings = children[folder] ?? []
                    if isSame(other, as: ordered[0]) {
                        merge(other, into: ordered[0], in: folder, children: &children)
                    } else if let twin = siblings.first(where: {
                        $0 != other && !merged[$0]!.isFolder && merged[$0]!.sha256 == merged[other]!.sha256
                            && isSame(other, as: $0)
                    }) {
                        // Already on the drive under another name (e.g. a conflicted copy sent
                        // last time, before the sync was interrupted).
                        merge(other, into: twin, in: folder, children: &children)
                    } else {
                        let taken = Set(siblings.map { merged[$0]!.name })
                        renamed[other] = name
                        let fresh = ConflictName.make(for: name) { taken.contains($0) }
                        merged[other] = merged[other]?.at(.init(parent: folder, name: fresh))
                    }
                }
            }
            queue += (children[folder] ?? []).filter { merged[$0]?.isFolder == true }
        }
    }

    /// `other` (only here) and `keeper` (only on the drive) are the same: the local one becomes
    /// the keeper, and anything inside it moves into the keeper.
    private mutating func merge(
        _ other: String, into keeper: String, in folder: String?, children: inout [String?: [String]]
    ) {
        localSource[keeper] = localSource.removeValue(forKey: other)
        if let original = splitFrom.removeValue(forKey: other) { splitFrom[keeper] = original }
        for child in children.removeValue(forKey: other) ?? [] {
            merged[child] = merged[child]?.under(keeper)
            children[keeper, default: []].append(child)
        }
        children[folder]?.removeAll { $0 == other }
        merged[other] = nil
    }
}
