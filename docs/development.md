# Development and implementation

[Documentation index](README.md) | [Contributing](../CONTRIBUTING.md) |
[Agent instructions](../AGENTS.md)

This is the source-setup and implementation reference. User-facing settings and
safety rules live in [Usage and configuration](usage.md); release internals live
in [Auto-update](auto-update.md).

## Build and run without installing

Use macOS 13+, Git, Swift 5.9+, and Xcode Command Line Tools or Xcode. There are
no third-party Swift package dependencies or service credentials to configure.

```bash
git clone https://github.com/mbianchidev/kill-switch.git
cd kill-switch
swift build -c release --product KillSwitch
.build/release/KillSwitch
```

The last command launches the GUI without creating a login item. Like an
installed app, it runs background Dev cleanup while saved auto-kill is enabled
(the default). Expect the
activity dashboard and menu-bar icon. Local builds report `dev`, so the updater
considers any published release newer. Do not enable automatic updates if you
want to keep running your local development build.

Headless calls require a `killswitchctl` symlink; arguments passed directly to
a binary named `KillSwitch` do not select CLI mode. See [CLI setup](cli.md#setup).
Do not launch the GUI, open Dev cleanup, or invoke `cleanup` as a build smoke
test: with saved auto-kill enabled, the running app's background cleanup can
terminate real processes without opening the page. Validate with the core checks
and the synthetic probe build's `--interface-checks` instead.

## Tech stack

- **Swift 5.9+ and Swift Package Manager:** the package targets macOS 13+.
- **SwiftUI and Swift Charts:** native application views and live resource graphs.
- **AppKit:** `NSWorkspace` supplies application icons; `NSStatusItem` implements
  the menu-bar status item and menu.
- **CoreGraphics and workspace notifications:** idle-input timing, plus
  `NSWorkspace` sleep, display, and session notifications, drive screen-time
  tracking without recording app, website, or input histories.
- **Native process and resource APIs:** `libproc`, Mach CPU/VM statistics, and
  IOKit provide low-overhead CPU, memory, disk, and power data; the interface MIB
  sysctl supplies network totals. `top`, `nettop`, and `pmset` run only for
  metrics that require them. See
  [resource data sources and restrictions](system-diagnostics.md#resources).
- **User Notifications:** the app bundle posts watchdog, folder, Dev cleanup,
  and break notifications with the KillSwitch icon, asking for permission at
  first launch. A standalone binary, which has no bundle identifier, falls back
  to `osascript`. If notifications are turned off for KillSwitch in System
  Settings, alerts stay in the app and are not rerouted.
- **`osascript`:** standalone-binary notifications and administrator-authorized diagnostics.
- **Software inventory commands:** the user's own `brew` for Homebrew, `spctl`
  for Gatekeeper assessments, `softwareupdate --list`, and the unprivileged
  `fdesetup`, `socketfilterfw`, `spctl --status`, and `csrutil status` reads.
  `system_profiler`, IOKit, and `SystemConfiguration` supply system details.
- **SQLite:** macOS's built-in `sqlite3` library stores private, bounded activity
  history through the `CSQLite` system-library target, without a package download.
- **Process inspection and startup:** NUL-delimited `lsof` data, launchd
  overrides, System Events legacy login items, macOS background-item inventory,
  and confirmed crontab edits. System-wide changes require authorization.
- **`URLSession` with async/await and the GitHub Releases API:** release checks
  and in-app update downloads.
- **Built-in macOS packaging tools:** native `.app` and DMG creation, without
  third-party packaging dependencies. The universal app includes the universal
  `KillSwitchUpdateHelper` for whole-app replacement and relaunch.
- **Startup integration:** macOS Login Items for app installations; a LaunchAgent
  for standalone installations.
- **GitHub Actions and CodeQL:** continuous releases from pushes to `main`, plus
  advanced CodeQL setup with a manual Swift build. See
  [release automation](auto-update.md#release-automation) and
  [CI and security scanning](ci-security.md).

## Process identifiers in the UI

SwiftUI formats integers interpolated into a localized `Text` literal with the
locale's grouping separator, so `Text("PID \(pid)")` can show `65.134`. Render
PIDs with `pidString(_:)` or `Text(verbatim:)`, never by interpolating the
integer into a localized string. Apply `.copyProcessName(_:)` and `.copyPID(_:)`
from `PageComponents.swift` wherever a process name or PID is shown, and
`.copyOnClick(_:label:)` for other identifying values such as names, paths,
commands, endpoints, and versions; an empty value adds no copy action and can
keep placeholder help through `emptyHelp`. Clicking copies the value through a
simultaneous gesture, so selection and row actions keep working, and no extra
control is added. Copy the full value, not an abbreviated display.

Every table gets search, the Filter builder, sorting by header and picker, and
resizable columns. Give `TableColumn`s a `min`/`ideal` width rather than a fixed
width, except checkbox or icon columns. Pages that scroll as a whole embed
tables with `EmbeddedDataTable` from `TableControls.swift`, which shows up to
twelve rows before scrolling itself. Its search and sort live in a keyed
`TableStateStore` that the page retains with `@State` above its visibility
boundary (Security, System, and Disk cleanup's Maintenance view), so filters
survive navigation while only the tables observe changes. The
custom CPU, Memory, Disk, Network, and Energy process table keeps its widths in
`ResourceColumnWidths`, resized by header drag handles.

## Shared core targets

| Target | Responsibility |
| --- | --- |
| [`TableQueryCore`](../Sources/TableQueryCore) | Typed text/numeric/date/boolean filters, unit parsing, quoted search, and bidirectional comparators shared by all data tables |
| [`DevCleanupCore`](../Sources/DevCleanupCore) | Preferences, integration-port merging, CLI parsing, cleanup classification, and shared termination protection |
| [`DiskCleanupCore`](../Sources/DiskCleanupCore) | Parallel file scanning, cleanup candidates, protected-path checks, Trash operations, and folder size measurement, alert thresholds, and watched-folder persistence |
| [`KeepAwakeCore`](../Sources/KeepAwakeCore) | IOKit power assertions, timed sessions, and resource cleanup |
| [`InstallCore`](../Sources/InstallCore) | Binary/symlink path safety, native command execution, whole-app validation, staging, startup confirmation, and rollback |
| [`MaintenanceCore`](../Sources/MaintenanceCore) | Merged-PR artifact planning, verification, Trash moves and audit log; agent session/worktree discovery and agent root presets; stale worktree, missing worktree, and gone branch planning; mac maintenance steps (archives, installed DMGs, idle build output, tool caches, simulators, Docker, Trash), settings, CLI parsing, and 24-hour summaries |
| [`ScreenTimeCore`](../Sources/ScreenTimeCore) | Active-time tracking, idle breaks, daily rollover, and reminder boundaries |
| [`SoftwareInventoryCore`](../Sources/SoftwareInventoryCore) | Homebrew inventory parsing and upgrade/uninstall plans, application scanning and Gatekeeper classification, macOS update parsing, and security checks (statuses, evidence, remediation links, change detection, launchd/TCC/system-extension parsing) behind a mockable command runner |
| [`SystemMetricsCore`](../Sources/SystemMetricsCore) | Resource/system-health parsing, continuous sampling policy, PID-safe history/rates and inspection, network destination grouping and interface addresses, system details with CPU clusters and kernel limits, HID/SMC sensor and fan decoding, PowerLog battery-history analysis, bounded project discovery, and private SQLite storage |
| [`StartupCore`](../Sources/StartupCore) | Startup inventory, protected-service policy, command planning, reversible cron/login changes, backups, and the persistence watch inventory, diff, signature/quarantine/location enrichment, and private store |
| [`BaselineCore`](../Sources/BaselineCore) | Machine baseline model, drift comparison, JSON import/export validation, Markdown reports, daily golden scheduling, and the private baseline library |
| [`InferenceCore`](../Sources/InferenceCore) | Local model process discovery, ds4 and llama.cpp log parsing, log tailing, llama.cpp metrics, and bounded request and speed history |

[`KillSwitch`](../Sources/KillSwitch) contains the GUI and basename-dispatched
headless CLI. [`KillSwitchUpdateHelper`](../Sources/KillSwitchUpdateHelper)
performs supervised app replacement. Test executables live in [`Tests`](../Tests).

Disk cleanup scans use a shared work stack of directories. Every listed
subfolder becomes work for any idle worker thread, up to the active CPU count
(at most 16), so deep or wide trees fan out instead of being read one directory
at a time. Workers keep private size totals, counters, and largest-file heaps
that are merged after the walk, so results match a single-worker scan. Progress
counts are serialized and monotonic. An entry whose metadata cannot be read
marks its top-level folder as incomplete and therefore protected. A failed root
listing marks every listed folder incomplete. Each queued folder keeps the
device and inode seen when it was discovered. Before listing, it is opened
without following a final symbolic link and the descriptor identity is
compared. Foundation then lists it by path, so the path is re-checked after
listing and after its entries are visited. A folder that changed or was swapped
for a link is reported as incomplete instead of measuring another tree. A swap
reverted between two checks can still escape detection.

The GUI delegates shared classification, persistence, and safety decisions to
the core targets. CLI dispatch happens in `Sources/KillSwitch/main.swift` before
SwiftUI starts; GUI and CLI cleanup use the same core configuration and service.
The updater delegates unprivileged bundle replacement and startup supervision
to `InstallCore` and the bundled helper.

When extending behavior, add reusable rules to the corresponding core target
and mock-based checks rather than duplicating them in a view or CLI handler.
Preserve ownership checks, Porto hostagent protection, and installer path safety.

<a id="ui-and-menu-bar"></a>
<a id="developer-cleanup-defaults"></a>

User behavior moved to the [menu-bar guide](usage.md#menu-bar-tray) and
[developer-cleanup defaults](usage.md#developer-cleanup-defaults), which are the
authoritative references for UI actions, runtime/protection lists, and saved
configuration. The [CLI guide](cli.md) covers integration-owned port syncing.

## Watchdog model

The native watchdog mirrors the consecutive-check approach of the
`cpu-watchdog.sh` / `cpu-hog-monitor.sh` scripts referenced in its
[source comments](../Sources/KillSwitch/CPUWatchdog.swift). Those shell scripts
are not distributed or required by this repository.

The first check runs when monitoring starts; subsequent checks follow the
selected interval. The default three observations at five-minute intervals are
sampled evidence, not a measurement of exactly 15 minutes of continuous load.
After an alert, the process counter resets and can alert again after the same
number of further consecutive sightings. See the
[watchdog guide](usage.md#cpu-watchdog) for controls, recent alerts,
kill buttons, and the bounded log.

## Folder size alert model

[`FolderSizeWatch.swift`](../Sources/DiskCleanupCore/FolderSizeWatch.swift)
holds the reusable rules: threshold parsing, the alert policy, watched-folder
list changes, `du`-style measurement, and JSON persistence. Measurement reuses
the parallel directory walk with at most four workers, includes hidden files and
package contents, skips symbolic links, and counts hard-linked files once by
device and inode. Unreadable entries make a measurement incomplete; its size
is a lower bound that may alert but cannot re-arm. An unreadable root is an
error rather than zero bytes. Unreadable saved data is copied to
`foldersize.watches.unreadable` before the list is reset and the error is shown.

`FolderSizeMonitor.shared` starts with the app delegate, measures one folder at
a time on a utility queue, and uses per-folder cancellation tokens. Removing or
pausing a folder, or changing its limit, cancels its pending measurement, and
results for removed, paused, or replaced work are ignored. Root permission
failures are tracked separately from denied entries so the Full Disk Access
action stays visible. Folder paths keep the unified log's default private
redaction. Probe builds back the shared monitor with an empty, isolated
defaults suite. Notifications use the same shared
path as the watchdog. The in-app banner is a leaf view above the native page
host; it observes the monitor without making `ContentView` observe updates.
Opening the visible Folder alerts page acknowledges banner alerts.

## Local model speed model

`InferenceCollector` belongs to one serial queue. Every ten seconds it asks
`InferenceProcessFinder` for this account's inference processes; argument
vectors are read once per process lifetime and name, because a launcher such as
`nohup` becomes the server without changing its PID or start time. `libproc`
supplies the model file, listening address, and the log, which is standard
error, then standard output, then another file open for writing named `.log`.

`InferenceLogTail` opens the log only while reading, checks its device and
inode, reads at most the last 1 MB at first, and keeps incomplete lines for the
next read. `InferenceLogParser` recognizes only speed lines from ds4 and
llama.cpp; other lines are dropped. Speeds are the server's own figures, never
estimated. ds4 logs no request ID, so requests are told apart by prompt length.
Undated llama.cpp lines from before monitoring keep an unknown time. A
`llama-server` without a log file but with `--metrics` is read over loopback;
its counters grow only when a request finishes.

`InferenceMonitor.shared` samples every two seconds only while the Local models
page and window are visible, so it adds no background work. Probe builds publish
fictional servers.

## Software inventory model

`SoftwareInventoryCore` keeps every external command behind
`SoftwareCommandRunning`; checks use a recording mock and synthetic JSON, plist,
and command output. Homebrew is located only at its standard Apple silicon and
Intel paths. `HomebrewCommandPlanner` builds explicit `brew upgrade --formula`
and `--cask` commands from the parsed inventory, so self-updating, unversioned,
and pinned packages are never named, and validates names before they become
arguments. Uninstall plans never add `--force`, `--zap`, or
`--ignore-dependencies`. Commands set `HOMEBREW_NO_AUTO_UPDATE` and a fixed
`PATH`; `HomebrewService.perform` stops at the first failure and returns the
transcript so far. Casks are upgraded one per command. `RunningCaskDetector`
matches each cask's app bundles and uninstall `quit` bundle IDs against running
applications; a running cask is never named, and if running applications cannot
be listed every cask is skipped. The monitor rechecks before each cask command.

`HomebrewMonitor.shared` serializes Homebrew work and is shared by the Homebrew,
Applications, and Security pages. `ApplicationsMonitor` assesses apps in batches
of eight on every scan; editing files inside a bundle does not change its
folder's modification date, so results are not cached. Gatekeeper output is
classified from `spctl`'s standard error, using only the last verdict line and
the lines after it, because the echoed bundle path can contain newlines;
acceptance also requires a zero exit status; anything not notarized, from the Mac
App Store, or from Apple is local, and unrecognized output is unverified rather
than local. Security posture parsers return Unknown for unrecognized output.
`softwareupdate` output is parsed into items and readable warnings; same-major
macOS, Safari, and security-response items are marked security-relevant.

Destinations reuse `ProcessInspectionMonitor` in connections mode and group
records with `NetworkDestinationGrouping`. Remote addresses keep IPv6 zones as part of their identity;
zones are dropped only for scope classification and interface display.
`ReverseDNSCache` resolves at most four addresses at a time and caches names and
definitive missing names (`EAI_NONAME`) for the app's lifetime; other resolver
errors are retried after a minute. When the cache is full it keeps the
addresses currently requested, and a lookup that finishes after its address was
evicted is discarded. System details load once per System page visit through
`SystemDetailsMonitor`. All of these pages load on demand, only while visible,
and skip live reads when live operations are disabled, as in the probe.

## Maintenance model

[`MaintenanceCore`](../Sources/MaintenanceCore) formalizes the disk steps of
the mac maintenance routine and the merged-PR artifact cleanup. Every external
command (`git`, `gh`, `lsof`, `hdiutil`, `ps`, `osascript`, tool cache commands)
goes through `SoftwareCommandRunning` with argument lists, never a shell.
Repository, session, and PR text is data only.

`MergedArtifactPlanner` fails closed:

- An `lsof` or `hdiutil info` failure produces no plan. A GitHub failure stops
  further verification and marks the plan incomplete; it never reuses older
  PR state or switches accounts.
- Sessions come from `workspace.yaml` under the artifact roots. KillSwitch has
  no access to the Copilot app's status API, so a session is active if its
  `inuse.<pid>.lock` PID is alive, any of its history files changed in the last
  15 minutes, or its activity cannot be read. Active sessions, their
  workspaces, worktrees with Git activity in the last hour, prewarm worktrees,
  and any worktree with an open file or process working directory are protected.
- PRs are read with `gh api -X GET repos/OWNER/REPO/pulls` for the branch. An
  open PR wins; closed-unmerged is ineligible. Worktrees must be clean, with
  `HEAD` equal to the merged PR's head SHA. Archived session artifacts must
  predate `merged_at` plus one hour.
- Eligible items: `.dmg`/`.pkg` installers, `.zip`/`.tar.gz` archives whose top
  level is an `.app`, staged apps in packaging folders, and wholly ignored
  `node_modules`, `dist`, `dist-electron`, `coverage`, `test-results`, Rust
  `target` (next to `Cargo.toml`) and CMake `build` (with `CMakeCache.txt`).
  Links, other owners' items, nested `.git`, tracked files, unreadable entries,
  local configuration or secrets, and anything under `.git` are rejected, as is
  anything `MaintenancePath.protectedReason` refuses: outside the home folder,
  the home folder itself, `~/Library`, the Trash, or `~/Downloads`.
- Attached images are ejected only with a normal `hdiutil detach` when they are
  read-only, user-owned, unused, and their backing file (resolved through the
  `diskimages-helper` PID when `hdiutil` reports a stale path) is eligible.
- Apply rechecks activity, tracking, identity and modification time per item,
  moves it with `FileManager.trashItem`, and verifies the owning checkout and
  session history afterwards. Whole worktrees and sessions are only listed;
  worktree removal is a separate confirmed `git worktree remove` without
  `--force`.

`MaintenanceAuditLog` appends one JSON line per run to
`~/.copilot/logs/merged-artifact-cleanup.jsonl`, rotating at 5 MB with two older
copies; it records paths, sizes, and reasons, never file contents, credentials,
or full process arguments. `MaintenanceHistoryStore` keeps only counts and
sizes for 24 hours.

The mac maintenance steps reuse the same protections: `ArchiveSweeper` (idle,
untracked, unopened archives in agent worktrees), `InstalledDiskImageFinder`
(top-level DMGs in `~/Downloads` and `~/Desktop`, attached `-readonly
-nobrowse` and always detached, compared with installed app versions),
`IdleBuildOutputFinder`, `ToolCacheManager` (each tool's own clean command,
skipped while that tool runs), and `TrashBin` (Finder through `osascript`).
Repository pulls from the routine are intentionally not included. Every scan
revalidates its roots with `MaintenanceSettings.validRoots`, and
`MaintenanceStepEnvironment.trash` applies the same protected-path boundary
(allowing only installed DMGs in `~/Downloads`) immediately before each move.

`StaleWorktreePlanner` reads `git worktree list --porcelain -z` for the main
checkout of every repository found under the agent roots and directly inside
the repository roots. Candidates must be clean linked worktrees, not locked,
not in use (`WorkspaceActivity`, shared with the merged-artifact planner), and
match an enabled `StaleWorktreeRules` rule; without a verified merged PR at
HEAD, `git rev-list --count HEAD --not --remotes` must be zero. Idle time is
the newest of the checkout's Git activity, its folder, and its top-level
entries. Every action re-runs the same judgement first: removal uses
`git worktree remove` (never `--force`), branch deletion `git branch -d`, with
`git update-ref -d refs/heads/<branch> <verified head>` only for a verified
merged PR, and pruning `git worktree prune` only when every prunable entry
of the repository was approved and its folder is still missing.

`MaintenanceMonitor.shared` owns settings, the optional schedule (off by
default; it runs merged-artifact cleanup only), and serialized work. Turning the
schedule off or stopping the monitor revokes a token that `apply` checks before
each move, so an unattended run stops; confirmed manual runs do not use it.
Changing roots discards plans and scans, including ones still running. Empty
Trash records an unreadable volume capacity as unavailable, never as zero.
Automatic Empty Trash stores the start of its interval in
`MaintenanceSettings.trashScheduleAnchor`; a 15-minute check runs it once
`isTrashEmptyDue` is true, resetting the anchor before the attempt so failures
wait a full interval. The automatic run skips an empty Trash and checks a
revocable token immediately before asking Finder, so turning it off or quitting
stops a pending run. Probe builds never start the monitor. Probe
builds back it with an isolated defaults suite and fixture data.

## Run checks

The regression targets are executable checks, not an XCTest suite. Run the same
core checks as [CI](../.github/workflows/ci.yml):

```bash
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
```

Use the smallest relevant target while iterating. Tests use synthetic processes,
temporary files, and mock dependencies. Install checks use signed mock bundles
for identity/version/signature rejection, path safety, quarantine handling,
permissions, replacement/rollback, and startup-loop prevention.
System-metric checks also open synthetic files, hold/probe a POSIX lock, and
create a loopback listener to verify real `lsof` output. Lock fields are compared
with the installed collector's complete output because macOS can omit them.
Startup checks use mock command runners, temporary files, and a private fake
crontab executable to exercise staging, hashes, installation, and cleanup.
Isolated launch-directory fixtures cover updater placeholders, configuration
plists, read-only links, duplicate labels per domain, and source revalidation.
They never change live startup entries, request administrator access, or control
a desktop application. Persistence-watch checks build temporary launch folders,
use a synthetic code-signature inspector and quarantine reader, and verify that
touched timestamps and unreadable folders do not produce false changes.
Baseline checks compare synthetic baselines, round-trip JSON, reject malformed
imports, render Markdown, and use a temporary library folder.
Security checks feed synthetic `launchctl`, `profiles`, `csrutil`, and
`systemextensionsctl` output and synthetic preference files through the mock
runner. System-metric checks decode synthetic SMC values, analyze synthetic
battery samples, and query a synthetic PowerLog SQLite database; they do not
open the SMC or read the real PowerLog.
Maintenance checks build a synthetic home and temporary Git repositories and
script `lsof`, `hdiutil`, `gh`, `ps`, and `osascript`; they never touch real
sessions, worktrees, disk images, caches, or the Trash.

For table-query changes, `swift run SystemMetricsChecks --table-query-checks`
runs only the shared query, measurement-availability, and activity-field checks.
The full command also covers inspection filtering and ownership scope. Startup, disk-cleanup, and
dev-cleanup checks verify their own field definitions without running live
operations. Numeric sort keys are projected once per row; views reuse each
filtered snapshot rather than sorting again for every cell.
The energy cache keys both power and verified sleep-assertion states by process
lifetime. An empty successful assertion inventory records No only for the
identities observed in that read; missing or failed reads remain unknown.
Mode changes clear current readings without clearing unresolved collector errors;
every sampling tick republishes those errors until the relevant reader succeeds.

For memory regressions, run `swift run SystemMetricsChecks --memory-stress`.
This adds two simulated hours of 5,000 synthetic processes, checks that all
processes remain in the bounded live history and minute averages, and enforces a
256 MiB peak-resident-memory budget for the checks process, not the full GUI.

`ResourceMonitor.shared` owns the app-lifetime sampler; dashboard and resource
views observe the same snapshots and history selection. The page container keeps
model lifetimes stable without observing their updates; only the relevant leaf
views subscribe, so a resource tick does not rebuild navigation. A native
`NSTabViewController` without a tab strip lazily creates visited
`NSHostingController` pages and retains their SwiftUI filter/sort state.
Inactive monitoring and inspection pages keep their small state owners but
remove the expensive chart/table subtree and collapse the unshown native view.
Reopening reconstructs that subtree with the same filters, sorting, and
history-process search rather than retaining every visited page's backing
surfaces. Synthetic interface checks verify appearance/disappearance and state
restoration through this suspension.
Metric requests carry page-specific leases, so an outgoing page cannot clear a
newer selection. Actual window visibility gates heavier collection while
continuous CPU, memory, disk, and traffic sampling remains unchanged.
Sampling callbacks consume SwiftUI's new visibility/permission selection,
not captured environment values from the preceding render. Inspection mounts
also have distinct lease owners: repeated appearances reuse their active
session, and an outgoing mount cannot stop a newer owner's collection.
Synthetic native-host checks cover inspection handoffs and hide/show recovery,
plus health visibility, operation permissions, and continued automatic polling.
Native window visibility includes occlusion: minimizing or fully covering the
window pauses optional health/inspection work, just like hiding. Confirmed Dev
cleanup follows its selected-page execution lease instead of window visibility.
Separately, the app-lifetime `DevCleanupScheduler` runs background Dev cleanup
regardless of page or visibility: `AppDelegate` starts it at launch and stops it
at quit (never in probe builds, where it requires an injected service). A
one-minute check runs a pass on its own serial queue once the saved interval has
elapsed and saved auto-kill is enabled. `DevCleanupService.cleanup` takes a
`shouldTerminate` gate that the scheduler binds to its session and the current
saved auto-kill, rechecked before every termination. The live terminator
(`ProcessTerminationPolicy.terminate`) receives the same gate and rechecks it
after its blocking command-line read, immediately before each signal, so
stopping or disabling halts a pass mid-way. Kills are logged and announced with a native notification;
`BackgroundCleanupStatus` is the only view observing it. The preview's
**Turn off auto-kill** always saves the safer setting and, for the current visit
only, opens read-only cleanup without a pass.
Metric leases and window visibility are updated synchronously in one locked
selection, rather than waiting behind already-queued samples. The native reader
rechecks that selection before starting Energy or memory-pressure phases;
continuous history sampling is not paused by hiding or minimizing.
Energy rechecks that admission between its blocking power read, sleep-assertion
read, and battery read. Revocation clears optional measurements and resets its
refresh deadline without interrupting the continuous base sample.
Memory pressure checks its live admission immediately before the optional
subprocess, after base VM/swap collection. Unreadable pressure is reported as a
warning rather than silently becoming a zero measurement.
Application visibility also gates queued health and inspection work at the
window delegate, before SwiftUI updates its view leases. Health retains its
automatic deadline across hide/show; inspection and project discovery recheck
visibility between stages. Already-started system calls can finish, but a hidden
window cannot admit subsequent inspection metadata lookups.
Listener project metadata uses a thirty-second monotonic cache deadline;
wall-clock adjustments affect displayed update dates, not cache expiration.
The app uses one macOS `Window` scene rather than permitting independent windows
with conflicting visibility or resource selections. Dashboard scrubber-reset
observers live outside the suspended chart subtree, so changes on another page
cannot restore a stale inspected time.
Scrubbed dates also carry the monitor's history-selection token. Each process
or range change rotates that token, so even coalesced changes that return to
the original values invalidate an old scrubber when the page returns. This
does not add observers or work to ordinary sampling ticks.
`DevCleanupTab` also keeps its state owner mounted through the safe preview and
confirmation, retaining filters and prior cleanup results without starting its
active content. Session leases reject canceled queued passes and old timer
callbacks. Cleanup rereads saved settings at queue admission; outcomes from
already-started authorized passes remain retained after hiding. Interface
checks use an injected synthetic cleanup service, never the live terminator.
Page-session authorization is separate from the editable auto-kill setting and is
revoked on stop. Resetting preferences cannot grant it. The view requires
explicit confirmation for resetting defaults or re-enabling auto-kill; queue
admission rechecks authorization as well as current saved settings.
Permission revisions fence delayed revocation: an older disabled pass cannot
revoke a newer explicit confirmation. Passive window resumption does not renew
that permission revision.
`ContentView` owns the retained cleanup monitor without observing its updates.
Confirmation starts its execution immediately, without depending on visible
content tasks. Navigation revokes its lease synchronously; hiding preserves a
confirmed selected-page session while removing the heavy UI subtree.
The port-polling lease is separate: hiding cancels its timer and queued scans,
but preserves the cleanup timer and its deadline. Showing refreshes ports and
resumes the existing session instead of restarting cleanup. Leaving the page
restores the safe preview on return. Read-only hidden sessions stop their timers.
Foreground scans also carry a generation checked at admission and in both
success/error callbacks, so a coalesced hide/show cannot revive pre-hide work
or let its completion overwrite a new scan's rows or busy state.
Read-only cleanup keys its startup task by the visit token, so a coalesced
hide/show or away/back still starts a fresh session without losing outer filters.
Transient copy feedback and authorization requests carry a cleanup-visit token.
Navigation and hiding rotate that token directly, so coalesced conditional-view
updates cannot revive old feedback or dialogs. Confirmation callbacks also
check the current token and individual request identity before changing settings.
Presentation dismissal alone retains the payload for the native button action;
Cancel and completed actions consume it, preventing replay or approval of a
newer dialog.
The process-inspection sheet observes resource updates only in its live header;
six-second samples do not rebuild or re-sort its files/connections tables.
The native
history-process menu creates its choices on opening and releases them after
closing instead of maintaining a SwiftUI view for every recorded process.
Its shortcut delegate bypasses populating choices during closed-menu key checks.
`ActivityProcessCatalog` reconciles samples with explicit per-PID lifetime
evidence before live coalescing or minute aggregation, so neither can hide a
short-lived process while its measurements await storage. Missing measurements
or descriptors do not prove an exit. A matching lifetime, verified absence,
defunct state, or replacement identity resolves a restored record; unavailable
reads preserve unresolved lifetimes for later retries. Confirmed exits keep
their original deadline, dating verified downtime exits from the last saved
sighting. Exited descriptors expire after six hours or when their last sighting
is more than 24 hours old, and delayed writes exclude expired processes. SQLite
persists exit deadlines alongside descriptors; process metadata and measurements
are pruned together in a transaction. Defunct states are excluded by both PS
parsing and the native lifetime reader; sleeping and stopped processes remain
live. Whole-Mac and running-process history still use the 24-hour window.
Pruning-only ticks persist pending termination records without rewriting the
live inventory. Successful pruning acknowledges only those saved records;
dirty live metadata stays pending for the next minute save, and failed pruning
preserves pending changes for retry. Minute saves persist all pending process
metadata, including lifetimes absent from the completed measurement bucket.
Queued minute saves reuse one snapshot of the latest pending metadata throughout
the drain and acknowledge it only after every queued save succeeds. A later
failure leaves that metadata pending for retry, preventing older bucket
descriptors from overwriting the current process name or user during recovery.
Sample-derived metadata updates skip already-terminated rows, so delayed
buckets cannot overwrite finalized names, owners, or last-sighting times after
pruning acknowledges an exit. Historical measurements are still saved;
authoritative lifecycle records remain responsible for metadata changes.
`OpenFilesTab` subscribes only to shared process-scope changes; resource ticks
do not rerun its file filtering and sorting.
Sampling and inspection queues drain autoreleased objects after each work item.
Six-second samples remain in memory for five minutes, bounded to 51 snapshots
by `ActivityLiveHistory`; extra refreshes replace their current six-second slot.
`ActivityAccumulator` still receives every measurement and writes minute
averages on rollover and normal termination. Store operations stay on the
sampling queue. `ActivityProcessIdentity` includes boot identity and process
start time to avoid merging reused PIDs. Failed/restricted measurements remain
optional and do not become zeroes. See
[history storage](system-diagnostics.md#history-and-storage) and
[startup management](startup.md) for user-facing behavior and persistence.

There is no separate formatter or linter configuration. Match the existing
Swift style and keep failure messages actionable. Add regression checks in the
existing executable target for the subsystem you change.

`SystemHealthMonitor` is shared by Dashboard and the three health pages.
Battery and Thermal do not observe six-second resource updates; only the
System page's CPU/runtime leaf card subscribes to those values. The rest of
the health interface follows the shared health snapshot instead.
Visible clients share one monotonic automatic-refresh deadline, at least thirty
seconds after each completed read. Page changes and hiding/reopening preserve
that deadline rather than causing extra IOKit reads. Only visible clients keep
a one-shot timer; an in-flight machine-wide read finishes into the shared cache
even if its original page disappears. A queued request checks its visible lease
before reading; cancellation does not consume a polling interval.
Explicit Refresh reads on demand and
restarts the automatic cooldown. Synthetic interface checks cover exact timing
boundaries, overlapping clients, hidden intervals, and in-flight handoffs.
No health history is accumulated.
Hardware information is loaded off the main thread and retained once available.
Inspection uses one serial work queue per visible panel and synchronized
activation leases to reject queued work before collection or between expensive
stages. It verifies process lifetimes around collection, rejects stale results,
and releases row snapshots immediately on hiding; project caches drain on the
collector queue. The per-process sheet selects only its
verified PID and shares one files/connections read. Developer listeners cache
native working-directory/Git context by lifetime for at most thirty seconds,
walk at most twelve ancestors, and read at most 4 KiB per metadata file without
following a metadata-file symlink or running git. In listeners mode, one bounded
`ps` read fetches command lines between the lifetime snapshot and verification;
only verified commands reach `DevServerClassifier`, the DevCleanupCore rule
shared with Dev cleanup scans, so both pages detect the same dev servers. For
Python server scripts only, the classifier lazily reads argv through
`ProcessArguments` (`KERN_PROCARGS2`) and uses it only when it joins back to
the exact `ps` command line, which rejects reused PIDs and rewritten titles.

### Measure isolated UI footprint

CPU/RAM measurement, scenarios, budgets, and the baseline procedure are in
[performance baselines](performance.md). One command builds the isolated
release probe (the compile-time entry point is absent from normal app and
package builds), measures, and checks the reviewed budgets:

```bash
bash scripts/benchmark-footprint.sh --suite pull-request --reference origin/main
```

To build the probe directly:

```bash
swift build -c release --scratch-path .build/performance \
  -Xswiftc -DKILLSWITCH_PERFORMANCE_PROBE --product KillSwitch
PROBE="$(swift build -c release --scratch-path .build/performance \
  -Xswiftc -DKILLSWITCH_PERFORMANCE_PROBE --show-bin-path)/KillSwitch"
```

Content-based scenarios use an isolated cleanup preference suite reset to fixed
defaults, without production cleanup settings or legacy migration. The suite is
removed on exit. The harness checks the compile-time probe identity in the
executable before launching it; a normal or older unmarked app is refused
without execution. Probe commands require `--performance-probe`, which
production apps reject before any GUI/services start. Package verification
checks that rejection support is present before running probe arguments
against a copied app.

Energy fixtures populate and prune the same session chart read by the real
Energy page. The isolated interface checks assert both the retained point count
and reported power total so a blank/startup chart cannot stand in for that
rendering workload.

Run the deterministic native-state checks directly:

```bash
"$PROBE" --performance-probe --interface-checks
"$PROBE" --performance-probe dashboard 3 1000 .build/dashboard.png 900x650
"$PROBE" --performance-probe cleanup-settings 3 3 .build/cleanup-settings.png 1280x1400
"$PROBE" --performance-probe folder-alerts 3 3 .build/folder-alerts.png 1280x900
```

The optional PNG is the probe's own unshown window, never a desktop capture.
`cleanup-settings` renders the real cleanup page with isolated defaults and
explicit synthetic providers/termination results. It is a GUI fixture, not a
live-cleanup measurement; synthetic cleanup startup rejects a missing injected
service. The other navigation scenarios still exclude cleanup.
`folder-alerts`, `homebrew`, `applications`, `security`, `persistence`,
`baselines`, `maintenance`, and `storage-menu` are also GUI fixtures rather than
footprint scenarios;
`storage-menu` renders the menu's storage row at fixed used shares on light and
dark backgrounds without reading any capacity. The page fixtures render their pages with
fictional in-memory data and never measure folders, run `brew`, `spctl`,
`softwareupdate`, `git`, `gh`, or `hdiutil`, move files, persist, or notify. The `system` scenario also renders
fictional system details and identifiers; `battery` and `thermal` render fictional
PowerLog history, sensors, and fans without opening PowerLog or the SMC; and
`persistence` and `baselines` render fictional changes and drift without scanning
or writing the persistence store or baseline library.
`--performance-probe --native-health-check` separately verifies public native health interfaces
without identifiers, UI interaction, or privileged diagnostics; it is not a
synthetic measurement scenario.

The probe drains an autorelease pool around drawing and each event-loop pass,
matching AppKit's normal event behavior. These probes complement
`SystemMetricsChecks --memory-stress`; see
[coverage and limits](performance.md#coverage-and-limits).

## Build and verify the app and DMG

Run on macOS from the checkout:

```bash
bash scripts/package-macos.sh
bash scripts/check-macos-package.sh
```

The packaging script builds Apple Silicon (`arm64`) and Intel (`x86_64`)
executables, combines them, creates the native app with its icon and metadata,
and ad-hoc signs the app, standalone executable, and update helper. It writes:

```text
dist/KillSwitch.dmg
dist/KillSwitch.dmg.sha256
dist/KillSwitch
dist/KillSwitch.sha256
dist/KillSwitch.tar.gz
```

`scripts/make-app-icon.swift` draws the letter-free split-bolt/open-circuit mark
with built-in Core Graphics. Packaging includes all ten native PNG variants
(16-1024 pixels) in `AppIcon.icns`, with transparent margins and no font or
third-party asset dependency. Package checks decode and verify every size.
Because macOS caches icons by bundle path, an in-place update can keep showing
the previous icon. At launch, `AppIconSetup` sets `NSApp.applicationIconImage`
from the bundled `AppIcon.icns`, and once per version and icon fingerprint
`InstallCore`'s `AppIconRefresh` updates the bundle's modification date and
calls `LSRegisterURL` on a utility queue; a failure is logged and retried at
the next launch. The menu-bar icon is the monochrome `bolt.slash` template symbol. The menu's first
item hosts `StorageMenuView`; `AppDelegate.menuWillOpen` asks `StorageMenuModel`
to read `SystemDetailsReader.startupVolume()` off the main thread, so capacity is
read only when the menu opens and the previous reading shows meanwhile.

CI and releases use `bash scripts/package-macos.sh --universal-build` to build
both architectures together in one SwiftPM build graph per product, with the
worker count set to the logical CPU count. This mode explicitly selects the
SwiftBuild backend and requires a SwiftBuild-capable toolchain (Swift 6.3+).
The default command above retains sequential architecture builds for older
Swift and Command Line Tools compatibility. Both paths produce and verify the
same asset formats and supported architectures.

The DMG contains `KillSwitch.app`, an Applications shortcut, and installation
instructions. Local app bundles default to `dev` (`0.0.0`). To label a local
app bundle, use the supported environment variable:

```bash
KILLSWITCH_VERSION=v1.2.3 bash scripts/package-macos.sh
```

This is an illustrative local version, not a publishing command. The release
workflow separately embeds the published fallback version for the standalone
binary. These builds are **not Developer ID signed or Apple-notarized**.
Packaging uses built-in macOS tools and no third-party packaging dependencies.

The package check mounts the DMG read-only without opening Finder, checks bundle
metadata, icon, signatures, architectures, checksums, the standalone tarball,
and headless CLI dispatch, then ejects it. It also checks a disposable copied
app and the helper's argument handling. It does not launch the GUI, install a
login item, update the live app, or run process cleanup.

Local packaging and verification do not publish anything. The
[existing release workflow](auto-update.md#release-automation) handles versioning
and GitHub publication from `main`; do not push a tag or run publication as a
test.

## Standalone source installation

From a checkout with Swift available, `install.sh` builds locally by default.
To explicitly select source mode, run `KILLSWITCH_INSTALL_MODE=source bash install.sh`.
The original executable-script recipe is also supported:

```bash
chmod +x install.sh uninstall.sh
./install.sh
```

This installs and **immediately launches the GUI**, then enables startup at
login. It is not a headless smoke test. The installer:

1. Builds the release binary, or downloads it in release mode.
2. Installs it at `~/bin/KillSwitch` without `sudo`.
3. Links `~/bin/killswitchctl` to the same binary.
4. Writes and loads the login LaunchAgent.

Force a mode with `KILLSWITCH_INSTALL_MODE=source` or
`KILLSWITCH_INSTALL_MODE=release`. The [installation guide](installation.md#standalone-binary-and-cli)
describes checksum verification, `PATH`, and protection of existing directories
and non-symlink CLI paths.

To pull/rebase the current checkout branch, rebuild, replace the standalone
binary, and reload the LaunchAgent:

```bash
./update.sh
```

The equivalent `bash update.sh` invocation is supported.

### Compatible SDK override

If preview Command Line Tools cannot load `SwiftUIMacros`,
[troubleshooting](troubleshooting.md#source-build-reports-a-missing-swiftuimacros-plugin)
explains how to export a compatible installed `SDKROOT` for build/check commands.
To scope the override to a single packaging command instead, the original recipe remains
available when the macOS 26.5 SDK is installed:

```bash
SDKROOT="$(xcrun --sdk macosx26.5 --show-sdk-path)" bash scripts/package-macos.sh
```

Neither form changes the global toolchain selection.

## Debugging and manual checks

Resource and cleanup failures surface in the UI or stderr; native controllers
also use macOS logging. Watchdog and update logs are listed in
[usage](usage.md#cpu-watchdog) and [update recovery](auto-update.md#app-bundles).
Inspect logs for private paths and command lines before sharing.

Reproduce process/file behavior with mock inputs or a disposable account.
Do not run installers, live cleanup, privileged diagnostics, or destructive
buttons on a normal workstation as a validation shortcut. For UI changes,
follow the [manual accessibility checklist](../ACCESSIBILITY.md#verification);
core/package checks do not establish VoiceOver or keyboard coverage.

## Further implementation details

- [Auto-update](auto-update.md): complete app staging, signature and architecture
  validation, 30-second startup acknowledgement, rollback, failed-version
  handling, preference migration, and standalone update behavior.
- [Resources and diagnostics](system-diagnostics.md): native metric sources,
  unavailable counters, report previews, storage paths, permissions, and
  diagnostic entry points.
- [Build and package verification](#build-and-verify-the-app-and-dmg):
  universal packaging, checksums, copied-app checks, and safe headless dispatch.
