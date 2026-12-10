import ATDriveCore
import ArgumentParser
import Foundation

struct Sync: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Keep a folder on this computer in sync with the drive.",
        discussion: """
            Changes go both ways as they happen. Edit, add, move or delete files in the folder and the drive follows within seconds. Changes made elsewhere (the Mac app, other computers, other atdrive commands) show up in the folder within --interval seconds (sync.interval in config.toml, 30 by default; see `atdrive config`).

              atdrive sync                  sync sync.folder until stopped
              atdrive sync ~/Drive --once   sync ~/Drive once, then exit
              atdrive sync --install        keep sync.folder in sync in the
                                            background (Linux, systemd)

            The folder is sync.folder in config.toml (~/atdrive unless you set it), or the one you name. A running sync, or the background one, follows a change to sync.folder: it restarts to sync the new folder (and leaves the old one as it is).

            What's ignored is left alone: neither uploaded nor downloaded, and never deleted on either side. A .atdriveignore in any folder works exactly like a .gitignore, and .gitignore files count too (unless ignore.respect_gitignore = false in config.toml). ignore.patterns in config.toml is like a .atdriveignore at the top of the folder; by default it lists what file browsers and editors leave around (`atdrive config` shows it). `atdrive dev list-ignored` lists what's ignored, and `atdrive dev delete-ignored` deletes it.

            On a Mac with the ATDrive app signed in, the app keeps your drive in sync in Finder, and sync.folder is a link to its folder. There, atdrive sync (the one inside the app) only makes or mends that link, and another atdrive won't sync a second copy beside it. Elsewhere on a Mac, it won't sync a folder another sync app keeps (in ~/Library/CloudStorage, or iCloud Drive).

            A folder that already has files in it is merged with the drive: matching files and folders are paired up, and nothing is deleted. A file edited in both places keeps the drive's version under its name, and yours is saved next to it as "name (conflicted copy <date>)".
            """
    )

    @Argument(help: "The folder to sync (default: sync.folder in config.toml, which is ~/atdrive unless set).")
    var folder: String?

    @Flag(help: "Sync once, then exit.")
    var once = false

    @Option(help: "Seconds between checks for changes on the drive (default: sync.interval in config.toml, or 30).")
    var interval: Int?

    @Flag(help: "Linux: sync in the background from now on, as a systemd user service.")
    var install = false

    @Flag(help: "Linux: stop syncing in the background and remove the service.")
    var uninstall = false

    /// Exit status for problems retrying won't fix (the service doesn't restart on it).
    static let fatalStatus: Int32 = 78
    /// Exit status for "start again": sync.folder changed (the service restarts on it).
    static let restartStatus: Int32 = 75

    func validate() throws {
        if let interval, interval < LocalConfig.minimumSyncInterval {
            throw ValidationError("--interval must be at least \(LocalConfig.minimumSyncInterval) seconds")
        }
        if install && uninstall { throw ValidationError("choose --install or --uninstall") }
        if once && (install || uninstall) { throw ValidationError("--once can't be combined with --install") }
    }

    func run() async throws {
        let named = folder.map { URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath) }
        if install { return try Service.install(folder: named, interval: interval) }
        if uninstall { return try Service.uninstall() }
        // Read again before each check of the drive, so editing config.toml takes effect without
        // a restart. A file that stops making sense keeps the last settings that did.
        let config = ConfigFile.standard()
        var settings: LocalConfig
        do { settings = try config.load() } catch let error as ConfigError { throw Self.fatal(error) }
        ConfigWarning.ifNotTheMacApps(config)
        let url = named ?? URL(fileURLWithPath: settings.syncFolderPath())
        #if os(macOS)
            // Where the app keeps the drive in Finder, Finder syncs it, and this only links to it.
            let container = SecretStorage.enclosingAppContainer()
            switch FinderMode.decide(
                record: container.flatMap { FinderFolderRecord.load(container: $0) }, insideApp: container != nil,
                home: FileManager.default.homeDirectoryForCurrentUser.path)
            {
            case .folderSync: break
            case .link(let finder): return try await Self.link(url.standardizedFileURL.path, to: finder, settings)
            case .refuse(let finder):
                throw Self.fatal(FinderModeError.appKeepsIt(finder: finder, folder: url.standardizedFileURL.path))
            }
        #endif
        var checkEvery: Int { interval ?? settings.syncInterval }
        var configProblem: String?
        func reloadConfig() {
            do {
                settings = try config.load()
                configProblem = nil
            } catch {
                if configProblem != "\(error)" {
                    SyncLog.write("Not using config.toml's changes: \(error)", toStandardError: true)
                }
                configProblem = "\(error)"
            }
        }

        // As a service (no terminal), wait to be signed in rather than fail.
        let waits = !once && isatty(STDIN_FILENO) == 0
        var context = waits ? try await Self.waitForSignIn() : try await Context.load()
        let sync: FolderSync
        do {
            sync = try FolderSync(folder: url, drive: context.joined, ignore: settings.ignore) {
                SyncLog.write($0.description)
            }
        } catch let error as SyncError {
            throw Self.fatal(error)
        }
        let handle = await context.session.session.handle
        SyncLog.write("Syncing \(sync.root) with @\(handle)'s drive\(once ? "" : " (Ctrl-C to stop)").")

        if once {
            var result = try await sync.sync()
            for _ in 0..<30 where result.waiting {
                try await Task.sleep(for: .seconds(2))
                result = try await sync.sync(checkRemote: false)
            }
            SyncLog.write(result.waiting ? "Some files are still being written; they'll sync next time." : "✓ In sync.")
            return
        }

        let watcher = FolderWatcher()
        let clock = ContinuousClock()
        var nextDriveCheck = clock.now
        var failures = 0
        var announced = false
        var followedFolder = settings.syncFolder
        while true {
            let mark = watcher.mark()
            do {
                let result = try await sync.sync(checkRemote: clock.now >= nextDriveCheck)
                if result.checkedRemote {
                    let previous = checkEvery
                    let spaces = settings.spaces
                    reloadConfig()
                    if checkEvery != previous { SyncLog.write("Checking the drive every \(checkEvery)s now.") }
                    if named == nil, settings.syncFolder != followedFolder {
                        let moved = settings.syncFolderPath()
                        followedFolder = settings.syncFolder
                        // The service starts again with the new folder (systemd restarts it); in
                        // a terminal, you do.
                        if waits {
                            SyncLog.write(
                                "sync.folder is \(moved) now: restarting to sync it (\(sync.root) is left as it is).")
                            throw ExitCode(Self.restartStatus)
                        }
                        SyncLog.write(
                            "sync.folder is \(moved) now: still syncing \(sync.root) until you run `atdrive sync` again."
                        )
                    }
                    if settings.ignore != sync.ignore {
                        sync.ignore = settings.ignore
                        SyncLog.write("The ignore settings changed; they apply from the next pass.")
                    }
                    if settings.spaces != spaces {
                        context.joined.showSpaces(settings.spaces)
                        SyncLog.write(settings.spaces == nil ? "Spaces is off now." : "Spaces changed; updating it.")
                        nextDriveCheck = clock.now  // now, rather than in checkEvery seconds
                        continue
                    }
                    nextDriveCheck = clock.now + .seconds(checkEvery)
                }
                watcher.watch(result.folders)
                if !announced || failures > 0 {
                    SyncLog.write(
                        "✓ In sync. "
                            + (watcher.isWatching
                                ? "Watching for changes; the drive is checked every \(checkEvery)s."
                                : "Checking the folder every 5s and the drive every \(checkEvery)s."))
                    announced = true
                    failures = 0
                }
                var timeout = nextDriveCheck - clock.now
                if result.waiting { timeout = min(timeout, .seconds(1)) }  // files still being written
                if !watcher.isWatching { timeout = min(timeout, .seconds(5)) }
                await watcher.wait(since: mark, timeout: max(timeout, .milliseconds(100)))
            } catch let error as SyncError {
                throw Self.fatal(error)
            } catch let exit as ExitCode {
                throw exit
            } catch let error as ATDriveError where error == .sessionEnded || error == .notLoggedIn {
                let expired = await context.session.session
                SyncLog.write("Your session has ended. Run `atdrive login <handle>` to resume syncing.")
                context = try await Self.waitForSignIn(after: expired)
                do { try sync.use(context.joined) } catch let error as SyncError { throw Self.fatal(error) }
                SyncLog.write("Signed in again; resuming.")
            } catch {
                failures += 1
                let delay = min(15 << min(failures - 1, 5), 300)
                SyncLog.write("error: \(error) (trying again in \(delay)s)", toStandardError: true)
                try await Task.sleep(for: .seconds(delay))
            }
        }
    }

    #if os(macOS)
        /// The `atdrive` inside the app, where the app keeps the drive in Finder: makes `folder` a
        /// link to the Finder folder, or mends it (the app can only reach `~/atdrive`). A folder
        /// this command kept in sync there is synced one last time and moved to the Trash first,
        /// as the app does.
        private static func link(_ folder: String, to finder: String, _ settings: LocalConfig) async throws {
            if FinderLink.existing(at: folder) == .syncedFolder {
                SyncLog.write(
                    "\(folder) was synced by atdrive sync: syncing it one last time, then moving it to the Trash.")
                let context = try await Context.load()
                let retired: FinderLink.Retired
                do {
                    retired = try await FinderLink.retire(folder, drive: context.joined, ignore: settings.ignore) {
                        try FileManager.default.trashItem(at: URL(fileURLWithPath: $0), resultingItemURL: nil)
                    }
                } catch let error as SyncError {
                    throw fatal(error)  // another atdrive sync is syncing it: stop that first
                }
                if !retired.onlyHere.isEmpty {
                    SyncLog.write("Only it had these (ignored, or not synced); they're in the Trash with it:")
                    for path in retired.onlyHere { SyncLog.write("  \(path)") }
                }
            }
            switch try FinderLink.link(folder, to: finder) {
            case .linked: SyncLog.write("\(folder) is a link to your drive's Finder folder now (\(finder)).")
            case .alreadyLinked: SyncLog.write("\(folder) is a link to your drive's Finder folder (\(finder)).")
            case .blocked(let existing): throw fatal(FinderModeError.blocked(folder: folder, existing))
            }
            SyncLog.write(
                "The ATDrive app keeps your drive in sync on this Mac (files download when they're opened): "
                    + "there's nothing more for atdrive sync to do.")
        }
    #endif

    private static func fatal(_ error: any Error) -> ExitCode {
        SyncLog.write("Error: \(error)", toStandardError: true)
        return ExitCode(fatalStatus)
    }

    /// Waits until a session other than `expired` is saved (by `atdrive login`), and this device
    /// has the drive's keys, then loads it. Never creates a drive: that's `atdrive login`'s, as it
    /// decides whether it's encrypted.
    private static func waitForSignIn(after expired: Session? = nil) async throws -> Context {
        var said = expired != nil
        var saidLocked: String?
        while true {
            let saved: Session?
            do {
                saved = try SessionStore().load()
            } catch {
                // E.g. the keyring is still locked, at startup before you've logged in.
                if saidLocked != "\(error)" {
                    SyncLog.write("Waiting: \(error). Syncing starts once it can be read.")
                    saidLocked = "\(error)"
                }
                try await Task.sleep(for: .seconds(15))
                continue
            }
            if let saved, saved != expired {
                do {
                    return try await Context.load()
                } catch let error as DriveAccessError {
                    if saidLocked != error.description {
                        SyncLog.write("Waiting: \(error). Syncing starts once it has.")
                        saidLocked = error.description
                    }
                }
            } else if !said {
                SyncLog.write("Not signed in. Run `atdrive login <handle>`; syncing starts once you have.")
                said = true
            }
            try await Task.sleep(for: .seconds(5))
        }
    }
}

