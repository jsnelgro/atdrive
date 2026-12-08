import AppKit
import Foundation

/// Lets the sandboxed app reach the folder the synced folder's link goes in (`sync.folder`'s
/// parent), wherever it is. The sandbox lets it into `~/atdrive` by itself (an entitlement);
/// anywhere else needs the user to have chosen the folder once (`choose`), which is remembered as
/// a security-scoped bookmark, so the app can make and mend the link there from then on.
@MainActor
enum FolderAccess {
    private static let key = "syncFolderParentBookmark"

    /// Asks where to put the link: a folder, with `name` (the link's name) going in it. The
    /// chosen folder is remembered; the link's path is returned (for `sync.folder`).
    static func choose(name: String, startingIn current: URL?) -> String? {
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = current
        panel.message = "Choose the folder to put “\(name)”, the link to your drive, in."
        panel.prompt = "Put It Here"
        guard panel.runModal() == .OK, let folder = panel.url else { return nil }
        if let bookmark = try? folder.bookmarkData(
            options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        {
            UserDefaults.standard.set(bookmark, forKey: key)
        }
        return folder.appendingPathComponent(name).path
    }

    /// Runs `body` with access to `folder`, if it's the one chosen (or inside it); otherwise
    /// just runs it, which the sandbox allows for `~/atdrive` only.
    static func reaching<T>(_ folder: String, _ body: () async throws -> T) async rethrows -> T {
        guard let chosen = chosenFolder(), folder == chosen.path || folder.hasPrefix(chosen.path + "/"),
            chosen.startAccessingSecurityScopedResource()
        else { return try await body() }
        defer { chosen.stopAccessingSecurityScopedResource() }
        return try await body()
    }

    /// The folder chosen last, if its bookmark still resolves (renewed if it's gone stale).
    private static func chosenFolder() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        var stale = false
        guard
            let url = try? URL(
                resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale)
        else { return nil }
        if stale, url.startAccessingSecurityScopedResource() {
            defer { url.stopAccessingSecurityScopedResource() }
            if let renewed = try? url.bookmarkData(
                options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            {
                UserDefaults.standard.set(renewed, forKey: key)
            }
        }
        return url.standardizedFileURL
    }
}
