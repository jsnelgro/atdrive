import Foundation

/// This machine's settings: the ones that aren't secret and aren't the drive's.
///
/// - The drive's own settings (encryption, how long history is kept) are in its settings record,
///   so every device follows them (`DriveSettings`).
/// - Secrets (the session, this device's key) are never in a config file (`SecretStorage`).
/// - Everything else is here, in `config.toml` (`ConfigFile`), which the CLI and the Mac app both
///   read, and the Mac app's Settings window writes. It's safe to keep in a dotfiles repository.
public struct LocalConfig: Sendable, Equatable {
    /// Seconds between checks for changes made elsewhere: `atdrive sync`'s, and the Mac app's.
    public var syncInterval = 30

    public static let minimumSyncInterval = 5

    /// The synced folder: what `atdrive sync` keeps in sync when it isn't given one, and what
    /// `atdrive sync --install` keeps in sync. As written in the file: `~` is the home folder
    /// (`syncFolderPath`).
    public var syncFolder = "~/atdrive"

    /// `syncFolder` as a path, `~` being `home`.
    public func syncFolderPath(home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        let path =
            syncFolder == "~" ? home : syncFolder.hasPrefix("~/") ? home + syncFolder.dropFirst() : syncFolder
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// Show what's in every space you're in (other apps' data, and spaces shared with you) as a
    /// read-only folder at the top of the drive (`spacesFolder`): in Finder, a synced folder and
    /// the CLI. Off by default: it downloads other people's data, and (once ATDrive's scope is
    /// narrow) needs a wider sign-in (`OAuthLogin.spacesScope`).
    public var spacesEnabled = false

    /// The Spaces folder's name, at the top of the drive. If a folder of yours already has it,
    /// the Spaces folder is numbered (`Spaces (2)`).
    public var spacesFolder = "Spaces"

    /// Let Spotlight search the Spaces folder on a Mac. Off by default, so other people's data
    /// shared with you doesn't turn up in searches.
    public var spacesSpotlight = false

    /// Spaces to show that aren't found by themselves: ones shared with you that you've never
    /// written to (atproto can't list those). Addresses: `at://<handle or DID>/space/<type>/<key>`.
    public var spacesInclude: [String] = []

    /// Spaces not to show, found by themselves or included.
    public var spacesExclude: [String] = []

    /// Respect `.gitignore` files, as well as `.atdriveignore` files (which always are).
    public var ignoreRespectGitignore = true

    /// Ignored everywhere on this computer: lines of a `.atdriveignore` at the top of the drive,
    /// which every ignore file in the drive can override.
    public var ignorePatterns: [String] = IgnoreSettings.defaultPatterns

    /// Where the web client is: links to shares are its pages (`ShareLinkAddress.url(webHost:)`).
    /// A host (`my.atdrive.app`, or `drive.example.com:8443`), or an origin, for a web client run
    /// locally (`http://127.0.0.1:5173`). Empty: links are `atdrive://` ones, which only ATDrive
    /// opens, and nothing depends on a web client.
    public var webHost = ShareLinkAddress.defaultWebHost

    /// Whether `value` can be `webHost`: a host (letters, digits, `.` and `-`) with a port or
    /// not, or an `https://` or `http://` origin (no path).
    public static func isWebHost(_ value: String) -> Bool {
        var host = Substring(value)
        for scheme in ["https://", "http://"] where host.hasPrefix(scheme) { host = host.dropFirst(scheme.count) }
        if let colon = host.lastIndex(of: ":") {
            let port = host[host.index(after: colon)...]
            guard !port.isEmpty, port.count <= 5, port.allSatisfy(\.isASCII), port.allSatisfy(\.isNumber) else {
                return false
            }
            host = host[..<colon]
        }
        return !host.isEmpty && !host.hasPrefix(".") && !host.hasPrefix("-")
            && host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
    }

    /// What decides which files are left alone (`IgnoreRules`).
    public var ignore: IgnoreSettings {
        IgnoreSettings(respectGitignore: ignoreRespectGitignore, patterns: ignorePatterns)
    }

    /// The settings the drive needs to show Spaces; `nil` while it's off.
    public var spaces: SpacesSettings? {
        guard spacesEnabled else { return nil }
        return SpacesSettings(folder: spacesFolder, include: spacesInclude, exclude: spacesExclude)
    }

    public init() {}

    /// Every setting: its key in the file, what it does, and how it's read and written. Adding a
    /// setting is adding one here.
    static let settings: [Setting] = [
        Setting(
            key: "sync.interval",
            help: "Seconds between checks for changes made elsewhere (atdrive sync, and the Mac app). At least 5.",
            read: { config, value in
                guard case .integer(let seconds) = value else { return "must be a whole number of seconds" }
                guard seconds >= LocalConfig.minimumSyncInterval else {
                    return "must be at least \(LocalConfig.minimumSyncInterval) seconds"
                }
                config.syncInterval = seconds
                return nil
            },
            value: { .integer($0.syncInterval) }),
        Setting(
            key: "sync.folder",
            help: "The folder atdrive sync keeps in sync when it isn't given one (~ is your home folder).",
            read: { config, value in
                guard case .string(let folder) = value else { return "must be text, in quotes" }
                guard folder == "~" || folder.hasPrefix("~/") || folder.hasPrefix("/") else {
                    return "must be a full path: starting with / or ~/"
                }
                config.syncFolder = folder
                return nil
            },
            value: { .string($0.syncFolder) }),
        Setting(
            key: "spaces.enabled",
            help:
                "Show what's in every space you're in (other apps' data, spaces shared with you) in a read-only folder in your drive.",
            read: { config, value in
                guard case .boolean(let enabled) = value else { return "must be true or false" }
                config.spacesEnabled = enabled
                return nil
            },
            value: { .boolean($0.spacesEnabled) }),
        Setting(
            key: "spaces.folder",
            help: "The Spaces folder's name, at the top of your drive.",
            read: { config, value in
                guard case .string(let name) = value else { return "must be text, in quotes" }
                guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
                    return "must be a folder name: not empty, and no /"
                }
                config.spacesFolder = name
                return nil
            },
            value: { .string($0.spacesFolder) }),
        Setting(
            key: "spaces.include",
            help: "Spaces shared with you to show though you've never written to them (at://… addresses).",
            read: { config, value in
                guard case .strings(let addresses) = value else { return "must be a list of space addresses" }
                if let bad = addresses.first(where: { !SpacesSettings.isAddress($0) }) {
                    return "has \(bad), which isn't a space's address (at://<handle or DID>/space/<type>/<key>)"
                }
                config.spacesInclude = addresses
                return nil
            },
            value: { .strings($0.spacesInclude) }),
        Setting(
            key: "spaces.exclude",
            help: "Spaces not to show (at://… addresses; `atdrive spaces` lists them).",
            read: { config, value in
                guard case .strings(let addresses) = value else { return "must be a list of space addresses" }
                if let bad = addresses.first(where: { !SpacesSettings.isAddress($0) }) {
                    return "has \(bad), which isn't a space's address (at://<handle or DID>/space/<type>/<key>)"
                }
                config.spacesExclude = addresses
                return nil
            },
            value: { .strings($0.spacesExclude) }),
        Setting(
            key: "spaces.spotlight",
            help: "Let Spotlight search the Spaces folder on a Mac (other people's data included).",
            read: { config, value in
                guard case .boolean(let indexed) = value else { return "must be true or false" }
                config.spacesSpotlight = indexed
                return nil
            },
            value: { .boolean($0.spacesSpotlight) }),
        Setting(
            key: "ignore.respect_gitignore",
            help: "Leave out what .gitignore files ignore, as well as what .atdriveignore files ignore (always).",
            read: { config, value in
                guard case .boolean(let respected) = value else { return "must be true or false" }
                config.ignoreRespectGitignore = respected
                return nil
            },
            value: { .boolean($0.ignoreRespectGitignore) }),
        Setting(
            key: "ignore.patterns",
            help:
                "Ignored everywhere on this computer, in .gitignore's syntax: like a .atdriveignore at the top of the drive. The default is what file browsers and editors leave around; setting it replaces that list.",
            read: { config, value in
                guard case .strings(let patterns) = value else { return "must be a list of patterns, in quotes" }
                if patterns.contains(where: { $0.contains("\n") || $0.contains("\r") }) {
                    return "must have one pattern per item (no line breaks)"
                }
                config.ignorePatterns = patterns
                return nil
            },
            value: { .strings($0.ignorePatterns) }),
        Setting(
            key: "web.host",
            help:
                "Where ATDrive on the web is: links to your shares are its pages (https://<host>/open#…). A host, or an origin such as http://127.0.0.1:5173 for a web client run locally. Empty (\"\"): links are atdrive:// ones, which only ATDrive opens.",
            read: { config, value in
                guard case .string(let host) = value else { return "must be text, in quotes" }
                guard host.isEmpty || LocalConfig.isWebHost(host) else {
                    return
                        "must be a host (my.atdrive.app), an origin (https://drive.example.com) with no path, or \"\" for atdrive:// links"
                }
                config.webHost = host
                return nil
            },
            value: { .string($0.webHost) }),
    ]

