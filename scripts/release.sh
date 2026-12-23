#!/bin/bash
# Builds the downloadable artefacts for one Roomtone release into dist/release/<version>/.
#
#   scripts/release.sh <version> [--dry-run] [--sign <identity>] [--notarize <keychain-profile>]
#                                [--skip-tests] [--no-dmg] [--no-verify] [--output <dir>] [--scratch-path <dir>]
#                                [--publish]
#
#   <version>            must equal the VERSION file (semver, e.g. 0.1.0) and have a "## [<version>] - <date>"
#                        section in CHANGELOG.md.
#   --dry-run            run the checks and print the plan; builds and changes nothing.
#   --sign <identity>    signing identity: its name or its SHA-1 (hardened runtime + timestamp + the entitlements,
#                        via scripts/bundle.sh). Either a Developer ID Application identity, or Roomtone's
#                        self-signed one (scripts/make-signing-identity.sh; give its SHA-1, because codesign only
#                        finds an untrusted certificate by hash). Default: ad-hoc ("-").
#   --notarize <profile> notarise with `xcrun notarytool submit --keychain-profile <profile> --wait`, then staple.
#                        Needs a Developer ID identity in --sign. RT_NOTARY_KEYCHAIN=<path> picks a non-default keychain (CI).
#   --skip-tests         don't run `swift test` (CI runs it as its own step first).
#   --no-dmg             zip only.
#   --no-verify          skip scripts/verify-bundle.sh (it runs the app binary headless with --list-targets).
#   --output <dir>       base output directory (default dist/release); artefacts go to <dir>/<version>/.
#   --scratch-path <dir> SwiftPM scratch path for the release build (default .build-release).
#   --publish            after building: asks you to type the version, then creates an annotated tag v<version>,
#                        pushes that tag to origin and creates a DRAFT GitHub release with `gh`. Nothing is pushed,
#                        tagged or published without this flag.
#
# Artefacts (see docs/releasing.md):
#   Roomtone-<v>.zip          the app (ditto -c -k --keepParent)
#   Roomtone-<v>.dmg          the app, an Applications link and the optional driver installer folder
#   Roomtone-Driver-<v>.zip   optional audio driver: install.sh, uninstall.sh, build/RoomtoneDevice.driver
#   SHA256SUMS.txt, RELEASE_NOTES.md
#
# scripts/bundle.sh always writes dist/Roomtone.app; an existing dist/Roomtone.app is moved aside first and
# put back afterwards. Never installs the driver, never uses sudo, never launches the app UI.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION=""
DRY=0
IDENTITY="-"
NOTARY_PROFILE=""
SKIP_TESTS=0
MAKE_DMG=1
VERIFY=1
PUBLISH=0
OUT_BASE="$ROOT/dist/release"
SCRATCH="$ROOT/.build-release"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY=1; shift ;;
        --sign) IDENTITY="${2:?--sign needs an identity}"; shift 2 ;;
        --notarize) NOTARY_PROFILE="${2:?--notarize needs a keychain profile}"; shift 2 ;;
        --skip-tests) SKIP_TESTS=1; shift ;;
        --no-dmg) MAKE_DMG=0; shift ;;
        --no-verify) VERIFY=0; shift ;;
        --output) OUT_BASE="${2:?}"; shift 2 ;;
        --scratch-path) SCRATCH="${2:?}"; shift 2 ;;
        --publish) PUBLISH=1; shift ;;
        -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
        -*) echo "unknown option: $1" >&2; exit 64 ;;
        *) [[ -z "$VERSION" ]] || { echo "only one version argument" >&2; exit 64; }; VERSION="$1"; shift ;;
    esac
done
[[ -n "$VERSION" ]] || { sed -n '2,6p' "$0" >&2; exit 64; }
VERSION="${VERSION#v}"
# codesign finds an untrusted (self-signed) identity only by its SHA-1, which find-identity prints in upper case.
[[ "$IDENTITY" =~ ^[0-9a-fA-F]{40}$ ]] && IDENTITY="$(printf '%s' "$IDENTITY" | tr '[:lower:]' '[:upper:]')"

OUT="$OUT_BASE/$VERSION"
APP_NAME=Roomtone
DRIVER_NAME=RoomtoneDevice.driver
ZIP="$APP_NAME-$VERSION.zip"
DMG="$APP_NAME-$VERSION.dmg"
DRIVER_DIR="$APP_NAME-Driver-$VERSION"
DRIVER_ZIP="$DRIVER_DIR.zip"
TAG="v$VERSION"

