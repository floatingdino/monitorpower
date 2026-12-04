#!/bin/bash
# Static checks on the built MonitorPowerDevice.driver bundle (no install, no coreaudiod).
# Usage: check_bundle.sh <bundle dir> <entry point symbol> <factory UUID> [version]
set -uo pipefail

bundle="$1"
entry="$2"
factory="$3"
version="${4:-}"
plist="$bundle/Contents/Info.plist"
exe="$bundle/Contents/MacOS/MonitorPowerDevice"
fail=0

check() { # description, command...
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then
        echo "ok   - $desc"
    else
        echo "FAIL - $desc"
        fail=1
    fi
}

plist_get() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null; }

check "bundle layout: Contents/{Info.plist,MacOS/MonitorPowerDevice}" test -f "$plist" -a -x "$exe"
check "Info.plist lints" plutil -lint "$plist"
check "CFBundlePackageType = BNDL" test "$(plist_get CFBundlePackageType)" = "BNDL"
check "CFBundleExecutable = MonitorPowerDevice" test "$(plist_get CFBundleExecutable)" = "MonitorPowerDevice"
check "CFBundleIdentifier = com.monitorpower.driver" test "$(plist_get CFBundleIdentifier)" = "com.monitorpower.driver"
check "CFPlugInFactories[$factory] = $entry" test "$(plist_get "CFPlugInFactories:$factory")" = "$entry"
check "CFPlugInTypes[kAudioServerPlugInTypeUUID] lists the factory" \
    test "$(plist_get "CFPlugInTypes:443ABAB8-E7B3-491A-B985-BEB9187030DB:0")" = "$factory"
if [ -n "$version" ]; then
    check "CFBundleShortVersionString = $version" test "$(plist_get CFBundleShortVersionString)" = "$version"
fi
check "AudioServerPlugIn_MachServices present (empty)" test "$(plist_get AudioServerPlugIn_MachServices)" != ""

exported="$(nm -gU -arch arm64 "$exe" | awk '{print $3}')"
check "exactly one exported symbol (arm64): _$entry" test "$exported" = "_$entry"
exported86="$(nm -gU -arch x86_64 "$exe" | awk '{print $3}')"
check "exactly one exported symbol (x86_64): _$entry" test "$exported86" = "_$entry"

archs="$(lipo -archs "$exe")"
check "architectures include arm64 ($archs)" grep -qw arm64 <<<"$archs"
check "architectures include x86_64 ($archs)" grep -qw x86_64 <<<"$archs"
check "Mach-O bundle (MH_BUNDLE)" bash -c "file '$exe' | grep -q 'bundle'"
check "links only system libraries" bash -c "! otool -L '$exe' | grep -E '^[[:space:]]' | grep -v -E '^[[:space:]]+(/usr/lib/|/System/Library/)'"

check "codesign --verify --strict" codesign --verify --strict --verbose=2 "$bundle"
check "signature is ad-hoc" bash -c "codesign -dv '$bundle' 2>&1 | grep -q 'Signature=adhoc'"

exit $fail