/// Unbuffered (unlike `print` when not on a terminal), so lines reach journald right away.
enum SyncLog {
    private static let timestamps = isatty(STDOUT_FILENO) != 0  // journald adds its own

    static func write(_ line: String, toStandardError: Bool = false) {
        var text = line
        if timestamps {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            text = "\(formatter.string(from: Date())) \(line)"
        }
        (toStandardError ? FileHandle.standardError : FileHandle.standardOutput).write(Data((text + "\n").utf8))
    }
}

/// `atdrive sync` as a systemd user service, so the folder stays in sync after the terminal
/// closes and after a reboot.
enum Service {
    static let name = "atdrive-sync.service"

    /// `folder` and `interval`: given on the command line, they're fixed; otherwise config.toml's
    /// are used (`sync.folder`, `sync.interval`), and changing them there takes effect without
    /// reinstalling.
    static func install(folder named: URL?, interval: Int?) throws {
        #if os(Linux)
            let store = SessionStore()
            guard let session = try store.load() else { throw ATDriveError.notLoggedIn }
            let config = ConfigFile.standard()
            let folder: URL
            do {
                folder = try named ?? URL(fileURLWithPath: config.load().syncFolderPath())
            } catch let error as ConfigError {
                throw ValidationError("\(error)")
            }
            let executable = URL(fileURLWithPath: "/proc/self/exe").resolvingSymlinksInPath().path
            var command = [executable, "sync"]
            if let named { command.append(named.standardizedFileURL.path) }
            if let interval { command += ["--interval", String(interval)] }
            // The same files this shell uses, whatever systemd's environment says.
            var environment = ["ATDRIVE_CONFIG_DIR=\(config.url.deletingLastPathComponent().path)"]
            environment += store.storage.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            let unit = """
                [Unit]
                Description=ATDrive: keep \(named == nil ? "sync.folder" : escape(folder.path)) in sync with @\(session.handle)'s drive

                [Service]
                ExecStart=\(command.map { quote($0, forCommand: true) }.joined(separator: " "))
                \(environment.map { "Environment=\(quote($0, forCommand: false))" }.joined(separator: "\n"))
                Restart=on-failure
                RestartSec=30
                RestartPreventExitStatus=\(Sync.fatalStatus)

                [Install]
                WantedBy=default.target

                """
            let file = unitFile
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(unit.utf8).write(to: file)
            print("Wrote \(file.path)")
            if executable.contains("/.build/") {
                print("note: it runs \(executable); copy atdrive somewhere permanent and run --install from there")
            }

            guard systemctl("daemon-reload"), systemctl("enable", name), systemctl("restart", name) else {
                print(
                    """

                    Couldn't start it with systemctl (is systemd running for your user?). To start it by hand:
                      systemctl --user daemon-reload && systemctl --user enable --now \(name)
                    """)
                throw ExitCode.failure
            }
            print("Syncing \(folder.path) in the background, now and whenever you're logged in.")
            if named == nil {
                print(
                    "It's sync.folder in config.toml: change that to sync another folder (the old one is left as it is)."
                )
            }
            LinkHandler.install(executable: executable)
            if run("loginctl", "show-user", String(getuid()), "--property=Linger", "--value").output == "no" {
                print(
                    """

                    To keep syncing after you log out (e.g. on a server you SSH into), run:
                      loginctl enable-linger
                    """)
            }
            print(
                """

                  journalctl --user -u \(name) -f        follow what it's doing
                  systemctl --user status \(name)        is it running?
                  atdrive sync --uninstall                     stop and remove it
                """)
        #else
            throw ValidationError("--install is for Linux (systemd). On a Mac, use the ATDrive app.")
        #endif
    }

