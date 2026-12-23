<p align="center"><img src="Resources/AppIcon-1024.png" width="160" alt="Roomtone app icon: a meter dial whose scale is a frequency response, rough before the needle and smooth after it"></p>

# Roomtone

Roomtone is a macOS menu-bar tool for calibrating home audio. It measures your speakers with a microphone, fits a
parametric EQ that moves the response towards a target curve, and applies that EQ to all Mac audio, with a separate
profile for each output device (and for imported headphone corrections).

It is a personal project in development. Most of it has been built and tested offline, but the live audio path has
not yet run on this Mac. The status table below shows what has been checked and what hasn't.

> **Roomtone can install an audio driver** (optional, for the processed microphone). To remove it and everything
> else Roomtone puts on your Mac, see **[Uninstalling](#uninstalling)**: in the app, Options → Settings →
> "Uninstall Roomtone…", or `scripts/uninstall.sh` in Terminal.

## Status

Source of truth: [`BACKLOG.md`](BACKLOG.md). As of 2026-11-30 the full suite has 603 tests, 0 failures and 5 skips
(the skipped tests need hardware, network or permissions).

| State | What |
|---|---|
| **Built and tested offline** | Sweep generation, deconvolution, gating and quality report (per-band SNR, usable range, sweep recommendation, tonal-noise detection). Mic-calibration and target import. PEQ fitter, checked by an end-to-end conformance matrix on simulated rooms: 36 pass, 3 correctly refused, 2 known near-misses ([docs/conformance.md](docs/conformance.md)). Profile store, per-device assignment rules and import/export codecs (checked against format documentation, never against Equalizer APO, REW or CamillaDSP themselves). The `rtcal` CLI. Separate left/right calibration (wizard and `rtcal fit --measurement-left/-right`, level-matched, per-channel EQ), multi-channel sweeps (`--out-channel 0,1`), sweeps up to 30 s × 8 repeats in the wizard, mic-cal invert, AutoEq "refit to my target" — offline and with fakes only. The "My hearing" layer (audiogram → gentle per-ear lift, optional tinnitus notch; [docs/hearing-support.md](docs/hearing-support.md)). Correction-engine DSP (matches the analytic response, no allocations on the audio thread). App view models and offscreen renders of every window. AutoEq catalogue (the live-network test is opt-in). The virtual-device driver, tested by loading the built bundle in a fake host. VST3 effect hosting (S04): tested with a fixture plug-in built by the suite, and four installed plug-ins loaded and run on test noise without sound; never listened to ([docs/host.md](docs/host.md)). |
| **Verified on virtual devices** (Wing/X32 Simulator loopback drivers, no sound) | Play-and-record sessions. Audio Unit hosting with Apple's built-in effects. Passthrough and sidetone routing. Creating the tap and its aggregate device (no audio came through because the permission had not been granted). |
| **Partly checked on real hardware** | Test sweeps on the Scarlett 2i4 with the EMM-6, run with the `rtprobe` tool. These established levels, a flat loopback, the room-noise analysis and that the Dayton cal file parses. No correction has ever been applied to real playback. |
| **Needs verification with you present** | The live correction engine: system audio → tap → EQ → speakers, including muting of the original audio, device switching and the permission prompt. The app UI: nobody has looked at a live window. The tap coverage matrix (system sounds, DRM, AirPlay, hog mode and so on). A real calibration run. Headphone auto-switching. Sidetone on real headphones. Third-party Audio Units (never loaded). Installing the driver and the processed-microphone route. Developer ID signing. Launch at login. See [docs/first-run-checklist.md](docs/first-run-checklist.md). |
| **Not built** | T16 hardware verify mode (automated re-measurement with the correction live; for now `rtcal measure --compensate-preamp` and the wizard's offline Verify step are the only tools). A consumer for the driver's fallback output path (installing the driver adds a "Roomtone Output" device, but nothing processes audio sent to it; the app now refuses to correct into it and says so). An editor for the right channel of a left/right profile (the PEQ editor edits the left channel). Excluding call apps from the tap. Sidetone ducking (only the hook exists). VST3 hosting (deferred). |

## How it works

```
 Playback (always on once enabled)

   apps ──► macOS mix ──► process tap ──► [AU effects, pre-EQ] ──► parametric EQ ──► [AU effects, post-EQ] ──► default output device
                          (originals muted                         + preamp,          (optional)                (profile chosen per
                           only while the                            safety limiter                               device / data source)
                           tap is being read)

 Measurement (only when you click Measure / run `rtcal measure`)

   log sweep ──► chosen output channel(s) ──► speaker ──► room ──► mic ──► input channel ──► deconvolve, gate,
                         │                                                                    mic-cal, quality check
                         └──► optional loopback cable ──► second input channel (timing reference)
                                                                        │
                                                    fit PEQ to target ◄─┘ ──► profile ──► assigned to the output

 Processed microphone (optional, needs the driver)

   physical mic ──► [AU effects] ──► "Roomtone Mic Feed" (hidden) ══ driver loopback ══► "Roomtone Mic" (input for other apps)
```

- The playback path uses a Core Audio **process tap** (macOS 14.2+ API; this project requires 14.4) inside a private
  aggregate device. No virtual device or driver is needed, but macOS asks for the **System Audio Recording**
  permission. If Roomtone stops or crashes, the tap disappears and audio plays uncorrected. Roomtone never
  changes default devices, volumes or sample rates. Details: [docs/engine.md](docs/engine.md),
  [docs/process-tap.md](docs/process-tap.md).
- The **optional driver** (`Driver/`, an AudioServerPlugIn) exists only for the processed-mic feature and as a
  possible fallback output. It needs an admin install. Details: [docs/driver.md](docs/driver.md).

## Download

Install or update the latest release from Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/floatingdino/roomtone/main/scripts/install.sh | bash
```

Add `-s -- --driver` after `bash` to also install the optional audio driver (asks for your admin password), or
`-s -- --version 0.1.0` for a specific release. The script ([scripts/install.sh](scripts/install.sh)) downloads the
release, checks it against its `SHA256SUMS.txt` and puts Roomtone in Applications. Roomtone isn't notarised by Apple,
so a copy downloaded in a browser is blocked the first time you open it; one installed this way is not, because
`curl` doesn't mark downloads for that check. Read the script first if you want to know what you are running.

Builds are also on the [releases page](https://github.com/floatingdino/roomtone/releases) (the app's "Check for
updates…" link opens it). Each release's notes say how it was signed and how to open it if macOS warns. How
releases are made: [docs/releasing.md](docs/releasing.md).

## Requirements

- macOS 14.4 or later. Developed on macOS 26.6.2, Apple Silicon.
- Xcode or the Xcode command-line tools with Swift 6. Developed with Apple Swift 6.3.3. The package uses
  swift-tools-version 6.0 in Swift 5 language mode.
- To build the driver only: `cmake` (for example `brew install cmake`).
- For measurements: an audio interface, a measurement mic with its calibration file, and optionally a loopback cable.

## Build, test, bundle, run

```sh
swift build                                   # all targets (debug)
swift test                                    # full suite; silent: live tests use only the virtual simulators
scripts/test.sh                               # same suite, about 3x faster: parallel pass, then timing tests and previews serially
scripts/test.sh --part timing                 # one part only (parallel, timing, previews); CI runs the parts as concurrent jobs
swift test --filter ConformanceTests          # end-to-end calibration conformance (about 60 s)

swift build --product rtcal                   # CLI → .build/debug/rtcal  (reference: docs/cli.md)
.build/debug/rtcal --help

scripts/bundle.sh                             # → dist/Roomtone.app (debug, ad-hoc signed)
scripts/bundle.sh --release                   # release build
scripts/bundle.sh --sign "Developer ID Application: …"   # real identity (your decision, see below)
scripts/verify-bundle.sh                      # structural + signature check, no launch
scripts/verify-bundle.sh --launch             # plus a few seconds of SAFE-MODE launch (no audio, no prompts)

open dist/Roomtone.app                    # real launch: menu-bar icon, correction off until you enable it
```

`dist/` and `measurements/` are git-ignored. `dist/Roomtone.app` and `dist/previews/*.png` exist only on the Mac
where they were built.

Environment switches. Each one is opt-in; leave it unset unless you mean it:

| Variable | Effect |
|---|---|
| `RT_APP_SAFE_MODE=1` | App starts with an inert engine: no playback, no recording, no permission prompts. |
| `RT_APP_SUPPORT_DIR=<dir>` | App keeps all its data (and the AutoEq cache) in `<dir>`. |
| `RT_ENABLE_LOGIN_ITEM=1` | Lets "Launch at login" register for real (only when the app runs from /Applications). |
| `RTCAL_STORE`, `RTCAL_AUTOEQ_CACHE` | CLI store and AutoEq cache locations ([docs/cli.md](docs/cli.md)). |
| `RT_HW_TESTS=1` | **Audible.** Hardware tests on the default output. Always use it with `--filter`. |
| `RT_LIVE_ENGINE_TEST=1` | **Routes all Mac audio through the engine** for a test. Run it only when you are at the speakers. |
| `RT_NETWORK_TESTS=1` | Live AutoEq download test. |

## Uninstalling

### What Roomtone puts on your Mac

| What | Where | Removed by |
|---|---|---|
| **Audio driver** (only if you installed it with `Driver/install.sh`): adds the "Roomtone Mic" and "Roomtone Output" devices plus two hidden helper devices | `/Library/Audio/Plug-Ins/HAL/RoomtoneDevice.driver` (system-wide, needs an administrator password to remove) | in-app uninstall, `scripts/uninstall.sh`, `Driver/uninstall.sh` |
| Settings | `~/Library/Application Support/Roomtone/app-settings.json` (incl. hotkeys and the remembered default input), `input-strips.json` | in-app uninstall, `scripts/uninstall.sh` |
| Caches | `~/Library/Caches/Roomtone/` (AutoEq catalogue, plug-in list) | in-app uninstall, `scripts/uninstall.sh` |
| Preferences | `~/Library/Preferences/com.roomtone.app.plist` (window positions) | in-app uninstall, `scripts/uninstall.sh` |
| **Your calibration work** | `~/Library/Application Support/Roomtone/`: `Profiles/`, `assignments.json`, `History/` (measurements), `Targets/`, `MicCalibrations/` | only if you ask: in-app checkbox (off by default), `scripts/uninstall.sh` without `--keep-data` |
| Login item (only if you turned on "Open Roomtone at login" in an installed build) | System Settings → General → Login Items | in-app uninstall; otherwise by hand |
| Permissions | Microphone, System Audio Recording (System Settings → Privacy & Security) | by hand, see below |
| The app | wherever you put `Roomtone.app` | by hand: drag it to the Trash |

Nothing else is left behind. The process tap and the private aggregate devices exist only while Roomtone runs
(they are private to the app and gone when it quits). Global hotkeys and Shortcuts actions are registered by the
running app and disappear with it. Roomtone only changes a system default device when you click "Use for all apps"
for the processed microphone, and it puts the previous input back when you turn that off or quit.

Everything is moved to the **Trash**, never deleted, so you can still get it back until you empty the Trash.

### In the app (recommended)

Options → Settings → **Uninstall Roomtone…**. The sheet lists what it found (driver installed or not, size of
settings and of your profiles/measurements) with three checkboxes: remove the audio driver (on if installed), remove
settings and caches (on), move profiles and measurements to the Trash (off). Click **Uninstall**:

1. correction, input effects and the processed mic stop;
2. if "Roomtone Mic" or "Roomtone Output" is the system default, it is switched back to your previous device
   (or the built-in one);
3. macOS asks for your administrator password (its own dialog; Roomtone never sees the password) to move the
   driver to your Trash and restart Core Audio. **All sound stops for a few seconds.** If you cancel the prompt,
   nothing after this step is changed;
4. settings, caches and (if ticked) profiles and measurements go to the Trash.

Then quit Roomtone and drag it to the Trash. The sheet shows each step's result and the commands below.

### In Terminal (also when the app is already gone)

From a checkout of this repository:

```sh
scripts/uninstall.sh --dry-run      # shows what it would do; changes nothing
scripts/uninstall.sh                # driver (admin password) + settings, caches, prefs, profiles → Trash
scripts/uninstall.sh --keep-data    # same, but keeps profiles, measurements, targets and mic calibrations
Driver/uninstall.sh                 # only the driver
```

Without the repository, the driver comes out with two commands (the second restarts Core Audio; all sound stops for a
few seconds):

```sh
sudo mv /Library/Audio/Plug-Ins/HAL/RoomtoneDevice.driver ~/.Trash/
sudo killall coreaudiod
```

and the rest by moving `~/Library/Application Support/Roomtone`, `~/Library/Caches/Roomtone` and
`~/Library/Preferences/com.roomtone.app.plist` to the Trash in Finder (Go → Go to Folder…).

### Check that the driver is gone

```sh
system_profiler SPAudioDataType | grep -i 'Roomtone'    # no output = gone
ls /Library/Audio/Plug-Ins/HAL/                              # no RoomtoneDevice.driver
```

Audio MIDI Setup (and System Settings → Sound) no longer lists "Roomtone Mic" or "Roomtone Output". If they
are still listed, restart the Mac.

### Reset permissions (optional)

```sh
tccutil reset All com.roomtone.app             # Microphone and System Audio Recording together
tccutil reset Microphone com.roomtone.app      # or one at a time
tccutil reset AudioCapture com.roomtone.app
```

Or remove Roomtone in System Settings → Privacy & Security → Microphone, and → Screen & System Audio Recording.
Grants given to Terminal or another app you ran `swift test`/`rtcal` from belong to that app and are not affected.

## Permissions

| Permission | Needed for | When it is asked |
|---|---|---|
| **System Audio Recording** (System Settings → Privacy & Security → Screen & System Audio Recording, "System Audio Recording Only") | The process tap. Without it the engine never receives audio, and the app shows "Allow System Audio Recording" while sound keeps playing uncorrected. | The first time you enable correction and click Continue on the explanation card. |
| **Microphone** | Recording the measurement mic, the live input meter, sidetone and the processed mic. | The first time you click "Play test signal" or "Show live input level". |

Permission goes to whichever app macOS considers responsible. For `Roomtone.app` that is the app itself. For
`swift test` or `rtcal` it is the terminal app you run them from (Terminal, iTerm, the Claude app), so the two
grants are separate.

**Ad-hoc signing caveat.** By default `scripts/bundle.sh` signs ad hoc, and the ad-hoc identity changes on every
rebuild. macOS may then treat each build as a new app and drop its Microphone and System Audio Recording grants, so
expect to re-allow them after rebuilding. Signing with a stable identity such as your Developer ID would stop this.
That is your decision ([first-run checklist, step 9](docs/first-run-checklist.md#9-decide-on-developer-id-signing)).

## Repository layout

| Path | What |
|---|---|
| `Sources/RTCore` | Frequency responses, PEQ filters and biquads, FFT, smoothing, interpolation, WAV I/O |
| `Sources/RTMeasure` | Log sweep, deconvolution, IR gating, response extraction, averaging, quality report |
| `Sources/RTCurves` | Target curves (built-in and imported), mic-calibration files; `Resources/` holds two Harman CSVs |
| `Sources/RTFit` | PEQ auto-fit, preamp/headroom, minimum-phase FIR |
| `Sources/RTSim` | Simulated speaker, room and mic for hardware-free tests |
| `Sources/RTProfile` | Profile model, per-device store and assignments, import/export codecs, AutoEq catalogue |
| `Sources/RTAudio` | Device enumeration, play-and-record, process tap, input meter, driver UIDs |
| `Sources/RTEngine` | Realtime correction engine (tap → EQ → output), profile resolver, insert hooks |
| `Sources/RTHost` | Audio Unit and VST3 host, effect chains, passthrough, sidetone, output-safety rules |
| `Sources/RTVST3Shim`, `Sources/rtvst3scan` | Objective-C++ shim over the vendored Steinberg VST 3 SDK (MIT); the helper that scans and test-runs VST3 plug-ins out of process |
| `Sources/RTAppKit` | All app logic, view models and SwiftUI views (testable) |
| `Sources/RoomtoneApp` | The small `@main` launcher for the menu-bar app |
| `Sources/rtcal` | The CLI |
| `Sources/rtprobe` | Hardware probe used during development (plays an audible sweep; don't run it casually) |
| `Tests/*` | One test target per module, plus `ConformanceTests` (end-to-end) |
| `Driver/` | Optional AudioServerPlugIn (C++17 on vendored libASPL), build/install/uninstall scripts ([Uninstalling](#uninstalling)) |
| `scripts/` | `bundle.sh`, `verify-bundle.sh`, `uninstall.sh` ([Uninstalling](#uninstalling)) |
| `docs/` | Design notes and user docs (below) |

## Documentation

- [docs/first-run-checklist.md](docs/first-run-checklist.md): the things only you can do, in order.
- [docs/user-guide.md](docs/user-guide.md): how to use the app.
- [docs/cli.md](docs/cli.md): the `rtcal` reference.
- Design and verification notes: [app](docs/app.md), [engine](docs/engine.md), [Audio Unit host / sidetone](docs/host.md),
  [driver](docs/driver.md), [conformance](docs/conformance.md), [process taps](docs/process-tap.md),
  [research and licensing](docs/research.md).

## Licence

Roomtone's own code is released under the **MIT licence** (see [LICENSE](LICENSE)). MIT was chosen because every
dependency is already MIT, Apache-2.0 or similarly permissive, GPL code was deliberately kept out, and it places no
conditions on reuse beyond keeping the notice.

The MIT licence covers Roomtone's own code only. Third-party components and data, with their licences and
caveats, are listed in [LICENSES.md](LICENSES.md). The most important caveat: two Harman headphone target CSVs taken
from AutoEq are bundled in the app and are **not** covered by the MIT licence. That is fine for personal use but must
be resolved before any binary release.
