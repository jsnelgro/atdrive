import Foundation
import Testing

@testable import ATDriveCore

/// `~/atdrive` on a Mac with the app: a link to the Finder folder, which replaces nothing of yours,
/// and a folder `atdrive sync` kept, synced once more and moved to the Trash.
@Suite struct FinderLinkTests {
    let home: String
    /// An ATDrive Finder folder, as macOS makes one.
    let finder: String
    let link: String

    init() throws {
        home = try temporaryDirectory().resolvingSymlinksInPath().path
        finder = "\(home)/Library/CloudStorage/ATDrive-alice.example.com"
        try FileManager.default.createDirectory(atPath: finder, withIntermediateDirectories: true)
        link = "\(home)/atdrive"
    }

    func destination() -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: link) }

    @Test func tellsWhatsThere() throws {
        #expect(FinderLink.existing(at: link) == .nothing)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: finder)
        #expect(FinderLink.existing(at: link) == .link(finder))
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createDirectory(atPath: link, withIntermediateDirectories: true)
        #expect(FinderLink.existing(at: link) == .folder)
        try FileManager.default.createDirectory(atPath: "\(link)/.atdrive", withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: "\(link)/.atdrive/state.json"))
        #expect(FinderLink.existing(at: link) == .syncedFolder)
        try Data().write(to: URL(fileURLWithPath: "\(home)/file"))
        #expect(FinderLink.existing(at: "\(home)/file") == .other)
    }

    @Test func knowsAFinderFolder() {
        #expect(FinderLink.isFinderFolder(finder))
        #expect(FinderLink.isFinderFolder("/Users/bob/library/cloudstorage/atdrive-bob.example.com/"))
        #expect(!FinderLink.isFinderFolder("\(home)/Library/CloudStorage/Dropbox"))
        #expect(!FinderLink.isFinderFolder("\(finder)/docs"))
        #expect(!FinderLink.isFinderFolder("\(home)/ATDrive-alice.example.com"))
    }

    @Test func linksAndMendsTheLink() throws {
        #expect(try FinderLink.link(link, to: finder) == .linked)
        #expect(destination() == finder)
        #expect(try FinderLink.link(link, to: finder) == .alreadyLinked)
        // Signed in again under another handle: the Finder folder's name changed.
        let renamed = "\(home)/Library/CloudStorage/ATDrive-alice.bsky.social"
        try FileManager.default.createDirectory(atPath: renamed, withIntermediateDirectories: true)
        #expect(try FinderLink.link(link, to: renamed) == .linked)
        #expect(destination() == renamed)
        // A link to nothing (the folder it named is gone) is mended too.
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "\(home)/gone")
        #expect(try FinderLink.link(link, to: finder) == .linked)
        #expect(destination() == finder)
        // A custom place, in a folder that isn't there yet.
        #expect(try FinderLink.link("\(home)/Work/drive", to: finder) == .linked)
    }

    @Test func replacesNothingOfYours() throws {
        // Your own link to a folder that's there.
        try FileManager.default.createDirectory(atPath: "\(home)/Elsewhere", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "Elsewhere")
        #expect(try FinderLink.link(link, to: finder) == .blocked(.link("Elsewhere")))
        #expect(destination() == "Elsewhere")
        try FileManager.default.removeItem(atPath: link)
        // A folder, synced or not, and a file.
        try FileManager.default.createDirectory(atPath: "\(link)/.atdrive", withIntermediateDirectories: true)
        #expect(try FinderLink.link(link, to: finder) == .blocked(.folder))
        try Data("{}".utf8).write(to: URL(fileURLWithPath: "\(link)/.atdrive/state.json"))
        #expect(try FinderLink.link(link, to: finder) == .blocked(.syncedFolder))
        try Data().write(to: URL(fileURLWithPath: "\(home)/file"))
        #expect(try FinderLink.link("\(home)/file", to: finder) == .blocked(.other))
        #expect(FinderLink.existing(at: link) == .syncedFolder)
    }

    @Test func removesOnlyItsOwnLink() throws {
        #expect(!FinderLink.remove(link))
        _ = try FinderLink.link(link, to: finder)
        #expect(FinderLink.remove(link))
        #expect(FinderLink.existing(at: link) == .nothing)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "\(home)/Elsewhere")
        #expect(!FinderLink.remove(link))
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createDirectory(atPath: link, withIntermediateDirectories: true)
        #expect(!FinderLink.remove(link))
        #expect(FinderLink.existing(at: link) == .folder)
    }

    @Test func decidesWhatAtdriveSyncDoesOnAMac() throws {
        let record = FinderFolderRecord(account: "did:plc:alice", path: finder)
        // The atdrive inside the app links, to where the app said, or to the only Finder folder.
        #expect(FinderMode.decide(record: record, insideApp: true, home: home) == .link(finder: finder))
        #expect(FinderMode.decide(record: nil, insideApp: true, home: home) == .link(finder: finder))
        // Another atdrive leaves the drive to the app.
        #expect(FinderMode.decide(record: nil, insideApp: false, home: home) == .refuse(finder: finder))
        // Two Finder folders and no record: not guessed.
        try FileManager.default.createDirectory(
            atPath: "\(home)/Library/CloudStorage/ATDrive-bob.example.com", withIntermediateDirectories: true)
        #expect(FinderMode.decide(record: nil, insideApp: true, home: home) == .folderSync)
        #expect(FinderMode.decide(record: record, insideApp: true, home: home) == .link(finder: finder))
        // No app (and other apps' folders don't count): sync, as on Linux.
        let bare = try temporaryDirectory().path
        try FileManager.default.createDirectory(
            atPath: "\(bare)/Library/CloudStorage/Dropbox", withIntermediateDirectories: true)
        #expect(FinderMode.finderFolders(home: bare).isEmpty)
        #expect(FinderMode.decide(record: nil, insideApp: false, home: bare) == .folderSync)
        #expect(FinderMode.decide(record: nil, insideApp: true, home: bare) == .folderSync)
    }

    @Test func recordsTheFinderFolderForTheCommandInsideTheApp() throws {
        let container = try temporaryDirectory()
        #expect(FinderFolderRecord.load(container: container) == nil)
        let record = FinderFolderRecord(account: "did:plc:alice", path: finder)
        try record.save(container: container)
        #expect(FinderFolderRecord.load(container: container) == record)
        FinderFolderRecord.delete(container: container)
        #expect(FinderFolderRecord.load(container: container) == nil)
    }
}

