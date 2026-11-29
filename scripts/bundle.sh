#!/bin/bash
# Builds dist/MonitorPower.app from the SwiftPM executable `MonitorPowerApp`.
#
#   scripts/bundle.sh [--release] [--sign <identity>] [--scratch-path <dir>] [--no-build]
#
# - Default signing is ad-hoc (`codesign -s -`). Pass --sign "<identity>" to use a real identity
#   (e.g. a Developer ID); nothing else ever picks one from the keychain.
# - Hardened runtime is on, with only the audio-input entitlement (the app needs no others).
# - MPCurves' SwiftPM resource bundle is copied to Contents/Resources (code signing forbids it at the
#   .app root, where the generated accessor looks; MPCurvesResources finds it in Contents/Resources).
# - Check the result with scripts/verify-bundle.sh [--launch].
# - Version: CFBundleShortVersionString = latest git tag (or 0.1.0), CFBundleVersion = commit count,
#   plus the short commit hash in MPGitCommit.
#
# Installs nothing, needs no sudo, never launches the app.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG=debug
IDENTITY="-"
SCRATCH="$ROOT/.build-bundle"
BUILD=1
while [[ $# -gt 0 ]]; do
    case "$1" in
        --release) CONFIG=release; shift ;;
        --sign) IDENTITY="${2:?--sign needs an identity}"; shift 2 ;;
        --scratch-path) SCRATCH="${2:?}"; shift 2 ;;
        --no-build) BUILD=0; shift ;;
        -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 64 ;;
    esac
done

APP_NAME=MonitorPower
BUNDLE_ID=com.monitorpower.app
DIST="$ROOT/dist"
APP="$DIST/$APP_NAME.app"

if [[ $BUILD == 1 ]]; then
    swift build --package-path "$ROOT" --scratch-path "$SCRATCH" -c "$CONFIG" --product MonitorPowerApp
fi
BIN_DIR="$(swift build --package-path "$ROOT" --scratch-path "$SCRATCH" -c "$CONFIG" --show-bin-path)"
EXE="$BIN_DIR/MonitorPowerApp"
[[ -x "$EXE" ]] || { echo "missing executable $EXE (build first)" >&2; exit 1; }

cd "$ROOT"
TAG="$(git describe --tags --abbrev=0 2>/dev/null || true)"
SHORT_VERSION="${TAG#v}"; [[ -n "$SHORT_VERSION" ]] || SHORT_VERSION="0.1.0"
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
if [[ -n "$(git status --porcelain 2>/dev/null)" ]]; then COMMIT="$COMMIT-dirty"; fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$EXE" "$APP/Contents/MacOS/$APP_NAME"

# SwiftPM resource bundles (MPCurves' target CSVs + attribution).
shopt -s nullglob
for b in "$BIN_DIR"/*.bundle; do
    cp -R "$b" "$APP/Contents/Resources/"
done
shopt -u nullglob
[[ -d "$APP/Contents/Resources/MonitorPower_MPCurves.bundle" ]] || { echo "MPCurves resource bundle missing" >&2; exit 1; }

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleDisplayName</key><string>$APP_NAME</string>
    <key>CFBundleExecutable</key><string>$APP_NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$SHORT_VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>MPGitCommit</key><string>$COMMIT</string>
    <key>LSMinimumSystemVersion</key><string>14.4</string>
    <key>LSUIElement</key><true/>
    <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>MonitorPower records your measurement microphone while it plays test sweeps, to calibrate your speakers.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>MonitorPower processes the sound your Mac plays so it can apply your speaker and headphone correction. Audio never leaves your Mac and is not recorded.</string>
    <key>NSHumanReadableCopyright</key><string>MonitorPower. AutoEq data is fetched on demand and belongs to its measurers.</string>
</dict>
</plist>
PLIST
printf 'APPL????' > "$APP/Contents/PkgInfo"

ENTITLEMENTS="$DIST/MonitorPower.entitlements"
cat > "$ENTITLEMENTS" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.device.audio-input</key><true/>
</dict>
</plist>
ENT

plutil -lint "$APP/Contents/Info.plist" "$ENTITLEMENTS" >/dev/null

SIGN_ARGS=(--force --options runtime --entitlements "$ENTITLEMENTS" --sign "$IDENTITY")
if [[ "$IDENTITY" != "-" ]]; then SIGN_ARGS+=(--timestamp); fi
# The resource bundle holds no code; it is sealed as part of the app's resources.
codesign "${SIGN_ARGS[@]}" "$APP"
codesign --verify --strict --deep --verbose=2 "$APP"

echo "Built $APP ($CONFIG, version $SHORT_VERSION ($BUILD_NUMBER), $COMMIT, signed: $([[ $IDENTITY == "-" ]] && echo ad-hoc || echo "$IDENTITY"))"
