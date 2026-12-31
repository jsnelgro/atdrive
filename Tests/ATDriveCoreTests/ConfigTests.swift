import Foundation
import Testing

@testable import ATDriveCore

/// `config.toml` (read, and edited in place) and where secrets are kept instead.
@Suite struct ConfigTests {
    let directory: URL

    init() throws {
        directory = try temporaryDirectory()
    }

    func configFile(_ text: String? = nil) throws -> ConfigFile {
        let file = ConfigFile(url: directory.appendingPathComponent("atdrive/config.toml"))
        if let text {
            try FileManager.default.createDirectory(
                at: file.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file.url)
        }
        return file
    }

    func text(_ file: ConfigFile) throws -> String { try String(contentsOf: file.url, encoding: .utf8) }

    // MARK: Reading

    @Test func noFileMeansTheDefaults() throws {
        let loaded = try configFile().loadInDetail()
        #expect(loaded.config == LocalConfig())
        #expect(!loaded.exists)
        #expect(
            loaded.entries.map(\.key) == [
                "sync.interval", "sync.folder", "spaces.enabled", "spaces.folder", "spaces.include", "spaces.exclude",
                "spaces.spotlight", "ignore.respect_gitignore", "ignore.patterns", "web.host",
            ])
        #expect(loaded.entries.allSatisfy { !$0.isSet })
    }

    @Test func showsEverySettingAsTOML() throws {
        let file = try configFile(
            """
            [sync]
            interval = 60
            [ignore]
            patterns = ["node_modules/", '\\#*#']
            """)
        let loaded = try file.loadInDetail()
        let shown = loaded.toml
        #expect(shown.contains("[sync]\n# Seconds between checks"))
        #expect(shown.contains("\ninterval = 60\n"))
        #expect(shown.contains("\n# enabled = false\n"))
        #expect(shown.contains("patterns = [\n  \"node_modules/\",\n  \"\\\\#*#\",\n]"))
        #expect(!shown.split(separator: "\n").contains { $0.count > 100 && $0.hasPrefix("# ") && !$0.contains(" = ") })

        // It's a config.toml: as it is, it means the same settings…
        let asShown = try configFile(shown).load()
        #expect(asShown == loaded.config)
        // …and so it does with every default uncommented.
        let uncommented = shown.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            line.hasPrefix("# ") && (line.contains(" = ") || line.hasPrefix("#   ") || line == "# ]")
                ? String(line.dropFirst(2)) : String(line)
        }.joined(separator: "\n")
        let everything = try configFile(uncommented).loadInDetail()
        #expect(everything.config == loaded.config)
        #expect(everything.entries.allSatisfy { $0.isSet })
    }

    @Test func readsSettings() throws {
        let file = try configFile(
            """
            # mine
            [sync]
            interval = 60  # a minute
            """)
        let loaded = try file.loadInDetail()
        #expect(loaded.config.syncInterval == 60)
        #expect(loaded.entries.first?.isSet == true)
        #expect(loaded.unknownKeys.isEmpty)
    }

    @Test func ignoreSettings() throws {
        #expect(LocalConfig().ignore == IgnoreSettings())
        #expect(LocalConfig().ignore.respectGitignore)
        #expect(LocalConfig().ignorePatterns == IgnoreSettings.defaultPatterns)
        let config = try configFile(
            """
            [ignore]
            respect_gitignore = false
            patterns = [
              "node_modules/",
              '*.tmp',  # literal strings work too
              '\\#not-a-comment',
            ]
            """
        ).load()
        #expect(
            config.ignore
                == IgnoreSettings(respectGitignore: false, patterns: ["node_modules/", "*.tmp", "\\#not-a-comment"]))
        #expect(throws: ConfigError.self) { try configFile("[ignore]\nrespect_gitignore = \"no\"\n").load() }
        #expect(throws: ConfigError.self) { try configFile("[ignore]\npatterns = \"*.tmp\"\n").load() }
        let file = ConfigFile(url: directory.appendingPathComponent("fresh/config.toml"))
        try file.update { $0.ignorePatterns = ["*.log"] }
        #expect(try file.load().ignorePatterns == ["*.log"])
        // The defaults survive being written out (backslashes and all).
        try file.update { $0.ignorePatterns = IgnoreSettings.defaultPatterns + ["*.log"] }
        #expect(try file.load().ignorePatterns == IgnoreSettings.defaultPatterns + ["*.log"])
    }

    @Test func webHost() throws {
        #expect(LocalConfig().webHost == "my.atdrive.app")
        #expect(try configFile("[web]\nhost = \"drive.example.com\"\n").load().webHost == "drive.example.com")
        #expect(try configFile("[web]\nhost = \"http://127.0.0.1:5173\"\n").load().webHost == "http://127.0.0.1:5173")
        for good in ["atdrive.app", "drive.example.com:8443", "https://drive.example.com", "localhost"] {
            #expect(LocalConfig.isWebHost(good), "\(good)")
        }
        for bad in [
            "", "atdrive.app/open", "https://", "https://a.b/", "a b", "atdrive.app:", "atdrive.app:x", "-a", "ftp://a",
        ] {
            #expect(!LocalConfig.isWebHost(bad), "\(bad)")
        }
        #expect(throws: ConfigError.self) { try configFile("[web]\nhost = \"atdrive.app/open\"\n").load() }
        // None: links are atdrive:// ones.
        #expect(try configFile("[web]\nhost = \"\"\n").load().webHost == "")
    }

    @Test func theSyncedFolder() throws {
        #expect(LocalConfig().syncFolder == "~/atdrive")
        #expect(LocalConfig().syncFolderPath(home: "/home/me") == "/home/me/atdrive")
        let config = try configFile("[sync]\nfolder = \"~/Drive/../My Drive/\"\n").load()
        #expect(config.syncFolder == "~/Drive/../My Drive/")
        #expect(config.syncFolderPath(home: "/home/me") == "/home/me/My Drive")
        #expect(try configFile("sync.folder = \"~\"\n").load().syncFolderPath(home: "/home/me") == "/home/me")
        #expect(
            try configFile("sync.folder = \"/srv/drive\"\n").load().syncFolderPath(home: "/home/me") == "/srv/drive")
        // Not relative to wherever you happen to be, nor someone else's ~.
        for wrong in ["\"atdrive\"", "\"\"", "\"~bob/atdrive\"", "1"] {
            let error = try thrown(ConfigError.self) { try configFile("[sync]\nfolder = \(wrong)\n").load() }
            #expect(error.line == 2)
        }
        // Written back as given.
        let file = try configFile("[sync]\ninterval = 60\n")
        try file.update { $0.syncFolder = "~/Sync/drive" }
        #expect(try file.load().syncFolder == "~/Sync/drive")
        #expect(try file.load().syncInterval == 60)
    }

    @Test func dottedKeysWorkToo() throws {
        let config = try configFile("sync.interval = 1_200\n").load()
        #expect(config.syncInterval == 1200)
    }

    @Test func theSpacesViewIsOffUnlessTurnedOn() throws {
        #expect(!LocalConfig().spacesEnabled)
        #expect(!LocalConfig().spacesSpotlight)
        let config = try configFile("[spaces]\nenabled = true\nspotlight = true\n").load()
        #expect(config.spacesEnabled)
        #expect(config.spacesSpotlight)
        let wrong = try configFile("[spaces]\nenabled = \"yes\"\n")
        let error = try thrown(ConfigError.self) { try wrong.load() }
        #expect(error.message.contains("true or false"))

        let file = try configFile("[sync]\ninterval = 60\n")
        try file.update { $0.spacesEnabled = true }
        #expect(try file.load().spacesEnabled)
        #expect(try file.load().syncInterval == 60)
    }

    @Test func reportsKeysItDoesntKnow() throws {
        let loaded = try configFile("[sync]\nintervl = 60\n[later]\nthing = 'x'\n").loadInDetail()
        #expect(loaded.unknownKeys == ["later.thing", "sync.intervl"])
        #expect(loaded.config == LocalConfig())
    }

    @Test func wrongValuesSayWhere() throws {
        let file = try configFile("\n[sync]\ninterval = \"60\"\n")
        let error = try thrown(ConfigError.self) { try file.load() }
        #expect(error.line == 3)
        #expect(error.message.contains("whole number"))
        let tooShort = try configFile("[sync]\ninterval = 1\n")
        #expect(throws: ConfigError.self) { try tooShort.load() }
    }

    @Test func badSyntaxSaysWhere() throws {
        for (text, line) in [
            ("[sync\n", 1), ("a = \n", 1), ("\n\nb = nope\n", 3), ("a = 1\na = 2\n", 2),
            ("[t]\n[t]\n", 2), ("a = \"open\n", 1), ("a = 1 2\n", 1),
        ] {
            let file = try configFile(text)
            let error = try thrown(ConfigError.self) { try file.load() }
            #expect(error.line == line, "\(text.debugDescription)")
        }
    }

    @Test func unsupportedTOMLIsSaidToBe() throws {
        for text in [
            "a = [1, 2]", "a = { b = 1 }", "[[a]]", "a = 1979-05-27", "\"a\" = 1", "a = \"\"\"x\"\"\"", "a = 0xff",
        ] {
            let file = try configFile(text)
            let error = try thrown(ConfigError.self) { try file.load() }
            #expect(error.message.contains("aren't supported"), "\(text)")
        }
    }

    // MARK: TOML values

    @Test func valuesParse() throws {
        let document = try TOMLDocument(
            parsing: """
                a = "tab\\there \\"q\\" \\u00e9" # comment
                b = 'C:\\path'
                c = -17
                d = +3.5e2
                e = true
                f = false
                g = 0
                h = 1e3
                i = "# not a comment"
                """)
        #expect(document.value("a") == .string("tab\there \"q\" é"))
        #expect(document.value("b") == .string("C:\\path"))
        #expect(document.value("c") == .integer(-17))
        #expect(document.value("d") == .float(350))
        #expect(document.value("e") == .boolean(true))
        #expect(document.value("f") == .boolean(false))
        #expect(document.value("g") == .integer(0))
        #expect(document.value("h") == .float(1000))
        #expect(document.value("i") == .string("# not a comment"))
        #expect(throws: TOMLError.self) { try TOMLDocument(parsing: "a = 01") }
        #expect(throws: TOMLError.self) { try TOMLDocument(parsing: "a = 1__0") }
    }

    @Test func arraysOfTextParse() throws {
        let document = try TOMLDocument(
            parsing: """
                one = ["a", 'b']
                none = []
                many = [
                  "at://x/space/a.b.c/1",  # a comment
                  # a line of comment
                  'at://y/space/a.b.c/2',
                ]
                after = 1
                """)
        #expect(document.value("one") == .strings(["a", "b"]))
        #expect(document.value("none") == .strings([]))
        #expect(document.value("many") == .strings(["at://x/space/a.b.c/1", "at://y/space/a.b.c/2"]))
        #expect(document.value("after") == .integer(1))
        for bad in ["a = [1]", "a = [\"x\" \"y\"]", "a = [\"x\"", "a = [\"x\",\n"] {
            #expect(throws: TOMLError.self, "\(bad)") { try TOMLDocument(parsing: bad) }
        }
        let error = try thrown(TOMLError.self) { try TOMLDocument(parsing: "a = [\n\"x\",\n2]") }
        #expect(error.line == 3)
    }

    @Test func arraysAreEditedInPlace() throws {
        var document = try TOMLDocument(
            parsing: "# mine\r\n[spaces]\r\ninclude = [\r\n  \"a\", # keep?\r\n]\r\nenabled = true # on\r\n")
        document.set("spaces.include", to: .strings(["a", "b"]))
        document.set("spaces.exclude", to: .strings(["c"]))
        #expect(
            document.text
                == "# mine\r\n[spaces]\r\ninclude = [\r\n  \"a\",\r\n  \"b\",\r\n]\r\nenabled = true # on\r\nexclude = [\r\n  \"c\",\r\n]\r\n"
        )
        let reread = try TOMLDocument(parsing: document.text)
        #expect(reread.value("spaces.include") == .strings(["a", "b"]))
        #expect(reread.value("spaces.exclude") == .strings(["c"]))
        #expect(reread.value("spaces.enabled") == .boolean(true))
        document.set("spaces.include", to: .strings([]))
        #expect(try TOMLDocument(parsing: document.text).value("spaces.include") == .strings([]))
    }

    @Test func valuesWriteBackAsTheyRead() throws {
        for value: TOMLDocument.Value in [
            .string("plain"), .string("q\"uo\\te\n\t\u{1}"), .integer(-3), .float(0.25), .float(-.infinity),
            .boolean(true), .strings([]), .strings(["x", "y\"z"]),
        ] {
            var document = try TOMLDocument(parsing: "")
            document.set("t.k", to: value)
            let reread = try TOMLDocument(parsing: document.text)
            #expect(reread.value("t.k") == value)
        }
    }

    // MARK: Editing

    @Test func savingMakesTheFileWithAHeader() throws {
        let file = try configFile()
        try file.update { $0.syncInterval = 45 }
        let saved = try text(file)
        #expect(saved.hasPrefix("# ATDrive's settings"))
        #expect(saved.hasSuffix("\n\n[sync]\ninterval = 45\n"))
        #expect(try file.load().syncInterval == 45)
    }

    @Test func savingWhatsAlreadyThereWritesNothing() throws {
        let file = try configFile()
        try file.update { $0.syncInterval = LocalConfig().syncInterval }
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
    }

    @Test func interveningWriterWinsWithoutLosingCommentsOrUnknownKeys() throws {
        let original = "# heading\n[sync]\ninterval  =  30 # seconds\n[other]\nkeep = 'me'\n"
        let file = try configFile(original)
        let other = ConfigFile(url: file.url)
        var nested: Result<Void, Error>?
        let error = try thrown(ConfigError.self) {
            try file.update { config in
                config.syncFolder = "~/second"
                nested = Result { try other.update { $0.syncInterval = 90 } }
            }
        }
        try #require(nested).get()
        #expect(error.message.contains("retry"))
        let expected = original.replacingOccurrences(of: "30", with: "90")
        #expect(try text(file) == expected)
        try file.update { $0.syncInterval = 90 }
        #expect(try text(file) == expected)
        try file.update { $0.syncFolder = "~/second" }
        let saved = try file.load()
        #expect(saved.syncInterval == 90)
        #expect(saved.syncFolder == "~/second")
    }

    @Test func missingFileAndEmptyFileAreDistinctDuringAnEdit() throws {
        let file = try configFile()
        try FileManager.default.createDirectory(
            at: file.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(throws: ConfigError.self) {
            try file.update { config in
                config.syncInterval = 90
                #expect(FileManager.default.createFile(atPath: file.url.path, contents: Data()))
            }
        }
        #expect(try Data(contentsOf: file.url).isEmpty)
    }

    @Test func invalidUTF8IsNotReplaced() throws {
        let file = try configFile("")
        let invalid = Data([0xff, 0xfe, 0x80])
        try invalid.write(to: file.url)
        #expect(throws: ConfigError.self) { try file.update { $0.syncInterval = 90 } }
        #expect(try Data(contentsOf: file.url) == invalid)
    }

    @Test func savingChangesOnlyTheValue() throws {
        let original = """
            # my settings
            [sync]
            # how often
            interval   =   30   # seconds

            [other]
            keep = 'me'

            """
        let file = try configFile(original)
        try file.update { $0.syncInterval = 300 }
        #expect(try text(file) == original.replacingOccurrences(of: "=   30   #", with: "=   300   #"))
    }

    @Test func savingAddsToTheTableThatsThere() throws {
        let file = try configFile("[sync]\n# nothing yet\n\n[other]\nkeep = 1\n")
        try file.update { $0.syncInterval = 60 }
        #expect(try text(file) == "[sync]\ninterval = 60\n# nothing yet\n\n[other]\nkeep = 1\n")
    }

    @Test func savingKeepsWindowsLineEndings() throws {
        let file = try configFile("# hi\r\n[sync]\r\ninterval = 30\r\n")
        try file.update { $0.syncInterval = 15 }
        #expect(try text(file) == "# hi\r\n[sync]\r\ninterval = 15\r\n")
    }

    @Test func savingRefusesAFileItCantRead() throws {
        let broken = "[sync\ninterval = 30\n"
        let file = try configFile(broken)
        #expect(throws: ConfigError.self) { try file.update { $0.syncInterval = 60 } }
        #expect(try text(file) == broken)
        #expect(throws: ConfigError.self) { try configFile().update { $0.syncInterval = 1 } }
    }

    // MARK: Where things are

    @Test func configLivesInTheConfigFolder() {
        #expect(ConfigFile.standard(environment: ["ATDRIVE_CONFIG_DIR": "/x"]).url.path == "/x/config.toml")
        #expect(
            ConfigFile.standard(environment: ["XDG_CONFIG_HOME": "/xdg"], followingXDG: true).url.path
                == "/xdg/atdrive/config.toml")
        #expect(ConfigFile.standard(environment: [:]).url.path.hasSuffix("/.config/atdrive/config.toml"))
        // On a Mac, the app's file, whatever XDG_CONFIG_HOME says: the app can't follow it.
        let mac = ConfigFile.standard(environment: ["XDG_CONFIG_HOME": "/xdg"], followingXDG: false)
        #expect(mac.url.path.hasSuffix("/.config/atdrive/config.toml"))
        #expect(mac.isTheMacApps())
        #expect(!ConfigFile.standard(environment: ["ATDRIVE_CONFIG_DIR": "/x"]).isTheMacApps())
        #if os(macOS)
            #expect(!ConfigFile.followsXDGConfigHome)
        #else
            #expect(ConfigFile.followsXDGConfigHome)
        #endif
        #expect(
            ConfigFile.inHome(URL(fileURLWithPath: "/Users/me")).url.path == "/Users/me/.config/atdrive/config.toml")
    }

    @Test func secretsNeverLiveInTheConfigFolder() {
        let state = SecretStorage.standard(environment: ["ATDRIVE_STATE_DIR": "/s"])
        #expect(state.directory?.path == "/s")
        #expect(SecretStorage.defaultDirectory(environment: ["XDG_STATE_HOME": "/st"]).path == "/st/atdrive")
        #expect(SecretStorage.defaultDirectory(environment: [:]).path.hasSuffix("/.local/state/atdrive"))
        // Not even when the config folder is moved (the old variable named both).
        let moved = SecretStorage.standard(environment: ["ATDRIVE_CONFIG_DIR": "/c", "XDG_CONFIG_HOME": "/xdg"])
        #expect(moved.directory?.path.hasPrefix("/c") != true)
        #expect(moved.directory?.path.hasPrefix("/xdg") != true)
        #if os(macOS)
            #expect(moved.directory == nil)  // the Keychain
        #else
            #expect(moved.directory?.path.hasSuffix("/.local/state/atdrive") == true)
        #endif
    }

    @Test func sessionsAreSavedPrivately() throws {
        let storage = SecretStorage.directory(directory.appendingPathComponent("state"))
        let store = SessionStore(storage: storage)
        #expect(try store.load() == nil)
        let session = Session(
            did: "did:plc:me", handle: "me.test", service: URL(string: "https://pds.test")!, accessJwt: "a",
            refreshJwt: "r",
            oauth: OAuthInfo(
                issuer: "https://pds.test", tokenEndpoint: URL(string: "https://pds.test/token")!,
                revocationEndpoint: nil, clientID: "c", dpopKey: Data([1, 2]), expiresAt: nil))
        try store.seedForTest(session)
        #expect(try store.load() == session)
        let file = directory.appendingPathComponent("state/session.json")
        let fileMode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        let folderMode =
            try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)[.posixPermissions]
            as? NSNumber
        #expect(fileMode?.intValue == 0o600)
        #expect(folderMode?.intValue == 0o700)
        try store.delete()
        #expect(try store.load() == nil)
        try store.delete()  // nothing to delete is fine
    }
}

/// The error `body` throws, which must be an `E`: `#require(throws:)` returns it only from Swift
/// 6.1, and the tests also run on 6.0 (`scripts/setup-swift.sh`).
private func thrown<E: Error>(_ type: E.Type, _ body: () throws -> Void) throws -> E {
    do {
        try body()
    } catch let error as E {
        return error
    }
    Issue.record("expected \(E.self) to be thrown")
    throw CancellationError()
}