    struct Setting: Sendable {
        let key: String
        let help: String
        /// Takes the value from the file; what's wrong with it, if it can't.
        let read: @Sendable (inout LocalConfig, TOMLDocument.Value) -> String?
        let value: @Sendable (LocalConfig) -> TOMLDocument.Value
    }
}

/// `config.toml`: `LocalConfig` as a file.
///
/// The CLI's is `$ATDRIVE_CONFIG_DIR/config.toml`, or else `~/.config/atdrive/config.toml`
/// (on Linux, `$XDG_CONFIG_HOME/atdrive/config.toml` if that's set). The Mac app, which can't see
/// your shell's variables, always uses `~/.config/atdrive/config.toml`; so on a Mac the CLI does
/// too, unless `ATDRIVE_CONFIG_DIR` says otherwise (`isTheMacApps` tells).
public struct ConfigFile: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// Whether the CLI follows `XDG_CONFIG_HOME`: not on a Mac, where the app can't.
    #if os(macOS)
        public static let followsXDGConfigHome = false
    #else
        public static let followsXDGConfigHome = true
    #endif

    /// The CLI's.
    public static func standard(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        followingXDG: Bool = followsXDGConfigHome
    ) -> ConfigFile {
        let directory: URL
        if let configured = environment["ATDRIVE_CONFIG_DIR"], !configured.isEmpty {
            directory = URL(fileURLWithPath: (configured as NSString).expandingTildeInPath, isDirectory: true)
        } else if followingXDG, let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            directory = URL(fileURLWithPath: xdg, isDirectory: true).appendingPathComponent("atdrive")
        } else {
            directory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".config/atdrive", isDirectory: true)
        }
        return ConfigFile(url: directory.appendingPathComponent("config.toml"))
    }

    /// `~/.config/atdrive/config.toml` in `home`: the Mac app's (sandboxed, it passes the real
    /// home folder, not its container).
    public static func inHome(_ home: URL) -> ConfigFile {
        ConfigFile(url: home.appendingPathComponent(".config/atdrive/config.toml"))
    }

    /// Whether this is the file the Mac app reads (`inHome`), for home folder `home`.
    public func isTheMacApps(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        url.standardizedFileURL.path == Self.inHome(home).url.standardizedFileURL.path
    }

    /// The settings, and how each came to be.
    public struct Loaded: Sendable, Equatable {
        public var config: LocalConfig
        /// Every setting, in order, with its value as TOML.
        public var entries: [Entry]
        /// Keys the file sets that ATDrive doesn't know (misspelled, or from a newer version).
        public var unknownKeys: [String]
        public var exists: Bool
    }

    public struct Entry: Sendable, Equatable {
        public var key: String
        /// As TOML, on one line.
        public var value: String
        /// As TOML, as a file has it (a list one item per line).
        public var fileValue: String
        public var help: String
        /// In the file, rather than the default.
        public var isSet: Bool
    }

    /// The settings: the defaults where the file doesn't say, or there's no file. Throws
    /// `ConfigError` for a file that can't be read as TOML, or a value that's wrong.
    public func load() throws -> LocalConfig { try loadInDetail().config }

    public func loadInDetail() throws -> Loaded {
        let (document, original) = try read()
        return try decode(document, exists: original != nil)
    }

    private func decode(_ document: TOMLDocument, exists: Bool) throws -> Loaded {
        var config = LocalConfig()
        var entries: [Entry] = []
        for setting in LocalConfig.settings {
            if let entry = document.entries[setting.key] {
                if let problem = setting.read(&config, entry.value) {
                    throw ConfigError(file: url, line: entry.line + 1, message: "\(setting.key) \(problem)")
                }
            }
            entries.append(
                Entry(
                    key: setting.key, value: setting.value(config).description,
                    fileValue: setting.value(config).fileText, help: setting.help,
                    isSet: document.entries[setting.key] != nil))
        }
        let known = Set(LocalConfig.settings.map(\.key))
        let unknown = document.entries.keys.filter { !known.contains($0) }.sorted()
        return Loaded(config: config, entries: entries, unknownKeys: unknown, exists: exists)
    }

    /// Changes settings, writing only the ones that changed, each in place: the rest of the file
    /// (comments included) stays as it is. Creates the file if there's none. Refuses a file it
    /// can't read rather than replace it.
    public func update(_ change: (inout LocalConfig) -> Void) throws {
        let (document, original) = try read()
        let exists = original != nil
        let before = try decode(document, exists: exists).config
        var after = before
        change(&after)
        let changed = LocalConfig.settings.filter { $0.value(after) != $0.value(before) }
        guard !changed.isEmpty else { return }
        var edited = exists ? document : try! TOMLDocument(parsing: Self.header)
        for setting in changed {
            var check = LocalConfig()
            if let problem = setting.read(&check, setting.value(after)) {
                throw ConfigError(file: url, line: nil, message: "\(setting.key) \(problem)")
            }
            edited.set(setting.key, to: setting.value(after))
        }
        try write(edited.text, replacing: original)
    }

    /// What a new file starts with.
    static let header = """
        # ATDrive's settings for this computer. Nothing secret is kept here, so this file is safe to
        # keep with your dotfiles. Your session and this device's key are kept elsewhere: run
        # `atdrive config` to see where, and every setting there is.

        """

    private func contents() throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    private func read() throws -> (TOMLDocument, Data?) {
        let original = try contents()
        guard let text = String(data: original ?? Data(), encoding: .utf8) else {
            throw ConfigError(file: url, line: nil, message: "expected UTF-8")
        }
        do {
            return (try TOMLDocument(parsing: text), original)
        } catch {
            throw ConfigError(file: url, line: error.line, message: error.message)
        }
    }

    /// Lock a stable sibling because replacing the config changes its inode. The
    /// caller's edit runs outside this lock and is never replayed on different input.
    private func write(_ text: String, replacing original: Data?) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lock = directory.appendingPathComponent(".\(url.lastPathComponent).lock")
        let descriptor = open(lock.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        let conflict = ConfigError(file: url, line: nil, message: "settings changed during this edit, please retry")
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            if errno == EWOULDBLOCK { throw conflict }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try Data(text.utf8).write(to: temporary, options: .withoutOverwriting)
        do {
            guard try contents() == original else { throw conflict }
            try replace(url, with: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}

extension ConfigFile.Loaded {
    /// Every setting as config.toml would have it, each under its table with its help as a
    /// comment above: what the file sets as it is, and the defaults commented out (`# key = …`).
    /// What `atdrive config` shows. It's TOML, so any of it can be copied into the file.
    public var toml: String {
        var lines: [String] = []
        var table: Substring?
        for entry in entries {
            let parts = entry.key.split(separator: ".", maxSplits: 1)
            let (section, key) = parts.count == 2 ? (parts[0], parts[1]) : ("", parts[0])
            if section != table {
                if !lines.isEmpty { lines.append("") }
                if !section.isEmpty { lines.append("[\(section)]") }
                table = section
            } else {
                lines.append("")
            }
            lines += Self.wrap(entry.help, width: 98).map { "# \($0)" }
            let assignment = "\(key) = \(entry.fileValue)".split(separator: "\n", omittingEmptySubsequences: false)
            lines += assignment.map { entry.isSet ? String($0) : "# \($0)" }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func wrap(_ text: String, width: Int) -> [String] {
        var lines: [String] = []
        var line = ""
        for word in text.split(separator: " ") {
            if !line.isEmpty, line.count + 1 + word.count > width {
                lines.append(line)
                line = ""
            }
            line += line.isEmpty ? String(word) : " \(word)"
        }
        if !line.isEmpty { lines.append(line) }
        return lines
    }
}

/// `config.toml` can't be used as it is.
public struct ConfigError: Error, Equatable, CustomStringConvertible {
    public let file: URL
    public let line: Int?
    public let message: String

    public var description: String {
        "\(file.path)\(line.map { ", line \($0)" } ?? ""): \(message)"
    }
}
