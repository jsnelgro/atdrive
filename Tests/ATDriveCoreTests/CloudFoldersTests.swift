import Foundation
import Testing

@testable import ATDriveCore

/// `atdrive sync` stays out of the folders other sync apps keep on a Mac, ATDrive's own Finder
/// folder above all (it would loop).
@Suite struct CloudFoldersTests {
    /// A home folder with ATDrive's Finder folder, Dropbox's and iCloud Drive in it.
    private func home() throws -> String {
        let home = try temporaryDirectory().resolvingSymlinksInPath().path
        for folder in [
            "Library/CloudStorage/ATDrive-alice.example.com/docs", "Library/CloudStorage/Dropbox",
            "Library/CloudStorage/GoogleDrive-alice@example.com", "Library/Mobile Documents/com~apple~CloudDocs",
        ] {
            try FileManager.default.createDirectory(atPath: "\(home)/\(folder)", withIntermediateDirectories: true)
        }
        return home
    }

    @Test func refusesATDrivesOwnFinderFolder() throws {
        let home = try home()
        let finder = "\(home)/Library/CloudStorage/ATDrive-alice.example.com"
        #expect(CloudFolders.problem(syncing: finder, home: home) == .insideFinderFolder(finder))
        // Inside it, existing or about to be created, and whatever the case of the names.
        for folder in [
            "\(finder)/docs", "\(finder)/new/folder", "\(home)/library/cloudstorage/atdrive-alice.example.com/docs",
        ] {
            #expect(CloudFolders.problem(syncing: folder, home: home) == .insideFinderFolder(folder))
        }
    }

    @Test func refusesOtherAppsFolders() throws {
        let home = try home()
        let dropbox = "\(home)/Library/CloudStorage/Dropbox/work"
        #expect(
            CloudFolders.problem(syncing: dropbox, home: home) == .insideCloudFolder(folder: dropbox, app: "Dropbox"))
        let google = "\(home)/Library/CloudStorage/GoogleDrive-alice@example.com/My Drive"
        #expect(
            CloudFolders.problem(syncing: google, home: home) == .insideCloudFolder(folder: google, app: "GoogleDrive"))
        let icloud = "\(home)/Library/Mobile Documents/com~apple~CloudDocs/atdrive"
        #expect(
            CloudFolders.problem(syncing: icloud, home: home) == .insideCloudFolder(folder: icloud, app: "iCloud Drive")
        )
        let all = "\(home)/Library/CloudStorage"
        #expect(
            CloudFolders.problem(syncing: all, home: home) == .insideCloudFolder(folder: all, app: "other sync apps"))
    }

    @Test func followsSymlinks() throws {
        let home = try home()
        // A link to the Finder folder (as ~/atdrive will be), and a folder to be made under it.
        let link = "\(home)/atdrive"
        try FileManager.default.createSymbolicLink(
            atPath: link, withDestinationPath: "\(home)/Library/CloudStorage/ATDrive-alice.example.com")
        #expect(CloudFolders.problem(syncing: link, home: home) == .insideFinderFolder(link))
        #expect(CloudFolders.problem(syncing: "\(link)/new", home: home) == .insideFinderFolder("\(link)/new"))
    }

    @Test func refusesAFolderWithOneInside() throws {
        let home = try home()
        #expect(
            CloudFolders.problem(syncing: home, home: home)
                == .containsCloudFolder(folder: home, cloud: "\(home)/Library/CloudStorage"))
        #expect(
            CloudFolders.problem(syncing: "\(home)/Library", home: home)
                == .containsCloudFolder(folder: "\(home)/Library", cloud: "\(home)/Library/CloudStorage"))
    }

    @Test func allowsEverywhereElse() throws {
        let home = try home()
        for folder in [
            "\(home)/atdrive", "\(home)/Documents/Drive", "\(home)/Library/CloudStorageNotes",
            "\(home)/Library/Mobile", "/tmp/elsewhere",
        ] {
            #expect(CloudFolders.problem(syncing: folder, home: home) == nil)
        }
        // A home without these folders (Linux) has nothing to stay out of.
        let bare = try temporaryDirectory().path
        #expect(CloudFolders.problem(syncing: bare, home: bare) == nil)
    }
}
