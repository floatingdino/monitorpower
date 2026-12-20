#!/bin/bash
# Install the Roomtone virtual audio device (HAL plug-in) for all users.
#
#   Driver/install.sh          # shows the plan, asks, then uses sudo (admin password)
#   Driver/install.sh --yes    # same, without the question
#
# What it does (nothing until you confirm):
#   1. checks Driver/build/RoomtoneDevice.driver exists and its signature verifies
#   2. copies it to /Library/Audio/Plug-Ins/HAL/RoomtoneDevice.driver
#      (staged next to it, owner root:wheel, mode u=rwX,go=rX, then moved into place;
#      a previous copy is moved to your Trash, not deleted)
#   3. restarts Core Audio with `killall coreaudiod` (launchd relaunches it on demand).
#      Apple, macOS 14.4 release notes (Core Audio): "using launchctl kickstart -k is no
#      longer permitted for critical system processes ... it is recommended to use kill".
#      ALL audio on the Mac stops for a few seconds; apps that were playing or recording
#      may need to be restarted. Default devices, volumes and sample rates are not changed.
#
# Idempotent: if the identical bundle is already installed it says so and does nothing.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
name="RoomtoneDevice.driver"
src="$here/build/$name"
hal="/Library/Audio/Plug-Ins/HAL"
dst="$hal/$name"
stage="$hal/.$name.new"
assume_yes=0
# The driver as it was named before the rename from MonitorPower. Both must not be loaded together
# (same plug-in factory), so an install moves the old one to the Trash.
legacy_name="MonitorPowerDevice.driver"
legacy_dst="$hal/$legacy_name"
legacy_ok=0
if [ -d "$legacy_dst" ] && [ ! -L "$legacy_dst" ] && \
   [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$legacy_dst/Contents/Info.plist" 2>/dev/null || true)" = "com.monitorpower.driver" ]; then
    legacy_ok=1
fi

for arg in "$@"; do
    case "$arg" in
        -y|--yes) assume_yes=1 ;;
        -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done

as_root() { if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi; }
run() { echo "+ $*"; as_root "$@"; }

# --- preflight (no changes) ---------------------------------------------------------------
if [ ! -d "$src" ]; then
    echo "Not built yet: $src"
    echo "Run: $here/build.sh"
    exit 1
fi
if ! codesign --verify --strict "$src" 2>/dev/null; then
    echo "Signature check failed for $src; rebuild with $here/build.sh"
    exit 1
fi
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$src/Contents/Info.plist")"
if [ "$bundle_id" != "com.roomtone.driver" ]; then
    echo "Unexpected bundle identifier '$bundle_id' in $src"
    exit 1
fi

if [ "$legacy_ok" -eq 0 ] && [ -d "$dst" ] && diff -rq "$src" "$dst" >/dev/null 2>&1; then
    echo "Roomtone virtual audio device is already installed and identical:"
    echo "  $dst"
    echo "Nothing to do."
    exit 0
fi

user_name="${SUDO_USER:-$(id -un)}"
user_home="$(dscl . -read "/Users/$user_name" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
trash="${user_home:-$HOME}/.Trash"
stamp="$(date +%Y%m%d-%H%M%S)"

echo "Roomtone virtual audio device: install"
echo
echo "Source:      $src"
codesign -dv "$src" 2>&1 | grep -E "^(Identifier|Format|Signature)=" | sed 's/^/             /'
echo "Destination: $dst"
echo
echo "Commands that will run (with sudo):"
[ -d "$stage" ] && echo "  rm -rf '$stage'                      # leftover from an interrupted install"
echo "  mkdir -p '$hal'"
echo "  cp -R '$src' '$stage'"
echo "  chown -R root:wheel '$stage'"
echo "  chmod -R u=rwX,go=rX '$stage'"
if [ -d "$dst" ]; then
    echo "  mv '$dst' '$trash/$name.$stamp'   # previous version, recoverable"
fi
[ "$legacy_ok" -eq 1 ] && echo "  mv '$legacy_dst' '$trash/$legacy_name.$stamp'   # the driver from before the rename, recoverable"
echo "  mv '$stage' '$dst'"
echo "  killall coreaudiod"
echo
echo "Effect: adds 'Roomtone Mic' (input) and 'Roomtone Output' (output) to every"
echo "app's device list, plus two hidden helper devices. Nothing is selected as default."
echo "WARNING: restarting Core Audio interrupts ALL audio for a few seconds."
echo

if [ "$assume_yes" -ne 1 ]; then
    read -r -p "Proceed? [y/N] " answer
    case "$answer" in
        y|Y|yes|YES) ;;
        *) echo "Cancelled. Nothing was changed."; exit 1 ;;
    esac
fi

# --- install ---------------------------------------------------------------------------------
if [ -d "$stage" ]; then run rm -rf "$stage"; fi
run mkdir -p "$hal"
run cp -R "$src" "$stage"
run chown -R root:wheel "$stage"
run chmod -R u=rwX,go=rX "$stage"
if [ -d "$dst" ]; then
    mkdir -p "$trash" 2>/dev/null || true
    run mv "$dst" "$trash/$name.$stamp"
    run chown -R "$user_name" "$trash/$name.$stamp"
fi
if [ "$legacy_ok" -eq 1 ]; then
    mkdir -p "$trash" 2>/dev/null || true
    run mv "$legacy_dst" "$trash/$legacy_name.$stamp"
    run chown -R "$user_name" "$trash/$legacy_name.$stamp"
fi
run mv "$stage" "$dst"

old_pid="$(pgrep -x coreaudiod || true)"
run killall coreaudiod || true

# launchd starts coreaudiod again as soon as any client asks for it (it is a MachServices
# daemon, and system clients reconnect immediately). Wait up to 10 s for a new pid.
new_pid=""
for _ in $(seq 1 50); do
    sleep 0.2
    new_pid="$(pgrep -x coreaudiod || true)"
    if [ -n "$new_pid" ] && [ "$new_pid" != "$old_pid" ]; then
        break
    fi
done

echo
if [ -n "${new_pid:-}" ] && [ "$new_pid" != "$old_pid" ]; then
    echo "Core Audio restarted (pid ${old_pid:-none} -> $new_pid)."
else
    echo "Core Audio did not visibly restart; if the devices don't appear, reboot."
fi
echo "Installed: $dst"
echo
echo "Check:"
echo "  system_profiler SPAudioDataType | grep -A8 'Roomtone'"
echo "  log show --last 2m --predicate 'process == \"coreaudiod\" OR process BEGINSWITH \"Core Audio Driver\"' | grep -i roomtone"
echo "Uninstall: $here/uninstall.sh"
