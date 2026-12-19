#!/bin/bash
# Checks a bundle built by scripts/bundle.sh, without installing or changing anything:
#   1. structure: executable, Info.plist keys, RTCurves resource bundle (+ both Harman CSVs) in Contents/Resources,
#      the app icon (CFBundleIconFile → a valid .icns with every size up to 1024 px), nothing at the bundle root,
#      valid code signature;
#   2. `Roomtone --list-targets` (no UI) inside the relocated, signed bundle: all built-in targets load and the
#      resources resolve inside Contents/Resources;
#   3. with --launch: a real SAFE-MODE launch (RT_APP_SAFE_MODE=1, scratch RT_APP_SUPPORT_DIR) for a few seconds; its
#      stderr must log the loaded targets with "problems: none"; then the app is quit with SIGTERM (its handler stops
#      everything). Safe mode: no engine, no playback, no permission prompts, no login item.
#
#   scripts/verify-bundle.sh [--app <path>] [--launch] [--seconds N]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/Roomtone.app"
LAUNCH=0
SECONDS_UP=4
while [[ $# -gt 0 ]]; do
    case "$1" in
        --app) APP="${2:?}"; shift 2 ;;
        --launch) LAUNCH=1; shift ;;
        --seconds) SECONDS_UP="${2:?}"; shift 2 ;;
        -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 64 ;;
    esac
done

fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

EXE="$APP/Contents/MacOS/Roomtone"
RES="$APP/Contents/Resources/Roomtone_RTCurves.bundle"
[[ -x "$EXE" ]] || fail "missing executable $EXE"
ok "executable"
plutil -lint "$APP/Contents/Info.plist" >/dev/null || fail "Info.plist invalid"
for key in CFBundleIdentifier CFBundleExecutable NSMicrophoneUsageDescription NSAudioCaptureUsageDescription LSUIElement; do
    /usr/libexec/PlistBuddy -c "Print :$key" "$APP/Contents/Info.plist" >/dev/null 2>&1 || fail "Info.plist lacks $key"
done
ok "Info.plist keys"
for f in harman-over-ear-2018.csv harman-in-ear-2019.csv ATTRIBUTION.md; do
    [[ -f "$RES/$f" || -f "$RES/Contents/Resources/$f" ]] || fail "resource $f missing from $RES"
done
ok "RTCurves resources in Contents/Resources"
ICON_NAME="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIconFile" "$APP/Contents/Info.plist" 2>/dev/null)" \
    || fail "Info.plist lacks CFBundleIconFile"
ICON="$APP/Contents/Resources/${ICON_NAME%.icns}.icns"
[[ -f "$ICON" ]] || fail "app icon $ICON missing"
ICON_CHECK="$(mktemp -d "${TMPDIR:-/tmp}/mp-icon.XXXXXX")"
iconutil -c iconset "$ICON" -o "$ICON_CHECK/AppIcon.iconset" 2>/dev/null || { rm -rf "$ICON_CHECK"; fail "app icon is not a valid .icns"; }
for f in icon_16x16 icon_16x16@2x icon_32x32 icon_32x32@2x icon_128x128 icon_128x128@2x icon_256x256 icon_256x256@2x \
         icon_512x512 icon_512x512@2x; do
    [[ -f "$ICON_CHECK/AppIcon.iconset/$f.png" ]] || { rm -rf "$ICON_CHECK"; fail "app icon lacks $f"; }
done
rm -rf "$ICON_CHECK"
ok "app icon ($ICON_NAME, 16–1024 px)"
extra="$(find "$APP" -maxdepth 1 -mindepth 1 ! -name Contents)"
[[ -z "$extra" ]] || fail "unexpected items at the bundle root: $extra"
ok "nothing at the bundle root"
codesign --verify --strict --deep "$APP" 2>/dev/null || fail "code signature invalid"
ok "code signature"
# S04: the VST3 scan/probe helper sits next to the app executable, runs, and both carry the entitlement that lets
# them load third-party plug-in code under the hardened runtime.
HELPER="$APP/Contents/MacOS/rtvst3scan"
[[ -x "$HELPER" ]] || fail "missing VST3 helper $HELPER"
rc=0; "$HELPER" >/dev/null 2>&1 || rc=$?
[[ $rc == 64 ]] || fail "VST3 helper did not run (exit $rc, expected the usage exit 64)"
for bin in "$EXE" "$HELPER"; do
    codesign -d --entitlements - "$bin" 2>/dev/null | grep -q "com.apple.security.cs.disable-library-validation" \
        || fail "$(basename "$bin") lacks the disable-library-validation entitlement (VST3 plug-ins could not load)"
done
[[ -s "$APP/Contents/Resources/Licenses/VST3SDK/LICENSE.txt" ]] || fail "VST 3 SDK licence notice missing from the bundle"
ok "VST3 helper (rtvst3scan) present, runs, entitled; SDK licence notice bundled"

SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/mp-verify.XXXXXX")"
trap 'rm -rf "$SCRATCH"' EXIT
OUT="$(RT_APP_SAFE_MODE=1 RT_APP_SUPPORT_DIR="$SCRATCH/support" "$EXE" --list-targets)" || fail "--list-targets exited $?: $OUT"
echo "$OUT" | sed 's/^/   /'
echo "$OUT" | grep -q "headphone.harman-oe-2018" || fail "Harman over-ear target not loaded"
echo "$OUT" | grep -q "headphone.harman-ie-2019" || fail "Harman in-ear target not loaded"
echo "$OUT" | grep -q "^resources: .*Contents/Resources/Roomtone_RTCurves.bundle" || fail "resources not resolved inside the app"
echo "$OUT" | grep -q "^problems: none" || fail "problems reported"
ok "--list-targets inside the bundle"

if [[ $LAUNCH == 1 ]]; then
    LOG="$SCRATCH/launch.log"
    RT_APP_SAFE_MODE=1 RT_APP_SUPPORT_DIR="$SCRATCH/support" "$EXE" >"$LOG" 2>&1 &
    PID=$!
    sleep "$SECONDS_UP"
    if kill -0 "$PID" 2>/dev/null; then
        kill -TERM "$PID"
        for _ in $(seq 1 50); do kill -0 "$PID" 2>/dev/null || break; sleep 0.1; done
        kill -0 "$PID" 2>/dev/null && { kill -KILL "$PID"; fail "app did not quit on SIGTERM"; }
    else
        cat "$LOG" >&2; fail "app exited early"
    fi
    sed 's/^/   /' "$LOG"
    grep -q "SAFE MODE" "$LOG" || fail "no safe-mode banner"
    grep -q "targets .*headphone.harman-oe-2018" "$LOG" || fail "safe-mode launch did not log the headphone targets"
    grep -q "problems: none" "$LOG" || fail "safe-mode launch logged problems"
    ok "safe-mode launch logged all targets and quit on SIGTERM"
fi
echo "Bundle OK: $APP"
