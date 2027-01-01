/// A move between spaces changes the audience for every version. Decide whether
/// to send the scanned item or keep a concurrent edit private at the source.
private enum Transfer {
    case destination(String)
    case sourceEdit

    var targetID: String? {
        if case .destination(let id) = self { return id }
        return nil
    }
}

extension LocalView {
    func separatingTransfers(
        in snapshot: JoinedSnapshot, base: SyncBase, remote: RemoteView, readOnly: ReadOnlyFolders
    ) throws -> (local: LocalView, preserved: Set<String>) {
        let pending = Set(base.items.compactMap { id, item in
            item.folder && item.pending == .restoreSourceFolder ? id : nil
        })
        guard !snapshot.mounts.isEmpty else { return (self, pending) }

        let decisions = try transfers(in: snapshot, base: base, remote: remote, readOnly: readOnly)
        guard !decisions.isEmpty else { return (self, pending) }
        let destinations = decisions.compactMapValues(\.targetID)
        let retained = Set(decisions.keys).subtracting(destinations.keys)
        let local = try remapping(destinations, retaining: retained)
        let parents = remote.preservedParents(of: destinations, base: base)
        return (local, pending.union(parents))
    }

    /// Traverse iteratively so deeply nested folders don't consume the call stack.
    private func transfers(
        in snapshot: JoinedSnapshot, base: SyncBase, remote: RemoteView, readOnly: ReadOnlyFolders
    ) throws -> [String: Transfer] {
        let children = Dictionary(grouping: entries, by: { $0.value.parent })
        var stack: [(parent: String?, mount: String?)] = [(nil, nil)]
        var decisions: [String: Transfer] = [:]
        while let (parent, destination) = stack.popLast() {
            for (id, entry) in children[parent] ?? [] {
                if snapshot.mounts[id] != nil {
                    guard destination == nil else { throw SharingError.nested(entry.name) }
                    if entry.isFolder { stack.append((id, id)) }
                    continue
                }
                // A concurrent move follows the drive. A remote deletion still
                // wins over unchanged local bytes.
                let source = NodeID.split(id).mount
                let before = base.entries[id]
                let there = remote.entries[id]
                let movedThere = there != nil && before?.location != there?.location
                if entry.isFolder { stack.append((id, movedThere ? source : destination)) }
                guard let before, let there, !movedThere, source != destination,
                    readOnly.mount(of: id) == nil, destination.flatMap({ readOnly.keepsCopies[$0] }) == nil,
                    !remote.unknown.contains(id), let path = paths[id]
                else { continue }
                let unseen = entry.sha256 == before.sha256 && there.sha256 != before.sha256
                decisions[id] = unseen ? .sourceEdit : .destination(temporaryID(path))
            }
        }
        return decisions
    }

    /// Rebuild every index from the same mapping. A duplicate target fails the
    /// plan before any bytes can be written or an old ID forgotten.
    func remapping(_ destinations: [String: String], retaining edits: Set<String>) throws -> LocalView {
        func key(_ id: String) -> String { destinations[id] ?? id }
        func rekey<T>(_ values: [String: T]) throws -> [String: T] {
            guard !destinations.isEmpty else { return values }
            return try Dictionary(values.lazy.map { (key($0.key), $0.value) }) { _, _ in
                throw ATDriveError.integrity("two transferred items have the same destination")
            }
        }
        let relocated = destinations.isEmpty ? entries : entries.mapValues { entry in
            guard let parent = entry.parent, let fresh = destinations[parent] else { return entry }
            return entry.at(.init(parent: fresh, name: entry.name))
        }
        return try LocalView(
            entries: rekey(relocated), paths: rekey(paths), stats: rekey(stats), frozen: Set(frozen.map(key)),
            waiting: waiting, incomplete: incomplete, sourceEdits: sourceEdits.union(edits),
            skipped: skipped, folders: folders)
    }
}

extension RemoteView {
    /// A moved folder differs from an explicitly deleted one. Keep any ignored
    /// source contents and the folders needed to contain them.
    fileprivate func preservedParents(of transfers: [String: String], base: SyncBase) -> Set<String> {
        guard !transfers.isEmpty else { return [] }
        let ignored = tree.nodes.keys.filter { entries[$0] == nil }
        let parents = Set(unknown.union(ignored).compactMap { tree.parent(of: $0) ?? base.entries[$0]?.parent })
        return parents.filter { parent in
            guard entries[parent] != nil else { return false }
            var ancestor: String? = parent
            while let id = ancestor {
                if transfers[id] != nil { return true }
                ancestor = tree.parent(of: id)
            }
            return false
        }
    }
}
