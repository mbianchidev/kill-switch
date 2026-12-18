# KillSwitch

[Documentation](docs/README.md) |
[Releases](https://github.com/mbianchidev/kill-switch/releases) |
[Issues](https://github.com/mbianchidev/kill-switch/issues)

<img width="1728" height="1117" alt="image" src="https://github.com/user-attachments/assets/44f3e089-c0f8-4b69-a405-0d00a37bde9a" />

KillSwitch is a native macOS resource manager and menu-bar utility for developers
managing long-running workloads, including AI-assisted development. Monitor
processes and 24-hour resource history, inspect connections and open files,
find project-grouped development listeners, check battery and thermal pressure,
manage startup entries, review disk cleanup candidates, and control sleep,
with optional headless developer-tool integration.

## Contents

[Quickstart](#quickstart) | [Why KillSwitch](#why-killswitch) |
[How it works](#how-it-works) | [Configuration](#get-started-and-configuration) |
[Features](#features) | [Documentation](#documentation) |
[AI policy](#ai-policy) | [Contributing](#contributing) |
[Security](#security) | [License](#license)

<a id="requirements"></a><a id="install"></a>
<a id="macos-app-recommended"></a><a id="first-run"></a>

## Quickstart

Requires **macOS 13+** on Apple Silicon or Intel. The universal release needs no
developer tools; Windows and Linux are not supported.

With [Homebrew](https://brew.sh) installed:

```bash
brew install --cask mbianchidev/tap/killswitch
```

This installs the app and `killswitchctl`. Open **KillSwitch** from `/Applications`.
See [Homebrew installation and updates](docs/installation.md#homebrew-cask).
Or install manually:

1. Download [KillSwitch.dmg](https://github.com/mbianchidev/kill-switch/releases/latest/download/KillSwitch.dmg).
2. Open it, drag **KillSwitch.app** to **Applications**, and eject the DMG.
3. Open **KillSwitch** from `/Applications`. The activity dashboard and menu-bar
   icon confirm it is running.

The app is **ad-hoc signed, not Developer ID signed or Apple-notarized**. For a
trusted download, try opening it, then use **System Settings > Privacy & Security >
Open Anyway** where offered. Do not bypass malware warnings or managed-device
policy. See [opening precautions and troubleshooting](docs/troubleshooting.md).

**Auto-kill starts enabled: while KillSwitch runs, background Dev cleanup
terminates qualifying dev servers older than 12 hours every 10 minutes, on any
page and with the window hidden.** Turn it off from the Dev cleanup preview
without running a pass. Use the separate, read-only **Dev servers** page for
discovery. Review cleanup's [settings and safety rules](docs/usage.md#dev-cleanup)
first.

Closing the window leaves KillSwitch running in the menu bar. Choose
**Quit KillSwitch** there to exit. For CLI/standalone installs, login startup,
permissions, migration, or removal, use the [installation guide](docs/installation.md).

## Why KillSwitch

- Inspect process resources, developer listeners, and system diagnostics in one
  native app instead of maintaining separate monitoring scripts.
- Review cleanup candidates and use Trash with confirmation rather than
  permanently deleting files.
- Share developer-cleanup settings between the GUI and optional JSON CLI.

Cleanup is process-age-based, not idle detection, and can terminate a busy dev
server. macOS permissions still restrict some metrics and file locations.

<a id="tech-stack"></a>

## How it works

SwiftUI/AppKit views use shared Swift core targets for sampling, cleanup,
preferences, and safety checks. The same executable selects headless mode when
invoked as `killswitchctl`. A bundled helper handles verified whole-app updates.
See [architecture and development](docs/development.md).

<a id="tabs"></a><a id="usage"></a><a id="resources"></a>
<a id="disk-cleanup"></a><a id="dev-cleanup"></a><a id="cpu-watchdog"></a>
<a id="screen-time"></a><a id="diagnostics"></a><a id="keep-awake"></a>
<a id="safety-and-limitations"></a><a id="menu-bar-tray"></a>

## Get started and configuration

- **Dashboard / Performance:** use the grouped sidebar to compare live data and
  24-hour history. **My processes** is the default.
- **Local models:** see tokens per second for running GGUF models (ds4, llama.cpp),
  live and per request, read from their own logs.
- **Investigate:** browse read-only dev listeners, connections, remote
  destinations, and open files; **Inspect** opens a lifetime-verified,
  per-process view.
- **System / Battery / Thermal:** view public macOS counters and system details
  without a helper or administrator access.
- **Applications / Security:** see which apps came from Homebrew or are local
  (not notarized), macOS protections, and security updates.
- **Homebrew:** upgrade or uninstall formulae and casks when Homebrew is
  installed; self-updating and running casks are always skipped.
- **Startup:** review apps, services, and cron jobs before disabling future
  launches. System-wide changes require administrator approval.
- **Disk cleanup > Maintenance:** move merged-PR build artifacts, idle archives,
  installed DMGs, and idle build output to the Trash, clear tool caches,
  unavailable Xcode simulators, and old Docker data, and review stale
  worktrees (merged, unused, or with a deleted remote branch), missing
  worktree records, and gone branches for removal. Presets add Claude Code,
  Codex, Cursor, and Conductor worktree folders. Always previewed and
  confirmed; optional automatic cleanup and automatic Empty Trash are off by
  default.
- **Folder alerts:** add folders and per-folder size limits; KillSwitch alerts
  in the app and through macOS notifications when a folder reaches its limit.
- **Dev cleanup:** understand the age-based safety rules; background cleanup
  runs without opening the tab. Its Settings card controls auto-kill, age,
  interval, detection, and exclusions.
- **Screen time / Keep awake:** enable optional reminders or sleep prevention.
- **Updates:** installation is opt-in; checks run at launch and hourly by default.

All settings, defaults, persistence, menu actions, and limitations are in
[Usage and configuration](docs/usage.md). Start optional CLI integration with
the read-only [status command](docs/cli.md#read-saved-status).

## Features

| Capability | Implemented behavior |
| --- | --- |
| Dashboard and resources | Global/per-process CPU, memory, traffic, and disk history for 24 hours, plus live energy and process actions |
| Local AI models | Generation and prompt tokens per second for local GGUF servers, with a chart and recent requests; read-only, no prompts sent |
| Process inspection | Dedicated Connections, Destinations, and Open files pages, plus per-process files/connections with search, sorting, and reported advisory locks |
| Developer listeners | Read-only TCP listeners grouped by project or working directory, Git branch context, copy/reveal/browser actions, and no automatic cleanup |
| System health | CPU/hardware details, firmware, CPU clusters and caches, kernel limits, storage, displays, and masked identifiers; battery health and 30-day PowerLog history; thermal pressure, temperature sensors, and fan speeds |
| Software and security | Homebrew upgrades/removals, installed apps marked Homebrew or local, scheduled security checks with evidence and remediation links, and security updates |
| Persistence and drift | Watches launch agents, daemons, helpers, and other persistence locations for changes with signing, notarization, quarantine, and location details; machine baselines with JSON/Markdown drift reports and a daily golden comparison |
| Startup | Reversible login app, service, and cron controls, with protected macOS entries kept read-only |
| Disk cleanup | Large files, temporary data, caches, and folders with confirmation and Trash; merged-PR artifact and Mac maintenance steps |
| Folder size alerts | Background size checks for chosen folders, with per-folder limits, in-app alerts, and macOS notifications |
| Developer tools | Configurable dev cleanup, protected-process rules, CPU alerts, and JSON port syncing |
| Screen time | Local active-time totals, continuous stretches, and optional break reminders |
| Keep awake | Timed or indefinite sessions with optional display sleep and launch activation |
| Diagnostics and updates | Native spindump/sysdiagnose, menu-bar access, and opt-in automatic updates |

<a id="standalone-binary-and-cli"></a><a id="headless-cli-and-porto-integration"></a>
<a id="uninstall"></a><a id="updates"></a><a id="updating"></a>
<a id="development"></a><a id="run-without-installing"></a>
<a id="build-and-run-without-installing"></a><a id="run-checks"></a>
<a id="build-the-standalone-installation-from-source"></a>
<a id="build-the-app-and-dmg-from-source"></a><a id="build-and-verify-the-app-and-dmg"></a>

## Documentation

The [documentation index](docs/README.md) separates user and developer guides.

| Guide | Coverage |
| --- | --- |
| [Installation](docs/installation.md) | Homebrew, app/standalone installs, first run, login startup, and uninstall |
| [Usage and configuration](docs/usage.md) | All tabs, settings, defaults, safety, and persistence |
| [CLI](docs/cli.md) | Setup, Porto integration, JSON examples, and exit codes |
| [Resources and diagnostics](docs/system-diagnostics.md) | Counters, sampling, permissions, and report collection |
| [Startup management](docs/startup.md) | Login apps, background items, services, cron jobs, authorization, and recovery |
| [Updates](docs/auto-update.md) | User controls, release delivery, verification, and rollback |
| [Development](docs/development.md) | Source builds, architecture, core checks, and local packaging |
| [Performance baselines](docs/performance.md) | KillSwitch's own CPU/RAM measurements, budgets, and regression checks |
| [Troubleshooting](docs/troubleshooting.md) | Opening the app, permissions, CLI, updates, and SDK issues |

## AI policy

You are responsible for everything you contribute, including AI-assisted code,
documentation, and assets. Review and test your contribution. Be able to explain
what the code does and why it is needed.

## Contributing

Bug reports, documentation, accessibility improvements, and focused pull requests
are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md),
[accessibility guidance](ACCESSIBILITY.md), and the
[Code of Conduct](CODE_OF_CONDUCT.md). Coding agents must read [AGENTS.md](AGENTS.md).

## Security

Use the enabled [private vulnerability reporting process](SECURITY.md), not public
issues. Security fixes target the latest stable release; the policy explains
best-effort response and coordinated disclosure.

## License

KillSwitch is available under the [MIT License](LICENSE).
