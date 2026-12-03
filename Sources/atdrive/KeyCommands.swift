import ATDriveCore
import ArgumentParser
import Foundation

struct Devices: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "The devices that hold the drive's keys, and those asking for them.",
        discussion: """
            atdrive devices                 list them
            atdrive devices approve         give a waiting device the keys
            atdrive devices rm <device>     take one off


            On an encrypted drive, only devices that hold its keys can read it. A new device asks for them when you run `atdrive login` there; approve it from one that has them, after checking both show the same code. Or set it up with the recovery key (`atdrive encryption unlock`).
            """,
        subcommands: [ListDevices.self, ApproveDevice.self, RemoveDevice.self],
        defaultSubcommand: ListDevices.self
    )
}

struct ListDevices: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ls", abstract: "List the drive's devices (the default).", shouldDisplay: false)

    func run() async throws {
        let context = try await Context.locked()
        // Unlocked, the roster says which are approved; without the keys, only their records do.
        let unlocked = (try? await context.drive.open()) == .encrypted
        let devices = try await context.drive.devices()
        let width = devices.map(\.name.count).max() ?? 0
        for device in devices {
            let status = device.approved ? "approved" : "waiting for approval"
            let marker = device.isThisDevice ? "*" : " "
            let note = device.isThisDevice ? "  (this device)" : ""
            print(
                "\(marker) \(device.name.padding(toLength: width, withPad: " ", startingAt: 0))  \(device.id)  \(status)\(note)"
            )
        }
        if !unlocked {
            print("\n(This device doesn't have the drive's keys, so these are as the records say.)")
        }
        if devices.contains(where: { !$0.approved }) {
            print("\nTo approve one: atdrive devices approve <name>")
        }
    }
}

struct ApproveDevice: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "approve", abstract: "Give a waiting device the drive's keys.",
        discussion: """
            Shows the new device's 20-digit code, which it shows too unless something in between swapped in a key of its own: approve only if they match. Then shows this device's code, for the new device to check before it takes the keys.
            """)

    @Argument(help: "The device's name or ID (default: the only one waiting).")
    var device: String?

    func run() async throws {
        let context = try await Context.encrypted()
        let drive = context.drive
        guard drive.identity != nil else { throw DriveAccessError.locked }
        let waiting = try await drive.devices().filter { !$0.approved && !$0.isThisDevice }
        let target: DeviceInfo
        if let device {
            target = try pick(device, from: waiting, describing: "waiting for approval")
        } else {
            switch waiting.count {
            case 0:
                print("No device is waiting. On the new device, run `atdrive login`.")
                return
            case 1: target = waiting[0]
            default:
                print("Several devices are waiting:")
                for device in waiting { print("  \(device.name)  \(device.id)") }
                throw ValidationError("say which: atdrive devices approve <name or ID>")
            }
        }
        let code = try drive.requestCode(for: target)
        print(
            """
            “\(target.name)” (\(target.id)) is asking for the drive's keys.

              Its code: \(code)

            “\(target.name)” shows its code too. If it isn't the same, something swapped in a key
            of its own: don't approve.
            """)
        guard Prompt.confirm("Does “\(target.name)” show the same code?") else {
            print("Not approved.")
            return
        }
        try await drive.approve(target)
        print(
            """
            ✓ Approved “\(target.name)”. To finish, it asks whether this code is the one shown here:

              This device's code: \(try drive.approvalCode(for: target))

            If it shows another, it was given keys that aren't the drive's, and should refuse them.
            """)
    }
}

