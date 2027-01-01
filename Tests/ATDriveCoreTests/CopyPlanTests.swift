import Testing

@testable import ATDriveCore

@Suite struct CopyPlanTests {
    private func source(folder: Bool = false, version: String = "v1") -> Node {
        var record = NodeRecord(name: "entry", parent: nil, kind: folder ? .folder : .file)
        record.version = version
        return Node(id: "source", cid: "cid", record: record)
    }

    private func staged(_ id: String, operation: String, from source: String) -> Node {
        var record = NodeRecord(name: "entry", parent: nil, kind: .file)
        record.version = "saved"
        record.transfer = NodeRecord.Transfer(
            operation: operation, source: source, sourceRevision: "v1", writtenVersion: "saved")
        return Node(id: id, cid: "copy", record: record)
    }

    @Test func onlyAReturnedFolderAllocatesChildIDs() throws {
        let folder = try CopyPlan(.returnFolder(root: "root"), existing: [])
        guard case .allocateChild(let child) = try folder.decide(source(), in: nil, as: "entry") else {
            Issue.record("a returned folder must allocate an ID for each new child")
            return
        }
        #expect(child.source == "source")
        #expect(child.operation == "root")
        for (policy, expected, original) in [
            (CopyPlan.Transfer.share(spaceKey: "space"), "source", "source"),
            (.returnFile(root: "root", mount: "mount"), "root", "mount"),
        ] {
            let plan = try CopyPlan(policy, existing: [])
            let decision = try plan.decide(source(), in: nil, as: "entry")
            guard case .write(.create(let id, let origin)) = decision else {
                Issue.record("missing transfer creation")
                return
            }
            #expect(id == expected)
            #expect(origin.source == original)
        }
    }

    @Test func aSingleFilePlanCannotStageAFolderOrAnotherMount() throws {
        let file = CopyPlan.Transfer.returnFile(root: "root", mount: "mount")
        let plan = try CopyPlan(file, existing: [])
        #expect(throws: ATDriveError.self) {
            try plan.decide(source(folder: true), in: nil, as: "entry")
        }
        let unrelated = staged("root", operation: "root", from: "other")
        #expect(throws: ATDriveError.self) { try CopyPlan(file, existing: [unrelated]) }
    }

    @Test func anUnchangedRevisionDoesNotAuthorizeADifferentPlacement() throws {
        let previous = staged("source", operation: "space", from: "source")
        let plan = try CopyPlan(.share(spaceKey: "space"), existing: [previous])
        #expect(throws: ATDriveError.self) { try plan.decide(source(), in: "elsewhere", as: "entry") }
        #expect(throws: ATDriveError.self) { try plan.decide(source(), in: nil, as: "renamed") }
        guard case .reuse(let node) = try plan.decide(source(), in: nil, as: "entry") else {
            Issue.record("a rejected decision must leave the original plan intact")
            return
        }
        #expect(node == previous)
    }

    @Test func duplicateSourceReceiptsCannotCreateAPlan() {
        let copies = ["a", "b"].map { staged($0, operation: "root", from: "source") }
        #expect(throws: ATDriveError.self) { try CopyPlan(.returnFolder(root: "root"), existing: copies) }
    }

    @Test func supersededShareCannotBecomeHistory() throws {
        let previous = staged("source", operation: "space", from: "source")
        let plan = try CopyPlan(.share(spaceKey: "space"), existing: [previous])
        #expect(throws: ATDriveError.self) {
            try plan.decide(source(version: "v2"), in: nil, as: "entry")
        }
        #expect(throws: ATDriveError.self) { try CopyPlan(.share(spaceKey: "other"), existing: [previous]) }
    }

    @Test func onlyAVerifiedReturnCanBeReplaced() throws {
        let previous = staged("source", operation: "space", from: "source")
        let plan = try CopyPlan(.returnFolder(root: "space"), existing: [previous])
        guard case .reuse(let copy) = try plan.decide(source(), in: nil, as: "entry"),
            case .write(.replace(let edit)) = try plan.decide(
                source(version: "v2"), in: nil, as: "entry")
        else {
            Issue.record("expected reuse followed by replacement")
            return
        }
        #expect(copy == previous)
        #expect(edit.node == previous)
        #expect(edit.origin.revision == "v2")
        #expect(throws: ATDriveError.self) { try CopyPlan(.returnFolder(root: "other"), existing: [previous]) }
    }
}
