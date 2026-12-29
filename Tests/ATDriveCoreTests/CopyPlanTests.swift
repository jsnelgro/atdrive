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
        for (policy, expected, original) in [
            (CopyPlan.Transfer.share(spaceKey: "space"), "source", "source"),
            (.returnFolder(root: "root"), "generated", "source"),
            (.returnFile(root: "root", mount: "mount"), "root", "mount"),
        ] {
            let plan = try CopyPlan(policy, existing: [])
            let decision = try plan.decide(source(), in: nil, as: "entry", nextID: { "generated" })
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
            try plan.decide(source(folder: true), in: nil, as: "entry", nextID: { "unused" })
        }
        let unrelated = staged("root", operation: "root", from: "other")
        #expect(throws: ATDriveError.self) { try CopyPlan(file, existing: [unrelated]) }
    }

    @Test func supersededShareCannotBecomeHistory() throws {
        let previous = staged("source", operation: "space", from: "source")
        let plan = try CopyPlan(.share(spaceKey: "space"), existing: [previous])
        #expect(throws: ATDriveError.self) {
            try plan.decide(source(version: "v2"), in: nil, as: "entry", nextID: { "unused" })
        }
        #expect(throws: ATDriveError.self) { try CopyPlan(.share(spaceKey: "other"), existing: [previous]) }
    }

    @Test func onlyAVerifiedReturnCanBeReplaced() throws {
        let previous = staged("source", operation: "space", from: "source")
        let plan = try CopyPlan(.returnFolder(root: "space"), existing: [previous])
        guard case .reuse(let copy) = try plan.decide(source(), in: nil, as: "entry", nextID: { "unused" }),
            case .write(.replace(let edit)) = try plan.decide(
                source(version: "v2"), in: nil, as: "entry", nextID: { "unused" })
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
