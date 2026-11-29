# MonitorPower

MonitorPower is a macOS menu-bar tool for calibrating home audio. It measures your speakers with a microphone, fits a
parametric EQ that moves the response towards a target curve, and applies that EQ to all Mac audio, with a separate
profile for each output device (and for imported headphone corrections).

It is a personal project in development. Most of it has been built and tested offline, but the live audio path has
not yet run on this Mac. The status table below shows what has been checked and what hasn't.

## Status

Source of truth: [`BACKLOG.md`](BACKLOG.md). As of 2026-11-30 the full suite has 603 tests, 0 failures and 5 skips
(the skipped tests need hardware, network or permissions).

| State | What |
|---|---|
| **Built and tested offline** | Sweep generation, deconvolution, gating and quality report (per-band SNR, usable range, sweep recommendation, tonal-noise detection). Mic-calibration and target import. PEQ fitter, checked by an end-to-end conformance matrix on simulated rooms: 36 pass, 3 correctly refused, 2 known near-misses ([docs/conformance.md](docs/conformance.md)). Profile store, per-device assignment rules and import/export codecs (checked against format documentation, never against Equalizer APO, REW or CamillaDSP themselves). The `mpcal` CLI. Separate left/right calibration (wizard and `mpcal fit --measurement-left/-right`, level-matched, per-channel EQ), multi-channel sweeps (`--out-channel 0,1`), sweeps up to 30 s × 8 repeats in the wizard, mic-cal invert, AutoEq "refit to my target" — offline and with fakes only. Correction-engine DSP (matches the analytic response, no allocations on the audio thread). App view models and offscreen renders of every window. AutoEq catalogue (the live-network test is opt-in). The virtual-device driver, tested by loading the built bundle in a fake host. |
| **Verified on virtual devices** (Wing/X32 Simulator loopback drivers, no sound) | Play-and-record sessions. Audio Unit hosting with Apple's built-in effects. Passthrough and sidetone routing. Creating the tap and its aggregate device (no audio came through because the permission had not been granted). |
| **Partly checked on real hardware** | Test sweeps on the Scarlett 2i4 with the EMM-6, run with the `mpprobe` tool. These established levels, a flat loopback, the room-noise analysis and that the Dayton cal file parses. No correction has ever been applied to real playback. |
| **Needs verification with you present** | The live correction engine: system audio → tap → EQ → speakers, including muting of the original audio, device switching and the permission prompt. The app UI: nobody has looked at a live window. The tap coverage matrix (system sounds, DRM, AirPlay, hog mode and so on). A real calibration run. Headphone auto-switching. Sidetone on real headphones. Third-party Audio Units (never loaded). Installing the driver and the processed-microphone route. Developer ID signing. Launch at login. See [docs/first-run-checklist.md](docs/first-run-checklist.md). |
| **Not built** | T16 hardware verify mode (automated re-measurement with the correction live; for now `mpcal measure --compensate-preamp` and the wizard's offline Verify step are the only tools). A consumer for the driver's fallback output path (installing the driver adds a "MonitorPower Output" device, but nothing processes audio sent to it; the app now refuses to correct into it and says so). An editor for the right channel of a left/right profile (the PEQ editor edits the left channel). Excluding call apps from the tap. Sidetone ducking (only the hook exists). VST3 hosting (deferred). |

## How it works

```
 Playback (always on once enabled)

   apps ──► macOS mix ──► process tap ──► [AU effects, pre-EQ] ──► parametric EQ ──► [AU effects, post-EQ] ──► default output device
                          (originals muted                         + preamp,          (optional)                (profile chosen per
                           only while the                            safety limiter                               device / data source)
                           tap is being read)

 Measurement (only when you click Measure / run `mpcal measure`)

   log sweep ──► chosen output channel(s) ──► speaker ──► room ──► mic ──► input channel ──► deconvolve, gate,
                         │                                                                    mic-cal, quality check
                         └──► optional loopback cable ──► second input channel (timing reference)
                                                                        │
                                                    fit PEQ to target ◄─┘ ──► profile ──► assigned to the output

 Processed microphone (optional, needs the driver)

   physical mic ──► [AU effects] ──► "MonitorPower Mic Feed" (hidden) ══ driver loopback ══► "MonitorPower Mic" (input for other apps)
```

- The playback path uses a Core Audio **process tap** (macOS 14.2+ API; this project requires 14.4) inside a private
  aggregate device. No virtual device or driver is needed, but macOS asks for the **System Audio Recording**
  permission. If MonitorPower stops or crashes, the tap disappears and audio plays uncorrected. MonitorPower never
  changes default devices, volumes or sample rates. Details: [docs/engine.md](docs/engine.md),
  [docs/process-tap.md](docs/process-tap.md).
- The **optional driver** (`Driver/`, an AudioServerPlugIn) exists only for the processed-mic feature and as a
  possible fallback output. It needs an admin install. Details: [docs/driver.md](docs/driver.md).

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
swift test --filter ConformanceTests          # end-to-end calibration conformance (about 60 s)

swift build --product mpcal                   # CLI → .build/debug/mpcal  (reference: docs/cli.md)
.build/debug/mpcal --help

scripts/bundle.sh                             # → dist/MonitorPower.app (debug, ad-hoc signed)
scripts/bundle.sh --release                   # release build
scripts/bundle.sh --sign "Developer ID Application: …"   # real identity (your decision, see below)
scripts/verify-bundle.sh                      # structural + signature check, no launch
scripts/verify-bundle.sh --launch             # plus a few seconds of SAFE-MODE launch (no audio, no prompts)

open dist/MonitorPower.app                    # real launch: menu-bar icon, correction off until you enable it
```

`dist/` and `measurements/` are git-ignored. `dist/MonitorPower.app` and `dist/previews/*.png` exist only on the Mac
where they were built.

Environment switches. Each one is opt-in; leave it unset unless you mean it:

| Variable | Effect |
|---|---|
| `MP_APP_SAFE_MODE=1` | App starts with an inert engine: no playback, no recording, no permission prompts. |
| `MP_APP_SUPPORT_DIR=<dir>` | App keeps all its data (and the AutoEq cache) in `<dir>`. |
| `MP_ENABLE_LOGIN_ITEM=1` | Lets "Launch at login" register for real (only when the app runs from /Applications). |
| `MPCAL_STORE`, `MPCAL_AUTOEQ_CACHE` | CLI store and AutoEq cache locations ([docs/cli.md](docs/cli.md)). |
| `MP_HW_TESTS=1` | **Audible.** Hardware tests on the default output. Always use it with `--filter`. |
| `MP_LIVE_ENGINE_TEST=1` | **Routes all Mac audio through the engine** for a test. Run it only when you are at the speakers. |
| `MP_NETWORK_TESTS=1` | Live AutoEq download test. |

## Permissions

| Permission | Needed for | When it is asked |
|---|---|---|
| **System Audio Recording** (System Settings → Privacy & Security → Screen & System Audio Recording, "System Audio Recording Only") | The process tap. Without it the engine never receives audio, and the app shows "Allow System Audio Recording" while sound keeps playing uncorrected. | The first time you enable correction and click Continue on the explanation card. |
| **Microphone** | Recording the measurement mic, the live input meter, sidetone and the processed mic. | The first time you click "Play test signal" or "Show live input level". |

Permission goes to whichever app macOS considers responsible. For `MonitorPower.app` that is the app itself. For
`swift test` or `mpcal` it is the terminal app you run them from (Terminal, iTerm, the Claude app), so the two
grants are separate.

**Ad-hoc signing caveat.** By default `scripts/bundle.sh` signs ad hoc, and the ad-hoc identity changes on every
rebuild. macOS may then treat each build as a new app and drop its Microphone and System Audio Recording grants, so
expect to re-allow them after rebuilding. Signing with a stable identity such as your Developer ID would stop this.
That is your decision ([first-run checklist, step 9](docs/first-run-checklist.md#9-decide-on-developer-id-signing)).

## Repository layout

| Path | What |
|---|---|
| `Sources/MPCore` | Frequency responses, PEQ filters and biquads, FFT, smoothing, interpolation, WAV I/O |
| `Sources/MPMeasure` | Log sweep, deconvolution, IR gating, response extraction, averaging, quality report |
| `Sources/MPCurves` | Target curves (built-in and imported), mic-calibration files; `Resources/` holds two Harman CSVs |
| `Sources/MPFit` | PEQ auto-fit, preamp/headroom, minimum-phase FIR |
| `Sources/MPSim` | Simulated speaker, room and mic for hardware-free tests |
| `Sources/MPProfile` | Profile model, per-device store and assignments, import/export codecs, AutoEq catalogue |
| `Sources/MPAudio` | Device enumeration, play-and-record, process tap, input meter, driver UIDs |
| `Sources/MPEngine` | Realtime correction engine (tap → EQ → output), profile resolver, insert hooks |
| `Sources/MPHost` | Audio Unit host, effect chains, passthrough, sidetone, output-safety rules |
| `Sources/MPAppKit` | All app logic, view models and SwiftUI views (testable) |
| `Sources/MonitorPowerApp` | The small `@main` launcher for the menu-bar app |
| `Sources/mpcal` | The CLI |
| `Sources/mpprobe` | Hardware probe used during development (plays an audible sweep; don't run it casually) |
| `Tests/*` | One test target per module, plus `ConformanceTests` (end-to-end) |
| `Driver/` | Optional AudioServerPlugIn (C++17 on vendored libASPL), build/install/uninstall scripts |
| `scripts/` | `bundle.sh`, `verify-bundle.sh` |
| `docs/` | Design notes and user docs (below) |

## Documentation

- [docs/first-run-checklist.md](docs/first-run-checklist.md): the things only you can do, in order.
- [docs/user-guide.md](docs/user-guide.md): how to use the app.
- [docs/cli.md](docs/cli.md): the `mpcal` reference.
- Design and verification notes: [app](docs/app.md), [engine](docs/engine.md), [Audio Unit host / sidetone](docs/host.md),
  [driver](docs/driver.md), [conformance](docs/conformance.md), [process taps](docs/process-tap.md),
  [research and licensing](docs/research.md).

## Licence

The project's own licence is **undecided**. No licence file has been added, and choosing one is the owner's call.
Until then all rights are reserved by default.

Third-party components and data, with their licences and caveats, are listed in [LICENSES.md](LICENSES.md). The most
important caveat: two Harman headphone target CSVs taken from AutoEq are bundled in the app. That is fine for personal
use but should be revisited before any distribution.
