import ATDriveCore
import ArgumentParser
import Foundation

struct ShowConfig: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Show this computer's settings, and where they and your secrets are kept.",
        discussion: """
            Settings are in config.toml, which is safe to keep with your dotfiles: nothing secret goes in it. Edit it to change them; the Mac app's Settings window changes the same file. The drive's own settings (encryption, how long history is kept) are kept in the drive, for every device.

            The file is ~/.config/atdrive/config.toml. On Linux, $XDG_CONFIG_HOME/atdrive/config.toml if XDG_CONFIG_HOME is set. On a Mac it's always ~/.config/atdrive, so the CLI and the Mac app read the same file. ATDRIVE_CONFIG_DIR moves it for the CLI only.

            Your session and this device's key are kept elsewhere: in the login Keychain on a Mac, and in $XDG_STATE_HOME/atdrive (~/.local/state/atdrive) on Linux. ATDRIVE_STATE_DIR moves them to a folder of your choice.
            """
    )

    func run() async throws {
        let file = ConfigFile.standard()
        let loaded = try file.loadInDetail()
        print("# \(file.url.path)\(loaded.exists ? "" : " (not created yet)")")
        print("# Settings that are commented out are at their defaults: uncomment one to change it.")
        print("")
        print(loaded.toml)
        for key in loaded.unknownKeys { Output.warn("config.toml sets \(key), which isn't a setting") }
        ConfigWarning.ifNotTheMacApps(file)
        print("# Your session and this device's key are kept elsewhere: \(SessionStore().storage)")
    }
}

enum ConfigWarning {
    /// On a Mac, says so when the CLI isn't reading the file the Mac app reads (ATDRIVE_CONFIG_DIR
    /// moved it), as the two then follow different settings.
    static func ifNotTheMacApps(_ file: ConfigFile) {
        #if os(macOS)
            guard !file.isTheMacApps() else { return }
            Output.warn(
                "\(file.url.path) isn't the file the ATDrive app reads (~/.config/atdrive/config.toml): "
                    + "with ATDRIVE_CONFIG_DIR set, this command and the app follow different settings")
        #endif
    }
}