struct RemoveDevice: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rm", abstract: "Take a device off the drive, and re-encrypt the drive so its keys open nothing.",
        discussion: """
            The drive's keys are replaced with a new one, which the removed device never gets, and everything stored is encrypted again with it: every record, and every file's contents, history included (`--drop-history` deletes the history instead, which is quicker). That uploads the whole drive again, and can be interrupted: `atdrive encryption rotate` picks it up. Once it's done, the old keys open nothing on your PDS, and anything sealed with them is refused.

            What it can't do: the removed device keeps whatever it downloaded or decrypted before. And it stays signed in to your account until you sign it out on your PDS's account page: until then it can delete what's in the drive, and what it writes before the re-encryption finishes is still read.
            """)

    @Flag(name: .shortAndLong, help: "Don't ask for confirmation.")
    var yes = false

    @Flag(help: "Delete the drive's history (old versions, the trash) instead of re-encrypting it.")
    var dropHistory = false

    @Argument(help: "The device's name or ID.")
    var device: String

    func run() async throws {
        let context = try await Context.encrypted()
        let drive = context.drive
        let devices = try await drive.devices()
        let target = try pick(device, from: devices.filter { !$0.isThisDevice }, describing: "in this drive")
        guard target.approved else {
            guard yes || Prompt.confirm("“\(target.name)” is only waiting for approval. Remove its request?") else {
                return
            }
            try await drive.remove(target.id, recoveryKey: nil)
            print("✓ Removed “\(target.name)”'s request.")
            return
        }
        let estimate = try await drive.rotationEstimate()
        print(
            """
            Removing “\(target.name)” (\(target.id)):
              - The drive's keys are replaced with a new one, which “\(target.name)” never gets.
              - Everything is encrypted again with it: \(Output.size(estimate.pendingBytes)) of files uploaded again\(dropHistory ? "" : ", history included").
                It can be interrupted; `atdrive encryption rotate` picks it up.\(dropHistory ? "\n  - The drive's history (old versions, the trash) is deleted first." : "")
              - “\(target.name)” keeps anything it already downloaded. Removing it can't take that back.
              - It stays signed in to your account until you sign it out on your PDS (see below).
            """)
        guard yes || Prompt.confirm("Remove “\(target.name)”?") else { return }

        let recoveryKey = try await KeyRotation.recoveryKey(for: drive)
        try await drive.remove(target.id, recoveryKey: recoveryKey)
        let left = devices.filter { $0.approved && $0.id != target.id }.count
        print(
            "✓ Removed “\(target.name)”. The drive has a new key, held by \(left) device\(left == 1 ? "" : "s") "
                + "and the recovery key.")
        // It had the sharing key too: a new one, so what's shared with you from now on is wrapped
        // for a key it never had. People who share with you see it change, and check it.
        if (try? await context.joined.rotateSharingKey()) != nil {
            print("✓ Your sharing key is new too. People who share encrypted files with you will see it change.")
        }
        try await KeyRotation.finish(drive, dropHistory: dropHistory)
        KeyRotation.signOutNotice(for: target.name, issuer: try? context.store.load()?.oauth.issuer)
    }
}

/// Replacing the drive's keys (`devices rm`, `encryption rotate`).
enum KeyRotation {
    /// The recovery key to wrap the new keys for: a new one, shown (the default), or the current
    /// one, typed. Only the recovery key itself can wrap them.
    ///
    /// A new one is safer: the PDS keeps the old recovery record, which opens the old keys, and
    /// can hand it to a device set up with the recovery key later. With a new key it doesn't
    /// open (#36).
    static func recoveryKey(for drive: Drive) async throws -> RecoveryKey {
        print(
            """

            The drive's new key gets a new recovery key too: the old one stops working. (A server
            could otherwise give a device set up with the old one the keys from before this change.)
            """)
        let typed = Prompt.secret("Press Enter for a new recovery key, or type your current one to keep it: ")
        if let typed, !typed.trimmingCharacters(in: .whitespaces).isEmpty {
            let recoveryKey = try RecoveryKey(parsing: typed)
            guard try await drive.isRecoveryKey(recoveryKey) else { throw DriveAccessError.wrongRecoveryKey }
            Output.warn(
                "keeping the recovery key: whoever runs your PDS could give a device you set up with it the "
                    + "keys from before this change. Check new devices from one you have (`atdrive devices`)")
            return recoveryKey
        }
        let recoveryKey = RecoveryKey()
        try RecoveryKeyNotice.show(recoveryKey, replacing: true)
        return recoveryKey
    }

