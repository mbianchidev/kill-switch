# Performance baselines

KillSwitch monitors resources, so its own CPU and memory use is measured and
enforced. This guide covers how to reproduce measurements, read reports, which
environments are supported, and how to update the reviewed baseline. Tracking
issue: [#37](https://github.com/mbianchidev/kill-switch/issues/37).

## Reproduce a measurement

Run on macOS 13+ with Xcode Command Line Tools or Xcode, from a clean checkout:

```bash
bash scripts/benchmark-footprint.sh --suite pull-request --reference origin/main
```

The command builds isolated release probes (`-DKILLSWITCH_PERFORMANCE_PROBE`)
for the working tree and, with `--reference`, for that revision in a temporary
Git worktree. It compiles the harness and checker, measures, and compares the
result with [`benchmarks/footprint/baseline.json`](../benchmarks/footprint/baseline.json).
It needs no desktop interaction and writes `report.json` and `summary.md` to
`.build/footprint/SUITE` (or `--output DIR`). `--no-check` only measures.

| Suite | Scenarios | Duration | Use |
| --- | --- | --- | --- |
| `pull-request` | `hidden`, `dashboard`, `navigation`, `live-background`, `live-energy` | 30 s × 3, paired; 6 more pairs to confirm a regression | Pull requests |
| `scheduled` | Every footprint scenario, including `live-dashboard` and `live-history` | 30 s × 3 | Daily |
| `extended` | `live-background`, `navigation` | 20 min × 1 | Daily memory growth |
| `canary-cpu`, `canary-memory` | `hidden` with an injected regression | 30 s × 3 | Daily self-test |

A workstation reproduces CI's procedure but not its budgets: budgets apply only
to the reviewed environment they were measured in (see
[supported environments](#supported-environments)).

## Safety

Probe builds are separate executables; production apps reject probe arguments
before any GUI or service starts. The harness refuses an executable without
the probe marker. Probes never open, activate, or capture a desktop window,
never start Dev cleanup, updates, startup changes, folder alerts, maintenance,
or privileged diagnostics, and use isolated cleanup preferences.

Live scenarios run the real resource sampler and its read-only collectors
(`ps`, `nettop`, the interface MIB sysctl, and for Energy `top`, `pmset`, and IOKit battery
reads). Their history database is written only to a private, user-owned
`killswitch-footprint-history-*` directory that the harness creates and
removes; the probe refuses any other location. `live-history` first seeds that
directory with 24 hours of fictional per-minute samples. Reports contain only
aggregate counters, never process names, command lines, or paths. All probe
processes are reaped and all temporary files are removed on every exit path.

## Scenarios

Synthetic scenarios publish fictional process rows and a 51-sample live
history every six seconds, so they isolate UI and model cost from the host:

- `background`: no views; model updates only.
- `hidden`: the full dashboard view tree is alive but the window is hidden,
  mirroring the app after its window is closed to the menu bar.
- `dashboard`, `cpu`, `memory`, `energy`, `system`, `battery`, `thermal`,
  `connections`, `files`, `servers`, `inspector`: visible pages, drawn
  offscreen after each update. Inspection pages use 1,000 synthetic records.
- `navigation`: cycles ten safe pages to expose retained view trees.

Live scenarios use the real collectors and the host's process table:

- `live-background`: hidden dashboard with continuous sampling, the default
  menu-bar state.
- `live-dashboard`, `live-energy`: visible pages; Energy adds `top` sampling
  every 15 seconds.
- `live-history`: dashboard on the 24-hour range with a near-retention
  database.

`PROCESSES` (1,000 in suites) sets synthetic rows; live scenarios measure the
host's real process count.

## Metrics and definitions

The harness samples the probe with `proc_pid_rusage` every 100 ms on a
monotonic clock. CPU ticks are converted with the native Mach timebase.

- **CPU normalization:** 100% is one logical core, not the whole machine.
- **App CPU:** the probe process only. Average and p95 cover the steady window
  after a 3-second warm-up (half the 6-second sampling cadence), so every
  repetition contains the same number of samples. p95 uses consecutive
  1-second windows.
- **Collector CPU/RAM:** child collectors are reaped by the probe, so the probe
  reports `RUSAGE_CHILDREN` at exit. Collector CPU percent divides by the probe
  lifetime, including warm-up. Collector peak RSS is the largest single child.
  `combinedLifetimeCPUPercent` is app plus collectors over the lifetime.
- **Physical footprint** (`ri_phys_footprint`) is dirty and compressed memory
  charged to the process, which is what Activity Monitor calls Memory.
  **Resident memory** (`ri_resident_size`) also counts shared clean pages.
  Steady values are medians of the final third of the steady window; peaks are
  observed every 100 ms, not lifetime kernel peaks.
- **Growth:** least-squares slope of physical footprint over the steady window,
  in bytes per hour. Only extended runs are long enough to budget it.
- **Aggregation:** checks use the median of measured repetitions for each probe
  and scenario.

Reports record the commit, build configuration, OS, hardware model,
architecture, logical CPUs, memory, toolchain, timebase, sampling settings,
warm-up, duration, process counts, and repetitions. A failed run is kept with
its error and fails the check; no metric is replaced with zero. A reference
revision that predates a scenario is reported as `unsupported` for that
scenario, and only the absolute budget applies.

## Interpret results

`summary.md` (also the job summary in CI) lists each budgeted metric with the
measured median, reviewed baseline, budget, and status, followed by the paired
comparison with the reference revision.

- **Budget violations** fail the check. A median above a reviewed budget is a
  regression unless it is noise outside the reviewed variance, which should be
  confirmed by rerunning.
- **Paired regressions** exceed the reference by more than the relative
  tolerance *and* the per-metric absolute floor. Candidate and reference
  alternate on the same runner, so shared-runner contention affects both.
  Medians of three runs still cross the line by chance, so the script measures
  those scenarios six more times and fails when the means of all nine runs
  exceed the same tolerances. The comparison uses means there because the
  memory of `live-energy` settles near 52 or 65 MiB from run to run, and a
  median flips between the two. The extra runs are in `confirmation.json`, and
  a difference that was not confirmed stays listed in the summary.
  Budget violations and failed measurements are never measured again.
- **Measurement errors and unsupported environments** fail. They never pass
  silently.
- **Canaries** pass only when the injected regression is reported as a budget
  violation without measurement errors. `canary-cpu` busy-loops 600 ms per
  6-second tick in the probe (about 10% of a core); `canary-memory` retains
  16 MiB per tick. Injection is accepted only through the probe's
  `KILLSWITCH_PROBE_INJECT_REGRESSION` variable, which the harness sets for the
  candidate only.

## Supported environments

Budgets are keyed by `macos<major>-<arch>-<hw.model>-<logical CPUs>cpu`,
reported in each summary. The reviewed environment is GitHub's hosted
`macos-26` arm64 runner, the image CI's `macos-latest` uses, pinned so budgets
do not move with image changes. Hosted runners are shared virtual machines, so
PR checks rely on paired, alternating runs for relative changes and use
absolute budgets with variance-based margins. Set the `FOOTPRINT_RUNNER`
repository variable to a dedicated self-hosted macOS runner label for a
quieter, controlled environment, then review a baseline for its key.

The reviewed key today is `macos26-arm64-VirtualMac2,1-3cpu`, with
`pull-request` (also used by both canaries), `scheduled` and `extended`
budgets. The `extended` suite runs one repetition per workflow run, and
derivation needs at least three samples per metric, so derive its budgets from
three or more runs.
Canaries measure only `hidden` and are checked against that scenario's
`pull-request` budgets.

Any other key, including Intel, another OS major version, or a different
hardware class, is reported as unsupported and fails until a baseline for it is
reviewed. Do not reuse budgets across architectures.

## Test the checker

```bash
swiftc -O scripts/check-footprint.swift -o .build/check-footprint
swiftc scripts/test-check-footprint.swift -o .build/test-check-footprint
.build/test-check-footprint .build/check-footprint
```

It runs the checker on fictional reports and measures nothing. The Performance
workflow runs it on pull requests.

## Update the reviewed baseline

Budgets never change automatically, and a regression must never be accepted by
raising a budget without review.

1. Merge or identify the revision whose costs should become the baseline.
2. Download the `footprint-*` artifacts from at least two workflow runs for that
   revision on the reviewed environment (for example, the scheduled run and a
   manual `workflow_dispatch` run).
3. Derive a proposal from all reports of one suite:

   ```bash
   swiftc -O scripts/check-footprint.swift -o .build/check-footprint
   .build/check-footprint --baseline benchmarks/footprint/baseline.json \
     --report run1/scheduled/report.json --report run2/scheduled/report.json \
     --derive .build/baseline-proposal.json --source "REVISION, workflow runs RUN1 and RUN2"
   ```

   Each budget is the larger of the median plus 25% and the median plus four
   standard deviations across all repetitions, plus a per-metric floor (0.3
   percentage points average CPU, 1.5 p95, 8 MiB steady and 16 MiB peak
   footprint, 16 MiB/hour growth). Floors absorb sub-noise differences on
   small values.
4. Review every change against the comparison reports, explain increases in the
   pull request, and commit `benchmarks/footprint/baseline.json` separately
   from code changes.

Paired tolerances in the same file (25% relative plus an absolute floor per
metric) cover run-to-run noise between alternating candidate and reference
runs; change them only with variance evidence.

## Coverage and limits

Probes measure the shipped SwiftUI/AppKit code and collectors, but offscreen
drawing is triggered once per update rather than by the window server, and
interactive VoiceOver, scrolling, and menu-bar drawing are not measured.
Inspection pages (connections, open files, servers) use synthetic records;
their live `lsof` collection is not part of the recurring suites. Live
scenarios depend on the host's process count, so their budgets apply only to
the reviewed environment.
`swift run -c release SystemMetricsChecks --memory-stress` separately bounds
history structures at 5,000 processes.
