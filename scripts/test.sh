#!/bin/bash
# Runs the test suite in three parts (what CI runs; plain `swift test` still works and is the same tests, slower):
#   parallel  everything that doesn't care about wall-clock time, in parallel (one process per test);
#   timing    realtime-safety and timing tests (flaky under load), serially in one process;
#   previews  the tests that share one full preview render (SharedPreviews caches it per process), in one process.
# With no --part, runs all three in that order.
#
# Usage: scripts/test.sh [--part parallel|timing|previews] [--only 'TargetA|TargetB'] [--except 'TargetA|TargetB']
#                        [extra `swift test` arguments, e.g. --scratch-path .build-x]
#   --only / --except   limit the parallel part to, or exclude from it, whole test targets (CI shards it this way;
#                       the last shard uses --except so a new test target is never left out).
set -euo pipefail
cd "$(dirname "$0")/.."

TIMING=(
    'RealtimeSafe' 'DoesNotAllocate' 'testPerformance'
    'RealtimeSafetyTests' 'InsertAndRealtimeTests' 'PluginChainTests' 'LiveEngineTests'
    'VirtualDevicePresenceTests' 'SimBehaviourTests' 'AutoEqIndexAndSearchTests'
)
PREVIEWS=(
    'testPreviewRendersInputStrips' 'testPreviewsIncludeTheRetargetedProfile'
    'testPreviewRendererWritesPNGs' 'testPreviewsIncludeChannelPairs'
)

part="all"; only=""; except=""
extra=()
while [ $# -gt 0 ]; do
    case "$1" in
        --part) part="${2:?}"; shift 2 ;;
        --only) only="${2:?}"; shift 2 ;;
        --except) except="${2:?}"; shift 2 ;;
        *) extra+=("$1"); shift ;;
    esac
done

join() { local IFS='|'; echo "$*"; }

run_parallel() {
    local args=(--parallel)
    for p in "${TIMING[@]}" "${PREVIEWS[@]}"; do args+=(--skip "$p"); done
    [ -n "$only" ] && args+=(--filter "^($only)\\.")
    [ -n "$except" ] && args+=(--skip "^($except)\\.")
    echo "== parallel pass${only:+ (only $only)}${except:+ (except $except)}"
    swift test ${extra[@]+"${extra[@]}"} "${args[@]}"
}
run_timing() {
    echo "== timing pass (realtime-safety and timing-sensitive tests, serial)"
    swift test ${extra[@]+"${extra[@]}"} --filter "$(join "${TIMING[@]}")" --skip "$(join "${PREVIEWS[@]}")"
}
run_previews() {
    echo "== previews pass (tests sharing one preview render, one process)"
    swift test ${extra[@]+"${extra[@]}"} --filter "$(join "${PREVIEWS[@]}")"
}

case "$part" in
    parallel) run_parallel ;;
    timing) run_timing ;;
    previews) run_previews ;;
    all) run_parallel; run_timing; run_previews ;;
    *) echo "unknown --part: $part (parallel, timing, previews)" >&2; exit 2 ;;
esac