say() { echo "==> $*"; }
problems=0
check() { # check <ok?> <message>
    if [[ "$1" == 1 ]]; then echo "  ok   $2"; else echo "  FAIL $2"; problems=$((problems + 1)); fi
}
die() { echo "error: $*" >&2; exit 1; }

# --- checks (same in dry-run and real runs) -------------------------------------------------------
say "Checks for $APP_NAME $VERSION"
semver='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?$'
[[ "$VERSION" =~ $semver ]] && ok=1 || ok=0
check "$ok" "version '$VERSION' is semver"

file_version="$(tr -d '[:space:]' < VERSION 2>/dev/null || true)"
[[ "$file_version" == "$VERSION" ]] && ok=1 || ok=0
check "$ok" "VERSION file says '$file_version'"

changelog_line="$(grep -E "^## \[$(printf '%s' "$VERSION" | sed 's/[.]/\\./g')\]" CHANGELOG.md 2>/dev/null | head -1 || true)"
[[ -n "$changelog_line" ]] && ok=1 || ok=0
check "$ok" "CHANGELOG.md has a section for $VERSION${changelog_line:+ ($changelog_line)}"
if [[ -n "$changelog_line" ]]; then
    [[ "$changelog_line" =~ \ -\ [0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && ok=1 || ok=0
    check "$ok" "CHANGELOG.md section for $VERSION is dated (YYYY-MM-DD, not TBD)"
fi

dirty="$(git status --porcelain 2>/dev/null || echo '?? not a git checkout')"
[[ -z "$dirty" ]] && ok=1 || ok=0
check "$ok" "working tree is clean$([[ -n "$dirty" ]] && echo " ($(echo "$dirty" | wc -l | tr -d ' ') changed/untracked paths)")"

head_sha="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null 2>&1; then
    tag_sha="$(git rev-parse "$TAG^{commit}")"
    [[ "$tag_sha" == "$head_sha" ]] && ok=1 || ok=0
    check "$ok" "tag $TAG already exists and points at HEAD"
else
    echo "  --   tag $TAG does not exist yet$([[ $PUBLISH == 1 ]] && echo " (--publish will create it)")"
fi

# SIGN_KIND: adhoc, developer-id or self-signed. Without -v, find-identity also lists untrusted identities.
SIGN_KIND=adhoc
SIGN_NAME=""
if [[ "$IDENTITY" != "-" ]]; then
    identity_line="$(security find-identity -p codesigning 2>/dev/null | grep -F -- "$IDENTITY" | head -1 || true)"
    [[ -n "$identity_line" ]] && ok=1 || ok=0
    check "$ok" "signing identity '$IDENTITY' is in the keychain search list"
    SIGN_NAME="$(printf '%s' "$identity_line" | sed -nE 's/^ *[0-9]+\) [0-9A-F]{40} "(.*)".*$/\1/p')"
    if [[ "$SIGN_NAME" == "Developer ID Application:"* ]]; then SIGN_KIND=developer-id; else SIGN_KIND=self-signed; fi
fi
case "$SIGN_KIND" in
    adhoc) SIGN_DESC="ad-hoc (not notarised)"; NOTES_SIGNED=" (ad-hoc signed)" ;;
    self-signed) SIGN_DESC="self-signed \"$SIGN_NAME\" (not notarised)"
                 NOTES_SIGNED=" (signed with Roomtone's own self-signed certificate, not an Apple Developer ID)" ;;
    *) SIGN_DESC="$SIGN_NAME"; NOTES_SIGNED="" ;;
esac
if [[ -n "$NOTARY_PROFILE" ]]; then
    [[ "$SIGN_KIND" == developer-id ]] && ok=1 || ok=0
    check "$ok" "--notarize has a Developer ID Application identity (--sign)"
fi
command -v cmake >/dev/null && ok=1 || ok=0
check "$ok" "cmake available (driver build)"
command -v hdiutil >/dev/null && command -v ditto >/dev/null && ok=1 || ok=0
check "$ok" "ditto and hdiutil available"
if [[ $PUBLISH == 1 ]]; then
    command -v gh >/dev/null && ok=1 || ok=0
    check "$ok" "gh available (--publish)"
fi

build_number="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
commit="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
driver_cmake_version="$(sed -nE 's/^project\(RoomtoneDevice VERSION ([0-9.]+).*/\1/p' Driver/CMakeLists.txt | head -1)"
echo "  --   driver version ${driver_cmake_version:-unknown} (its own version, set in Driver/CMakeLists.txt; see docs/releasing.md)"

