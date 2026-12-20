#!/bin/bash
# Remove the Roomtone virtual audio device (HAL plug-in). Works whether or not the app is still installed.
#
#   Driver/uninstall.sh            # shows the plan, asks, then uses sudo (admin password)
#   Driver/uninstall.sh --yes      # same, without the question
#   Driver/uninstall.sh --dry-run  # only shows what it would do; changes nothing, never uses sudo
#
# What it does (nothing until you confirm):
#   1. checks /Library/Audio/Plug-Ins/HAL/RoomtoneDevice.driver really is the Roomtone driver
#      (a real folder, not a symlink, CFBundleIdentifier com.roomtone.driver); touches nothing else
#   2. moves it to your Trash (recoverable; also a leftover .RoomtoneDevice.driver.new staging copy)
#   3. restarts Core Audio with `killall coreaudiod` (see install.sh for why not kickstart).
#      ALL audio stops for a few seconds. If a Roomtone device was the default input or
#      output, macOS picks another device by itself.
#
# Idempotent: if nothing is installed it says so and exits 0. Exit codes: 0 done / nothing to do,
# 1 cancelled, 2 bad option, 3 refused (unexpected bundle or symlink).
set -euo pipefail

name="RoomtoneDevice.driver"
hal="/Library/Audio/Plug-Ins/HAL"
dst="$hal/$name"
stage="$hal/.$name.new"
expected_id="com.roomtone.driver"
# The driver as it was named before the rename from MonitorPower; removed too when present.
legacy_name="MonitorPowerDevice.driver"
legacy_dst="$hal/$legacy_name"
legacy_id="com.monitorpower.driver"
assume_yes=0
dry_run=0

for arg in "$@"; do
    case "$arg" in
        -y|--yes) assume_yes=1 ;;
        -n|--dry-run) dry_run=1 ;;
        -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done

as_root() { if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi; }
run() { echo "+ $*"; as_root "$@"; }

if [ ! -e "$dst" ] && [ ! -L "$dst" ] && [ ! -e "$stage" ] && [ ! -L "$stage" ] && [ ! -e "$legacy_dst" ] && [ ! -L "$legacy_dst" ]; then
    echo "Roomtone virtual audio device is not installed ($dst not found). Nothing to do."
    exit 0
fi

# --- safety checks (read-only) -------------------------------------------------------------
for p in "$dst" "$stage" "$legacy_dst"; do
    if [ -L "$p" ]; then
        echo "Refusing: $p is a symbolic link, not the Roomtone driver. Nothing was changed." >&2
        exit 3
    fi
done
if [ -e "$dst" ]; then
    bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$dst/Contents/Info.plist" 2>/dev/null || true)"
    if [ "$bundle_id" != "$expected_id" ]; then
        echo "Refusing: $dst has bundle identifier '${bundle_id:-none}', expected '$expected_id'. Nothing was changed." >&2
        exit 3
    fi
fi

if [ -e "$legacy_dst" ]; then
    bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$legacy_dst/Contents/Info.plist" 2>/dev/null || true)"
    if [ "$bundle_id" != "$legacy_id" ]; then
        echo "Refusing: $legacy_dst has bundle identifier '${bundle_id:-none}', expected '$legacy_id'. Nothing was changed." >&2
        exit 3
    fi
fi

user_name="${SUDO_USER:-$(id -un)}"
user_home="$(dscl . -read "/Users/$user_name" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
trash="${user_home:-$HOME}/.Trash"
stamp="$(date +%Y%m%d-%H%M%S)"

echo "Roomtone virtual audio device: uninstall$([ "$dry_run" -eq 1 ] && echo ' (dry run: nothing will be changed)')"
echo
echo "Commands that will run (with sudo):"
[ -e "$dst" ] && echo "  mv '$dst' '$trash/$name.$stamp'   # recoverable from the Trash"
[ -e "$stage" ] && echo "  mv '$stage' '$trash/$name.new.$stamp'"
[ -e "$legacy_dst" ] && echo "  mv '$legacy_dst' '$trash/$legacy_name.$stamp'   # the driver from before the rename"
echo "  killall coreaudiod"
echo
echo "WARNING: restarting Core Audio interrupts ALL audio for a few seconds."
echo

if [ "$dry_run" -eq 1 ]; then
    echo "Dry run: nothing was changed."
    exit 0
fi

if [ "$assume_yes" -ne 1 ]; then
    read -r -p "Proceed? [y/N] " answer
    case "$answer" in
        y|Y|yes|YES) ;;
        *) echo "Cancelled. Nothing was changed."; exit 1 ;;
    esac
fi

mkdir -p "$trash" 2>/dev/null || true
if [ -e "$dst" ]; then
    run mv "$dst" "$trash/$name.$stamp"
    run chown -R "$user_name" "$trash/$name.$stamp"
fi
if [ -e "$stage" ]; then
    run mv "$stage" "$trash/$name.new.$stamp"
    run chown -R "$user_name" "$trash/$name.new.$stamp"
fi

if [ -e "$legacy_dst" ]; then
    run mv "$legacy_dst" "$trash/$legacy_name.$stamp"
    run chown -R "$user_name" "$trash/$legacy_name.$stamp"
fi

old_pid="$(pgrep -x coreaudiod || true)"
run killall coreaudiod || true
new_pid=""
for _ in $(seq 1 50); do
    sleep 0.2
    new_pid="$(pgrep -x coreaudiod || true)"
    if [ -n "$new_pid" ] && [ "$new_pid" != "$old_pid" ]; then
        break
    fi
done

echo
if [ -n "$new_pid" ] && [ "$new_pid" != "$old_pid" ]; then
    echo "Core Audio restarted (pid ${old_pid:-none} -> $new_pid)."
else
    echo "Core Audio did not visibly restart; reboot to be sure the plug-in is unloaded."
fi
echo "Removed. The bundle is in your Trash ($trash); empty it whenever you like."
echo
echo "Check (no output = gone; Audio MIDI Setup no longer lists Roomtone Mic / Roomtone Output):"
echo "  system_profiler SPAudioDataType | grep -i 'Roomtone'"
