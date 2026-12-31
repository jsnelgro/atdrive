import Foundation
import Testing

@testable import ATDriveCore

struct ExclusiveMoveTests {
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
    private func move(_ from: String, _ to: String) -> Int32? {
        switch ExclusiveMove.move("\(root)/\(from)", to: "\(root)/\(to)") {
        case .success: nil
        case .failure(let failure): failure.code
        }
    }

    @Test func movesAFile() throws {
        try write("a", "contents")
        #expect(move("a", "b") == nil)
        #expect(try names() == ["b"])
        #expect(read("b") == "contents")
    }

    @Test func movesAFolderWithWhatsInIt() throws {
        try makeFolder("a")
        try write("a/file", "contents")
        #expect(move("a", "b") == nil)
        #expect(try names() == ["b"])
        #expect(read("b/file") == "contents")
    }

    @Test func movesALinkNotWhatItPointsTo() throws {
        try write("target", "contents")
        try FileManager.default.createSymbolicLink(atPath: "\(root)/a", withDestinationPath: "target")
        #expect(move("a", "b") == nil)
        #expect(try names() == ["b", "target"])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: "\(root)/b") == "target")
    }

    /// Whatever moves, and whatever is there: a folder too, even an empty one.
    @Test(arguments: [false, true])
    func neverReplaces(movingAFolder: Bool) throws {
        if movingAFolder {
            try makeFolder("a")
            try write("a/file", "mine")
        } else {
            try write("a", "mine")
        }
        try write("file", "theirs")
        try makeFolder("folder")
        for occupied in ["file", "folder"] { #expect(move("a", occupied) == EEXIST) }
        #expect(try names() == ["a", "file", "folder"])
        #expect(read(movingAFolder ? "a/file" : "a") == "mine")
        #expect(read("file") == "theirs")
    }

    @Test func saysWhyItFailed() throws {
        #expect(move("missing", "b") == ENOENT)
        try write("a", "contents")
        #expect(move("a", "nowhere/b") == ENOENT)
        #expect(try names() == ["a"])
    }

    @Test(arguments: [EINVAL, ENOSYS, ENOTSUP, EPERM])
    func unsupportedMovePreservesBothPaths(_ code: Int32) throws {
        try write("a", "mine")
        let from = "\(root)/a"
        let to = "\(root)/b"
        let result = ExclusiveMove.move(from, to: to) { _, _ in code }
        #expect(throws: ExclusiveMove.Failure(code: code)) { try result.get() }
        #expect(try names() == ["a"])
        #expect(read("a") == "mine")

        let raced = ExclusiveMove.move(from, to: to) { _, _ in
            try? write("a", "revised")
            try? write("b", "competing save")
            return code
        }
        #expect(throws: ExclusiveMove.Failure(code: code)) { try raced.get() }
        #expect(read("a") == "revised")
        #expect(read("b") == "competing save")
    }
}
