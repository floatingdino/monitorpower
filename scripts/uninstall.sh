#!/bin/bash
# Uninstall MonitorPower from this Mac from the terminal (also when the app is already gone).
#
#   scripts/uninstall.sh                      # shows the plan, asks, then does it
#   scripts/uninstall.sh --dry-run            # only shows what it would do; changes nothing, never uses sudo
#   scripts/uninstall.sh --keep-data          # keep profiles, measurements, targets and mic calibrations
#   scripts/uninstall.sh --keep-driver        # leave the audio driver installed
#   scripts/uninstall.sh --reset-permissions  # also run `tccutil reset All com.monitorpower.app`
#   scripts/uninstall.sh --yes                # don't ask
#
# What it does:
#   1. the audio driver: runs Driver/uninstall.sh (admin password; moves the driver to the Trash and
#      restarts Core Audio — all sound stops for a few seconds)
#   2. moves MonitorPower's files to your Trash (never deletes them):
#        ~/Library/Application Support/MonitorPower   (with --keep-data only app-settings.json,
#                                                      input-strips.json and AutoEqCache)
#        ~/Library/Caches/MonitorPower
#        ~/Library/Preferences/com.monitorpower.app.plist
#        ~/Library/Saved Application State/com.monitorpower.app.savedState
#   3. prints the remaining manual steps (delete the app, permissions).
# Quit MonitorPower first: the script stops if it is running.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
bundle_id="com.monitorpower.app"
dry_run=0; keep_data=0; keep_driver=0; reset_tcc=0; assume_yes=0

for arg in "$@"; do
    case "$arg" in
        -n|--dry-run) dry_run=1 ;;
        --keep-data) keep_data=1 ;;
        --keep-driver) keep_driver=1 ;;
        --reset-permissions) reset_tcc=1 ;;
        -y|--yes) assume_yes=1 ;;
        -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done

support="$HOME/Library/Application Support/MonitorPower"
caches="$HOME/Library/Caches/MonitorPower"
prefs="$HOME/Library/Preferences/$bundle_id.plist"
saved_state="$HOME/Library/Saved Application State/$bundle_id.savedState"
stamp="$(date +%Y%m%d-%H%M%S)"

# The items to move to the Trash, in order.
items=()
if [ "$keep_data" -eq 1 ]; then
    for f in app-settings.json input-strips.json AutoEqCache; do
        [ -e "$support/$f" ] && items+=("$support/$f")
    done
else
    [ -e "$support" ] && items+=("$support")
fi
for p in "$caches" "$prefs" "$saved_state"; do
    [ -e "$p" ] && items+=("$p")
done

# Move to the Trash: macOS 15+ ships /usr/bin/trash (Finder's "Put Back" works); otherwise mv into ~/.Trash.
to_trash() {
    local p="$1"
    if [ -x /usr/bin/trash ]; then
        /usr/bin/trash "$p"
    else
        mkdir -p "$HOME/.Trash"
        mv "$p" "$HOME/.Trash/$(basename "$p").$stamp"
    fi
}

echo "MonitorPower uninstall$([ "$dry_run" -eq 1 ] && echo ' (dry run: nothing will be changed)')"
echo

if pgrep -x MonitorPower >/dev/null 2>&1 || pgrep -x MonitorPowerApp >/dev/null 2>&1; then
    if [ "$dry_run" -eq 1 ]; then
        echo "Note: MonitorPower is running. Quit it (menu → Quit) before the real run."
        echo
    else
        echo "MonitorPower is running. Quit it first (menu bar icon → Quit), then run this again." >&2
        exit 1
    fi
fi

# --- 1. driver --------------------------------------------------------------------------------
driver_script="$here/../Driver/uninstall.sh"
[ -f "$driver_script" ] || driver_script="$here/uninstall-driver.sh"   # copy inside an app bundle
echo "1. Audio driver"
if [ "$keep_driver" -eq 1 ]; then
    echo "   kept (--keep-driver)"
elif [ ! -e /Library/Audio/Plug-Ins/HAL/MonitorPowerDevice.driver ] && [ ! -e /Library/Audio/Plug-Ins/HAL/.MonitorPowerDevice.driver.new ]; then
    echo "   not installed"
elif [ ! -f "$driver_script" ]; then
    echo "   installed, but Driver/uninstall.sh was not found next to this script. Remove it by hand:" >&2
    echo "     sudo mv /Library/Audio/Plug-Ins/HAL/MonitorPowerDevice.driver ~/.Trash/" >&2
    echo "     sudo killall coreaudiod" >&2
    exit 1
else
    echo "   installed: /Library/Audio/Plug-Ins/HAL/MonitorPowerDevice.driver (removed by $driver_script)"
fi

echo "2. Files moved to the Trash"
if [ "${#items[@]}" -eq 0 ]; then
    echo "   none found"
else
    for p in "${items[@]}"; do echo "   $p"; done
fi
if [ "$keep_data" -eq 1 ] && [ -d "$support" ]; then
    echo "   kept (--keep-data): profiles, measurements, targets and mic calibrations in $support"
fi
echo "3. Permissions: $([ "$reset_tcc" -eq 1 ] && echo "tccutil reset All $bundle_id" || echo 'left alone (see the end)')"
echo

if [ "$dry_run" -eq 1 ]; then
    if [ "$keep_driver" -eq 0 ] && [ -f "$driver_script" ]; then
        echo "Driver step, dry run:"
        bash "$driver_script" --dry-run | sed 's/^/   /'
        echo
    fi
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

status=0
if [ "$keep_driver" -eq 0 ] && [ -f "$driver_script" ]; then
    bash "$driver_script" --yes || { echo "The driver was not removed (see above)." >&2; status=1; }
fi
for p in "${items[@]+"${items[@]}"}"; do
    if to_trash "$p"; then echo "Moved to the Trash: $p"; else echo "Could not move to the Trash: $p" >&2; status=1; fi
done
if [ "$reset_tcc" -eq 1 ]; then
    tccutil reset All "$bundle_id" || status=1
fi

echo
echo "Remaining by hand:"
echo "  - Drag MonitorPower.app to the Trash (from Applications or wherever you keep it)."
[ "$reset_tcc" -eq 1 ] || {
    echo "  - Optional, reset its Microphone and System Audio Recording permissions:"
    echo "      tccutil reset All $bundle_id"
}
echo "  - If you turned on \"Open MonitorPower at login\": System Settings → General → Login Items."
echo "Check the driver is gone (no output = gone):"
echo "  system_profiler SPAudioDataType | grep -i 'MonitorPower'"
exit "$status"
