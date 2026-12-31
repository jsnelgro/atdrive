import ATDriveCore
import FileProvider
import Foundation

/// Lists what's in a folder (or the whole drive, for the working set) and reports what
/// changed since a sync anchor.
final class Enumerator: NSObject, NSFileProviderEnumerator {
    enum Scope {
        /// Everything in the drive: how the system learns about changes in the background.
        case workingSet
        /// A folder's direct children (`nil` = top level), or just the item if it's a file.
        case container(String?)
    }

    private let scope: Scope
    private let index: DriveIndex

    init(scope: Scope, index: DriveIndex) {
        self.scope = scope
        self.index = index
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        Task {
            do {
                let view = try await index.refresh()
                let items = try listing(in: view)
                for start in stride(from: 0, to: items.count, by: 200) {
                    observer.didEnumerate(Array(items[start..<min(start + 200, items.count)]))
                }
                observer.finishEnumerating(upTo: nil)
                if case .workingSet = scope { await index.markSeen(view) }
            } catch {
                observer.finishEnumeratingWithError(FileProviderErrors.map(error))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        Task {
            do {
                try await reportChanges(to: observer, since: anchor)
            } catch {
                observer.finishEnumeratingWithError(FileProviderErrors.map(error))
            }
        }
    }

    private func reportChanges(to observer: NSFileProviderChangeObserver, since anchor: NSFileProviderSyncAnchor)
        async throws
    {
        let view = try await index.refresh()
        let (revision, tree) = (view.revision, view.tree)
        var isWorkingSet = false
        // Things a delete here left on the drive (see deleteItem): reported so they come back.
        var resend: Set<String> = []
        if case .workingSet = scope {
            isWorkingSet = true
            resend = await index.takeResend(in: view)
        }
        var updated: [Node] = []
        var deleted: [String] = []
        if revision != anchor.revision {
            // The system has had the drive, which is now gone: not reported as emptied (that
            // would delete everything here), nor re-listed as empty (the same).
            if revision == DriveIndex.emptyRevision { throw NSFileProviderError(.serverUnreachable) }
            // Too old to diff against (e.g. the extension restarted): the system re-lists instead.
            guard let old = await index.tree(at: anchor.revision, for: view) else {
                throw NSFileProviderError(.syncAnchorExpired)
            }
            let changes = tree.changes(since: old)
            updated = changes.updated.filter { isInScope($0.id, in: tree) || isInScope($0.id, in: old) }
            deleted = changes.deleted.filter { isInScope($0, in: old) }
            if revision.hasSuffix(" indexed") != anchor.revision.hasSuffix(" indexed") {
                // Spotlight turned on or off for Spaces: every item in it has new attributes.
                let changed = Set(updated.map(\.id))
                updated += tree.nodes.values.filter {
                    SpacesFolder.contains($0.id) && !changed.contains($0.id) && isInScope($0.id, in: tree)
                }
            }
        }
        let alreadyUpdated = Set(updated.map(\.id))
        let resent = resend.subtracting(alreadyUpdated)
        updated += resent.compactMap { tree.nodes[$0] }
            .sorted { tree.path(of: $0).components.count < tree.path(of: $1).components.count }
        var items = updated.map { view.item($0) }
        // Kept because it can't be read now, as it was last seen: after the folders it's in.
        for id in resent.sorted() where tree.nodes[id] == nil && tree.unreadable[id] != nil {
            if let held = view.held[id] { items.append(view.item(held, parentID: held.record.parent)) }
        }
        if !items.isEmpty { observer.didUpdate(items) }
        if !deleted.isEmpty {
            observer.didDeleteItems(withIdentifiers: deleted.map { NSFileProviderItemIdentifier($0) })
        }
        observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(revision: revision), moreComing: false)
        if isWorkingSet { await index.markSeen(view) }
    }

    func currentSyncAnchor(completionHandler: @escaping @Sendable (NSFileProviderSyncAnchor?) -> Void) {
        Task {
            let revision = try? await index.refresh().revision
            completionHandler(revision.map(NSFileProviderSyncAnchor.init(revision:)))
        }
    }

    /// `held`: what can't be read now, as this Mac last saw it (`DriveIndex.View.held`). Listed
    /// where it was: an item left out of a listing is one the system deletes here.
    private func listing(in view: DriveIndex.View) throws -> [Item] {
        let tree = view.tree
        let held = view.held.values.filter { tree.unreadable[$0.id] != nil }
        let heldIDs = Set(held.map(\.id))
        func heldItems(in folder: String?) -> [Item] {
            held.filter { $0.record.parent == folder }.map { view.item($0, parentID: folder) }
        }
        switch scope {
        case .workingSet:
            // Not what's inside a record this Mac can't read, unless it's held: otherwise it
            // can't be placed.
            return tree.nodes.values.filter {
                tree.unreadableContainer(of: $0.id).map(heldIDs.contains) ?? true
            }.map { view.item($0) } + held.map { view.item($0, parentID: $0.record.parent) }
        case .container(nil):
            return tree.children(of: nil).map { view.item($0) } + heldItems(in: nil)
        case .container(let id?):
            guard let node = tree.nodes[id] else {
                // A folder this Mac could read before but can't now: it's still there, and so is
                // what's inside it.
                if let unreadable = tree.unreadable[id] {
                    // A shared folder that can't be read: not empty, just unreachable for now.
                    if unreadable.reason == .unavailable { throw NSFileProviderError(.serverUnreachable) }
                    return tree.children(of: id).map { view.item($0) } + heldItems(in: id)
                }
                throw NSFileProviderError(.noSuchItem)
            }
            return node.isFolder
                ? tree.children(of: id).map { view.item($0) } + heldItems(in: id) : [view.item(node)]
        }
    }

    /// Whether a node belongs to what this enumerator covers, in a given tree.
    private func isInScope(_ id: String, in tree: DriveTree) -> Bool {
        if tree.nodes[id] == nil {
            // Unreadable in that tree (and since deleted): only the working set covers it, as
            // its folder isn't known.
            guard tree.unreadable[id] != nil, case .workingSet = scope else { return false }
            return true
        }
        switch scope {
        case .workingSet: return true
        case .container(let container):
            return id == container || tree.parent(of: id) == container
        }
    }
}