    /// Deletes the history if asked, then encrypts everything again with the new key.
    static func finish(_ drive: Drive, dropHistory: Bool) async throws {
        if dropHistory {
            let deleted = try await drive.dropHistory(in: try await drive.update(nil))
            print("✓ Deleted the drive's history (\(deleted) version\(deleted == 1 ? "" : "s")).")
        }
        try await EncryptionReport.convert(drive, adoptUnsealed: false)
    }

    /// How to sign a removed device out: only the PDS can, on its account page.
    static func signOutNotice(for name: String, issuer: String?) {
        let page = issuer.flatMap { URL(string: $0)?.appendingPathComponent("account").absoluteString }
        print(
            """

            “\(name)” is still signed in to your account. Sign it out on your PDS\(page.map { ": \($0)" } ?? "'s account page")
            (look for ATDrive among the apps or devices signed in). Until then it can delete what's in the drive.
            """)
    }
}

struct Unlock: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "unlock", abstract: "Give this device the drive's keys, with your recovery key.",
        discussion: """
            For when no other device can approve this one (or you'd rather not wait). The recovery key is the one shown when the drive was created, or by `atdrive encryption rotate-recovery-key` since.
            """)

    func run() async throws {
        let context = try await Context.locked(makingIdentity: true)
        do {
            guard try await context.drive.open() == .encrypted else { throw DriveAccessError.notEncrypted }
            print("This device already has the drive's keys.")
            return
        } catch let error as DriveAccessError {
            switch error {
            case .notApproved, .untrustedKeyring, .keyringMissingKeys: break
            default: throw error
            }
        }
        try await KeySetup.unlockWithRecoveryKey(context.drive)
    }
}

struct RotateRecoveryKey: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rotate-recovery-key",
        abstract: "Replace the recovery key with a new one. The old one stops working.")

    @Flag(name: .shortAndLong, help: "Don't ask for confirmation.")
    var yes = false

    func run() async throws {
        let drive = try await Context.encrypted().drive
        guard yes || Prompt.confirm("Make a new recovery key? The current one stops working.") else { return }
        // Shown before it's in effect, so it never is without having been seen.
        let recoveryKey = RecoveryKey()
        try RecoveryKeyNotice.show(recoveryKey, replacing: true)
        try await drive.replaceRecoveryKey(with: recoveryKey)
        print("✓ The new recovery key is in effect.")
    }
}

/// Opening the drive on this device after signing in (`atdrive login`), and getting it an
/// encrypted drive's keys (`atdrive encryption unlock`).
enum KeySetup {
    /// The first time this device opens the drive and finds it plain, asks whether that's
    /// expected (#35): the PDS says whether a drive is encrypted, and a new device can't check.
    /// Remembers a yes; a no stops before this device writes anything.
    private static func confirmPlain(_ context: Context) async throws {
        var drive = context.drive
        guard let check = try await drive.plainDriveCheck() else { return }
        if check.leftoverKeyRecords { Output.warn("this unencrypted drive has records left from encryption") }
        print("\n\(check.question)\n")
        guard Prompt.isInteractive else {
            Output.warn("not asking without a terminal; `atdrive login` asks again")
            return
        }
        guard Prompt.confirm("Do you expect your drive not to be encrypted?") else {
            throw CommandError(
                "stopped: if your drive is encrypted, don't use this device with it. On a device that has "
                    + "its keys, check that it's still encrypted (`atdrive whoami`), then sign in here again")
        }
        if drive.identity == nil {
            // Where the answer is kept (a plain drive doesn't need one otherwise).
            drive = try await Context.locked(makingIdentity: true).drive
            try await drive.open()
        }
        drive.confirmPlain()
    }

