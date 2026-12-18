# Agent instructions

Read [CONTRIBUTING.md](CONTRIBUTING.md), the relevant guide under
[docs/](docs/README.md), and more-specific instructions if any are added before
editing. Keep changes focused and preserve existing user changes.

## Repository map

- `Package.swift`: SwiftPM package, macOS 13+, Swift tools 5.9; no third-party
  package dependencies.
- `Sources/KillSwitch`: SwiftUI/AppKit GUI and basename-dispatched CLI.
- `Sources/BaselineCore`, `DevCleanupCore`, `DiskCleanupCore`, `InferenceCore`,
  `KeepAwakeCore`, `InstallCore`, `MaintenanceCore`, `ScreenTimeCore`, `SoftwareInventoryCore`,
  `StartupCore`, `SystemMetricsCore`: shared behavior and safety rules.
- `Sources/KillSwitchUpdateHelper`: supervised whole-app replacement.
- `Tests/*Checks`: executable regression checks, not an XCTest suite.
- `scripts/package-macos.sh` and `scripts/check-macos-package.sh`: local universal
  packaging and safe artifact/install verification.
- `.github/workflows`: core/package CI, CodeQL, and continuous releases.

See [development and architecture](docs/development.md) for implementation detail.

## Commands

Run on macOS with Swift and Xcode Command Line Tools or Xcode:

```bash
swift build -c release --product KillSwitch
swift run DevCleanupCoreChecks
swift run DiskCleanupCoreChecks
swift run InstallCoreChecks
swift run MaintenanceCoreChecks
swift run SystemMetricsChecks
swift run ScreenTimeCoreChecks
swift run SoftwareInventoryCoreChecks
swift run StartupCoreChecks
swift run BaselineCoreChecks
swift run InferenceCoreChecks
bash scripts/package-macos.sh
bash scripts/check-macos-package.sh
bash scripts/benchmark-footprint.sh --suite pull-request --reference origin/main
```

Use the smallest relevant checks for a change. No separate formatter/linter is
configured. Preview SDK problems and the compatible installed `SDKROOT`
workaround are covered in [troubleshooting](docs/troubleshooting.md#source-build-reports-a-missing-swiftuimacros-plugin).

## Safety and implementation

- Use typed Swift models and existing helpers. Keep reusable rules in the
  corresponding core target and test them with synthetic data.
- Never weaken Porto-managed Lima hostagent protection, ownership checks,
  protected-file rules, or installer symlink/directory safety.
- Never invoke `killswitchctl dev-cleanup cleanup --json` or launch the GUI as
  a smoke test. With saved auto-kill enabled, the running app's background
  cleanup can terminate qualifying processes without opening Dev cleanup, and
  opening it runs a pass immediately. Use core checks and the synthetic probe
  build's `--interface-checks`.
- Software inventory checks use mock command runners. Never run the Homebrew
  page's upgrade or uninstall actions, `brew upgrade`, or `softwareupdate
  --install` on a workstation as validation.
- Maintenance checks use synthetic homes, temporary Git repositories, and
  scripted `lsof`, `hdiutil`, `gh`, `ps`, and `osascript` runners. Never run
  Disk cleanup Maintenance actions (Move to Trash, scheduled cleanup, Empty
  Trash or automatic emptying, cache clearing, worktree removal) on a
  workstation as validation.
- `install.sh`, `update.sh`, and `uninstall.sh` change the user's installation
  and login agent. Do not run them on a normal workstation as validation.
- Prefer package verification: it mounts/ejects its own DMG, uses a disposable
  copied app, and exercises invalid headless arguments without live cleanup.
- Do not collect privileged system diagnostics or control a desktop UI without
  authorization. Never use real customer/person data as a fixture.
- Surface operation failures clearly; preserve resource cleanup and error
  reporting. Do not replace unavailable metrics with invented values.
- Measure CPU/RAM only with the isolated probe and `scripts/benchmark-footprint.sh`
  ([performance baselines](docs/performance.md)). Never raise a reviewed budget
  to accept a regression, and never disable features or reduce sampling to pass.
- Keep activity sampling shared across views, preserve process-lifetime
  identities, and test history/inspection with synthetic data. Startup checks
  must use mock runners, never live service, login-item, or crontab changes.
- Keep screenshots and useful documentation unless a change explicitly requires
  replacement. Move detailed README material into linked `docs/` guides.

Local packaging does not publish. Follow the
[release guide](docs/auto-update.md#release-automation); do not create tags,
publish releases, or change signing claims as part of a check.
