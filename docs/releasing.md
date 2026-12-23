# Releasing Roomtone (T65)

How downloadable builds get onto <https://github.com/floatingdino/roomtone/releases>, the page the app's
Options → Settings → About "Check for updates…" link opens.

Pieces:

| File | Role |
|---|---|
| `VERSION` | The release version (semver, e.g. `0.1.0`). The only place it is written by hand. |
| `CHANGELOG.md` | [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Each release needs a dated `## [x.y.z] - YYYY-MM-DD` section; it becomes the release notes. |
| `scripts/release.sh` | Local build of all artefacts into `dist/release/<version>/`. Publishes only with `--publish`. |
| `scripts/install.sh` | The one-line installer users run (`curl … \| bash`): downloads a release, checks its SHA-256, installs it without the Gatekeeper block. |
| `scripts/make-signing-identity.sh` | Creates the self-signed release certificate (once) and can store it as workflow secrets. |
| `.github/workflows/release.yml` | On a pushed `v*` tag: test, build the same artefacts on a GitHub macOS runner, create a **draft** release. Manual runs are dry runs. |
| `.github/workflows/ci.yml` | Build, test, driver build and bundle check on pushes and pull requests to `main`. |
| `.github/ISSUE_TEMPLATE/` | The form behind the app's "Report an issue…" link (version, macOS, Mac, interface, driver). |

Nothing in this repository has been pushed, tagged or published. Read [Before the first public
release](#before-the-first-public-release) first: there are open blockers.

## Versions

- **App version** = `VERSION`. The tag is `v<VERSION>`. `CFBundleShortVersionString` is the version;
  `CFBundleVersion` (the build number) is the commit count (`git rev-list --count HEAD`), and `RTGitCommit` is the short
  commit hash. The About section shows "0.1.0 (57)".
  `scripts/bundle.sh` currently takes the short version from the latest git tag; `release.sh` checks the built
  Info.plist and, when the tag doesn't exist yet, stamps `VERSION` in and re-signs the copy it packages.
- **Driver version** is the driver's own semver in `Driver/CMakeLists.txt` (`project(RoomtoneDevice VERSION …)`),
  compiled into the driver and used by the app to detect an outdated driver (T64). It changes only when the driver
  changes; bump it then and say "reinstall the driver" in the changelog. The release notes print it.
- Pre-releases: `0.2.0-beta.1` style versions become GitHub pre-releases.
- The CI checkout uses full history (`fetch-depth: 0`) so the build number matches a local build of the same commit.

## Artefacts

`dist/release/<version>/` (git-ignored, under `dist/`):

| File | Contents |
|---|---|
| `Roomtone-<v>.zip` | `Roomtone.app`, made with `ditto -c -k --keepParent` (keeps the signature and permissions). |
| `Roomtone-<v>.dmg` | `hdiutil` UDZO image: `Roomtone.app`, an `Applications` link, `Audio Driver (optional)/` (the driver folder below) and `Read Me.txt`. |
| `Roomtone-Driver-<v>.zip` | Folder `Roomtone-Driver-<v>/` with `install.sh`, `uninstall.sh`, `build/RoomtoneDevice.driver`, `README.txt`. The `build/` sub-folder is where `Driver/install.sh` looks for the bundle, so the scripts ship unmodified. |
| `SHA256SUMS.txt` | `shasum -a 256` of the three downloads. Check with `shasum -a 256 -c SHA256SUMS.txt`. |
| `RELEASE_NOTES.md` | The changelog section, a download list, the minimum macOS / architecture, an "Opening the app" paragraph matching how the build was signed, and the build number, commit and driver version. |

Why the driver is separate: it is optional (processed microphone only), needs an admin password, and restarts Core
Audio. Keeping it out of the app zip means a normal download never contains anything that touches the system; the
DMG carries it for people who prefer one download.

The app binary is built for the build machine's architecture (`swift build` in `scripts/bundle.sh`), so releases
from an Apple-silicon Mac or the `macos-26` runner are **Apple silicon only**. The driver is universal. A universal
app would need `--arch arm64 --arch x86_64` in `bundle.sh`'s `swift build` call.

## Cutting a release

1. Make sure `main` is what you want to ship and `swift test` passes.
2. Set the version: edit `VERSION` (e.g. `0.1.0`).
3. In `CHANGELOG.md`, move the `Unreleased` entries into `## [0.1.0] - 2026-12-05` (today's date, not `TBD`), and
   update the compare links at the bottom. Commit both files.
4. Dry run: `scripts/release.sh 0.1.0 --dry-run`. It checks semver, `VERSION`, the dated changelog section, a clean
   tree, an existing tag (must point at HEAD), the signing identity, `cmake`, `ditto`/`hdiutil`, and prints the plan.
5. Build. Pick one route:
   - **On GitHub (recommended once the repo is pushed).** Push `main`, then `git tag -a v0.1.0 -m "Roomtone 0.1.0"`
     and `git push origin v0.1.0`. The Release workflow tests, builds, and creates a **draft** release with the
     artefacts. To rehearse without a tag: Actions → Release → Run workflow, version `0.1.0` (dry run; the files are
     kept as a workflow artifact for 7 days).
   - **Locally.** `scripts/release.sh 0.1.0` (ad-hoc) or
     `scripts/release.sh 0.1.0 --sign "Developer ID Application: Name (TEAMID)" --notarize roomtone-notary`.
     Add `--publish` to have it ask you to type the version, then tag, push the tag and create a draft release with
     `gh`. The tag push also starts the workflow, which sees the existing release and leaves its files alone.
6. Open the draft on GitHub, check the notes and files (download the zip on another Mac if you can), and click
   **Publish release**.

Local-build notes:

- `scripts/bundle.sh` always writes `dist/Roomtone.app`. `release.sh` moves an existing one aside first and puts it
  back when it finishes, so your day-to-day signed build survives. The release build uses its own SwiftPM scratch
  directory (`.build-release`).
- `Driver/build.sh` builds into `Driver/build/` (the same place `Driver/install.sh` installs from), so after a release
  build that folder holds the release driver.
- `--skip-tests` skips `swift test` (the workflow runs it as a separate step). `--no-verify` skips
  `scripts/verify-bundle.sh`, which runs the bundled binary headless with `--list-targets` in safe mode.

## Signing and notarisation

| Mode | How | What users see |
|---|---|---|
| Ad-hoc (default) | `codesign -s -`, hardened runtime, audio-input entitlement (what `bundle.sh` does) | macOS blocks the first open of a browser download; see below. Permissions reset with every update. |
| Self-signed (what releases use) | `--sign <SHA-1>` of the identity from `scripts/make-signing-identity.sh`: hardened runtime, secure timestamp, the same entitlements; the driver and the DMG are signed with it too | The same Gatekeeper block for browser downloads (none through `scripts/install.sh`), but permissions survive updates. Free. |
| Developer ID | `--sign "Developer ID Application: …"`: hardened runtime, secure timestamp, the same entitlement; the driver and the DMG are signed with the same identity | Still blocked on first open until it is also notarised. |
| Developer ID + notarised | `--notarize <profile>`: `xcrun notarytool submit … --wait` for the app, the driver and the DMG, then `xcrun stapler staple` | Opens normally. |

The entitlements are `com.apple.security.device.audio-input` (microphone under hardened runtime) and, since S04,
`com.apple.security.cs.disable-library-validation` (needed to load third-party VST3 plug-ins; also on the bundled
`rtvst3scan` helper, which is signed before the app; see [host.md](host.md#signing)). The app is not
sandboxed. System Audio Recording has no entitlement; it is a TCC permission granted by the user.

### Self-signed releases (no Apple Developer Program)

The project doesn't pay for the Apple Developer Program, so releases are signed with a self-signed certificate made
for them. macOS ties the Microphone and System Audio Recording grants to the app's *designated requirement*. For an
ad-hoc signature that is the code hash, which changes with every build; for a certificate it is
`identifier "com.roomtone.app" and certificate leaf = H"<sha1>"`, the same for every release signed with that
certificate. Gatekeeper still treats the app as coming from an unidentified developer, so a browser download is
blocked on first open. `scripts/install.sh` avoids that: `curl` doesn't set the quarantine flag that triggers the
check. The release notes put the installer first.

Set it up once:

1. `scripts/make-signing-identity.sh --set-secrets` (add `--import` to also sign local releases with it). It writes
   the certificate, key and password to `~/RoomtoneSigning` and sets the repository secrets
   `SELF_SIGNED_P12_BASE64` and `SELF_SIGNED_P12_PASSWORD` with `gh`.
2. Store `roomtone-signing.p12` and its password in a password manager, then delete `~/RoomtoneSigning`.
   **Never lose or replace it**: a release signed with a different certificate makes every user grant the
   permissions again. It is valid for 20 years.
3. The Release workflow picks it up whenever the Developer ID secrets are absent.

The certificate isn't trusted by macOS, so `security find-identity -v` doesn't list it and codesign only finds it by
its SHA-1 hash; `release.sh --sign` takes the hash, and the workflow passes it.

The "Roomtone (Dev)" identity on the development Mac is a different self-signed certificate for local builds.
Don't use it for releases: keep releases and day-to-day builds apart.

The driver: `docs/driver.md` (Signing and distribution) describes the fully supported route for a system audio plug-in,
a Developer ID Installer–signed `.pkg`. This release keeps the scripted installer; notarising the bundle covers
Gatekeeper, but a `.pkg` would be the next step for a polished public release. `stapler` may refuse a `.driver`
bundle; the script warns and continues (Gatekeeper then checks the ticket online).

### Secrets for the workflow

Add these under Settings → Secrets and variables → Actions. With the Developer ID ones the workflow signs and
notarises with them; otherwise it uses the self-signed ones; with none it builds ad-hoc and warns.

| Secret | What it is |
|---|---|
| `SELF_SIGNED_P12_BASE64` | The self-signed release identity as a base64 `.p12` (`scripts/make-signing-identity.sh --set-secrets` sets it) |
| `SELF_SIGNED_P12_PASSWORD` | Its password (set by the same command) |

Developer ID (paid, optional):

| Secret | What it is | How to make it |
|---|---|---|
| `MACOS_CERT_P12_BASE64` | Your **Developer ID Application** certificate and private key, as a base64 `.p12` | Needs the Apple Developer Program (paid). Create the certificate in Xcode → Settings → Accounts → Manage Certificates (or developer.apple.com → Certificates). In Keychain Access, select the certificate *with* its private key → File → Export Items → `.p12` with a strong password. Then `base64 -i DeveloperID.p12 \| pbcopy` and paste. Delete the `.p12` file afterwards. |
| `MACOS_CERT_PASSWORD` | The `.p12` export password | The password you chose when exporting. |
| `NOTARY_APPLE_ID` | The Apple ID email of the developer account | — |
| `NOTARY_TEAM_ID` | Your 10-character Team ID | developer.apple.com → Membership details. |
| `NOTARY_PASSWORD` | An **app-specific password** for that Apple ID (not the account password) | account.apple.com → Sign-In and Security → App-Specific Passwords. |

In CI the certificate goes into a temporary keychain created for the job and deleted at the end; the notary
credentials are stored in that keychain as the profile `roomtone-notary` (`RT_NOTARY_KEYCHAIN` tells
`release.sh` where it is). Notarisation runs only when the certificate secrets are present too.

For local notarisation, store a profile once:
`xcrun notarytool store-credentials roomtone-notary --apple-id you@example.com --team-id TEAMID` (it asks for
the app-specific password and keeps it in your login keychain).

## What an un-notarised download means for users

Put this in front of people who download an ad-hoc build (the release notes say it automatically):

- **The installer avoids the block.** `scripts/install.sh` downloads with `curl`, which doesn't set the
  quarantine flag, so Gatekeeper never assesses the app. Point people at the one-liner in the README first.
- **First open of a browser download is blocked.** Files downloaded by a browser carry a quarantine flag; Gatekeeper refuses to open an
  app that isn't notarised ("Apple could not verify 'Roomtone' is free of malware…"). To open it anyway: try to
  open Roomtone once and dismiss the message, then go to **System Settings → Privacy & Security**, scroll to
  Security, find the line about Roomtone and click **Open Anyway**, then confirm with your password or Touch ID.
  macOS 15 and later no longer offer the old Control-click → Open shortcut for this.
- **With an ad-hoc signature, permissions reset with every new build** (self-signed releases keep them). Microphone and System Audio Recording grants are tied to the app's
  code signature. Ad-hoc signatures differ on every build, so after updating, macOS may ask again (or the app shows
  "Allow System Audio Recording" while audio plays uncorrected). Old entries can be removed in System Settings →
  Privacy & Security. A Developer ID signature keeps grants across updates.
- **The driver install needs an admin password** and restarts Core Audio (all sound stops for a few seconds). Run it
  from Terminal: `cd` into the unzipped `Roomtone-Driver-<v>` folder and `bash install.sh` (it shows the plan and
  asks first). For an ad-hoc download, clear the quarantine flag on the folder before installing:
  `xattr -dr com.apple.quarantine .` (unverified whether Core Audio rejects a quarantined plug-in, so do it to be
  safe). `bash uninstall.sh`, or Options → Uninstall in the app, removes it.
- **Apple silicon only** for builds made on Apple silicon (see Artefacts).

## Before the first public release

The repository is **public** on GitHub, so a published release is a public redistribution. These are open, and are
the owner's decisions:

1. **Project licence undecided** (`LICENSES.md`, README). With no licence, all rights are reserved: people may download
   the binary but have no licence to use, modify or redistribute the code. Choose a licence (or state terms for the
   binaries) before publishing.
2. **Bundled Harman target CSVs** (`Sources/RTCurves/Resources/harman-*.csv`) are copies of AutoEq's digitisation of
   Harman research curves with **no licence** for the data; BACKLOG and `LICENSES.md` flag them as a redistribution
   risk. Replace them with fetch-on-demand from AutoEq or curves digitised from the published papers before shipping
   them in a public download.
3. **Private TCC API use.** `AudioPermissions` calls the private `TCCAccessPreflight` and `TCCAccessRequest` via
   `dlsym` (BACKLOG T05/T20/T24). Remove or gate them before distributing; private API use is also a notarisation and
   App Store risk.
4. **Signing.** Without a paid Developer ID and notarisation, every user meets the Gatekeeper block above and the
   permission resets. Decide whether to enrol.
5. **Third-party notices.** The driver bundle already carries libASPL's three notices
   (`Contents/Resources/Licenses/libASPL/`). The app bundles `ATTRIBUTION.md` next to the target CSVs. `rtcal` is not
   shipped, so swift-argument-parser's Apache-2.0 text is not needed in the downloads.
6. **Push.** The workflows, `VERSION` and `CHANGELOG.md` only take effect once they are committed and pushed to
   `main` on GitHub; when to push is the owner's call.

Until then, a dry run (manual workflow run or `scripts/release.sh <v>` without `--publish`) is safe: nothing is
published.