echo
say "Plan"
echo "  version $VERSION, build $build_number, commit $commit"
case "$SIGN_KIND" in
    adhoc) echo "  signing: ad-hoc (Gatekeeper will warn users; permissions reset with every update)" ;;
    developer-id) echo "  signing: $SIGN_NAME, hardened runtime" ;;
    self-signed) echo "  signing: ${SIGN_NAME:-$IDENTITY} (self-signed, $IDENTITY), hardened runtime; Gatekeeper will warn users" ;;
esac
echo "  notarise: $([[ -n $NOTARY_PROFILE ]] && echo "yes, keychain profile '$NOTARY_PROFILE'" || echo no)"
echo "  1. $([[ $SKIP_TESTS == 1 ]] && echo "(skipped) swift test" || echo "swift test")"
echo "  2. scripts/bundle.sh --release --scratch-path $SCRATCH --sign $IDENTITY   (dist/Roomtone.app is moved aside and restored)"
echo "  3. $([[ $VERIFY == 1 ]] && echo "scripts/verify-bundle.sh --app <staged app>" || echo "(skipped) verify-bundle")"
echo "  4. Driver/build.sh   (Release, universal, ctest) → Driver/build/$DRIVER_NAME"
echo "  5. $OUT/"
echo "       $ZIP"
[[ $MAKE_DMG == 1 ]] && echo "       $DMG"
echo "       $DRIVER_ZIP"
echo "       SHA256SUMS.txt"
echo "       RELEASE_NOTES.md"
if [[ $PUBLISH == 1 ]]; then
    echo "  6. after you type the version: git tag -a $TAG, git push origin $TAG, gh release create $TAG --draft"
else
    echo "  6. no tag, no push, no GitHub release (pass --publish for that)"
fi
echo

if [[ $problems -gt 0 ]]; then
    if [[ $DRY == 1 ]]; then echo "Dry run: $problems check(s) would stop a real run."; exit 1; fi
    die "$problems check(s) failed; nothing was built"
fi
if [[ $DRY == 1 ]]; then echo "Dry run: all checks pass; nothing was built."; exit 0; fi

# --- build ---------------------------------------------------------------------------------------
STAGE="$OUT/.stage"
rm -rf "$OUT"
mkdir -p "$STAGE"

if [[ $SKIP_TESTS == 0 ]]; then
    say "swift test"
    swift test
fi

# bundle.sh always writes dist/Roomtone.app (+ dist/Roomtone.entitlements). Keep the user's copy.
DIST="$ROOT/dist"
BACKUP=""
restore_dist() {
    if [[ -n "$BACKUP" && -d "$BACKUP" ]]; then
        rm -rf "$DIST/$APP_NAME.app"
        mv "$BACKUP" "$DIST/$APP_NAME.app"
        echo "Restored the previous dist/$APP_NAME.app"
        BACKUP=""
    fi
}
trap restore_dist EXIT
if [[ -d "$DIST/$APP_NAME.app" ]]; then
    BACKUP="$DIST/.$APP_NAME.app.before-release-$$"
    mv "$DIST/$APP_NAME.app" "$BACKUP"
    echo "Moved the existing dist/$APP_NAME.app aside to $BACKUP (put back when this script exits)"
fi

say "Bundle the app (release)"
"$ROOT/scripts/bundle.sh" --release --scratch-path "$SCRATCH" --sign "$IDENTITY"
APP="$STAGE/$APP_NAME.app"
ditto "$DIST/$APP_NAME.app" "$APP"
ENTITLEMENTS="$STAGE/$APP_NAME.entitlements"
cp "$DIST/$APP_NAME.entitlements" "$ENTITLEMENTS"
rm -rf "$DIST/$APP_NAME.app"
restore_dist

sign_app() { # same arguments as scripts/bundle.sh
    local args=(--force --options runtime --entitlements "$ENTITLEMENTS" --sign "$IDENTITY")
    [[ "$IDENTITY" != "-" ]] && args+=(--timestamp)
    codesign "${args[@]}" "$1"
    codesign --verify --strict --deep "$1"
}

# bundle.sh takes CFBundleShortVersionString from the latest git tag. Before the tag exists, stamp VERSION in.
PLIST="$APP/Contents/Info.plist"
built_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
if [[ "$built_version" != "$VERSION" ]]; then
    echo "Stamping CFBundleShortVersionString $built_version -> $VERSION and re-signing"
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$PLIST"
    sign_app "$APP"
fi
app_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
app_commit="$(/usr/libexec/PlistBuddy -c 'Print :RTGitCommit' "$PLIST" 2>/dev/null || echo unknown)"
app_archs="$(lipo -archs "$APP/Contents/MacOS/$APP_NAME" 2>/dev/null || echo unknown)"

if [[ $VERIFY == 1 ]]; then
    say "Verify the bundle"
    "$ROOT/scripts/verify-bundle.sh" --app "$APP"
