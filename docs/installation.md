# Installation

[Documentation index](README.md) | [Usage and configuration](usage.md) |
[Troubleshooting](troubleshooting.md)

## Requirements

- **macOS 13+ (Ventura or later)** on Apple Silicon or Intel. Release apps and
  binaries are universal; Windows and Linux are not supported.
- **No developer tools are needed for prebuilt releases.** Source builds need
  Git, Swift 5.9+, and Xcode Command Line Tools or Xcode; see
  [development setup](development.md#build-and-run-without-installing).
- **Administrator authorization** is needed for spindump and sysdiagnose, not
  ordinary monitoring. Installation needs a folder writable by your account.
- Disk scans may need **Full Disk Access** for protected folders. macOS can
  still restrict individual process metrics.

## Homebrew cask

With [Homebrew](https://brew.sh) installed, use the
[`synctune-io/tap`](https://github.com/synctune-io/homebrew-tap) cask:

```bash
brew install --cask synctune-io/tap/killswitch
```

Installed it from `mbianchidev/tap`? That tap is closing.
[Move to the new one](https://github.com/synctune-io/homebrew-tap/blob/main/docs/migrating-from-mbianchidev-tap.md),
and don't skip the `brew trust` step: without it, Homebrew stops updating the app.

The cask installs the universal prebuilt app as `/Applications/KillSwitch.app`
and links `killswitchctl` into Homebrew's `bin` directory. Keep Homebrew on
`PATH`; no manual CLI symlink or Swift build is needed. Installation does not
launch the app or create a login item. Open **KillSwitch** yourself, following
the [trusted-app opening guidance](#macos-app) below.

For another app location, pass `--appdir="$HOME/Applications"` when installing.
The CLI link follows that location. See
[installation location and login startup](#installation-location-and-login-startup)
for writable-folder and login-item requirements.

Homebrew refuses an existing app or conflicting CLI alias. Quit and move aside
an older manually installed app, and inspect an existing `killswitchctl` before
removing any obsolete symlink. If switching from a script installation, follow
the [standalone migration steps](#switching-from-a-script-installation) first.
Do not force an overwrite of an unrelated file.

Use the [Homebrew update commands](#updates) and
[Homebrew uninstaller](#uninstall) to keep the installation tracked.

## macOS app

1. Download [KillSwitch.dmg](https://github.com/mbianchidev/kill-switch/releases/latest/download/KillSwitch.dmg)
   from the [latest release](https://github.com/mbianchidev/kill-switch/releases/latest).
2. Open the DMG and drag **KillSwitch.app** onto the **Applications** shortcut.
3. Eject the DMG, then open **KillSwitch** from `/Applications`.

The app is ad-hoc signed, but **not Developer ID signed or notarized by Apple**.
For a trusted download blocked because its developer cannot be verified, first
attempt to open it, then use **System Settings > Privacy & Security > Open Anyway**
where macOS offers that per-app exception. Follow
[Apple's opening guidance](https://support.apple.com/en-us/102445) and the
[troubleshooting precautions](troubleshooting.md#opening-the-downloaded-app).
Do not bypass malware warnings or a managed-device policy.

The release includes
[KillSwitch.dmg.sha256](https://github.com/mbianchidev/kill-switch/releases/latest/download/KillSwitch.dmg.sha256)
for checking the download's SHA-256. A matching checksum checks integrity
against the release, not an Apple-verified publisher identity.

### Installation location and login startup

Automatic updates require both the app and its parent folder to be writable.
A normal user-owned copy in `/Applications` works; use `~/Applications` if your
account cannot update the system Applications folder. Do not update a copy
running from the read-only DMG. Adjust any documented app paths and the optional
CLI symlink if you install elsewhere.

App installs do not create a login item automatically. To run at login, add
**KillSwitch** in **System Settings > General > Login Items**
(**Login Items & Extensions** on newer macOS versions).

The DMG does not change your shell or install `killswitchctl` automatically.
See [CLI setup](cli.md#setup) for its optional symlink.

### Switching from a script installation

Quit the old copy and use its [standalone uninstaller](#uninstall) before
switching to the app. Otherwise the old LaunchAgent can start a second copy.
Saved preferences, the auto-update opt-in, and synced integration ports are
retained; [preference migration](auto-update.md#app-bundles) describes the shared
defaults domain.

## Standalone binary and CLI

From outside a source checkout, this downloads the latest release, starts the
GUI immediately, and enables startup at login. No `sudo` or developer tools are
needed. Review the script before running it:

```bash
curl -fsSL https://raw.githubusercontent.com/mbianchidev/kill-switch/main/install.sh | bash
```

The installer verifies the binary's SHA-256, installs `~/bin/KillSwitch`, links
`~/bin/killswitchctl` to that same binary, and loads
`~/Library/LaunchAgents/io.killswitch.agent.plist`. Re-running it upgrades an
existing install and refreshes the CLI symlink.

From a checkout with Swift available, it builds locally instead. Override with
`KILLSWITCH_INSTALL_MODE=source` or `KILLSWITCH_INSTALL_MODE=release`; see
[source installation](development.md#standalone-source-installation).
Ensure `~/bin` is on `PATH` before invoking `killswitchctl`.

Install, update, and uninstall refuse to replace or remove `~/bin/KillSwitch`
when it is a real directory. Existing binary files and symlinks can be replaced
or removed safely. The CLI path is app-owned only when it is a symlink; regular
files and directories at `~/bin/killswitchctl` are preserved.

## First run

The app opens on **Dashboard** with **My processes** selected. Live charts, a
process table, and a KillSwitch menu-bar icon confirm it is running. Choose
**All processes** to include system and other-user processes.

**Background Dev cleanup:** automatic termination is **enabled by default**
for qualifying dev servers older than **12 hours**. While KillSwitch runs, it
checks every **10 minutes** without opening any page, even with the window
hidden; the first pass runs 10 minutes after launch. To opt out before then,
select **Dev cleanup** in the sidebar: its safe preview runs no pass, and
**Turn off auto-kill** disables background cleanup. **Open Dev cleanup**, then
confirming the dialog, enters and runs cleanup immediately; canceling leaves the
preview open. Use the separate **Dev servers** page for read-only discovery. Age
means total process lifetime, not inactivity. Read the
[configuration and safety guidance](usage.md#dev-cleanup) before using it.

Closing the window hides it and removes the Dock icon; it does **not** quit.
Use **Show KillSwitch** in the menu bar to reopen it or **Quit KillSwitch** to
exit. See [menu-bar behavior](usage.md#menu-bar-tray) for background activity.

## Updates

**Homebrew installation:** leave **Update automatically** off and prefer
Homebrew for version management:

```bash
brew update
brew upgrade --cask --greedy synctune-io/tap/killswitch
```

The cask declares a built-in updater, so `--greedy` includes it in Homebrew
upgrades. In-app updates remain available, but do not update Homebrew's
installed-version record.

**Manual app and standalone installations:**
The app checks at launch and on a saved interval; automatic installation is
opt-in. Use **Updates > Download & install**, enable **Update automatically**, or
replace the app manually with a trusted release. See
[update controls and recovery](auto-update.md#using-updates) for both install
types and their requirements.

## Uninstall

**Homebrew installation:** choose **Quit KillSwitch** in the menu bar, remove
any login item you added in System Settings, then run:

```bash
brew uninstall --cask synctune-io/tap/killswitch
```

Homebrew removes its app and `killswitchctl` link. Preferences are retained.

**Manual app installation:** choose **Quit KillSwitch** in the menu bar, remove its
login item in System Settings if you added one, then move
`/Applications/KillSwitch.app` to Trash. **Updates > Show in Finder** reveals
the installed app. Remove `~/bin/killswitchctl` too if you created that symlink.
Preferences are retained.

**Standalone installation:** use **Updates > Uninstall KillSwitch** to remove
the binary, CLI symlink, and LaunchAgent, then quit. Or run:

```bash
curl -fsSL https://raw.githubusercontent.com/mbianchidev/kill-switch/main/uninstall.sh | bash
# or, from a checkout:
./uninstall.sh
```

The uninstaller preserves preferences. Diagnostic reports and logs are separate
files; review them before deciding whether to remove them. Do not delete a whole
Library folder or unrelated preferences as part of uninstalling KillSwitch.