    /// Opens the drive on this device; creates it if the account has none, asking whether to
    /// encrypt it (and showing an encrypted one's recovery key); or, for an encrypted drive this
    /// device has no keys for, asks for them: from another device, or with the recovery key.
    static func run() async throws {
        var context = try await Context.locked()
        var drive = context.drive
        do {
            switch try await drive.open() {
            case .plain:
                try await confirmPlain(context)
                print("✓ Your drive is ready. It isn't encrypted (`atdrive encryption on` turns encryption on).")
            case .encrypted:
                print("✓ Your drive is encrypted, and this device has its keys.")
            }
            return
        } catch DriveAccessError.noDrive {
            let encrypted = askToEncrypt()
            if encrypted, drive.identity == nil {
                // An encrypted drive needs this device's identity (a plain one doesn't).
                context = try await Context.locked(makingIdentity: true)
                drive = context.drive
            }
            do {
                if let recoveryKey = try await drive.create(encrypted: encrypted) {
                    print("✓ Created your drive. It's encrypted: only your devices can read it.")
                    try RecoveryKeyNotice.show(recoveryKey, replacing: false)
                } else {
                    print(
                        """
                        ✓ Created your drive. It isn't encrypted: whoever runs your PDS can read it, and
                          there are no keys to look after. `atdrive encryption on` turns encryption on.
                        """)
                }
            } catch DriveAccessError.driveExists {
                return try await run()  // another device made it a moment ago
            }
            return
        } catch DriveAccessError.encryptionRemoved {
            print(
                """

                This device had the keys of your encrypted drive, and the drive's settings now say it
                isn't encrypted. When one of your devices turns encryption off, it publishes the keys
                as proof; these settings don't have them, so the server may have changed them.
                """)
            guard Prompt.confirm("Did you turn encryption off, and want this device to use the drive unencrypted?")
            else { throw DriveAccessError.encryptionRemoved }
            try await drive.acceptEncryptionRemoved()
            print("✓ This device now uses the drive unencrypted.")
            return
        } catch let error as DriveAccessError {
            switch error {
            case .notApproved, .untrustedKeyring, .keyringMissingKeys: break
            default: throw error
            }
            if case .notApproved = error {} else { Output.warn(error.description) }
        }
        if drive.identity == nil {
            context = try await Context.locked(makingIdentity: true)
            drive = context.drive
        }
        try await join(drive)
    }

    /// A new drive: encrypted, or not? Not, without a terminal to ask on.
    private static func askToEncrypt() -> Bool {
        guard Prompt.isInteractive else { return false }
        print(
            """

            Your account has no drive yet. Should it be encrypted?
              - Not encrypted: simplest. Whoever runs your PDS can read your files; there are no keys
                to keep or lose.
              - Encrypted: only your devices can read your files. You keep a recovery key, and
                approve each new device.
            You can change this later (`atdrive encryption on` or `off`).
            """)
        return Prompt.confirm("Encrypt it?")
    }

    /// For a drive this device has no keys for: approval from another device, or the recovery key.
    static func join(_ drive: Drive) async throws {
        guard Prompt.isInteractive else {
            if (try? await drive.arrivedKeyring()) == nil { try await drive.requestAccess() }
            throw ValidationError(
                "this device doesn't have the drive's keys. Run `atdrive login` in a terminal to compare "
                    + "codes with a device that has them, or `atdrive encryption unlock` with the recovery key")
        }
        print(
            """

            This account's drive is encrypted, and this device doesn't have its keys yet. Either:
              1. approve it from a device that has them (compare a code on both), or
              2. type the recovery key.
            """)
        let choice = Prompt.line("Choose 1 or 2 [1]: ")?.trimmingCharacters(in: .whitespaces)
        if choice == "2" { return try await unlockWithRecoveryKey(drive) }
        try await waitForApproval(drive)
    }

    static func unlockWithRecoveryKey(_ drive: Drive) async throws {
        guard let text = Prompt.secret("Recovery key: ") else { throw ValidationError("no recovery key given") }
        try await drive.unlock(recoveryKey: try RecoveryKey(parsing: text))
        print("✓ This device has the drive's keys now.")
    }