fi

say "Build the driver"
"$ROOT/Driver/build.sh"
DRIVER_SRC="$ROOT/Driver/build/$DRIVER_NAME"
[[ -d "$DRIVER_SRC" ]] || die "driver build produced no $DRIVER_SRC"
DRV="$STAGE/$DRIVER_DIR"
mkdir -p "$DRV/build"
ditto "$DRIVER_SRC" "$DRV/build/$DRIVER_NAME"
cp "$ROOT/Driver/install.sh" "$ROOT/Driver/uninstall.sh" "$DRV/"
chmod 755 "$DRV/install.sh" "$DRV/uninstall.sh"
if [[ "$IDENTITY" != "-" ]]; then
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$DRV/build/$DRIVER_NAME"
fi
codesign --verify --strict "$DRV/build/$DRIVER_NAME"
driver_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$DRV/build/$DRIVER_NAME/Contents/Info.plist")"
cat > "$DRV/README.txt" <<TXT
Roomtone virtual audio device (optional), driver version $driver_version, from Roomtone $VERSION.

You only need this for the processed microphone ("Roomtone Mic"). Playback correction works without it.

Install (asks for your admin password; restarting Core Audio interrupts all sound for a few seconds):
    cd "<this folder>"
    xattr -dr com.apple.quarantine .      # only for a download that is not notarised, see below
    bash install.sh

Uninstall:
    bash uninstall.sh

install.sh expects the driver at build/$DRIVER_NAME next to it; keep the folder layout as it is.
The app's Options window also has an Uninstall section.
Signing of this copy: $SIGN_DESC
TXT

notarize() { # notarize <file to submit>
    local extra=()
    [[ -n "${RT_NOTARY_KEYCHAIN:-}" ]] && extra=(--keychain "$RT_NOTARY_KEYCHAIN")
    xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" ${extra[@]+"${extra[@]}"} --wait --timeout 1h \
        | tee "$STAGE/notary-$(basename "$1").log"
    grep -q "status: Accepted" "$STAGE/notary-$(basename "$1").log" || die "notarisation of $(basename "$1") was not accepted (see the log above; xcrun notarytool log <id> --keychain-profile $NOTARY_PROFILE)"
}

if [[ -n "$NOTARY_PROFILE" ]]; then
    say "Notarise the app and the driver"
    (cd "$STAGE" && ditto -c -k --keepParent "$APP_NAME.app" notarize-app.zip)
    notarize "$STAGE/notarize-app.zip"
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
    (cd "$DRV/build" && ditto -c -k --keepParent "$DRIVER_NAME" "$STAGE/notarize-driver.zip")
    notarize "$STAGE/notarize-driver.zip"
    # stapler may not accept a .driver bundle; Gatekeeper then fetches the ticket online.
    xcrun stapler staple "$DRV/build/$DRIVER_NAME" || echo "warning: could not staple the driver bundle; its ticket is online only"
    rm -f "$STAGE"/notarize-*.zip
fi

say "Package"
(cd "$STAGE" && ditto -c -k --keepParent "$APP_NAME.app" "$OUT/$ZIP")
(cd "$STAGE" && ditto -c -k --keepParent "$DRIVER_DIR" "$OUT/$DRIVER_ZIP")

if [[ $MAKE_DMG == 1 ]]; then
    DMGROOT="$STAGE/dmg"
    mkdir -p "$DMGROOT"
    ditto "$APP" "$DMGROOT/$APP_NAME.app"
    ln -s /Applications "$DMGROOT/Applications"
    ditto "$DRV" "$DMGROOT/Audio Driver (optional)"
    cat > "$DMGROOT/Read Me.txt" <<TXT
Roomtone $VERSION

1. Drag Roomtone to Applications, then open it from there.
2. The audio driver is optional (processed microphone only). See "Audio Driver (optional)/README.txt".

Help, known issues and how to open an app macOS warns about:
https://github.com/floatingdino/roomtone/releases/tag/$TAG
TXT
    created=0
    for attempt in 1 2 3; do
        if hdiutil create -volname "$APP_NAME $VERSION" -srcfolder "$DMGROOT" -fs HFS+ -format UDZO -ov "$OUT/$DMG"; then
            created=1; break
        fi
        echo "hdiutil create failed (attempt $attempt); retrying"; sleep 3
    done
    [[ $created == 1 ]] || die "hdiutil could not create $DMG"
    if [[ "$IDENTITY" != "-" ]]; then
        codesign --force --timestamp --sign "$IDENTITY" "$OUT/$DMG"
    fi
    if [[ -n "$NOTARY_PROFILE" ]]; then
        notarize "$OUT/$DMG"
        xcrun stapler staple "$OUT/$DMG"
    fi
    hdiutil verify "$OUT/$DMG" >/dev/null
