/// A normal move always allocates IDs. Only a transfer has an operation,
/// previous receipts and a policy for reusing IDs.
struct CopyPlan: Sendable {
    enum Transfer: Sendable {
        case share(spaceKey: String)
        case returnFolder(root: String)
        case returnFile(root: String, mount: String)

        var operation: String {
            switch self {
            case .share(let key): return key
            case .returnFolder(let root), .returnFile(let root, _): return root
            }
        }

        func accepts(_ receipt: NodeRecord.Transfer, at node: Node) -> Bool {
            guard receipt.operation == operation, receipt.writtenVersion == node.record.version else { return false }
            switch self {
            case .share: return node.id == receipt.source
            case .returnFolder: return node.id != operation
            case .returnFile(let root, let mount):
                return !node.isFolder && node.id == root && receipt.source == mount
            }
        }
    }

    /// Only a checked receipt can authorize replacing a previous copy.
    struct Replacement {
        let node: Node
        let origin: Drive.CopyOrigin

        fileprivate init(_ node: Node, origin: Drive.CopyOrigin) {
            self.node = node
            self.origin = origin
        }
    }

    enum Write {
        case fresh
        case create(id: String, origin: Drive.CopyOrigin)
        case replace(Replacement)
    }

    enum Decision {
        case reuse(Node)
        case write(Write)
        case allocateChild(Drive.CopyOrigin)
    }

    private enum Operation: Sendable {
        case move
        case transfer(Transfer, previous: [String: Node])
    }

    private let operation: Operation
    static let move = CopyPlan()

    var previous: [String: Node] {
        guard case .transfer(_, let copies) = operation else { return [:] }
        return copies
    }

    private init() { operation = .move }

    init(_ transfer: Transfer, existing: [Node]) throws {
        let copies = try existing.reduce(into: [String: Node]()) { bySource, node in
            guard let receipt = node.record.transfer, transfer.accepts(receipt, at: node),
                bySource[receipt.source] == nil
            else {
                throw ATDriveError.mountUnavailable(
                    path: node.name, why: "an unfinished copy was edited or contains unrelated items")
            }
            bySource[receipt.source] = node
        }
        operation = .transfer(transfer, previous: copies)
    }

    /// Validate the source, revision and placement before allocating any ID.
    static func matches(_ copy: Node, source: Node, in parent: String?, as name: String) -> Bool {
        copy.record.transfer?.sourceRevision == (source.record.version ?? source.cid)
            && copy.record.kind == source.record.kind && copy.record.parent == parent && copy.name == name
            && copy.record.size == source.record.size && copy.record.sha256 == source.record.sha256
    }

    func decide(_ node: Node, in parent: String?, as name: String) throws -> Decision {
        guard case .transfer(let transfer, let previous) = operation else { return .write(.fresh) }
        let source: String
        switch transfer {
        case .returnFile(_, let mount):
            guard !node.isFolder else { throw ATDriveError.isAFolder(node.name) }
            source = mount
        case .share, .returnFolder:
            source = node.id
        }
        let origin = Drive.CopyOrigin(node, operation: transfer.operation, source: source)
        if let copy = previous[source] {
            if Self.matches(copy, source: node, in: parent, as: name) {
                return .reuse(copy)
            }
            // Only a private return home may create another version of a
            // staged copy. A share must restart in a fresh space instead.
            if case .share = transfer {
                throw ATDriveError.mountUnavailable(path: name, why: "the staged share has changed")
            }
            return .write(.replace(Replacement(copy, origin: origin)))
        }
        switch transfer {
        case .share: return .write(.create(id: node.id, origin: origin))
        case .returnFolder: return .allocateChild(origin)
        case .returnFile(let root, _): return .write(.create(id: root, origin: origin))
        }
    }
}
