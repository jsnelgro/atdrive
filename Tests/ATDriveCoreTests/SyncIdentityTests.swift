import Testing

@testable import ATDriveCore

@Suite struct SyncIdentityTests {
    typealias PlanID = SyncIdentities.PlanID

    private func node(_ id: String, parent: String? = nil, folder: Bool = true) -> Node {
        Node(id: id, cid: id, record: NodeRecord(name: "entry", parent: parent, kind: folder ? .folder : .file))
    }

    @Test func aSnapshotCannotBindATemporaryPlanKey() throws {
        let key = PlanID(temporaryID("folder"))
        var ids = SyncIdentities(DriveTree([node(key.value), node("folder")]))
        #expect(ids[key] == nil)
        #expect(ids.current(key) == nil)
        try ids.remember(node("new"), as: key)
        #expect(ids[key]?.id == "new")
        #expect(ids[PlanID("folder")]?.id == "folder")
        #expect(ids.planID(for: try #require(SyncIdentities.RemoteID("new"))) == key)
    }

    @Test func anUncreatedParentIsNeverTheRoot() throws {
        var ids = SyncIdentities(DriveTree([]))
        let parent = PlanID(temporaryID("photos"))
        #expect(ids.parent(nil) == .root)
        #expect(ids.parent(parent) == nil)
        #expect(ids.current(parent) == nil)
        #expect(ids.current(PlanID("=copy")) == nil)
        try ids.remember(node("mount/year"), as: parent)
        #expect(ids.parent(parent)?.value == "mount/year")
        try ids.remember(node("photo", folder: false), as: PlanID("photo"))
        #expect(ids.parent(PlanID("photo")) == nil)
    }

    @Test func secondMoveUsesCurrentIDsButKeepsPlanKeys() throws {
        var ids = SyncIdentities(DriveTree([node("a"), node("b", parent: "a")]))
        try ids.replace(["a": node("mount/x"), "b": node("mount/y", parent: "mount/x")])
        try ids.replace(["mount/x": node("c"), "mount/y": node("d", parent: "c")])
        #expect(ids.current(PlanID("a"))?.value == "c")
        #expect(ids.current(PlanID("b"))?.value == "d")
        #expect(ids.parentPlanID(of: PlanID("b")) == PlanID("a"))
        #expect(throws: ATDriveError.self) { try ids.replace(["mount/x": node("stale")]) }
        #expect(ids.current(PlanID("a"))?.value == "c")
    }

    @Test func aBadMoveLeavesNoPartialMapping() throws {
        var ids = SyncIdentities(DriveTree([node("a"), node("b")]))
        #expect(throws: ATDriveError.self) { try ids.replace(["a": node("x"), "b": node("x")]) }
        #expect(throws: ATDriveError.self) { try ids.remember(node("+local"), as: PlanID("b")) }
        #expect(throws: ATDriveError.self) { try ids.remember(node("a"), as: PlanID("b")) }
        #expect(ids.current(PlanID("a"))?.value == "a")
        #expect(ids.current(PlanID("b"))?.value == "b")
    }
}
