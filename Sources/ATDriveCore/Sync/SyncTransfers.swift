/// Changing spaces changes who can see every version. At the source, reconcile
/// a local deletion with any concurrent remote edits. At the destination, merge
/// only entries actually scanned there. Never publish a recursive remote copy,
/// even transiently. The ordinary checkpoint can then represent both sides of
/// an interrupted transfer, and retry by matching the new entries by path.
extension LocalView {
    mutating func separateTransfers(
        in snapshot: JoinedSnapshot, base: SyncBase, remote: RemoteView, readOnly: ReadOnlyFolders
    ) throws -> Set<String> {
        guard !snapshot.mounts.isEmpty else { return [] }
        var children: [String?: [String]] = [:]
        for (id, entry) in entries { children[entry.parent, default: []].append(id) }
        var stack: [(parent: String?, mount: String?)] = [(nil, nil)]
        var transfers: [String: String] = [:]
        while let (parent, destination) = stack.popLast() {
            for id in children[parent] ?? [] {
                guard let entry = entries[id] else { continue }
                if snapshot.mounts[id] != nil {
                    guard destination == nil else { throw SharingError.nested(entry.name) }
                    if entry.isFolder { stack.append((id, id)) }
                    continue
                }
                // Concurrent moves follow the drive's location. A remote
                // deletion still wins over unchanged local bytes as usual.
                let source = NodeID.split(id).mount
                let before = base.entries[id]
                let there = remote.entries[id]
                let movedThere = there != nil && before?.location != there?.location
                if entry.isFolder { stack.append((id, movedThere ? source : destination)) }
                guard let before, let there, !movedThere, source != destination,
                    readOnly.mount(of: id) == nil, destination.flatMap({ readOnly.keepsCopies[$0] }) == nil,
                    !remote.unknown.contains(id), let path = paths[id]
                else { continue }
                if entry.sha256 == before.sha256, there.sha256 != before.sha256 {
                    // Neither the superseded bytes nor the unseen replacement
                    // are approved for a different audience.
                    sourceEdits.insert(id)
                } else {
                    transfers[id] = temporaryID(path)
                }
            }
        }
        guard !transfers.isEmpty else { return [] }
        for (id, entry) in entries {
            if let parent = entry.parent, let fresh = transfers[parent] { entries[id]?.parent = fresh }
        }
        for (id, fresh) in transfers {
            entries[fresh] = entries.removeValue(forKey: id)
            paths[fresh] = paths.removeValue(forKey: id)
            stats[fresh] = stats.removeValue(forKey: id)
            if frozen.remove(id) != nil { frozen.insert(fresh) }
        }

        // A moved folder is different from an explicitly deleted one. Keep
        // any ignored source contents and the folders needed to contain them.
        var preserved: Set<String> = []
        let ignored = remote.tree.nodes.keys.filter { remote.entries[$0] == nil }
        for id in Set(ignored).union(remote.unknown) {
            guard let parent = remote.tree.parent(of: id) ?? base.entries[id]?.parent,
                remote.entries[parent] != nil
            else { continue }
            var ancestor: String? = parent
            while let id = ancestor {
                if transfers[id] != nil {
                    preserved.insert(parent)
                    break
                }
                ancestor = remote.tree.parent(of: id)
            }
        }
        return preserved
    }
}
