import Foundation
import Testing

@testable import ATDriveCore

struct JoinedTreeTests {
    @Test func mixedMountsKeepTheirIdentitiesAndDisplayOrder() throws {
        let drive = Drive(
            client: XRPCClient(service: URL(string: "https://example.invalid")!), owner: "did:plc:me", mode: .plain)
        let info = MountInfo(space: "at://did:plc:other/space/app.atdrive.drive/share")
        func mount(_ id: String) -> Node {
            var record = NodeRecord(name: id, parent: nil, kind: .mount)
            record.mount = info
            return Node(id: id, cid: id, record: record)
        }
        func state(_ tree: DriveTree?, name: String? = nil, file: Bool = false, problem: MountProblem? = nil) throws
            -> MountState
        {
            let settings = try JSONValue(encoding: DriveSettings(name: name, file: file))
            let snapshot = DriveSnapshot(
                listing: [(Lexicon.settings, Lexicon.settingsKey, "settings", settings)],
                commit: RepoCommit(rev: "revision", data: Data(repeating: 0, count: 32)), listedAt: Date(),
                reading: drive)
            return MountState(
                info: info, snapshot: tree.map { snapshot.replacingTree($0) }, problem: problem, readOnly: true,
                mode: .plain)
        }
        let child = Node(id: "child", cid: "file", record: NodeRecord(name: "Note.txt", parent: nil, kind: .file))
        let hidden = Node(
            id: "hidden", cid: "hidden", record: NodeRecord(name: "Hidden", parent: "locked", kind: .file))
        let locked = UnreadableNode(id: "locked", cid: "sealed", reason: .missingKey, value: nil)
        let folder = DriveTree([child, hidden], unreadable: [locked])
        let personal = Node(id: "local", cid: "local", record: NodeRecord(name: "Docs", parent: nil, kind: .folder))
        let home = DriveTree([personal] + ["shared", "single", "offline", "gone", "held"].map(mount))
        let mounts = try [
            "shared": state(folder, name: "Docs"),
            "single": state(DriveTree([child]), file: true),
            "offline": state(nil, problem: .unreachable("offline")),
            "gone": state(folder, problem: .access(.deleted)),
            "held": state(folder, name: "Archive", problem: .unreachable("offline")),
        ]
        var spaces = SpacesFolder(settings: SpacesSettings())
        spaces.tree = SpaceTree(SpaceData.Snapshot(account: drive.owner, spaces: [:]))
        let tree = JoinedSnapshot.join(home, mounts, spaces: spaces)
        let top = tree.children(of: nil)
        #expect(top.map(\.id) == ["held", "local", "shared", SpacesFolder.id, "single"])
        #expect(top.map(\.name) == ["Archive", "Docs", "Docs (2)", "Spaces", "Note.txt"])
        #expect(tree.nodes["single"]?.cid == "single|Note.txt+file")
        #expect(tree.nodes["single"]?.record.mount == info)
        #expect(tree.nodes.count == 9)
        #expect(Set(tree.unreadable.keys) == ["offline", "held/locked", "shared/locked"])
        #expect(tree.unreadable["offline"]?.reason == .unavailable)
        for id in ["held", "shared"] {
            #expect(tree.children(of: id).map(\.id) == [id + "/child"])
            #expect(tree.parent(of: id + "/child") == id)
            #expect(tree.unreadableContainer(of: id + "/hidden") == id + "/locked")
            #expect(tree.unreadable[id + "/locked"]?.reason == .missingKey)
        }
        #expect(JoinedSnapshot.join(home, mounts).nodes[SpacesFolder.id] == nil)
    }
}
