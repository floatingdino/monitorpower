#!/bin/bash
# Build, ad-hoc sign and test the MonitorPower virtual audio device.
#
#   Driver/build.sh            # Release, universal (arm64 + x86_64)
#   Driver/build.sh --debug    # Debug build
#   Driver/build.sh --trace    # libASPL tracing to syslog (debugging only)
#   Driver/build.sh --clean    # wipe Driver/build first
#
# Result: Driver/build/MonitorPowerDevice.driver. Installs nothing (see install.sh).
# Needs: Xcode command line tools, cmake (Homebrew is fine). Uses Unix Makefiles (no ninja).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
build="$here/build"
work="$build/cmake"
type="Release"
trace="OFF"

for arg in "$@"; do
    case "$arg" in
        --debug) type="Debug" ;;
        --trace) trace="ON" ;;
        --clean) rm -rf "$build" ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done

command -v cmake >/dev/null || { echo "cmake not found (brew install cmake)" >&2; exit 1; }

cmake -S "$here" -B "$work" -G "Unix Makefiles" \
    -DCMAKE_BUILD_TYPE="$type" \
    -DMPDEV_TRACE="$trace" \
    -DMPDEV_CODESIGN_ID="-"
cmake --build "$work" -j "$(sysctl -n hw.ncpu)"
(cd "$work" && ctest --output-on-failure)

echo
echo "Built: $build/MonitorPowerDevice.driver"
codesign -dv "$build/MonitorPowerDevice.driver" 2>&1 | grep -E "Identifier|Format|Signature" || true
echo "Install with: sudo \"$here/install.sh\"   (asks before doing anything)"
