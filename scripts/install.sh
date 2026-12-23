#!/bin/bash
# Installs (or updates) Roomtone from a GitHub release.
#
#   curl -fsSL https://raw.githubusercontent.com/floatingdino/roomtone/main/scripts/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/floatingdino/roomtone/main/scripts/install.sh | bash -s -- --driver
#
# Options (after `bash -s --` when piped):
#   --version <x.y.z>  install this release instead of the latest one.
#   --dir <dir>        install into <dir> (default /Applications, or ~/Applications if /Applications isn't writable).
#   --driver           also install the optional audio driver ("Roomtone Mic"); it shows its plan, asks, and needs
#                      your admin password.
#   --no-open          don't open Roomtone afterwards.
#
# What it does: downloads Roomtone-<version>.zip and SHA256SUMS.txt from the release, checks the zip's SHA-256,
# checks the app's code signature, quits a running Roomtone, replaces <dir>/Roomtone.app and opens it.
#
# Why this avoids the "Apple could not verify…" message: Roomtone isn't notarised by Apple. macOS checks that only
# for files carrying the quarantine flag, which web browsers add to downloads; curl doesn't. Read this script before
# you run it: it's the thing you are trusting instead of Apple's check.
#
# Never uses sudo itself (the driver installer asks for it, only with --driver).
set -euo pipefail

# Everything runs inside main, so a download that stops half way through never runs a partial script.
main() {
    local repo="${ROOMTONE_REPO:-floatingdino/roomtone}"
    local version="" dir="" driver=0 open_app=1
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --version) version="${2:?--version needs a version, e.g. 0.1.0}"; shift 2 ;;
            --dir) dir="${2:?--dir needs a directory}"; shift 2 ;;
            --driver) driver=1; shift ;;
            --no-open) open_app=0; shift ;;
            -h|--help) sed -n '2,22p' "${BASH_SOURCE[0]:-$0}" 2>/dev/null || echo "See the comments at the top of scripts/install.sh"; return 0 ;;
            *) fail "unknown option: $1" ;;
        esac
    done

    [[ "$(uname -s)" == Darwin ]] || fail "Roomtone is a macOS app."
    local macos
    macos="$(sw_vers -productVersion)"
    version_at_least "$macos" 14.4 || fail "Roomtone needs macOS 14.4 or later (this Mac has $macos)."

    # Latest release: github.com/<repo>/releases/latest redirects to .../releases/tag/v<version>.
    if [[ -z "$version" ]]; then
        local url
        url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$repo/releases/latest")" \
            || fail "couldn't reach GitHub to find the latest release."
        [[ "$url" == */releases/tag/* ]] || fail "$repo has no published release yet."
        version="${url##*/releases/tag/}"
    fi
    version="${version#v}"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || fail "'$version' isn't a version number."
    local base="${ROOMTONE_DOWNLOAD_BASE:-https://github.com/$repo/releases/download/v$version}"

    if [[ -z "$dir" ]]; then
        if [[ -w /Applications ]]; then dir=/Applications; else dir="$HOME/Applications"; fi
    fi
    mkdir -p "$dir"
    [[ -w "$dir" ]] || fail "can't write to $dir. Try --dir \"\$HOME/Applications\"."

    local work
    work="$(mktemp -d "${TMPDIR:-/tmp}/roomtone-install.XXXXXX")"
    # shellcheck disable=SC2064  # expand now: $work is local
    trap "rm -rf '$work'" EXIT

    say "Downloading Roomtone $version"
    local zip="Roomtone-$version.zip"
    fetch "$base/SHA256SUMS.txt" "$work/SHA256SUMS.txt"
    fetch "$base/$zip" "$work/$zip"
    verify_sum "$work" "$zip"

    ditto -x -k "$work/$zip" "$work/app"
    local new="$work/app/Roomtone.app"
    [[ -d "$new" ]] || fail "$zip doesn't contain Roomtone.app."
    codesign --verify --strict --deep "$new" 2>/dev/null || fail "Roomtone.app's code signature doesn't verify; not installing it."
    local archs
    archs="$(lipo -archs "$new/Contents/MacOS/Roomtone" 2>/dev/null || true)"
    [[ " $archs " == *" $(uname -m) "* ]] || fail "this release is built for $archs only; this Mac is $(uname -m)."

    if pgrep -xq Roomtone; then
        say "Quitting the running Roomtone"
        osascript -e 'quit app "Roomtone"' >/dev/null 2>&1 || true
        local i
        for i in $(seq 1 20); do pgrep -xq Roomtone || break; sleep 0.5; done
        pgrep -xq Roomtone && fail "Roomtone is still running. Quit it (menu bar icon → Quit) and run this again."
    fi

    say "Installing into $dir"
    local dest="$dir/Roomtone.app" staged="$dir/.Roomtone.app.installing-$$"
    rm -rf "$staged"
    ditto "$new" "$staged"
    if [[ -d "$dest" ]]; then rm -rf "$dest"; fi
    mv "$staged" "$dest"
    local installed authority
    installed="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$dest/Contents/Info.plist" 2>/dev/null || echo "?")"
    authority="$(codesign -dvv "$dest" 2>&1 | sed -n 's/^Authority=//p' | head -1)"
    echo "Installed Roomtone $installed at $dest (signed: ${authority:-ad-hoc})."

    if [[ $driver == 1 ]]; then
        say "Downloading the audio driver"
        local dzip="Roomtone-Driver-$version.zip"
        fetch "$base/$dzip" "$work/$dzip"
        verify_sum "$work" "$dzip"
        ditto -x -k "$work/$dzip" "$work/driver"
        # The driver installer asks before it changes anything; give it the terminal, not this piped script.
        if [[ -r /dev/tty ]]; then
            bash "$work/driver/Roomtone-Driver-$version/install.sh" < /dev/tty
        else
            fail "the driver installer needs a terminal to ask for confirmation."
        fi
    fi

    if [[ $open_app == 1 ]]; then open "$dest"; fi
    echo
    echo "Done. Roomtone lives in the menu bar. To remove it later: Options → Settings → Uninstall Roomtone…"
    [[ $driver == 1 ]] || echo "The optional audio driver (processed microphone) wasn't installed; add --driver to install it."
}

say() { printf '==> %s\n' "$*"; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

fetch() { # fetch <url> <file>
    curl -fL --progress-bar --retry 3 -o "$2" "$1" || fail "download failed: $1"
}

verify_sum() { # verify_sum <dir> <file name>
    local line
    line="$(grep -E "^[0-9a-f]{64}  $(printf '%s' "$2" | sed 's/[.]/\\./g')$" "$1/SHA256SUMS.txt" || true)"
    [[ -n "$line" ]] || fail "SHA256SUMS.txt has no entry for $2."
    (cd "$1" && printf '%s\n' "$line" | shasum -a 256 -c --status) || fail "$2 doesn't match its SHA-256 in SHA256SUMS.txt; not installing it."
    echo "Checksum OK: $2"
}

version_at_least() { # version_at_least <have> <need>
    local have need i h n
    IFS=. read -r -a have <<< "$1"
    IFS=. read -r -a need <<< "$2"
    for i in 0 1 2; do
        h="${have[i]:-0}"; n="${need[i]:-0}"
        (( h > n )) && return 0
        (( h < n )) && return 1
    done
    return 0
}

main "$@"
