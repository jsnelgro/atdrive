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
    }

    static let move = CopyPlan()
    private let transfer: Transfer?
    let previous: [String: Node]

    private init() {
        transfer = nil
        previous = [:]
    }

    init(_ transfer: Transfer, existing: [Node]) throws {
        var bySource: [String: Node] = [:]
        for node in existing {
            guard let receipt = node.record.transfer, transfer.accepts(receipt, at: node),
                bySource[receipt.source] == nil
            else {
                throw ATDriveError.mountUnavailable(
                    path: node.name, why: "an unfinished copy was edited or contains unrelated items")
            }
            bySource[receipt.source] = node
        }
        self.transfer = transfer
        previous = bySource
    }

    func decide(_ node: Node, in parent: String?, as name: String, nextID: () -> String) throws -> Decision {
        guard let transfer else { return .write(.fresh) }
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
            if copy.record.transfer?.sourceRevision == origin.revision, copy.record.kind == node.record.kind,
                copy.record.parent == parent, copy.name == name, copy.record.size == node.record.size,
                copy.record.sha256 == node.record.sha256
            {
                return .reuse(copy)
            }
            // Only a private return home may create another version of a
            // staged copy. A share must restart in a fresh space instead.
            if case .share = transfer {
                throw ATDriveError.mountUnavailable(path: name, why: "the staged share has changed")
            }
            return .write(.replace(Replacement(copy, origin: origin)))
        }
        let id: String
        switch transfer {
        case .share: id = node.id
        case .returnFolder: id = nextID()
        case .returnFile(let root, _): id = root
        }
        return .write(.create(id: id, origin: origin))
    }
}
