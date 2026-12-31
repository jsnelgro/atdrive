# ATDrive: Dropbox on the ATmosphere

> [!WARNING]
> Warning: this tool is a proof of concept and seems to work but was totally vibe-coded. Also ATProto spaces are Beta, so don't use this for data you care about. Just assume it _will_ be deleted at some point.

# Human-written
_This project is also hosted on [Tangled](https://tangled.org/jsnelgro.me/atdrive)_

A cli and macOS app providing an iCloud-like experience using ATProto Spaces. The macOS app includes Apple File Provider support, so it plays nicely with Finder (and potentially the iOS files app if I ever decide to dig into that). In Finder, you can drag and drop files, move them, open in a terminal, etc. On linux, you can use the `atdrive sync` command to sync a folder (`~/atdrive` by default) and use it in the same way.

<img width="742" height="494" alt="macOS Finder Screenshot" src="https://github.com/user-attachments/assets/69353fcd-bd79-4906-ad38-7f70d043dc39" />

## Get It
You can download the latest release from Github here: https://github.com/jsnelgro/atdrive/releases

Select `ATDrive-<version>-macos-arm64.zip` (it also includes the cli). Download, unzip, and move it to Applications.

Important! It's signed but not notarized by Apple, so newer versions of macOS block it the first time you try to run the app. You need to run:
```sh
xattr -dr com.apple.quarantine /Applications/ATDrive.app
```
to make macOS happy. It's on the roadmap to improve this so it's less scary of a process to install the app. It's not a high priority for early development though.

## Build It

Requires a Swift 6 toolchain: Xcode or the Command Line Tools on macOS,
[swift.org](https://www.swift.org/install/). There's also a `scripts/setup-swift.sh` command but I haven't tried it personally. Claude used it in its sandbox.

Build the cli:

```bash
scripts/build.sh
```

Then start the macOS Finder app with this command:
```bash
scripts/run-app.sh
```

## Usage

A menubar item should appear upon starting the macOS app. Click it and login with your handle. In Finder, you should now see an ATDrive Location next to iCloud Drive (can click "Show in Finder" in the menubar app). You're done, start using it as sync/cloud storage!

If you don't care about the Finder/macOS integration, you can also use the cli directly for everything. Here are some useful commands and examples:

```bash
# optionally copy the cli to somewhere on your path. Or just run commands with build/atdrive from the project root
cp build/atdrive ~/.local/bin/

atdrive login alice.example.com
atdrive login alice.example.com     # opens your browser to sign in
atdrive put -r ~/Documents/taxes /  # upload a folder
atdrive ls -l /taxes
atdrive tree
atdrive get /taxes/2026.pdf ~/Downloads/
atdrive mv /taxes /archive/taxes
atdrive rm -r /archive/taxes
```

## API
Get the latest api by running `atdrive` or `atdrive --help`:

```txt
Paths in the drive always start from the top: /photos/cat.jpg. Start with
`atdrive login <handle>`.

USAGE: atdrive <subcommand>

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  login                   Sign in through your account's sign-in page in the
                          browser.
  logout                  Log out and revoke the saved session.
  whoami                  Show the logged-in account and where its drive lives.
  ls                      List a folder.
  tree                    Show a folder and everything in it.
  put                     Upload files or folders.
  get                     Download files or folders.
  cat                     Print a file to standard output.
  mkdir                   Create folders.
  mv                      Rename or move a file or folder.
  rm                      Delete files or folders (they go to the trash).
  sync                    Keep a folder on this computer in sync with the drive.
  share                   Share a file or folder with people, or, naming
                          nobody, with a public link.
  unshare                 Take people off a share, or, naming nobody, stop
                          sharing it.
  shares                  What you share (with whom, and its link), and what's
                          shared with you.
  accept                  Add something shared with you to your drive: one
                          waiting for you, or from its link.
  decline                 Say no to something shared with you: it stops waiting
                          for you.
  verify                  Check someone's sharing key with a code you both
                          compare.
  history                 Show what changed: when, how, on which device, and
                          where.
  restore                 Bring something back: from the trash, or as it was
                          before its last change.
  trash                   What's in the trash (`--all`: with what was deleted
                          along with its folder).
  encryption              Whether the drive is encrypted, and what's left to
                          convert; turning it on or off.
  devices                 The devices that hold the drive's keys, and those
                          asking for them.
  config                  Show this computer's settings, and where they and
                          your secrets are kept.
  spaces                  List the spaces in your Spaces folder: other apps'
                          data, and spaces shared with you.
  dev                     For developing and testing ATDrive.

  See 'atdrive help <subcommand>' for detailed help.
```

<details>
<summary><h1>View Claude Slop</h1></summary>

# Claude Slop

A file drive that keeps your files in your own atproto account, privately, using
[atproto spaces](https://atproto.com/blog/atproto-spaces-alpha). On macOS the drive shows up in
Finder like iCloud Drive or Dropbox: files download when you open them and upload when you save.
On Linux (a desktop, or a server you SSH into), a folder like `~/atdrive` stays in sync with it.
On both there's also a command-line tool.

> **Alpha. Don't store anything irreplaceable.**
> - Spaces are an alpha protocol, and Bluesky's hosted alpha PDS may be wiped without warning.
> - Your drive is **not encrypted unless you turn encryption on**: by default, whoever runs your
>   PDS can read your files, as with most cloud drives. Turned on, only your devices can read
>   them, and you have keys to look after. You can switch either way at any time. See
>   [Encryption](#encryption).

## Installing

Download from [Releases](https://github.com/jsnelgro/atdrive/releases). Each release's notes say
how to install it; in short:

- **Mac app** (Apple silicon, macOS 14+): `ATDrive-<version>-macos-arm64.zip`. Unzip it and move
  ATDrive to Applications. It's signed but not notarized by Apple, so macOS blocks it the first
  time: run `xattr -dr com.apple.quarantine /Applications/ATDrive.app`, or open it once and click
  **Open Anyway** in System Settings › Privacy & Security. Then see [The Mac app](#the-mac-app-finder)
  from step 1.
- **Linux:** `atdrive-<version>-linux-x86_64.tar.gz` or `-aarch64` (`uname -m` says which). The
  binary is fully static, so it runs on any distribution. Unpack it and put `atdrive` on your
  PATH (say `~/.local/bin`), then see [A synced folder](#a-synced-folder-linux).
- **Mac command line only:** `atdrive-<version>-macos-arm64.tar.gz`, unsigned. The Mac app has
  the command too (**Install Command-Line Tool…**).

Each file's checksum is next to it: `shasum -a 256 -c <file>.sha256` (`sha256sum -c` on Linux)
says OK if the download matches.

To build it yourself instead, read on.

## The Mac app (Finder)

To build it yourself: requires macOS 14+, Xcode or the Command Line Tools, and an **Apple Development certificate**.
A free Apple Developer account is enough: Xcode > Settings > Accounts > Manage Certificates >
\+ > Apple Development. macOS only lets signed apps add a drive to Finder.

```bash
scripts/run-app.sh
```

That builds `ATDrive.app`, installs it to `~/Applications`, and launches it.

1. Click the drive icon in the menu bar, enter your handle, and approve ATDrive on your account's
   sign-in page in the browser.
2. The first time, ATDrive asks whether to encrypt your new drive (see [Encryption](#encryption)),
   and shows the recovery key if you do. **Settings…** in the menu switches it later. If your
   drive is encrypted already, this Mac needs its keys first: approve it from a device that has
   them (comparing a code), or type the recovery key.
3. **ATDrive** appears in Finder's sidebar under Locations.
4. Drag files in, open them, rename them, delete them. Changes made elsewhere (another Mac, the
   CLI) show up within about 30 seconds.
5. For the `atdrive` command too, choose **Install Command-Line Tool…** in the menu. It copies a
   command that links the `atdrive` inside the app into `/usr/local/bin`. That `atdrive` shares
   the app's sign-in and this Mac's key: there's no second sign-in, the drive counts the Mac as
   one device, and signing out of either signs out of both.

Files are downloaded the first time you open them. Right-click > Remove Download frees the space
again. Right-click > **Restore Previous Version…** lists a file's versions, or a folder's changes,
to put one back, and **Trash…** in the menu shows what was deleted (see
[History and trash](#history-and-trash)). Changes made in two places at once are settled the same way as in a synced folder (see
[Conflicts](#conflicts)): no edit is lost.

**In Terminal, your drive is at `~/atdrive`:** a link the app keeps to the drive's Finder folder
(macOS puts that at `~/Library/CloudStorage/ATDrive-<handle>`, and the name changes if you sign in
under another handle). Finder does all the syncing, and files download when something opens them,
as in Finder: `grep -r` or an editor indexing the folder downloads what it reads.

- **Somewhere else:** **Settings… > Your drive in Terminal > Choose…** picks the folder the link
  goes in, and saves it as `sync.folder` in config.toml. The sandbox only lets the app into a
  folder you've chosen there (and `~/atdrive`). If you set `sync.folder` in the file instead, choose
  the same place once in Settings, or run `atdrive sync` once (the `atdrive` inside the app, see
  **Install Command-Line Tool…**), which makes or mends the link and exits.
- Nothing of yours is replaced. If `~/atdrive` is a folder or file of yours, or a link to somewhere
  else, the app leaves it and says so in **Settings…**.
- A folder `atdrive sync` kept in sync at `~/atdrive` (from before the app) is synced one last
  time, then moved to the Trash, and the link takes its place. Settings lists what only it had
  (ignored files, say): it's in the Trash with it. If `atdrive sync` is still running, the app
  waits for you to stop it.
- Signing out takes the link away.

`scripts/build-app.sh` builds the app without installing it. The top of the script lists its
signing options.

## A synced folder (Linux)

`atdrive sync` keeps a folder in sync with the drive in both directions, like a Dropbox folder.
Install the command-line tool (below), then:

```bash
atdrive login alice.example.com
```

The first time, that creates your drive (add `--encrypted` for an encrypted one, which shows its
recovery key). If the drive is encrypted, it also gets this computer the drive's keys (see
[Encryption](#encryption)). Then:

```bash
atdrive sync --install
```

That's it: work in `~/atdrive` as usual. Edit files in place, copy files in, and move, rename or
delete them; any program works, since they're ordinary files. Changes there reach the drive within
seconds. Changes made elsewhere (the Mac app, another computer, other `atdrive` commands) show up
within 30 seconds.

- **In the background:** `--install` sets up a systemd user service, so syncing keeps going after
  the terminal closes and starts again after a reboot. On a server you SSH into, also run
  `loginctl enable-linger` once, so it keeps running while you're logged out.
  - `journalctl --user -u atdrive-sync -f` shows what it's doing.
  - `atdrive sync --uninstall` stops it. The folder and the drive are left as they are.
- **In the foreground:** `atdrive sync [folder]` syncs until you press Ctrl-C, and
  `atdrive sync --once` syncs once and exits.
- **Which folder:** `sync.folder` in config.toml (see [Settings](#settings)), which is
  `~/atdrive` unless you set it, or the one you name. Change `sync.folder` and the background sync
  restarts to sync the new folder; the old one is left as it is.
- **Signing in over SSH:** `atdrive login` prints a link to open in a browser on any device, then
  you paste back the address the browser ends up on (see *Signing in on a remote machine* below).
  Sessions last two weeks; when one expires, the service waits until you `atdrive login` again,
  then carries on. It also waits while this computer doesn't have an encrypted drive's keys
  (say another device just turned encryption on). It never creates a drive: only `atdrive login`
  does.
- **Starting with files in the folder** is fine: the folder and the drive are merged. Matching
  files and folders are paired up, and nothing is deleted.
- **Conflicts** are settled the same way as on the Mac (see [Conflicts](#conflicts)): no edit is
  lost.
- **What isn't synced:** what's ignored (see [Ignoring files](#ignoring-files)): by default, the
  clutter file browsers and editors leave around (`.DS_Store`, `Thumbs.db`, Vim, Emacs,
  LibreOffice and Office swap and lock files). Nor are symlinks and other special files. Files are
  synced once they've stopped changing for a couple of seconds.
- **Safety:** the sync keeps its own state in `~/atdrive/.atdrive`. If the folder disappears (say,
  a disk that's no longer mounted), syncing stops rather than deleting things from the drive.
  Use a filesystem that supports atomic renames without replacing an existing file. Some
  network and virtual filesystems lack this operation. Affected moves will fail and retry
  to protect concurrent saves. Keep the `.atdrive` folder until recovery finishes.
  Deleting `.atdrive` starts over with a merge.
- **Not in another sync app's folder:** on a Mac, `atdrive sync` refuses a folder in
  `~/Library/CloudStorage` (Dropbox, Google Drive, OneDrive, and ATDrive's own Finder folder) or
  iCloud Drive. Two sync apps on one folder keep sending each other's changes round, and in
  ATDrive's Finder folder it would loop. Finder already keeps that folder in sync.

The folder holds a full copy of the drive. On a Mac, use the app instead: Finder downloads files
only when you open them, and `~/atdrive` is a link to its folder (see [The Mac app](#the-mac-app-finder)).
There, `atdrive sync` (the one inside the app) only makes or mends that link, and any other
`atdrive` refuses to sync a second copy beside Finder's: sign out in the app first to sync with the
command instead. A Mac without the app syncs a folder as Linux does.

## The command line (macOS and Linux)

Requires a Swift 6 toolchain: Xcode or the Command Line Tools on macOS,
[swift.org](https://www.swift.org/install/) on Linux.

```bash
scripts/build.sh
```

```bash
cp build/atdrive ~/.local/bin/
```

```bash
atdrive login alice.example.com     # opens your browser to sign in
atdrive put -r ~/Documents/taxes /  # upload a folder
atdrive ls -l /taxes
atdrive tree
atdrive get /taxes/2026.pdf ~/Downloads/
atdrive mv /taxes /archive/taxes
atdrive rm -r /archive/taxes
```

| Command | What it does |
|---|---|
| `login <handle>` / `logout` / `whoami` | Start, end, or show the session. `login` also creates the drive (asking whether to encrypt it), or gets this device its keys |
| `ls [-l] [path]`, `tree [path]` | Browse the drive |
| `put [-r] <local>… [dest]` | Upload. Works like `cp`. Existing files are replaced in place, and unchanged ones are skipped |
| `get [-r] <path>… [local]` | Download. Works like `cp`. Files that are already identical locally are skipped. Also takes a share link |
| `cat <path>` | Print a file to stdout |
| `mkdir [-p] <path>…`, `mv <from> <to>`, `rm [-r] <path>…` | What you'd expect. `rm` puts things in the trash |
| `sync [folder]` | Keep a folder in sync with the drive (see [claude notes here](#a-synced-folder-linux)) |
| `share <path> [people…]`, `unshare <path> [people…]` | Share with people, or naming nobody, with a public link; take people off, or naming nobody, stop sharing (see [Sharing](#sharing)) |
| `shares`, `accept [what…]`, `decline <what…>`, `verify <person>` | What you share, what's shared with you, and what's waiting for you; add something shared with you to your drive (one waiting for you, or from its link), or say no to it; check someone's key |
| `ls`, `tree`, `get`, `cat` with `--at <when>` | The drive as it was then (see [History and trash](#history-and-trash)) |
| `history [path]` | What changed, when, and on which device: for a file, a folder, or the whole drive |
| `restore <path> [--at <when>]` | Bring something back from the trash, or undo its latest change; with `--at`, as it was then |
| `trash`, `trash empty [path…]` | What was deleted in the last 30 days; delete it (or just these) for good, with its history |
| `encryption`, `encryption on`, `encryption off` | Whether the drive is encrypted, and turning encryption on or off (see [Encryption](#encryption)) |
| `encryption rotate [--drop-history]` | Replace the drive's keys, and encrypt everything again with the new one |
| `encryption unlock`, `encryption rotate-recovery-key` | Give this device the drive's keys with the recovery key; replace the recovery key |
| `devices`, `devices approve [name]`, `devices rm <name>` | An encrypted drive's devices; give a new one the keys (after comparing a code), or take one off |
| `dev reset`, `dev du`, `dev lexicons publish` | For development: delete everything, as if ATDrive had never been used; space used by files and history; publish the schemas ([docs/LEXICONS.md](docs/LEXICONS.md)) |

Paths in the drive always start from the top (`/photos/cat.jpg`).

**Signing in.** ATDrive uses atproto OAuth: you sign in on your own PDS's page in the browser,
and ATDrive never sees your password.
- **What it gets:** tokens that are tied to a key only it holds, kept as secrets on this machine:
  in the login Keychain for the CLI on a Mac, in `~/.local/state/atdrive/session.json` (mode 600;
  `$XDG_STATE_HOME/atdrive`) on Linux, or in the app's container for the Mac app. Never in
  `~/.config`, so dotfiles in version control can't carry them off.
- **Then it opens your drive:** the first `atdrive login` creates it, asking whether to encrypt
  it (an encrypted drive's recovery key is shown then). For an encrypted drive this device doesn't have the
  keys of yet, it asks how to get them (see [Encryption](#encryption)).
- **What it keeps beside them, for an encrypted drive:** this device's own key pair, which the
  drive's keys are wrapped for (`device.json`, also mode 600, or in the Keychain). `atdrive logout` leaves it, so
  signing in again on the same device doesn't need another approval.
- **What it asks for:**
  - writes only to ATDrive's own records;
  - creating its space;
  - uploading file contents;
  - read access to the private spaces you own. This is broader than ATDrive needs, until
    its schema is published (see PLAN.md).
- **Sessions last two weeks.** That's the limit Bluesky's servers set for apps without a
  backend. After that, sign in again.

**Signing in on a remote machine** (over SSH, or a server without a desktop) uses the same
command. `atdrive login` prints a link to open in a browser on any device. After you approve, the
browser lands on a page that won't load, at an address starting with `http://127.0.0.1`. Paste that
address back into the terminal and you're signed in.

Signing in is always through the browser: atproto spaces don't accept app passwords.

## Settings

This computer's settings are in `~/.config/atdrive/config.toml`. The CLI and the Mac app read
the same file, and the Mac app's **Settings…** window writes to it, changing only the value you
changed, so your comments and layout stay. Nothing secret is kept there, so it's safe to keep
with your dotfiles. The file only needs what you change: anything it leaves out is at its default,
so new settings (and better defaults) reach you without editing it. `atdrive config` shows every
setting as TOML, what you've set as it is and the defaults commented out, ready to copy into the
file, and says where the file and your secrets are.

```toml
[sync]
interval = 60  # seconds between checks for changes made elsewhere (default 30, at least 5)
folder = "~/Drive"  # the folder `atdrive sync` keeps in sync (default ~/atdrive)

[spaces]
enabled = true     # a read-only folder of what's in every space you're in (default false; see Spaces)

[ignore]
respect_gitignore = true   # leave out what .gitignore files ignore too (default true; see Ignoring files)
patterns = [               # ignored everywhere on this computer (this replaces the default list)
  ".DS_Store",
  "node_modules/",
]

[web]
host = "drive.example.com"  # where links to your shares go: https://<host>/open#… (default my.atdrive.app; "" for atdrive:// links)
```

- **Changes take effect without a restart:** `atdrive sync` and the Mac app read the file again
  before each check of the drive.
- **The drive's own settings are kept in the drive,** not here, so every device follows them:
  encryption (`atdrive encryption`) and how long history is kept.
- **Your secrets are kept elsewhere:** your session and this device's key.
  - **The Mac app** keeps them in its own container, and the `atdrive` inside it uses the same
    ones.
  - **An `atdrive` built on its own** keeps them in the login Keychain on a Mac. The first time a
    newly built one opens its Keychain items, macOS asks whether to allow it. Where it can't ask
    you (over SSH), set `ATDRIVE_STATE_DIR` to a folder to keep them in instead.
  - **On Linux**, they're in your desktop's keyring (GNOME Keyring, KWallet, KeePassXC: whatever
    offers the Secret Service) where there is one, through `secret-tool` (package
    `libsecret-tools` on Debian and Ubuntu, `libsecret` on Fedora and Arch). On a server without a
    desktop there isn't one, and they're files only you can read in `~/.local/state/atdrive`.
    Which one is decided the first time you sign in and remembered in
    `~/.local/state/atdrive/storage`: delete that file to decide again (after installing
    `secret-tool`, say). `atdrive config` says which this computer uses.
  - **A synced folder started before you log in** (the systemd service, with lingering) waits
    until your keyring is unlocked, if your secrets are in it.
- **On a Mac it's always `~/.config/atdrive`,** for the CLI as for the app, which can't see your
  shell's variables. So the CLI doesn't follow `XDG_CONFIG_HOME` there, as it does on Linux.
  `ATDRIVE_CONFIG_DIR` still moves the file for the CLI, but then the CLI and the app read
  different files, and `atdrive config` and `atdrive sync` say so.

## Ignoring files

Keep things out of the drive the way you keep them out of git: put a `.atdriveignore` file in
any folder. It works exactly like a `.gitignore` (same syntax, same rules), for that folder and
everything in it. ATDrive follows `.gitignore` files too, so a project's build output and
`node_modules` stay out without any setup.

```gitignore
# ~/atdrive/code/myapp/.atdriveignore
build/
*.log
!.env          # synced, though .gitignore ignores it
```

- **What ignored means:** left alone, both ways. It isn't uploaded, isn't downloaded, and is
  never deleted on either side. Something already in the drive that you ignore later stays there
  (`atdrive rm` removes it) and stays here. Stop ignoring it and the two copies are paired up
  again, like a first sync: nothing is lost.
- **Which file wins:** as in git, the last matching line wins, and a deeper folder's file beats a
  shallower one's. In one folder, `.atdriveignore` beats `.gitignore`, so it can bring back
  something git ignores (`!.env`). Nothing inside an ignored folder can be brought back.
- **Ignore files sync too,** so every device follows them (unless an ignore file ignores itself,
  as git allows).
- **`config.toml`:** `ignore.patterns` is like a `.atdriveignore` at the top of the drive that only
  this computer has; any ignore file in the drive can override it. Its default is the clutter
  file browsers and editors leave around (`atdrive config` lists it): setting it replaces that
  list, so keep the ones you want. `ignore.respect_gitignore = false` stops following `.gitignore`
  files (`.atdriveignore` files always count). See [Settings](#settings).
- **Where:** `atdrive sync`; `atdrive put -r`, inside the folders it uploads (what you name on the
  command line is always uploaded; `--include-ignored` uploads everything); and the Mac app, where
  something new that's ignored stays on that Mac only (Finder shows it as not syncing). On the Mac
  the rules come from the ignore files in the drive, and only new things are affected.
  `atdrive get` downloads whatever you ask for, ignored or not.
- **Never synced or uploaded, whatever the settings:** what ATDrive uses itself. That's a synced
  folder's `.atdrive` folder (the sync's state; see below) and half-finished downloads
  (`*.atdrive-partial`).
- **A folder deleted elsewhere** that still has ignored files in it here is kept here, with just
  those files, rather than deleted with them. Only `.DS_Store` and `Thumbs.db` go with it. An
  editor's swap file may hold unsaved work.
- **Cleaning up:** `atdrive dev list-ignored` lists everything that's ignored, in your synced
  folder and in the drive (what got in before it was ignored, or from a device that doesn't
  ignore it). `atdrive dev delete-ignored` lists the same and, once you say yes, deletes it.
  - What's in the drive goes to the drive's trash.
  - What's in your synced folder was never in the drive, so it goes to this computer's trash: the
    Trash on a Mac, the desktop's trash on Linux (`~/.local/share/Trash`, which file managers and
    `gio trash` show).

  The synced folder is the one `atdrive sync --install` set up, or else `~/atdrive`; `--folder`
  names another. It has to be a folder `atdrive sync` keeps in sync with your drive, so another
  folder can't be cleaned out by mistake.

## History and trash

The drive keeps 30 days of history: every edit, rename, move and delete, wherever it was made
(Finder, a synced folder, the command line), and which device made it.

```bash
atdrive history /docs/notes.txt             # its changes, newest first
atdrive cat /docs/notes.txt --at 2d         # as it was two days ago
atdrive restore /docs/notes.txt             # undo its latest change
atdrive restore /docs --at 3d               # a folder as it was 3 days ago
atdrive trash                               # what was deleted
atdrive restore /photos                     # bring it back from the trash
```

- **`--at <when>`** works with `ls`, `tree`, `get`, `cat` and `restore`. It takes `2h` or `3d`
  (that long ago), a day (`2026-11-08`, from midnight, local time), a time (`2026-11-08T14:00`),
  or a version ID from `atdrive history`. Paths are looked up as of then, so something renamed
  or moved since is found under its old path.
- **Restoring** puts back contents, name and place. A folder gets back what was in it then, and
  keeps what was added since. A restore is a change like any other, so it can be undone too.
- **The trash** holds what was deleted in the last 30 days. `restore` brings something deleted
  back where it was, with the folders it was in. If the name is taken by now, it comes back as a
  conflicted copy. (On something that isn't deleted, `restore` without `--at` undoes its latest
  change. It says which it did.)
- **For good:** `atdrive trash empty` deletes everything in the trash, with all its history, and
  `trash empty <path>` just that. To get rid of something right away, `rm` it, then `trash empty`
  it. It asks first (`--yes` skips the question).
- **Two devices changing the same file at once** don't lose an edit: both versions are kept, and
  `history` marks the one that "lost a race". Syncing brings a lost edit back as a conflicted copy.
- **Space:** history costs only what changed, since a chunk is stored once however many files and
  versions use it. `atdrive dev du` shows how much is current files and how much is history.
  `atdrive sync` and the Mac app delete history older than 30 days once a day.

In the Mac app:

- **Trash…** (in the menu) lists what was deleted, when, and where it was. **Restore** (or a
  double-click) puts it back where it was, with the folders it was in.
- **Restore Previous Version…** (right-click a file in Finder) lists its versions: each time its
  contents changed, when, and on which device. Restoring one makes it the file's contents again,
  keeping its name and place, as a new version, so it can be undone the same way. On a folder it
  lists the changes in it, and puts the folder back as it was at a time you pick, or just after a
  change. It isn't on things shared with you (their history is their owner's), or on a folder you
  share (its history is what's in it).

Times come from the clock of the device that made the change.

## Encryption

Encryption is optional, and off unless you turn it on.

- **Off (the default):** your PDS stores your files and their names as they are. Whoever runs it
  can read them, as with Dropbox or Google Drive, and nobody else can (the drive is private to
  your account). There are no keys: any device you sign in on can use the drive, and there's
  nothing to lose.
- **On:** your devices encrypt everything before it leaves them. Your PDS stores only what it
  can't read, so whoever runs it can't see your files, their names or the folders they're in. In
  exchange you have keys to look after: each new device has to be approved, and losing every
  device and the recovery key loses the drive.

```bash
atdrive encryption        # which it is, and whether anything is still being converted
atdrive encryption on     # (a new drive asks when it's created)
atdrive encryption off
```

On a Mac, the same switch is in the app's **Settings…**.

- **Turning it on** makes new keys and shows a recovery key, then uploads every file again,
  encrypted, history included. On a big drive that takes a while and a lot of transfer; it says
  how much before it starts. It can be interrupted: `atdrive encryption on` again picks up where
  it stopped, and until it's done your devices read both kinds. Your other devices have to be
  approved again. Whoever runs your PDS could read what was there until then: this protects it
  from then on, not from copies already made. It also shows how long history will be kept: the
  drive's settings are sealed then, and every device follows them, so a retention under a week
  in the unencrypted settings (which the PDS could have set) is replaced by the default 30 days
  unless you pass `--retention-days`.
- **Turning it off** is immediate: the drive's keys are published in the drive itself, so
  everything in it, history included, is readable by whoever runs your PDS from that moment. That
  can't be taken back for what's already there. The files are then uploaded again unencrypted, so
  apps that can't decrypt can read them; that part can be interrupted. Your other devices carry on by themselves: they recognize the published keys, so
  they know it was one of your devices that turned encryption off, not the server.
- **A new device asks once** when it finds your drive unencrypted: the server says whether a
  drive is encrypted, and a device that's never had the keys can't check that on its own. If you
  know your drive is encrypted, answer no: it signs out without writing anything.

The rest of this section is about encrypted drives.

- **The recovery key** is shown once, when the drive is created: 14 groups of 4 letters and
  digits. Write it down, or keep it in a password manager. With it, any device you sign in on can
  open the drive (`atdrive encryption unlock`). **If you lose every device that has the drive's
  keys and the recovery key too, nobody can read your files again**: not you, and not whoever runs
  your PDS. `atdrive encryption rotate-recovery-key` makes a new one; the old one stops working.
- **Adding a device:** sign in there (`atdrive login`, or the Mac app). Then either type the
  recovery key, or approve it from a device that has the keys:

  ```bash
  atdrive devices approve server      # on your laptop
  ```

  On a Mac with the app, a device asking to join shows in the menu (and under Devices in
  Settings): **Approve…** shows its code.

  The new device shows its 20-digit code, and so does the approving one: approve only if they
  match. If they don't, something between them swapped in a key of its own. The approving device
  then shows its own code, and the new device asks whether that's the code of the device that
  sent it the keys.
- **Removing a device** (`atdrive devices rm <name>`, or Remove… under Devices in the Mac app's
  Settings, say for a lost laptop) replaces the drive's
  keys with a new one, which the removed device never gets, and encrypts everything stored again
  with it: every record and every file, history included. That uploads the whole drive again; it
  can be interrupted, and `atdrive encryption rotate` picks it up. `--drop-history` deletes the
  history instead of re-encrypting it, which is quicker. It makes a new recovery key for the new
  key (save it; the old one stops working), or keeps the old one if you type it, which is less
  safe: your PDS could hand a device you set up with it the old keys. Once it's done, the old keys open nothing
  on your PDS, and anything written with them since is refused. `atdrive encryption rotate` (or
  Replace Keys… in the Mac app's Settings) does the same without removing a device. What it can't
  do:
  - Anything the removed device already downloaded or decrypted stays with it.
  - It stays signed in to your account until you sign it out on your PDS's account page (the
    command prints the address). Until then it can delete what's in the drive, and what it writes
    before the re-encryption finishes is still read. ATDrive can't sign it out for you: the PDS
    offers no way for one app to end another's session.
  - Shared folders have keys of their own and are left as they are.
- **What the PDS still sees:** how many files and folders there are, roughly how big each file
  is, when things are created and changed, which files share contents, and your devices' names.
  It can't read or change your files without it showing, but it can delete them, or serve an older
  copy of the drive.
- **What the PDS can't do** is switch encryption off behind your back. A device that has held the
  drive's keys believes the drive stopped being encrypted only if the drive publishes those keys,
  which the PDS never had. Otherwise it refuses to write anything, and says why.

## Sharing

Share a file or folder with specific people, or with anyone who has its link. Read-only for
them: they see it in their own drive (in Finder, or a synced folder), kept up to date.

Something shared with you always shows exactly what its owner has, under the name its owner
gives it: when they rename it, it's renamed for you too. You can move it anywhere in your drive,
or take it out of your drive, but not rename or change it. In a synced folder, a change you make
inside it (or to its name) is put back at the next sync. If you edited a file or added one there,
your version is kept first, at the top of your drive, so you don't lose it.

**Sharing with someone leaves it waiting for them.** It shows up in their ATDrive menu (the
menu-bar icon gets a ＋), or in `atdrive accept`, and goes into their drive once they add it. They
can also decline it. There's no link to pass around, though there is one if they'd rather. Someone
who hasn't opened ATDrive since this version won't see it waiting: send them the link, or share it
with them again once they have.

In Finder, right-click: **Share…** (who has it, and the link), **Copy Link**, **Stop Sharing**.
Shared things have a badge. Links are web pages (`https://my.atdrive.app/open#…`): anyone can open
one in a browser, and with ATDrive installed the page has **Open in ATDrive app**, which opens
ATDrive with **Add to My Drive** and **Download…**; so does **Add Shared Link…** in the menu bar.

From the command line:

```bash
atdrive share /photos alice.bsky.social      # share it with alice
atdrive share /photos                        # a public link anyone can open (prints it)
atdrive shares                               # what you share, with whom, and its link; and what's shared with you
atdrive unshare /photos alice.bsky.social    # take alice off
atdrive unshare /photos                      # stop sharing it: it's an ordinary folder again
atdrive shares --private-copies              # list private copies and their IDs
atdrive shares --recover <id>                # download one to a new directory here

atdrive accept                               # go through what's waiting for you: add it, or decline it
atdrive accept 1                             # add the first one waiting for you (`--all`: all of them)
atdrive decline 2                            # say no to the second
atdrive accept 'https://my.atdrive.app/open#at=…'         # add something to your drive from its link
atdrive get 'https://my.atdrive.app/open#at=…' ~/Downloads   # just download it (no sign-in needed for a link)
atdrive rm /from-alice                       # take something shared with you out of your drive
```

- **The first time something is shared,** it moves into a space of its own, which stays where it
  was in your drive. Its history up to then stays with your drive: people see it from then on.
  Once nobody has it any more (no people, no link), it's an ordinary file or folder again.
- **Stopping sharing keeps a private copy** on your PDS so you can recover changes made
  on another device during the move. Incomplete shares and superseded drafts can appear
  in the private list too. These copies use storage and survive normal history pruning.
  Turning off drive encryption makes encrypted recovery copies readable to your PDS.
- **Shares take your drive's mode.** An encrypted drive's shares are encrypted, even behind a
  link: an encrypted share's link ends with `#<key>`, which never reaches a server.
- **Sharing encrypted files with someone** wraps the share's keys for the sharing key they
  publish. To be sure it's really theirs, compare codes: `atdrive verify <handle>`. If their
  key changes later, you're asked before anything new is shared with them. If their own drive
  isn't encrypted, you're told: their PDS could read what you share.
- **Taking someone off** stops them getting anything new; what they already downloaded stays theirs.
- **Deleting something you share** (`rm`) stops sharing it; it asks first, and says who loses it.
- **If you lose access** to something shared with you, it stays as it was, and says why. If its
  owner deletes it, it's gone here too.
- **Turning encryption on or off ends your sharing:** your shares move back into your drive, and
  you share them again afterwards.
- **Links open in a browser,** in ATDrive on the web, signed out for a public link. The address
  and key are after the `#`, so the web host never sees them. Links made before this version
  (`atdrive://…`) still work: `atdrive sync --install` makes ATDrive open them on a Linux desktop,
  and the Mac app does on a Mac. `web.host` in config.toml makes your links point at a web client
  you host instead, or, set to `""`, makes them `atdrive://` links again, for no web page at all.
- **ATDrive never needs the web page.** Pasting an `https://…/open#…` link into `atdrive accept`,
  `atdrive get` or the Mac app reads the address and key from the link itself: nothing is fetched
  from its host, so it works with the host down, or on a host that never existed.

To start over while trying things out, `atdrive dev reset` deletes your whole drive (and
everything you shared), as if ATDrive had never been used on your account. The next sign-in makes
a new drive, and asks whether to encrypt it.

## Spaces

Other atproto apps keep data in spaces too: the sticky notes on a [Bulletin](https://bulletin.my)
board, say, yours and your friends'. ATDrive can show all of it in a **read-only** folder at the
top of your drive, called **Spaces**. It's in Finder, in a synced folder and in `atdrive ls`, like
the rest of the drive. It's off until you turn it on, because it downloads other people's data
to your computer.

```toml
[spaces]
enabled = true
folder = "Spaces"     # its name in your drive
include = [           # shared with you, never written to
  "at://carol.test/space/my.bulletin.board/kitchen",
]
exclude = [           # not shown
  "at://alice.test/space/com.example.noisy/x",
]
```

Settings… on a Mac changes the same settings. `atdrive spaces` lists every space: where it is in
the folder, its address (to copy into `include` or `exclude`), and whether it can be read.

It's laid out by app, then space, then record type:

```
Spaces/
├── Bulletin/                             ← the app (its own name for this kind of space)
│   ├── home/                             ← your board
│   │   ├── note/                         ← record type
│   │   │   ├── 3l2kabc.json              ← your note
│   │   │   ├── @bob.test 3l2mxyz.json    ← Bob's note on your board
│   │   │   └── @bob.test 3l2mxyz.blobs/  ← the files his note references
│   │   │       └── bafkreih….png
│   │   └── pin/
│   │       └── 3l2kabe.json
│   └── @carol.test kitchen/              ← Carol's board
│       └── note/
│           ├── 3l3aqrs.json
│           └── @carol.test 3l39tuv.json
└── AtmoBoards Forum/
    └── @dana.test default/               ← badged: can't be read
```

- **Records are JSON as stored**, `$type`, blob references and `$link`/`$bytes` included. The
  files a record references (images, say) are beside it.
- **Other people's** records and spaces start with their handle, so each person's sort together.
- **App folders** are named as the app names its kind of space ("AtmoBoards Forum"), or after
  its domain (`Bulletin` for `bulletin.my`) if it doesn't say.
- **Read-only, and always what's on the server.** ATDrive writes without validating records
  against their app's schema, so letting edits through could quietly break another app's data.
  Finder won't change anything in it, and in a synced folder whatever you change there is put
  back at the next sync.
- **Your ATDrive files aren't in it:** they're the rest of the drive.
- **Spaces you own or have written to show up by themselves.** One shared with you that you've
  never written to doesn't (atproto has no way to list those yet: #56): add its address to
  `include`.
- **A space that won't let ATDrive in** (its owner allows only certain apps), or that you've lost
  access to, is badged in Finder, and `atdrive spaces` says why. Your own records in it stay.
- **If a folder of yours already has the name**, Spaces is numbered (`Spaces (2)`).
- **Spotlight** leaves it out of search results unless you set `spotlight = true` under
  `[spaces]`.
- **Your config file lists your spaces.** If you keep `config.toml` in public dotfiles, anyone
  can see which spaces are in `include` and `exclude`. The addresses aren't secrets, but they
  are yours.
- **Sign-in:** ATDrive asks for its own spaces only when you sign in, so turning this on means
  signing in again, to grant read access to all your spaces (the consent screen warns about
  that, as it should). The web client asks when you switch it on.

## Conflicts

When something changes in two places before they sync (say, on the Mac and on a server), every
device settles it the same way. The Mac app and `atdrive sync` share these rules
(`ConflictRules` in the code):

- **Edited in both places:** the drive's version keeps the name, and yours is saved beside it as
  `name (conflicted copy <date>).ext`. If both edits came out identical, there's nothing to do.
- **Moved or renamed in both places:** the drive's move wins (it's the one other devices already
  see).
- **Deleted in one place, edited in the other:** the edit is kept. Moving or renaming it doesn't
  count as an edit: the delete goes ahead.
- **A folder deleted in one place** keeps whatever was added to it, moved into it or edited in it
  elsewhere in the meantime. Everything else in it is deleted.
- **Two different things given the same name:** the second one to arrive is renamed
  `name (conflicted copy <date>)`. Two identical ones (two folders, or two files with the same
  contents) become one.

## How it works

- **Your drive is one space:** `at://<your-did>/space/app.atdrive.drive/default`. It uses
  the `personalspace` policy, so only your account can read or write it.
- **Each file or folder is one record** (`app.atdrive.node`, see [`lexicons/`](lexicons)).
  A record names its parent folder by ID rather than storing a path, so a rename or move is one
  small update, however much a folder contains. Every change also writes a version record: the
  history.
- **Each record is plain or sealed,** and says which, so a drive can hold both while encryption
  is being turned on or off. The drive's settings record says which the drive is.
  - **Plain:** the record's fields as they are, and the file's bytes in blobs.
  - **Sealed:** all a record holds that the PDS doesn't need (name, folder, size, hash, times,
    and the keys to its chunks) is encrypted with AES-GCM under the drive's key, and bound to
    that record in that drive, so the PDS can't move it to another one. Only the references to
    the file's chunks stay readable, so the PDS keeps them.
- **File contents are stored as blobs,** in chunks of about 1 MiB (256 KiB to 4 MiB). Where a
  chunk ends depends on the bytes around it (content-defined chunking, FastCDC), so an edit or
  an insert changes the chunk or two around it, not every chunk after it. On an encrypted drive,
  where the cuts go is keyed by the drive, so chunk sizes don't give away which files you have.
- **Only what changed moves.** Identical chunks are identical blobs, which are stored once. On
  an encrypted drive that still holds: a chunk's key comes from its contents and the drive key
  (as in Tahoe-LAFS and borg), and without the drive key nobody can tell what a chunk holds.
  - **Uploads** skip the chunks the drive already has: a new version costs what changed, and a
    copy of a file costs nothing.
  - **Downloads** use what the copy you have already holds (the synced file, or the file
    `atdrive get` replaces), and fetch only the rest.
  - Four chunks move at once. Each is checked against its content ID (CID) and decrypted, and
    each downloaded file against its SHA-256. A file changes on the drive only once all of its
    chunks are there, so an interrupted upload leaves the version before.
- **Big files:** a record holds the chunk list of about 2 GB. A longer one continues in
  `app.atdrive.chunks` records that belong to the file's version, and go when it does.
- **Keys** (encrypted drives): the drive key is random, made when encryption is turned on. Each
  device has its own key pair, and its own record in the drive (`app.atdrive.device`)
  with the drive's keys wrapped for it; one more wraps them for the recovery key. A device takes keys only from itself,
  from the device whose code you compared, or from another device you approved; so the PDS can't
  slip it a key of its own.
- **Nothing about your account is hardcoded.** Your handle resolves to your DID, and your DID
  resolves to your PDS, the same way every atproto app does it. Optional overrides:

  | Variable | Default |
  |---|---|
  | `ATDRIVE_CONFIG_DIR` | `~/.config/atdrive` (on Linux, `$XDG_CONFIG_HOME/atdrive` if that's set): `config.toml` |
  | `ATDRIVE_STATE_DIR` | The login Keychain on a Mac; `~/.local/state/atdrive` (or `$XDG_STATE_HOME/atdrive`) elsewhere: the session and this device's key, as files only you can read |
  | `ATDRIVE_PLC_URL` | `https://plc.directory` |
  | `ATDRIVE_HANDLE_RESOLVER` | `https://public.api.bsky.app` (used when a handle has no `/.well-known/atproto-did`) |

## Development

```bash
scripts/test.sh                       # offline tests on plain and encrypted drives
swift test                            # offline tests in one mode (default plain)
```

On Linux, Nix gives you everything needed (Swift 6.4, swift-format, secret-tool) without
installing Swift:

```bash
nix develop                           # a shell for scripts/test.sh, swift build, ...
nix run .# -- --help                  # or just run atdrive
```

```bash
scripts/format.sh
```

The regular Swift suite uses an in-memory PDS and fake services. Setting live account
variables alone never enables the integration tests.

### Live integration tests

Use `scripts/test-live.sh list` to build and list the separate integration suite without
running it. `scripts/test-live.sh` runs it once, serially. Only tests with their prerequisites
configured will run. Pass `--filter` to narrow the selection.

Use dedicated test accounts. These tests can create a drive, write and delete files, and
change sharing settings. The OAuth check only needs a handle and stops before approval.

```bash
ATDRIVE_LIVE_HANDLE=you.example.com scripts/test-live.sh --filter OAuthLiveTests

ATDRIVE_STATE_DIR=~/.atdrive-live-a atdrive login you.example.com
ATDRIVE_LIVE_STATE=~/.atdrive-live-a scripts/test-live.sh --filter 'roundTrip|followsTheDriveWithoutListingItAgain'

ATDRIVE_STATE_DIR=~/.atdrive-live-b atdrive login other.example.com
ATDRIVE_LIVE_STATE=~/.atdrive-live-a ATDRIVE_LIVE_STATE_B=~/.atdrive-live-b \
    scripts/test-live.sh --filter LiveSharingTests
```

`LiveTests` checks upload and download. `LiveChangeFeedTests` follows the change feed.
`LiveSharingTests` uses two accounts to check sharing and revocation. If a test device
cannot open an encrypted drive, `ATDRIVE_LIVE_RECOVERY_KEY` lets it join the drive.

On Linux with an unlocked Secret Service and `secret-tool`, run the keyring check with
`ATDRIVE_SECRET_SERVICE_TESTS=1 scripts/test-live.sh --filter LiveSecretServiceTests`.
It uses a dedicated service name.

The schemas in `lexicons/` are published, so PDSes can look them up:
`atdrive dev lexicons publish` the first time; `scripts/lexicons.sh lint`, `breaking` and `check`
(no credentials needed), and `publish`, which CI can run on each merge to `main` that changes
them. Setting it up, and keeping changes compatible with what's published:
[docs/LEXICONS.md](docs/LEXICONS.md).

### Releasing

Releases are built by scripts, so nothing depends on GitHub: the files can go on a GitHub
release or a Tangled tag alike. The version is written down once, in
`Sources/ATDriveCore/Version.swift` (`atdrive --version` and the app's Info.plists use it).

1. Change the version there and merge.
2. Tag the merged commit with an annotated tag (Tangled shows its message as the release notes)
   and push it:

   ```bash
   git tag -a v0.3.0 -m "ATDrive 0.3.0" && git push origin v0.3.0
   ```

3. **The Linux files** (static, x86_64 and aarch64) come from `scripts/build-static.sh`, which
   CI runs when the tag is pushed. It checks the tag matches the version first.
   - **GitHub:** `.github/workflows/release.yml` publishes a pre-release with them, their
     checksums and build attestations.
   - **Tangled:** `.tangled/workflows/release-linux-*.yml` attach them to the tag, with
     `scripts/publish-tangled.sh`. That needs two secrets under the repository's
     **Settings → Pipelines → Secrets**: `RELEASE_HANDLE` (your handle) and
     `RELEASE_APP_PASSWORD` (an app password for it).
   - **By hand:** run it on any machine with a Swift 6.4.x toolchain from swift.org, or in the
     `swift:6.4.2` container, and upload what it puts in `dist/`.
4. **The Mac files,** on your Mac:

   ```bash
   git checkout v0.3.0 && scripts/release-mac.sh
   ```

   It builds the app signed with your Apple Development certificate, and the command-line tool
   on its own, into `dist/` with their checksums, shows them in Finder and opens the release
   page on each forge you have as a remote (GitHub, Tangled): drag them onto it. The app isn't
   notarized (that needs a paid Apple Developer Program membership and a Developer ID
   certificate), which is why testers remove the quarantine flag.
5. **The web client** (`atdrive-web-<version>.tar.gz` and its `release.json`, whose checksum is
   the release's fingerprint) comes from `scripts/build-web-release.sh`, which both forges run
   on the tag (`.github/workflows/release.yml`, `.tangled/workflows/release-web.yml`). The build
   is reproducible, so the two should publish the same checksums. `my.atdrive.app` doesn't wait
   for a tag: it deploys each merge to `main` that changes the web client
   (`.github/workflows/web-deploy.yml`, [docs/CLOUDFLARE.md](docs/CLOUDFLARE.md)).
   To put it on another host, see [docs/SELF-HOSTING.md](docs/SELF-HOSTING.md).

#### Publishing to GitHub and Tangled together

Add Tangled as a second push URL of `origin`, so every push (branches and tags) goes to both:

```bash
git remote set-url --add --push origin git@github.com:jsnelgro/atdrive.git
git remote set-url --add --push origin git@tangled.org:<your-handle>/atdrive
```

Copy the Tangled URL from the repository's page there (**Code → SSH**) if it differs. The first
line keeps GitHub: once a push URL is set, `origin`'s fetch URL is no longer pushed to. Each forge's CI then does its part. On Tangled, tests run in the flake's dev shell
(`.tangled/workflows/test.yml`); pick a spindle under **Settings → Pipelines** for them to run.

Mac app logs (app and extension):

```bash
/usr/bin/log stream --level debug --predicate 'subsystem == "app.atdrive"'
```

See [PLAN.md](PLAN.md) for the roadmap and design notes.

## Current limitations

- **One drive per account.** The Mac app and the CLI each keep their own login.
- **Sharing is read-only.** Folders others can edit come later (#25). Shared folders can't go
  inside each other.
- **Remote changes are polled** every 30 seconds, not pushed.
- **`put`, `mv` and `rm` have no conflict detection: the last write wins.** The spaces alpha has
  no compare-and-swap for writes. What was overwritten stays in history, though, and `atdrive sync`
  and the Mac app bring a lost edit back as a conflicted copy.
- **Files transfer one at a time.** Each moves a few chunks at once, but while a big one
  transfers, other changes wait.
- **On the Mac, a file that changed elsewhere is downloaded whole.** Uploads from the Mac skip
  what the drive has, but the extension doesn't yet get Finder's old copy to reuse.
- **`atdrive sync` on a Mac** works, but two names that differ only in case (`Notes.txt` and
  `notes.txt`) clash on Mac disks. The app doesn't have this problem.
- **Emptying the trash, and `--at` reads (an old version opened without restoring it), are only
  in the command line.** The Mac app shows the trash and restores from it, and restores versions.
- **Symlinks and aliases aren't stored.**
- **A device that was offline when encryption was turned on** may write a few unencrypted
  records before it notices. Encrypted devices ignore those (the server could have written
  them) until you run `atdrive encryption on` again, which offers to encrypt and keep them.
- **Removing a device doesn't sign it out of your account.** Revoke its session in your
  account's settings too. See [Encryption](#encryption) for what removal does and doesn't do.
- **A device's name is readable while it waits to be approved,** on an encrypted drive: the
  device approving it shows the name beside the pairing code. Once approved, the name is
  encrypted, and a device that's still waiting lists the approved ones by ID.

</details>
