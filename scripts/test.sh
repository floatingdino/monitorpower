#!/bin/bash
# Runs the whole test suite in two passes (what CI runs; plain `swift test` still works and is the same tests, slower):
#   1. everything that doesn't care about wall-clock time, in parallel (one process per test);
#   2. the rest serially in one process: realtime-safety and timing tests (flaky under load) and the tests that
#      share one full preview render (SharedPreviews caches it per process).
# Usage: scripts/test.sh [extra `swift test` arguments, e.g. --scratch-path .build-x]
set -euo pipefail
cd "$(dirname "$0")/.."

SERIAL=(
    'RealtimeSafe' 'DoesNotAllocate' 'testPerformance'
    'RealtimeSafetyTests' 'InsertAndRealtimeTests' 'PluginChainTests' 'LiveEngineTests'
    'VirtualDevicePresenceTests' 'SimBehaviourTests' 'AutoEqIndexAndSearchTests'
    'testPreviewRendersInputStrips' 'testPreviewsIncludeTheRetargetedProfile'
    'testPreviewRendererWritesPNGs' 'testPreviewsIncludeChannelPairs'
)
skip=(); for p in "${SERIAL[@]}"; do skip+=(--skip "$p"); done
filter=$(IFS='|'; echo "${SERIAL[*]}")

echo "== parallel pass"
swift test "$@" --parallel "${skip[@]}"
echo "== serial pass (timing-sensitive and shared-render tests)"
swift test "$@" --filter "$filter"
