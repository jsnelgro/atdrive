import Foundation
import Testing

@testable import ATDriveCore

/// Every way of moving has to behave the same, whichever this machine's filesystem would use.
struct ExclusiveMoveTests {
    enum Support: CaseIterable {
        case everything, noExclusiveRename, noneOfThem

        var ways: [ExclusiveMove.Way] {
            switch self {
            case .everything: ExclusiveMove.ways
            case .noExclusiveRename: [{ _, _ in nil }, ExclusiveMove.linkFile, ExclusiveMove.claimFolder]
            case .noneOfThem: []
            }
        }
    }

    private let root: String

    init() throws { root = try temporaryDirectory().path }

    private func write(_ name: String, _ contents: String) throws {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: "\(root)/\(name)"))
    }

    private func read(_ name: String) -> String? {
        FileManager.default.contents(atPath: "\(root)/\(name)").map { String(decoding: $0, as: UTF8.self) }
    }

    private func makeFolder(_ name: String) throws {
        try FileManager.default.createDirectory(atPath: "\(root)/\(name)", withIntermediateDirectories: false)
    }

    private func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: root).sorted() }

    /// The `errno` it failed with, or `nil` if it moved.
    private func move(_ from: String, _ to: String, _ support: Support) -> Int32? {
        switch ExclusiveMove.move("\(root)/\(from)", to: "\(root)/\(to)", ways: support.ways) {
        case .success: nil
        case .failure(let failure): failure.code
        }
    }

    @Test(arguments: Support.allCases) func movesAFile(_ support: Support) throws {
        try write("a", "contents")
        #expect(move("a", "b", support) == nil)
        #expect(try names() == ["b"])
        #expect(read("b") == "contents")
    }

    @Test(arguments: Support.allCases) func movesAFolderWithWhatsInIt(_ support: Support) throws {
        try makeFolder("a")
        try write("a/file", "contents")
        #expect(move("a", "b", support) == nil)
        #expect(try names() == ["b"])
        #expect(read("b/file") == "contents")
    }

    @Test(arguments: Support.allCases) func movesALinkNotWhatItPointsTo(_ support: Support) throws {
        try write("target", "contents")
        try FileManager.default.createSymbolicLink(atPath: "\(root)/a", withDestinationPath: "target")
        #expect(move("a", "b", support) == nil)
        #expect(try names() == ["b", "target"])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: "\(root)/b") == "target")
    }

    /// Whatever moves, and whatever is there: a folder too, even an empty one.
    @Test(arguments: Support.allCases, [false, true])
    func neverReplaces(_ support: Support, movingAFolder: Bool) throws {
        if movingAFolder {
            try makeFolder("a")
            try write("a/file", "mine")
        } else {
            try write("a", "mine")
        }
        try write("file", "theirs")
        try makeFolder("folder")
        for occupied in ["file", "folder"] { #expect(move("a", occupied, support) == EEXIST) }
        #expect(try names() == ["a", "file", "folder"])
        #expect(read(movingAFolder ? "a/file" : "a") == "mine")
        #expect(read("file") == "theirs")
    }

    @Test(arguments: Support.allCases) func saysWhyItFailed(_ support: Support) throws {
        #expect(move("missing", "b", support) == ENOENT)
        try write("a", "contents")
        #expect(move("a", "nowhere/b", support) == ENOENT)
        #expect(try names() == ["a"])
    }
}