    static func uninstall() throws {
        #if os(Linux)
            let stopped = systemctl("disable", "--now", name)
            if FileManager.default.fileExists(atPath: unitFile.path) {
                try FileManager.default.removeItem(at: unitFile)
                print("Removed \(unitFile.path)")
            }
            guard stopped else {
                print("Couldn't reach systemd to stop it. If it's running: systemctl --user disable --now \(name)")
                throw ExitCode.failure
            }
            _ = systemctl("daemon-reload")
            LinkHandler.uninstall()
            print("Stopped syncing in the background. The folder and the drive are left as they are.")
        #else
            throw ValidationError("--uninstall is for Linux (systemd).")
        #endif
    }

    private static var unitFile: URL {
        let environment = ProcessInfo.processInfo.environment
        let config =
            environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        return config.appendingPathComponent("systemd/user/\(name)")
    }

    private static func escape(_ text: String) -> String { SystemdUnit.escape(text) }
    private static func quote(_ word: String, forCommand: Bool) -> String {
        SystemdUnit.quote(word, forCommand: forCommand)
    }

    /// The folder the installed service syncs, if it's installed: the one its unit file names, or
    /// else config.toml's (`sync.folder`), which it follows.
    static var installedFolder: String? {
        #if os(Linux)
            guard let unit = try? String(contentsOf: unitFile, encoding: .utf8),
                let words = SystemdUnit.command(in: unit), words.count >= 2, words[1] == "sync"
            else { return nil }
            if words.count >= 3, !words[2].hasPrefix("-") { return words[2] }
            return (try? ConfigFile.standard().load())?.syncFolderPath()
        #else
            return nil
        #endif
    }