    /// Asks for the keys, shows this device's codes, and waits until a keyring arrives whose
    /// sender's code the user confirms.
    static func waitForApproval(_ drive: Drive) async throws {
        guard let me = drive.identity else { throw DriveAccessError.locked }
        if (try? await drive.arrivedKeyring()) == nil { try await drive.requestAccess() }
        let approvers = try await drive.devices().filter { $0.approved && !$0.isThisDevice }
        print(
            """

            This device (“\(me.name)”, \(me.id)) is asking for the drive's keys. On a device that has
            them, run:

              atdrive devices approve \(me.name.contains(" ") ? me.id : me.name)

            It shows a code, which should be this device's:

              This device's code: \(drive.requestCode ?? "")
            """)
        if approvers.isEmpty { print("\n(No device has them: use the recovery key, `atdrive encryption unlock`.)") }
        print("\nWaiting for approval… (Ctrl-C to stop; `atdrive login` again picks up from here)")

        var ignored: Set<String> = []
        while true {
            let arrived: ArrivedKeyring?
            do {
                arrived = try await drive.arrivedKeyring()
            } catch let error as DriveAccessError {
                if case .untrustedKeyring = error, ignored.insert(error.description).inserted {
                    Output.warn(error.description)
                }
                arrived = nil
            }
            if let arrived {
                print(
                    """

                    “\(arrived.sender.name)” approved this device, and shows a code now. It should be:

                      \(arrived.code)

                    """)
                if Prompt.confirm("Is it the same as “\(arrived.sender.name)” shows?") {
                    try await drive.accept(arrived)
                    print("✓ This device has the drive's keys now.")
                    return
                }
                print("Not accepted. Asking again; approve it again from a device you trust.")
                try await drive.requestAccess()
            }
            try await Task.sleep(for: .seconds(3))
        }
    }
}

/// Shows a recovery key once, with what it's for.
enum RecoveryKeyNotice {
    static func show(_ key: RecoveryKey, replacing: Bool) throws {
        print(
            """

            \(replacing ? "The drive's new recovery key" : "Your drive's recovery key"):

                \(key.formatted)

            Write it down, or keep it in a password manager, now: it's shown only this once.
            With it, any device you sign in on can open the drive (`atdrive encryption unlock`).
            If you lose every device that has the drive's keys and this key too, nobody can
            read your files again: not you, and not whoever runs your PDS.\(replacing ? "\nThe old recovery key stops working." : "")

            """)
        guard Prompt.isInteractive else {
            print("(Not asking you to confirm: there's no terminal. Save it now.)")
            return
        }
        while true {
            guard let answer = Prompt.line("Type yes once you've saved it: ") else {
                throw ValidationError("stopped before the recovery key was confirmed; it's above")
            }
            if answer.trimmingCharacters(in: .whitespaces).lowercased() == "yes" { return }
        }
    }
}

/// Questions on the terminal.
enum Prompt {
    static var isInteractive: Bool { isatty(STDIN_FILENO) != 0 }

    /// A line from standard input, after showing `prompt`; `nil` at the end of input.
    static func line(_ prompt: String) -> String? {
        FileHandle.standardOutput.write(Data(prompt.utf8))
        return readLine()
    }

    /// Like `line`, without echoing what's typed when on a terminal.
    static func secret(_ prompt: String) -> String? {
        guard isInteractive else { return line(prompt) }
        guard let typed = getpass(prompt) else { return nil }
        return String(cString: typed)
    }

    /// Yes or no; no unless the answer starts with y.
    static func confirm(_ question: String) -> Bool {
        guard isInteractive else { return false }
        return line("\(question) [y/N] ")?.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("y") ?? false
    }
}

/// The one device named `name` (or with that ID) among `devices`.
private func pick(_ name: String, from devices: [DeviceInfo], describing place: String) throws -> DeviceInfo {
    if let byID = devices.first(where: { $0.id == name }) { return byID }
    let named = devices.filter { $0.name == name }
    switch named.count {
    case 1: return named[0]
    case 0: throw ValidationError("no device “\(name)” \(place) (see `atdrive devices`)")
    default:
        throw ValidationError(
            "several devices are called “\(name)”; use an ID: \(named.map(\.id).joined(separator: ", "))")
    }
}
