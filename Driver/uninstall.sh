#!/bin/bash
# Remove the MonitorPower virtual audio device (HAL plug-in).
#
#   Driver/uninstall.sh          # shows the plan, asks, then uses sudo (admin password)
#   Driver/uninstall.sh --yes    # same, without the question
#
# What it does (nothing until you confirm):
#   1. moves /Library/Audio/Plug-Ins/HAL/MonitorPowerDevice.driver to your Trash
#      (recoverable; also removes a leftover .MonitorPowerDevice.driver.new staging copy)
#   2. restarts Core Audio with `killall coreaudiod` (see install.sh for why not kickstart).
#      ALL audio stops for a few seconds. If a MonitorPower device was the default input or
#      output, macOS picks another device by itself.
#
# Idempotent: if nothing is installed it says so and exits 0.
set -euo pipefail

name="MonitorPowerDevice.driver"
hal="/Library/Audio/Plug-Ins/HAL"
dst="$hal/$name"
stage="$hal/.$name.new"
assume_yes=0

for arg in "$@"; do
    case "$arg" in
        -y|--yes) assume_yes=1 ;;
        -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done

as_root() { if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi; }
run() { echo "+ $*"; as_root "$@"; }

if [ ! -e "$dst" ] && [ ! -e "$stage" ]; then
    echo "MonitorPower virtual audio device is not installed ($dst not found). Nothing to do."
    exit 0
fi

user_name="${SUDO_USER:-$(id -un)}"
user_home="$(dscl . -read "/Users/$user_name" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
trash="${user_home:-$HOME}/.Trash"
stamp="$(date +%Y%m%d-%H%M%S)"

echo "MonitorPower virtual audio device: uninstall"
echo
echo "Commands that will run (with sudo):"
[ -e "$dst" ] && echo "  mv '$dst' '$trash/$name.$stamp'   # recoverable from the Trash"
[ -e "$stage" ] && echo "  mv '$stage' '$trash/$name.new.$stamp'"
echo "  killall coreaudiod"
echo
echo "WARNING: restarting Core Audio interrupts ALL audio for a few seconds."
echo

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