    static func systemctl(_ arguments: String...) -> Bool {
        let result = run("systemctl", ["--user"] + arguments)
        if result.status != 0, !result.error.isEmpty {
            FileHandle.standardError.write(Data((result.error + "\n").utf8))
        }
        return result.status == 0
    }

    static func run(_ tool: String, _ arguments: String...) -> (status: Int32, output: String, error: String) {
        run(tool, arguments)
    }

    private static func run(_ tool: String, _ arguments: [String]) -> (status: Int32, output: String, error: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [tool] + arguments
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        do { try process.run() } catch { return (127, "", "\(error)") }
        let out = output.fileHandleForReading.readDataToEndOfFile()
        let err = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        func text(_ data: Data) -> String {
            String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (process.terminationStatus, text(out), text(err))
    }
}

/// Opens `atdrive://` links on a Linux desktop: a desktop entry for `x-scheme-handler/atdrive`
/// that runs `atdrive accept <link>`, made the default handler. Installed with the sync service.
/// Links are web pages now (`https://…/open#…`), which open in the browser; the page's **Open in
/// ATDrive app** and links from before, or made with `web.host = ""`, come here.
enum LinkHandler {
    static let name = "atdrive-open.desktop"

    static var file: URL {
        let environment = ProcessInfo.processInfo.environment
        let data =
            environment["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share")
        return data.appendingPathComponent("applications/\(name)")
    }

    static func install(executable: String) {
        let entry = """
            [Desktop Entry]
            Type=Application
            Name=ATDrive
            Comment=Add something shared with you to your drive
            Exec="\(executable.replacingOccurrences(of: "\"", with: "\\\""))" accept %u
            Terminal=true
            NoDisplay=true
            MimeType=x-scheme-handler/atdrive;

            """
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(entry.utf8).write(to: file)
        } catch {
            Output.warn("couldn't install the atdrive:// link handler: \(error)")
            return
        }
        _ = Service.run("update-desktop-database", file.deletingLastPathComponent().path)
        if Service.run("xdg-mime", "default", name, "x-scheme-handler/atdrive").status == 0 {
            print("atdrive:// links now open here (`atdrive accept <link>`).")
        } else {
            print(
                "Wrote \(file.path); to open atdrive:// links with it: xdg-mime default \(name) x-scheme-handler/atdrive"
            )
        }
    }

    static func uninstall() {
        if FileManager.default.fileExists(atPath: file.path) { try? FileManager.default.removeItem(at: file) }
    }
}
