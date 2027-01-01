import Foundation
import Testing

@testable import ATDriveCore

extension FolderSyncTests {
    enum SaveTiming: CaseIterable { case beforeMove, beforeInstall, throughOpenFile }

    @Test(arguments: SaveTiming.allCases, [false, true])
    func retirementPreservesRacingSaves(_ timing: SaveTiming, replacing: Bool) throws {
        let sync = try open()
        let state = StateFolder(root: sync.root)
        let path = "\(sync.root)/note"
        try write("note", "original")
        let input = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? input.close() }
        let stat = try #require(LocalFS.status(path)?.stat)
        let file = ScannedFile(stat: stat, digest: try LocalFS.sha256(path))
        let old = "\(state.staging)/1"
        try state.beginStaging(["1": "note"])
        try write(".atdrive/incoming", "remote")
        let incoming = replacing ? "\(state.path)/incoming" : nil
        let save = Data("new edit".utf8)
        let retired = file.retire(path, staging: old, replacingWith: incoming) { from, to in
            if from == path, timing == .beforeMove {
                try? save.write(to: URL(fileURLWithPath: path), options: .atomic)
            }
            let moved = LocalFS.move(from, to: to)
            if moved, from == path {
                if timing == .beforeInstall { try? save.write(to: URL(fileURLWithPath: path)) }
                if timing == .throughOpenFile { try? input.write(contentsOf: save) }
            }
            return moved
        }
        if timing != .beforeInstall || replacing { #expect(!retired) }
        try state.recoverStaging()
        let names = try FileManager.default.contentsOfDirectory(atPath: sync.root)
        let kept = names.filter { $0 != SyncIgnore.stateFolder }.compactMap { read($0) }
        #expect(kept.contains("new edit"))
        #expect(!LocalFS.exists(state.staging))
    }
}

extension FolderSyncTests {
    @Test func uploadDigestMismatchLeavesNoScratchFile() throws {
        let sync = try open()
        let state = StateFolder(root: sync.root)
        let path = "\(sync.root)/note"
        try write("note", "private draft")
        let stat = try #require(LocalFS.status(path)?.stat)

        let upload = try SyncUpload(from: path, scanned: stat, digest: "different", folder: state)
        #expect(upload == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: state.downloads).isEmpty)
        #expect(read("note") == "private draft")
    }
}
