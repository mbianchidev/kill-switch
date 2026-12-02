#!/bin/bash
# Builds isolated release probes and measures KillSwitch's own CPU/RAM overhead. See docs/performance.md.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "Footprint benchmark failed: $1" >&2; exit 1; }
usage() {
  cat >&2 <<'EOF'
Usage: bash scripts/benchmark-footprint.sh --suite SUITE [--reference GIT_REF] [--output DIR] [--no-check]

Suites:
  pull-request   bounded paired check of the main scenarios (30 s x 3 runs)
  scheduled      every footprint scenario, including live collectors and a 24-hour history (30 s x 3 runs)
  extended       20-minute live-background and navigation runs for memory growth
  canary-cpu     pull-request budgets with a deliberate CPU regression; passes only if it is detected
  canary-memory  pull-request budgets with a deliberate memory regression; passes only if it is detected
EOF
  exit 2
}

SUITE=""
REFERENCE=""
OUTPUT=""
CHECK=1
while [ "$#" -gt 0 ]; do
  case "$1" in
    --suite) [ "$#" -ge 2 ] || usage; SUITE="$2"; shift 2 ;;
    --reference) [ "$#" -ge 2 ] || usage; REFERENCE="$2"; shift 2 ;;
    --output) [ "$#" -ge 2 ] || usage; OUTPUT="$2"; shift 2 ;;
    --no-check) CHECK=0; shift ;;
    *) usage ;;
  esac
done

BASELINE_SUITE="$SUITE"
INJECT=()
EXPECT=()
CANARY=0
HISTORY_PROCESSES=500
case "$SUITE" in
  pull-request)
    SCENARIOS="hidden,dashboard,navigation,live-background,live-energy"; SECONDS_PER_RUN=30; REPETITIONS=3 ;;
  scheduled)
    SCENARIOS="background,hidden,dashboard,cpu,memory,energy,navigation,system,battery,thermal,connections,files,servers,inspector,live-background,live-dashboard,live-energy,live-history"
    SECONDS_PER_RUN=30; REPETITIONS=3 ;;
  extended)
    SCENARIOS="live-background,navigation"; SECONDS_PER_RUN=1200; REPETITIONS=1 ;;
  canary-cpu|canary-memory)
    SCENARIOS="hidden"; SECONDS_PER_RUN=30; REPETITIONS=3; BASELINE_SUITE="pull-request"
    INJECT=(--inject-regression "${SUITE#canary-}"); EXPECT=(--expect-violation); CANARY=1 ;;
  *) usage ;;
esac
[ "$(uname -s)" = "Darwin" ] || die "macOS is required."
[ -z "$REFERENCE" ] || [ "$CANARY" -eq 0 ] || die "Canaries compare only with the reviewed baseline."

OUTPUT="${OUTPUT:-$ROOT/.build/footprint/$SUITE}"
mkdir -p "$OUTPUT" "$ROOT/.build"
WORK="$(mktemp -d "$ROOT/.build/footprint-work.XXXXXX")"
WORKTREE=""
cleanup() {
  if [ -n "$WORKTREE" ]; then
    git -C "$ROOT" worktree remove --force "$WORKTREE" >/dev/null 2>&1 \
      || echo "Could not remove the reference worktree $WORKTREE; run git worktree prune." >&2
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

build_probe() {
  local package="$1" scratch="$2"
  local args=(--package-path "$package" -c release --scratch-path "$scratch" -Xswiftc -DKILLSWITCH_PERFORMANCE_PROBE)
  local bin
  swift build "${args[@]}" --product KillSwitch >&2 || return 1
  bin="$(swift build "${args[@]}" --show-bin-path)" || return 1
  echo "$bin/KillSwitch"
}

echo "Compiling the measurement tools..."
swiftc -O "$ROOT/scripts/measure-footprint.swift" -o "$WORK/measure-footprint"
swiftc -O "$ROOT/scripts/check-footprint.swift" -o "$WORK/check-footprint"

echo "Building the candidate probe..."
CANDIDATE_REVISION="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
if [ -n "$(git -C "$ROOT" status --porcelain 2>/dev/null)" ]; then CANDIDATE_REVISION="$CANDIDATE_REVISION+dirty"; fi
CANDIDATE="$(build_probe "$ROOT" "$ROOT/.build/footprint-candidate")" || die "The candidate probe did not build."
PROBES=(--probe "candidate=$CANDIDATE" --revision "candidate=$CANDIDATE_REVISION")

if [ -n "$REFERENCE" ]; then
  REFERENCE_REVISION="$(git -C "$ROOT" rev-parse --verify "$REFERENCE^{commit}")" || die "Unknown reference $REFERENCE."
  echo "Building the reference probe at $REFERENCE_REVISION..."
  WORKTREE="$WORK/reference"
  git -C "$ROOT" worktree add --detach "$WORKTREE" "$REFERENCE_REVISION" >/dev/null
  REFERENCE_PROBE="$(build_probe "$WORKTREE" "$ROOT/.build/footprint-reference")" || die "The reference probe did not build."
  PROBES+=(--probe "reference=$REFERENCE_PROBE" --revision "reference=$REFERENCE_REVISION")
fi

echo "Measuring $SUITE: $SCENARIOS"
STATUS=0
"$WORK/measure-footprint" "${PROBES[@]}" --output "$OUTPUT/report.json" --suite "$BASELINE_SUITE" \
  --seconds "$SECONDS_PER_RUN" --repetitions "$REPETITIONS" --processes 1000 \
  --history-processes "$HISTORY_PROCESSES" --scenarios "$SCENARIOS" ${INJECT[@]+"${INJECT[@]}"} || STATUS=$?
[ -f "$OUTPUT/report.json" ] || die "The harness did not write a report."

if [ "$CHECK" -eq 1 ]; then
  CHECK_STATUS=0
  "$WORK/check-footprint" --report "$OUTPUT/report.json" --baseline "$ROOT/benchmarks/footprint/baseline.json" \
    --summary "$OUTPUT/summary.md" ${EXPECT[@]+"${EXPECT[@]}"} || CHECK_STATUS=$?
  # A canary run's own failed measurements are already reported by the checker.
  if [ "$CANARY" -eq 1 ] || [ "$CHECK_STATUS" -ne 0 ]; then STATUS=$CHECK_STATUS; fi
fi
echo "Report: $OUTPUT/report.json"
exit "$STATUS"