/// A folder `atdrive sync` kept, retired for the Finder folder: synced once more, then moved to
/// the Trash with what only it had, and never deleted.
@Suite struct RetiringASyncedFolderTests {
    let pds = FakePDS()
    let drive: Drive
    let folder: URL
    let trash: URL

    init() async throws {
        drive = pds.device("here")
        _ = try await drive.create(encrypted: TestMode.encrypted)
        folder = try temporaryDirectory().appendingPathComponent("atdrive")
        trash = try temporaryDirectory()
    }

    func write(_ path: String, _ contents: String) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }

    func moveToTrash(_ path: String) async throws {
        try FileManager.default.moveItem(atPath: path, toPath: trash.appendingPathComponent("atdrive").path)
    }

    @Test func syncsItOnceMoreThenMovesItToTheTrash() async throws {
        try write("notes.txt", "one")
        try await FolderSync(folder: folder, drive: drive, settle: 0).sync()
        // Changed since `atdrive sync` last ran, and things the drive never gets.
        try write("notes.txt", "two")
        // New on the drive since: not downloaded into a folder bound for the Trash.
        let elsewhere = pds.device("elsewhere", keyring: drive.keyring)
        let big = try temporaryDirectory().appendingPathComponent("big.bin")
        try Data(repeating: 7, count: 64).write(to: big)
        _ = try await elsewhere.upload(big, as: "big.bin", in: nil)
        try write("new.txt", "new")
        try write(".DS_Store", "x")
        try write(".atdriveignore", "build/\n")
        try write("build/out.o", "x")

        let retired = try await FinderLink.retire(
            folder.path, drive: JoinedDrive(home: drive, access: nil), ignore: IgnoreSettings(),
            moveToTrash: moveToTrash)
        #expect(retired.synced)
        #expect(retired.onlyHere == [".DS_Store", "build"])
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(FileManager.default.fileExists(atPath: trash.appendingPathComponent("atdrive/notes.txt").path))
        #expect(!FileManager.default.fileExists(atPath: trash.appendingPathComponent("atdrive/big.bin").path))

        let tree = try await drive.tree()
        let found = try tree.locate(DrivePath("/notes.txt"))
        let notes = try #require(found)
        var data = Data()
        try await drive.read(notes) { data += $0 }
        #expect(String(decoding: data, as: UTF8.self) == "two")
        let new = try? tree.locate(DrivePath("/new.txt"))
        let build = try? tree.locate(DrivePath("/build"))
        #expect(new != nil)
        #expect(build == nil)
    }

    @Test func waitsWhileAtdriveSyncIsSyncingIt() async throws {
        try write("notes.txt", "one")
        let running = try FolderSync(folder: folder, drive: drive, settle: 0)
        try await running.sync()
        await #expect(throws: SyncError.self) {
            try await FinderLink.retire(
                folder.path, drive: JoinedDrive(home: drive, access: nil), ignore: IgnoreSettings(),
                moveToTrash: moveToTrash)
        }
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("notes.txt").path))
        _ = running
    }

    @Test func movesAnotherAccountsFolderWithoutSyncingIt() async throws {
        let bob = pds.device("bob", account: pds.addAccount("bob"))
        _ = try await bob.create(encrypted: TestMode.encrypted)
        try write("theirs.txt", "bob's")
        try await FolderSync(folder: folder, drive: bob, settle: 0).sync()

        let retired = try await FinderLink.retire(
            folder.path, drive: JoinedDrive(home: drive, access: nil), ignore: IgnoreSettings(),
            moveToTrash: moveToTrash)
        #expect(!retired.synced)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        let tree = try await drive.tree()
        let theirs = try? tree.locate(DrivePath("/theirs.txt"))
        #expect(theirs == nil)
    }
}
