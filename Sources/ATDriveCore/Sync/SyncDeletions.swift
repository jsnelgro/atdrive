/// Start at the outermost deletions. A retained child is a boundary:
/// ignored contents travel with it, even if its planned move was blocked.
/// Use iterative postorder so no path or recursive call is needed per node.
struct SyncDeletions {
    let roots: [String]
    let ordered: [String]

    init(_ deleted: Set<String>, in tree: DriveTree, includeIgnored: (String) -> Bool) {
        let roots = deleted.filter { tree.parent(of: $0).map(deleted.contains) != true }
        self.roots = roots.sorted()
        var order: [String] = []
        var visited = Set<String>()
        var stack = self.roots.map { ($0, false) }
        while let (id, expanded) = stack.popLast() {
            if expanded {
                order.append(id)
                continue
            }
            // A tracked root can also be reached through an ignored parent.
            guard visited.insert(id).inserted else { continue }
            stack.append((id, true))
            for child in tree.children(of: id) where deleted.contains(child.id) || includeIgnored(child.id) {
                stack.append((child.id, false))
            }
        }
        ordered = order
    }
}