fi

say "Checksums"
sums=("$ZIP" "$DRIVER_ZIP")
[[ $MAKE_DMG == 1 ]] && sums+=("$DMG")
(cd "$OUT" && shasum -a 256 "${sums[@]}" > SHA256SUMS.txt && cat SHA256SUMS.txt)

say "Release notes"
NOTES="$OUT/RELEASE_NOTES.md"
{
    # The changelog section, without the link references and without leading/trailing blank lines.
    awk -v head="## [$VERSION]" '
        index($0, head) == 1 { on = 1; next }
        on && /^## \[/ { exit }
        on && /^\[[^]]+\]: / { next }
        on && /^[[:space:]]*$/ { if (started) blanks++; next }
        on { while (blanks > 0) { print ""; blanks-- } print; started = 1 }
    ' CHANGELOG.md
    echo
    echo "### Downloads"
    echo
    echo "- \`$ZIP\`: the app. Unzip and move Roomtone to Applications."
    [[ $MAKE_DMG == 1 ]] && echo "- \`$DMG\`: the app plus the optional audio driver installer, as a disk image."
    echo "- \`$DRIVER_ZIP\`: the optional audio driver (\"Roomtone Mic\"), only needed for the processed microphone. Run \`bash install.sh\` in Terminal; it asks for your admin password."
    echo
    echo "Requires macOS 14.4 or later on $( [[ "$app_archs" == *x86_64* ]] && echo "Apple silicon or Intel" || echo "Apple silicon ($app_archs)" )."
    echo
    echo "### Opening the app"
    echo
    if [[ -n "$NOTARY_PROFILE" ]]; then
        echo "This build is signed with a Developer ID and notarised by Apple, so it opens normally."
    else
        echo "This build is **not notarised**$NOTES_SIGNED. The easiest way to install it is the installer script, which downloads this release, checks it against \`SHA256SUMS.txt\` and puts Roomtone in Applications without the macOS warning:"
        echo
        echo '```bash'
        echo "curl -fsSL https://raw.githubusercontent.com/floatingdino/roomtone/main/scripts/install.sh | bash -s -- --version $VERSION"
        echo '```'
        echo
        echo "If you download the zip or disk image in a browser instead, macOS will refuse to open Roomtone the first time. To open it anyway: try to open Roomtone once, then go to **System Settings → Privacy & Security**, scroll down to the message about Roomtone and click **Open Anyway**, then confirm."
        echo
        if [[ "$SIGN_KIND" == self-signed ]]; then
            echo "Microphone and System Audio Recording permissions carry over to later Roomtone releases signed with the same certificate (SHA-1 \`$IDENTITY\`)."
        else
            echo "Microphone and System Audio Recording permissions may have to be granted again after installing a new build."
        fi
    fi
    echo
    echo "Verify a download with \`shasum -a 256 -c SHA256SUMS.txt\` in the download folder."
    echo
    echo "<sub>Build $app_build, commit $app_commit; driver $driver_version.</sub>"
} > "$NOTES"
cat "$NOTES"

rm -rf "$STAGE"
echo
say "Done: $OUT"
ls -l "$OUT"

# --- publish (explicit only) ----------------------------------------------------------------------
if [[ $PUBLISH == 1 ]]; then
    echo
    echo "About to: create the annotated tag $TAG at $commit, push it to origin, and create a DRAFT GitHub release"
    echo "with the files above. Pushing the tag also starts the release workflow on GitHub; it sees the existing"
    echo "release and does not replace its files."
    read -r -p "Type the version ($VERSION) to continue, anything else to stop: " answer
    [[ "$answer" == "$VERSION" ]] || { echo "Stopped. Nothing was tagged, pushed or published."; exit 0; }
    if ! git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
        git tag -a "$TAG" -m "$APP_NAME $VERSION"
    fi
    git push origin "$TAG"
    assets=("$OUT/$ZIP" "$OUT/$DRIVER_ZIP" "$OUT/SHA256SUMS.txt")
    [[ $MAKE_DMG == 1 ]] && assets+=("$OUT/$DMG")
    prerelease=()
    [[ "$VERSION" == *-* ]] && prerelease=(--prerelease)
    gh release create "$TAG" "${assets[@]}" --draft --verify-tag --title "$APP_NAME $VERSION" \
        --notes-file "$NOTES" ${prerelease[@]+"${prerelease[@]}"}
    echo "Draft release created. Review it on GitHub and click Publish when ready."
fi
