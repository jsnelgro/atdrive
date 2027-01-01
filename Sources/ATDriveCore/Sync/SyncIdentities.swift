/// A plan keeps referring to an item by its initial key, even when it has
/// moved to a new space twice. Only resolved IDs may leave the sync pass.
struct SyncIdentities {
    /// Constructed only by PlanID, after ruling out a drive ID.
    struct TemporaryID: Hashable {
        let value: String

        fileprivate init(_ value: String) { self.value = value }
    }

    enum PlanID: Hashable {
        case existing(RemoteID)
        case temporary(TemporaryID)

        init(_ value: String) {
            if let id = RemoteID(value) {
                self = .existing(id)
            } else {
                self = .temporary(TemporaryID(value))
            }
        }

        var value: String {
            switch self {
            case .existing(let id): return id.value
            case .temporary(let local): return local.value
            }
        }
    }

    struct RemoteID: Hashable {
        let value: String

        init?(_ value: String) {
            // Reject both temporary plan keys (+path) and the former
            // local-only copy keys (=id). Neither is a drive node ID.
            guard !value.isEmpty, !value.hasPrefix("+"), !value.hasPrefix("=") else { return nil }
            self.value = value
        }
    }

    /// A missing parent cannot silently become the drive root.
    enum Parent: Equatable {
        case root
        case folder(RemoteID)

        var value: String? {
            switch self {
            case .root: return nil
            case .folder(let id): return id.value
            }
        }
    }

    /// The scan stays immutable. Record only the assignments made by this pass.
    private let originals: [String: Node]
    private var assignments: [PlanID: Node] = [:]
    private var moved: [RemoteID: PlanID] = [:]

    init(_ tree: DriveTree) {
        originals = tree.nodes
    }

    subscript(_ key: PlanID) -> Node? {
        if let node = assignments[key] { return node }
        guard case .existing(let id) = key else { return nil }
        return originals[id.value]
    }

    func current(_ key: PlanID) -> RemoteID? {
        // A held item may exist only in the previous checkpoint.
        if let node = self[key] { return RemoteID(node.id) }
        if case .existing(let id) = key { return id }
        return nil
    }

    func parent(_ key: PlanID?) -> Parent? {
        guard let key else { return .root }
        guard self[key]?.isFolder != false, let id = current(key) else { return nil }
        return .folder(id)
    }

    func planID(for id: RemoteID) -> PlanID {
        moved[id] ?? .existing(id)
    }

    func parentPlanID(of key: PlanID) -> PlanID? {
        guard let parent = self[key]?.record.parent, let id = RemoteID(parent) else { return nil }
        return planID(for: id)
    }

    private struct Assignment {
        let key: PlanID
        let node: Node
        let id: RemoteID
    }

    private func checked(_ node: Node, as key: PlanID) throws -> Assignment {
        guard let id = RemoteID(node.id) else { throw ATDriveError.integrity("invalid remote node ID") }
        if let other = moved[id], other != key {
            throw ATDriveError.integrity("two sync entries point to the same node")
        }
        if let existing = self[.existing(id)], .existing(id) != key, existing.id == id.value {
            throw ATDriveError.integrity("replacement ID already exists")
        }
        return Assignment(key: key, node: node, id: id)
    }

    private mutating func assign(_ change: Assignment) {
        if let old = self[change.key], let previous = RemoteID(old.id) { moved[previous] = nil }
        assignments[change.key] = change.node
        if change.key != .existing(change.id) { moved[change.id] = change.key }
    }

    mutating func remember(_ node: Node, as key: PlanID) throws {
        assign(try checked(node, as: key))
    }

    /// Validate the entire subtree before changing either lookup. A bad child
    /// must not leave half a move in the next checkpoint.
    mutating func replace(_ copies: [String: Node]) throws {
        let changes = try copies.map { source, copy in
            guard let id = RemoteID(source) else { throw ATDriveError.integrity("invalid move source") }
            let key = planID(for: id)
            guard self[key]?.id == source else { throw ATDriveError.integrity("stale move source") }
            return try checked(copy, as: key)
        }
        guard Set(changes.lazy.map(\.id)).count == changes.count else {
            throw ATDriveError.integrity("duplicate move target")
        }
        for change in changes { assign(change) }
    }
}
