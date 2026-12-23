# Roomtone backlog

All-in-one home audio calibration for macOS: measure → fit to a target → apply system-wide,
per output device. This file is the single source of truth for project state; a fresh
coordinator session resumes by reading it top to bottom.

## How to resume (coordinator)

1. Read this file. Run `swift test` to confirm the tree is green.
2. Any task marked `doing` with no running agent: inspect its owned paths, then re-delegate or finish.
3. Pick every `todo` task whose deps are `done` and whose owned paths don't overlap; delegate each
   to an Opus agent using the brief template below. Update status here before and after.
4. After each agent reports: run the full `swift test` yourself, read the diff, then mark `done`.

Status values: `todo` · `doing` · `review` · `done` · `blocked(<why>)`.

## Decisions

- **Platform**: native macOS 14.4+, Swift (SwiftPM, language mode 5), Accelerate for DSP. No JUCE, no kernel/HAL driver.
- **System-wide "slot-in"**: Core Audio process taps (`AudioHardwareCreateProcessTap`, macOS 14.2+) into an
  aggregate device → EQ → real output. Needs only the System Audio Recording permission; no BlackHole install.
- **"Universal"** (user, 2026-11-29) = every output signal on the host goes through the correction, while the
  user keeps using the normal default system output devices with the tool slotted in the middle. Preferred
  route is the process tap above (no virtual device). T05/T06 must confirm the tap really covers everything
  (all apps, system sounds, muting the dry signal, device switches, latency); if it can't, fall back to a
  virtual audio device (AudioServerPlugin, needs admin install) and add that as a task.
- Profile import/export (EqualizerAPO/AutoEq ParametricEQ.txt, REW filter text, CamillaDSP YAML, FIR WAV) is a
  backlog feature (T09), not part of the "universal" requirement.
- **Headphones**: can't be measured with a room mic; headphone profiles come from importing AutoEq-style
  measurement CSVs / ParametricEQ.txt, fitted to headphone targets.
- **Testing**: everything must pass hardware-free. A simulated speaker+room (`RTSim`) drives the full
  measure→fit→verify loop in CI-style tests. Real-hardware tests are gated behind `RT_HW_TESTS=1`.
- **Plugin hosting (stretch)**: AU first via AVAudioUnit/AUAudioUnit (native). VST3 only if research (T06) shows a clean path.
- **App shell**: SwiftPM executable bundled into a `.app` by script (Info.plist with mic + audio-capture usage strings), no .xcodeproj.

## Module map (one owner per directory at a time)

| Target | Purpose |
|---|---|
| `RTCore` | FrequencyResponse, PEQFilter, FFT, biquads, smoothing, interpolation, WAV I/O |
| `RTMeasure` | Log sweep, deconvolution, IR gating, response extraction, averaging |
| `RTCurves` | Target curves (built-in + import), mic calibration files |
| `RTFit` | PEQ auto-fit, preamp/headroom, optional FIR |
| `RTSim` | Simulated speaker/room/mic for conformance tests |
| `RTProfile` | Profile model, per-device store, import/export formats |
| `RTAudio` | Device enumeration, play+record, process tap, realtime EQ engine |
| `RTHost` | (stretch) AU chain host, input→output passthrough, sidetone |
| `rtcal` | CLI over all of the above |
| `RoomtoneApp` | Menu-bar SwiftUI app |

## Tasks

### Wave 1 — foundations (parallel)

| ID | Status | Deps | Owns | Task |
|---|---|---|---|---|
| T01 | done | — | `Sources/RTCore`, `Tests/RTCoreTests` | Biquad (RBJ coeffs from PEQFilter, complex response, cascade response, realtime-safe processor), fractional-octave smoothing, log-grid resample/interpolate, FrequencyResponse arithmetic (add/sub/normalise/average), WAV read/write. Keep existing public signatures. |
| T02 | done | — | `Sources/RTMeasure`, `Tests/RTMeasureTests` | Exponential sine sweep + inverse filter, deconvolution to IR, peak alignment, frequency-dependent/gated windowing, IR→FrequencyResponse, multi-measurement averaging (power + vector), SNR/clipping/level quality checks. Tests against synthetic systems with known responses. |
| T03 | done | — | `Sources/RTCurves`, `Tests/RTCurvesTests` | Built-in targets (flat, Harman-style room with adjustable bass shelf + tilt, B&K 1974, Harman OE 2018 / IE 2019 headphone, X-curve), target import (CSV, REW txt, AutoEq csv), mic calibration import (miniDSP UMIK, REW .cal/.txt, Dayton, with sensitivity header + optional phase) and apply-to-measurement. |
| T05 | done | — | `Sources/RTAudio`, `Tests/RTAudioTests` | Core Audio device enumeration (UID, name, channels, rates, transport, default in/out), device-change listener, synchronous play+record of a buffer on chosen devices/channels with latency reporting, and a process-tap spike (tap system audio → passthrough to a device) documenting permissions. No audible output unattended. |
| T06 | done | — | `docs/research.md` | Prior-art + licensing check: AutoEq (data + targets licence, DB layout), REW formats, CamillaDSP, eqMac, process-tap gotchas, VST3 SDK licence + minimal hosting path, AU hosting API. Recommend reuse vs build per item. |

### Wave 2 — calibration pipeline

| ID | Status | Deps | Owns | Task |
|---|---|---|---|---|
| T07 | done | T01 | `Sources/RTFit`, tests | PEQ auto-fit: error = target − smoothed measurement over a configurable band; greedy peak placement + joint refinement; constraints (band count, max boost/cut, Q range, no-boost-above-Schroeder option, don't fill deep nulls); preamp for headroom; deterministic. Optional min-phase FIR export. |
| T08 | done | T01,T02 | `Sources/RTSim`, tests | Simulated loudspeaker + room (modes, reflections, roll-offs, noise, mic colouration, latency, clock drift option) producing "recorded" sweeps. |
| T09 | done | T01 | `Sources/RTProfile`, tests | Profile model (device UID match rules, filters, preamp, target ref, measurement refs, notes), JSON store in Application Support, import/export: AutoEq/EqualizerAPO ParametricEQ.txt, REW filters, CamillaDSP YAML, FIR WAV. Round-trip tests. |
| T10 | done | T02,T03,T07,T08 | `Tests/ConformanceTests` | End-to-end conformance: sim → measure → mic-cal → fit → apply → re-measure; assert within ±tolerance of target per band; matrix over targets/rooms; produces a machine-readable conformance report. |
| T11 | done | T07,T09,T05 | `Sources/rtcal` | CLI (swift-argument-parser): `devices`, `measure`, `fit`, `verify`, `profile list/import/export/assign`. JSON output mode. (`simulate` was dropped.) |

| T19 | done | T02 | `Sources/RTMeasure`, `Tests/RTMeasureTests` | Hardware-driven fixes from the first real recordings (`measurements/*.wav`, gitignored): band-limit the noise-floor estimate to the measurement band (cable loopback "noise" is 98% <20 Hz DC/drift), clamp band SNR (−3000 dB sentinel), make the verdict per-band aware (mic noise is 97% <95 Hz rumble + 50 Hz hum while >105 Hz is clean), recommend sweep length/repeats needed for LF SNR, add offline analysis of a saved recording as a regression fixture. |

### Wave 3 — live system

| ID | Status | Deps | Owns | Task |
|---|---|---|---|---|
| T12 | done (offline); live path unverified until System Audio Recording is allowed | T01,T05,T09 | `Sources/RTEngine`, `Tests/RTEngineTests` | Realtime engine: process tap → biquad cascade (+preamp, limiter guard) → output device; glitch-free profile swap; bypass; sample-rate change handling; offline render test proving applied response == profile response. |
| T13 | folded into T14 (ProfileResolver + follow-default already implement it) | T12 | `Sources/RTAudio/AutoSwitch*` | Auto-switch profile on default-output change (headphones vs speakers), per-device assignment. |
| T14 | done (logic tested; UI never seen by anyone — needs the user's eyes) | T11,T12 | `Sources/RoomtoneApp`, `scripts/bundle.sh` | Menu-bar app: device + profile picker, bypass, guided measurement wizard (level check → sweep(s) → result plot → fit → save), target picker/import, mic-cal import. Bundle + sign script. |
| T15 | done | T09,T06 | `Sources/RTProfile/AutoEq*` | Headphone library: fetch/search AutoEq results on demand (network, cached), convert to profiles. |
| T16 | blocked(user present + System Audio Recording) | T10,T12 | tests | Hardware verify mode: re-measure with correction live, report deviation from target; gated by `RT_HW_TESTS=1`. |
| T17 | done | T14 | `README.md`, `docs/` | User docs: quick start, permissions, mic cal, targets, export. |
| T25 | done (offline; real multi-out device unverified; no per-pair wizard step yet) | T12,T11,T14 | `Sources/RTEngine`, `Sources/RTProfile`, `Sources/RTAppKit` | Per-pair profiles on multi-output devices: assign a different profile to each stereo pair of one device (e.g. Scarlett outs 1–2 monitors, 3–4 headphones). Needs: assignment keyed by device + channel pair, engine rendering several pairs at once (one EQ per pair, system audio duplicated or routed to chosen pairs), per-pair measurement in the wizard/CLI, UI to pick pairs and their profiles. |
| T26 | done (core, CLI `rtcal miccal`, app "Calibrate a microphone" window; no real mics tested) | T03,T04,T10 | `Sources/RTMeasure`, `Sources/RTCurves`, `Sources/rtcal`, `Sources/RTAppKit` | Mic transfer calibration: derive a calibration file for an uncalibrated mic by comparing it with a known reference — either a calibrated mic measuring the same source at the same position (substitution or side-by-side), or a known output (loopback / a speaker whose response was already measured with the reference mic). Output a standard cal file (miniDSP/REW text) usable everywhere a cal import is; report the frequency range where the result is trustworthy. |
| T27 | done (offline + Wing simulator; real interfaces, processed-mic route, third-party AUs unverified) | S01,S02 | `Sources/RTHost`, `Sources/RTProfile`, `Sources/RTAppKit` | Per-input realtime FX paths: an independent effect chain for each input, separate from the output-correction path. Each device's inputs can be grouped as stereo pairs or as multiple mono channels, each group with its own chain, gain and routing (to passthrough/sidetone and, with the driver, to the processed mic). |
| T28 | done (simulated data; pre-T28 profiles refit with approximate range) | T10,T11,T14 | `Sources/RTProfile`, `Sources/RTFit`, `Sources/RTAppKit`, `Sources/rtcal` | Switch target without recalibrating: a profile keeps its raw measurement snapshots (`Profile.measurements` already exists), so changing the target curve refits from the stored measurement — no new sweep. Needs: guarantee every calibration path stores the raw (mic-corrected, pre-target) response per channel; a "change target" action in the app (profile editor + menu) and `rtcal profile retarget`; keep several fitted targets per profile for instant A/B; profiles without a stored measurement (imports) fall back to the AutoEq-style refit of the filter response; tests proving refit-from-stored == fresh fit. |
| T30 | done — see docs/discovery.md; proposed rows T31–T47 await user pick | — | `docs/discovery.md` (new) | Discovery/research pass: survey comparable tools (REW, Sonarworks SoundID, Dirac, HouseCurve, eqMac, SoundSource, CamillaDSP front-ends, AutoEq) and user workflows for meaningful features or UI this tool lacks; review our own app previews for usability gaps. Output: a ranked shortlist (value, effort, fit with "simple, universal, slot-in") with proposed backlog rows — research only, the user picks what gets built. |

| T29 | done | T12,T24 | `Sources/RTAudio` | Live tap never ran: tap aggregates used tap auto-start, so the IOProc only ran while a tapped app was already playing (looked like missing permission). Auto-start now off. Self-test passes on the X32→Wing simulator loopback (0.02/0.03 dB, `measurements/selftest-pass-2026-11-30.json`). Product path (global tap → physical output) still not run live. |

### Wave 4 — discovery picks (user picked T31–T43 minus T41 on 2026-11-30; full task text in docs/discovery.md §c)

Build order (shared RTAppKit/RTEngine files force waves): A = T31, T32, T33, T36, T39 · B = T34, T35, T40, T42 · C = T37, T38, T43, T48, T50.

| ID | Status | Deps | Owns | Task |
|---|---|---|---|---|
| T31 | done (offline; 0.5 dB match holds for moderate filters, ~1 dB with heavy sub-bass boost; blind A/B skipped; not heard on real outputs) | T12 | `Sources/RTEngine`, `Sources/RTAppKit` | Loudness-matched bypass (default on; setting for bit-transparent), optional blind A/B. |
| T32 | done (simulated data; preview room still fails 62.5 Hz and 125 Hz as real leftovers) | T21 | `Sources/RTFit`, `Sources/RTAppKit`, `Sources/rtcal` | Honest scoring: fit RMS and verify assess only the correctable band; protected/skipped regions shaded and explained; plain change summary. |
| T33 | done (offscreen renders only; first-launch auto-open unverified on screen) | T14,T24 | `Sources/RTAppKit` | First-run setup assistant + readiness checklist. Skippable, silent, never prompts by itself. |
| T34 | done (offscreen renders + simulated data; thresholds untested in real rooms) | T14 | `Sources/RTAppKit`, `Sources/RTMeasure` | Guided multi-position measurement: position map, live overlays, consistency check, redo/drop, centre-only mode; keep per-position responses. |
| T35 | done (offline; not heard on real outputs; `rtcal` export preamp can differ slightly from the app's) | T12,T09 | `Sources/RTProfile`, `Sources/RTEngine`, `Sources/RTAppKit` | Preference trims: per-profile bass/treble shelves after the fitted EQ, live, no refit. |
| T36 | done (offline; hotkeys firing and intents appearing in Shortcuts unverified until next signed bundle) | T14 | `Sources/RTAppKit`, `Sources/RoomtoneApp` | Global hotkeys (Carbon, no Accessibility permission) + App Intents. |
| T37 | done (offline; cap 50 per output; not run in the real app) | T28 | `Sources/RTProfile`, `Sources/RTAppKit` | Measurement history per output, overlay any two, drift warning. |
| T38 | done (simulator within 0.06 dB of spatial average; no real-room run; live spectrum ~1 Hz, segmented capture) | T19,T08 | `Sources/RTMeasure`, `Sources/RTSim`, `Sources/RTAppKit` | Moving-mic (pink-noise RTA average) measurement. |
| T39 | desk spike done — docs/iphone-mic-spike.md: needs the user's 15-min iPhone test; leaning no-go as default path; no wizard work until it passes | T26 | `docs/iphone-mic-spike.md` | iPhone-as-mic spike: go/no-go report. |
| T40 | done (VoiceOver/Audio Graph not run against the live app) | T14 | `Sources/RTAppKit` | Chart accessibility: VoiceOver descriptors, Audio Graph, colour-blind-safe dashes, display smoothing selector. |
| T42 | done offline (classification still assumes the old global tap — fix in T50; live detection unverified) | T16 | `Sources/RTAudio`, `Sources/RTAppKit` | Coverage indicator: processes not being corrected, each with a fix. |
| T43 | done (offline; whole-sample delay; EAPO polarity `Copy:` syntax unconfirmed; not heard on real outputs) | T12,T23 | `Sources/RTEngine`, `Sources/RTProfile`, `Sources/RTAppKit` | Per-channel level, delay (0–10 ms), polarity; pre-filled from wizard distances; EAPO/CamillaDSP Delay import/export. |
| T49 | done — verified live on the Scarlett 2026-11-30: engine output −44.74 dBFS vs −44.71 expected for a −40 dBFS probe; user confirmed by ear that the level is right (product path: muted tap → Scarlett, real music); outs 3–4 passthrough, multi-stream devices and the global fallback unverified live | T12,T29 | `Sources/RTEngine`, `Sources/RTAudio` | Volume drop with correction on: the global stereo-mixdown tap delivers −6.2 dB on the 4-ch Scarlett (−20.7 dB on the 32-ch X32 sim); a device-stream tap (`excludingProcesses:deviceUID:stream:`) is unity gain and picks up late-starting apps. Switch the product path to the device-stream tap with per-channel mapping and passthrough of unrendered channels; fall back to `.global` with a status warning. Diagnostic: `Roomtone --tap-gaincheck <json>`. |
| T50 | done (offline; warning and coverage rows not seen on screen) | T42,T49 | `Sources/RTAppKit` | Tap status in the app: coverage indicator's scope follows `EngineStatus.tapKind` (device-stream tap leaves other devices alone; global fallback moves them); menu warning when `tapGainUnknown`/`tapFallbackReason` is set; user docs for outputs passing through. |
| T51 | done (thresholds tuned on synthetic shapes and the preview room only) | T32 | `Sources/RTFit`, `Sources/RTAppKit`, `Sources/rtcal` | User decision 2026-11-30: spans left short because a boost limit is exhausted (per-filter, total, roll-off ramp, null) count as left alone (`boost-limited` regions), not fails. Leftover peaks and dips with boost to spare still count. Transition boost limit deliberately excluded. Preview room verify now passes. |
| T48 | done (offline + offscreen renders; dragging/keyboard untried on screen) | T28,T35 | `Sources/RTCurves`, `Sources/RTAppKit` | Target curve editor: drag-a-node editing of a target (add/move/delete nodes on the log-frequency plot, numeric entry, start from any built-in or imported target), optional limit of the corrected range, save as a named custom target usable everywhere targets are (wizard, retarget, `rtcal`), export/import as CSV. Editing a profile's target refits from the stored measurement (T28), no new sweep. |

### Wave 5 — UI refinements (user feedback 2026-12-04, after using the live app)

Agents: A = T52+T53+T54 (menu, scenes, settings, setup assistant, AppModel) · B = T55 (input FX) · C = T56 (plots, RTA, meter).
Coordinator wires C's new menu views into `MenuBarView` after A finishes.

| ID | Status | Deps | Owns | Task |
|---|---|---|---|---|
| T52 | review (offscreen renders only) | T14,T35,T31 | `Sources/RTAppKit/Views/{MenuBarView,MoreWindowView,RoomtoneScenes,ProfileTargetViews,ToneTrimViews}.swift` | Menu clean-up: rename "More…" to "Options…" (button, window, docs); move target selection and tone controls out of the menu-bar popover into the Options window (they already exist per profile there — make the active profile's reachable in one step); remove "Match loudness when bypassed" from the popover (keep it in Options → Settings). |
| T53 | review (fakes + offscreen renders; engine always starts on launch; `toggleCorrection` and `toggleBypass` hotkeys now nearly identical — merge later?) | T12 | `Sources/RTAppKit/Models/AppModel.swift`, `MenuBarView.swift`, intents/hotkeys that toggle the engine | No master on/off. When the app is open the correction is active: the engine starts on launch (after the first-run permission intro) and restarts after recoverable failures. The header switch becomes the bypass switch (on = corrected, off = bypassed); the separate bypass toggle row goes. Bypass or quit to turn off. Hotkeys/App Intents "turn correction on/off" map to bypass. Safe mode stays inert. |
| T54 | review (offscreen renders only) | T33 | `Sources/RTAppKit/Views/{MenuBarView,SetupAssistantView}.swift`, `Models/SetupAssistantModel.swift` | Remove "Measure…", "Headphones…" and "Setup assistant…" from the popover actions. Roll them into the empty state: when the current output has no profile, the popover shows a short empty state whose primary action opens the setup assistant, which leads to "Measure speakers" or "Find headphones". Measure/Headphones stay reachable from the Options window (new calibration / headphone library) for outputs that already have a profile. |
| T55 | review (simulators + Mic Feed live tests pass; Scarlett not connected, real-hardware path unverified; sidetone kept as a separate "Hear yourself (quick)" section; old processed-mic settings migrate to an input named "Microphone") | T27,S05,T18 | `Sources/RTHost`, `Sources/RTAppKit/{Views/InputFXViews,Views/EffectsViews,Models/InputFXModel,Models/HostFeatureModels,Services/InputFXServices}.swift`, tests | Input FX is not working (user, live app, driver installed): diagnose with the Wing/X32 simulators and fix. Merge the confusing separate "Input FX" and "Processed microphone" sections into one input section: per input strip, plug-ins + level, and one clear choice of where it goes (processed mic for other apps / headphones monitor), with a visible running state and input/output meters so the user can see it working. |
| T56 | review (popover = one chart with the live RTA overlaid on the target plot + meter row; overlay forces Level view; live spectrum is neutral grey; popover = compact RTA + meter, Options → Output = full monitor; live capture never run on real audio; UI polling cost unmeasured; `docs/app.md`/`docs/engine.md` not updated) | T40,T22 | `Sources/RTAppKit/{Views/ResponsePlotView,Views/Components,Models/PlotModel,Models/PlotStyle,Models/PlotSmoothing}.swift`, new `Views/LiveSpectrumView.swift`, `Views/OutputMonitorView.swift`, spectrum feed in `Sources/RTEngine` | Charts are ugly and hard to read, worst when the device is close to target (measured / target / corrected lines overlap). Redesign the response plot (hierarchy, fills, deviation-from-target emphasis, legend, compact variant) keeping T40 accessibility. Add an aesthetic live RTA (real-time spectrum of the corrected output, log-frequency, smooth ballistics, allocation-free feed from the engine). Uplift the output meter (peak hold, RMS, limiter state). User 2026-12-04: the popover shows no "Limiter engaged" label and no DSP load (limiter moves to the T60 icon's peak lamp); both stay in the Options window's full monitor. |

Added by the user later on 2026-12-04 (agent D = T57+T58 in new files, coordinator swaps the tabs in `MoreWindowView`; T59 goes to agent B):

| ID | Status | Deps | Owns | Task |
|---|---|---|---|---|
| T57 | review (wired into Options; previews use a fake device list; not clicked live) | T25 | new `Sources/RTAppKit/Views/DevicesTabView.swift` (replaces `AssignmentsTab` + `ChannelPairsSection`) | Devices screen is broken with the number of virtual devices/outputs on the user's Mac (Scarlett, Wing/X32 simulators with 32+ channels, Roomtone driver devices, aggregates). Make it scale: scrolling list, real outputs first, virtual/helper devices collapsed or filtered (never list Roomtone's own devices or private aggregates as targets), channel pairs disclosed per device on demand rather than all at once. |
| T58 | review (wired into Options; offscreen renders only) | T03,T48 | new `Sources/RTAppKit/Views/TargetsTabView.swift` (replaces `TargetsTab`) | Targets screen: remove the commentary text on each target and show its curve instead (thumbnail per row on a shared log-frequency/dB scale, larger preview for the selection). Keep import, edit (T48) and delete actions. |
| T59 | review (Apple AUs + Airwindows BassDrive in tests; sliders not tried on screen) | S01 | `Sources/RTHost/PluginUI.swift` (+ new generic editor), `EffectsViews.swift`, `InputFXViews.swift` | Default plug-in UI: Audio Units that ship no custom view (e.g. Airwindows) get a generated editor from their parameter tree — sliders with name, value and unit, switches for boolean parameters, pickers for indexed ones, grouped as the AU groups them, live two-way sync and state saved with the chain. Used on the output chain and the input chains. |

| T60 | review (wired as the MenuBarExtra label; animation proven in a throwaway menu-bar app, not the real app with a running engine; ~3% of one core while music plays at 12 fps, 0 when silent/bypassed; peak = hold tick + lamp) | T22 | new `Sources/RTAppKit/Views/MenuBarIconView.swift` (+ model/tests); coordinator swaps the `MenuBarExtra` label in `RoomtoneScenes` | Animated VU meter as the menu-bar icon while the correction is active: a traditional analog-style VU meter (user, 2026-12-04: needle, not bars) — template-image dial arc with a needle driven by the engine's output RMS with VU ballistics (0 VU = −10 dBFS RMS, a playback reference for finished masters, not the −18 studio line-up level), plus a peak indication (second hairline needle or peak marker/lamp); static icons for bypassed, failed, waiting and safe mode; still when silent, low frame rate, honours Reduce Motion. (Agent E.) |

| T61 | review (About section below the fold of the render, unseen) | T52 | `MoreWindowView.swift` Settings tab (agent A) | Options → Settings: "About" section with the app version and links to the GitHub repo (`https://github.com/floatingdino/roomtone`): "Check for updates" → `/releases`, "Report an issue" → `/issues/new`. Plain links opened in the browser; no auto-update, no network calls from the app. |

| T62 | review (wired into Options → Settings; real admin-prompt driver removal never run — user only; scripts dry-run only; bundle carries `uninstall.sh` + `uninstall-driver.sh`) | T18 | new `Sources/RTAppKit/{Views/UninstallView,Models/UninstallModel}.swift`, `Driver/uninstall.sh`, `README.md`, `docs/driver.md` (agent F; coordinator places the section in Options → Settings) | Uninstall path, because the app installs an audio driver: an "Uninstall…" entry in Options that lists what is on the Mac (driver, app data, caches, settings, permissions), restores the default input/output if a Roomtone device is selected, removes the driver with the system admin prompt (user enters the password; nothing silent), optionally moves profiles/measurements to the Trash, and tells the user how to finish (quit, delete the app, reset permissions). Same steps prominent in the README, with a manual/terminal route that works when the app is already gone. |
| T63 | review (rev 3 in repo: concept F "Sweep" in the app palette — measured #56B4E9, corrected #2CC79A, target #E69F00 on a neutral dark tile; own 16/32 px drawings; MP dial and others kept as `--variant`; not seen in Finder; `.icns` only) | T60 | new `scripts/make-icon.swift`, `Resources/AppIcon.icns` (+ source), `scripts/bundle.sh`, `scripts/verify-bundle.sh` (agent G) | App icon using the analog VU meter concept (dial arc, needle, red zone) in the macOS icon shape, all sizes 16–1024, generated reproducibly by script, bundled via `CFBundleIconFile`. |

| T64 | review (driver 0.2.0 + heartbeat built, driver CTest 4/4; app wired: announce at launch, withdraw at shutdown, "driver out of date" notice; NOT live — needs the user to rerun `Driver/build.sh` + `Driver/install.sh` with the new app build; installed driver here is still 0.1.0 always-visible) | T18 | `Driver/src`, `Driver/tests`, `Driver/CMakeLists.txt`, new `Sources/RTAudio/VirtualDevicePresence.swift` (+ tests), `docs/driver.md` (agent H; coordinator wires launch/quit calls into `AppModel`) | The driver's virtual devices ("Roomtone Mic", "Roomtone Output") are only visible while the app is open: the driver publishes them when the app announces itself and withdraws them when the app quits or dies (crash-safe — no stale devices), restoring the previous default input/output first. Needs a rebuilt driver, so the user must rerun `Driver/install.sh`; the app must detect an old driver and say so. |

| T65 | review (files in place; ad-hoc artefact build ran in a scratch copy; workflows never run on GitHub; repo is public with no releases/tags; draft releases only; follow-ups: `bundle.sh` should read `VERSION` and take `--dist`, Apple-silicon-only builds, CHANGELOG 0.1.0 date is TBD) | T61,T63 | new `.github/workflows/`, `scripts/release.sh`, `docs/releasing.md`, `CHANGELOG.md` (agent I) | GitHub releases: one version source, a local `scripts/release.sh <version>` (test → bundle app + driver installer + uninstall script → zip/DMG + checksums + release notes) and a tag-triggered workflow that builds the same artefacts on a macOS runner and publishes a GitHub release, so the T61 "Check for updates" link has something to show. Prepared locally only: nothing is pushed, tagged or published without the user (push-to-origin and Developer ID/notarisation are still open user decisions — without them CI builds are ad-hoc signed and Gatekeeper warns). |

| T66 | review (cause: the tab only metered inputs that were added, routed and switched on; now every channel of the selected device is metered while the tab is open, with mic-permission states; fakes only — not seen on the Scarlett) | T55 | `Sources/RTAppKit/Views/InputFXViews.swift`, `EffectsViews.swift` (MonitoringTab), `Models/InputFXModel.swift`, `Sources/RTHost` (agent K) | User (live signed build at 89f5503): "I still don't see any input monitoring in the monitor tab". Diagnose and fix: the Microphones tab must show the available inputs with live level meters without the user first having to discover/add anything (mic permission state shown and requestable; a clear reason when there is no input). |

| T67 | review (no in-app way left to delete a saved mic calibration) | — | `Sources/RTAppKit/Views/MoreWindowView.swift`, docs (agent J) | Remove the mic-calibration "Microphones" tab (`MicCalTab`) from Options: microphones are set up during profiling, no persistent access needed. Keep the wizard's own mic-cal entry points working. |

| T68 | review (SidetoneModel is a facade over InputFXModel.setHearYourself; new headphone sends start at −20 dB; old high-pass/limiter not carried over; `HostServices.sidetone` now unused; not tried on real headphones) | T55,T66 | `EffectsViews.swift` (SidetoneSection), `Models/HostFeatureModels.swift` (SidetoneModel), `Models/InputFXModel.swift`, the sidetone line in `MenuBarView.swift`, `Sources/RTHost` (agent K) | Sidetone comes after the input FX: remove the standalone "Hear yourself (quick)" sidetone management; the menu's sidetone toggle enables/bypasses the Inputs FX → "My headphones" tap (so the user hears the processed mic). Migrate existing sidetone settings; keep the loudspeaker safety policy. |

| T69 | review (monitor strip under the active-output bar; live spectrum behind the playing profile's plot) | T56 | `Sources/RTAppKit/Views/MoreWindowView.swift` (agent J) | Remove the Options "Output" tab; integrate the output monitor into the Profiles page. |

| T70 | review | T67 | `Sources/RTAppKit/Views/MoreWindowView.swift`, docs (agent J) | Rename the Options "Monitoring" tab to "Microphones" (after T67 frees the name). |

| T71 | review (view only; `SetupAssistantModel.takeShortcut` kept, unused by the UI) | T54 | `Sources/RTAppKit/Views/SetupAssistantView.swift` (coordinator) | Remove the "Know what you need? Go straight there" shortcut buttons from the setup assistant's first step: redundant with the Speakers/Headphones choice. |

| T72 | review (causes: needle smoothed twice — engine 300 ms RMS under the VU ballistics — now a 50 ms RMS; 30 fps, 10 Hz rest check; peak tick was hidden whenever it sat within 4.5° of the needle, now always drawn; meter stays up through engine restarts ≤ 3 s; whole-icon blanking not reproduced; not seen live, CPU at 30 fps not measured) | T60 | `Sources/RTAppKit/Models/MenuBarMeterModel.swift`, `Views/MenuBarIconView.swift`, their tests (agent L) | User (live): the menu-bar peak monitor's update rate seems slow and it sometimes disappears. Make the needle/peak marker update smoothly (was 12 fps, 2 Hz probe at rest) and find and fix why the meter (peak marker or whole icon) vanishes. |

| T73 | review (header subtitle per state in `MenuBarView.headerSubtitle`; meter bar starts at the plot area via `ResponsePlotView.leadingGutter`, edges checked by pixel column in renders; Profile picker keeps its natural width; not seen live) | T53,T56,T68 | `Sources/RTAppKit/Views/MenuBarView.swift`, the compact `SidetoneSection` in `EffectsViews.swift`, compact layout of `OutputMonitorView.swift` (agent M) | Menu popover layout. Header: drop the sliders glyph; show the output's speaker/headphones icon next to the "Roomtone" title and the output device name directly under the title (no "Correcting" prefix; other states keep a short status); remove the separate output-device row below. Remove the "assigned to this device" reason line. Right-justify the Hear-yourself switch. Align the near edges: frequency plot and output meter share one left (and right) edge. |

| T74 | review (pure `FrequencyAxis` shared by response plot, live spectrum, target editor and Targets tab; labels thinned by tier; crosshair in its own overlay layer; hover only checked with an injected pointer in previews, not in the live popover) | T56 | `Sources/RTAppKit/Views/ResponsePlotView.swift`, `LiveSpectrumOverlay.swift`, `LiveSpectrumView.swift`, plot tests (agent N) | Frequency plots everywhere. More space between legend and plot so the legend doesn't crowd the top Y tick. Smarter X scale: log axis with minor gridlines every 10 Hz to 100 Hz, every 100 Hz to 1 kHz, every 1 kHz to 10 kHz (labels at 20/50/100/200/500/1k/2k/5k/10k/20k as space allows). Hover crosshair with a frequency/level readout. Expose the plot-area leading inset so T73 can align the meter to it. |

| T75 | review (own `Loudness.swift`, no dependency; 1 kHz stereo −23 dBFS reads −22.99…−23.01 LUFS at 44.1/48/96 kHz, Tech 3341-style cases within 0.03 LU; IO-thread cost 2.6 µs per 512-frame stereo buffer in release; compact popover has no LUFS-I number, only the tick and tooltip; not heard on real music) | T56,T72 | new `Sources/RTEngine/Loudness.swift`, `CorrectionEngine.swift` (meter path), `Services/Protocols.swift` + `LiveServices.swift` (status fields), the RMS stat/bar in `OutputMonitorView.swift`, `LiveMonitorModels.swift`, tests (agent O) | User: "update the RMS meters to use LUFS-I instead". Output monitor (menu + Profiles): integrated loudness per ITU-R BS.1770-4 / EBU R 128 (K-weighting, 400 ms blocks, −70 LUFS absolute and −10 LU relative gates) of the corrected output replaces the RMS readout; the bar's solid part becomes momentary loudness with a tick at LUFS-I. Integration restarts after silence / output or profile change, and on click. Menu-bar needle unchanged pending the user's answer. |

| T76 | review (own `TruePeak.swift`: BS.1770-4 Annex 2, 4x below 88.2 kHz, 2x to 176.4 kHz; fs/4 test sine reads −5.94 dBTP vs −6.02 true; dial −40…0 dB piecewise, needle instant attack and 20 dB/s fall, tick at LUFS-I, lamp at ≥ −1 dBTP; monitor Peak stat is dBTP too; the −1 dBTP heavy segment is barely visible at 1x; not seen live) | T72,T75 | `Sources/RTAppKit/Models/MenuBarMeterModel.swift`, `Views/MenuBarIconView.swift`, `Previews/MenuBarIconPreviews.swift`, their tests (agent O, after T75) | User (revised; supersedes "needle on momentary LUFS"): on the menu-bar icon the main needle shows true peak (dBTP, 4x oversampled per BS.1770 Annex 2) and the top tick shows LUFS-I. Needle: fast attack, peak-meter style fall; right stop 0 dBTP. Tick: integrated loudness from T75 on a LUFS scale along the arc. |

| T77 | review (one biquad: RBJ high shelf of the total gain scaled by −gain/2, 0 dB at the pivot; fitter adds at most one, Q 0.3–0.6, from the residual's least-squares slope; off in every preset; EQ APO / REW / CamillaDSP export it as the equivalent boost shelf with the broadband part in the preamp, same response, imports back as that shelf; not heard, not seen in the app) | — | `Sources/RTCore/PEQFilter.swift` + `Biquad.swift`, `Sources/RTFit` (FitEngine, PEQFitter, ChangeSummary, BoostLimitedRegions, FitConfig docs), `Sources/RTProfile` codecs, wizard + filter table in `RTAppKit`, `rtcal fit --tilt`, T77 tests | Add a tilt EQ type to profile fitting: a broad ±N dB slope about a pivot frequency, built as a shelf pair. The fit config turns it on or off; renderer and codecs handle it (shelf decomposition where a format has no tilt). |

| T78 | review (curves computed in code, no bundled data; model pieces unit-tested against their physics and the shipped curves against the ranges in `docs/target-research.md`; human-ear (DRP) targets with no measurement-rig compensation yet, ≈3 dB above rig-derived targets at 2–10 kHz; not yet the default anywhere; not heard) | T03 | new `Sources/RTCurves/{AcousticModels,ModelledTargets}.swift`, `BuiltInTargets.swift` + `Resources+Bundle.swift` (built-in list), `Tests/RTCurvesTests/T78ModelledTargetTests.swift` (+ built-in-list assertions in RTCurves/RTAppKit tests), new `docs/targets.md` + `docs/targets.svg` + `docs/target-research.md`, new `scripts/plot-targets.py` (chart vs the bundled Harman curves via `rtcal targets export`) | Own-able target curves from first principles: near-field and far-field speaker targets (two-way piston directivity + Barron room model + boundary gain), over-ear and in-ear headphone targets and perceptually flat headphone options (rigid-sphere head + concha resonator + ear-canal transmission line, averaged over ear sizes; diffuse-field and speakers-in-a-room references). Follow-ups: rig → DRP compensation (GRAS 43AG/45CA, 711, 5128) before these become the default headphone targets; decide whether they replace the Harman-style room default (the Harman CSVs went in T79). |

| T79 | review (CSVs, loader and resource checks removed; retired ids kept as a name + replacement map for old profiles and `rtcal`; bundle not rebuilt, so `scripts/verify-bundle.sh` changes unrun) | T78 | `Sources/RTCurves` (`BuiltInTargets`, `Resources+Bundle`, `Resources/`), `Sources/rtcal/Support/Context.swift`, `ProfileTargetModel` name fallback, tests naming the Harman ids, `scripts/verify-bundle.sh`, `scripts/plot-targets.py`, `LICENSES.md`, docs | Remove the unlicensed Harman headphone CSVs from the bundle; the T78 targets replace them. |

| T80 | review (content + chart from `TargetPrimer`, tested; button in Profiles, wizard, headphone library and Targets tab; offscreen renders of the explainer only, popover not opened on screen) | T78,T79 | new `Sources/RTAppKit/Models/TargetPrimer.swift`, `Views/TargetPrimerViews.swift`, `EardrumModel.buildUp` in `RTCurves/ModelledTargets.swift`, the four picker views, `DevicesTargetsPreviews`, `Tests/RTAppKitTests/T80TargetPrimerTests.swift` | Info button where targets are selected, teaching the basics: what a target is, speakers in a room, ear gain and the diffuse field (why flat isn't flat in headphones), neutral vs preference. |

### Wave 6 — hearing exposure (proposed 2026-12-04, not started)

From `docs/hearing-exposure-research.md`. Phase 1 (H1–H4) works with no calibration; phase 2 (H5–H9) adds calibration paths; phase 3 (H10–H14) adds dose tracking and protection. True ear SPL is not knowable from software when the output level is set by an analog knob, so SPL figures are estimates under a stated assumption. Open decisions are listed in the research doc; nothing here starts until the user answers them.

| ID | Status | Deps | Owns | Task |
|---|---|---|---|---|
| H1 | todo | T75 | new `Sources/RTEngine/Exposure.swift`, `CorrectionEngine.swift` status fields, `Tests/RTEngineTests` | (M) A-weighted exposure feed of the corrected output: IEC 61672 A-weighting per channel, L/R power average, one value per 1 s segment through a preallocated ring, drained into `ExposureSample`; counts listening seconds above the −70 LUFS gate. Accept: A-weighting within class 1 tolerances at the 1/3-octave points; 1 kHz at −20 dBFS reads −20 dB(A)FS; no IO-thread allocations. No hardware needed. |
| H2 | todo | — | new `Sources/RTAudio/DeviceVolume.swift`, tests | (S) Output gain observer: read device volume (dB/scalar), mute and data source with listeners; classify the output as software volume / fixed level (e.g. Scarlett) / unknown. Never writes volume. Spike on the user's hardware: is the engine's signal before or after the device volume? |
| H3 | todo | H1,H2 | new `Sources/RTProfile/ListeningLog*.swift`, new `RTAppKit` `ListeningHistoryModel` + `ListeningView`, docs | (M) Listening history per output: hourly aggregates (minutes, mean dB(A)FS and LUFS, max momentary, device volume), local JSON, no app names; Options → Listening with today / 7 days; retention, pause, delete. Decision: keep logs at all, retention default. |
| H4 | todo | H3 | `ListeningHistoryModel`, one line in `MenuBarView`, new `Services/Notifications.swift` | (S) Session timer, optional break reminder, and a "louder than your usual" hint (≥ 6 dB over the output's 14-day median for ≥ 5 min); copy says it is digital level and the interface knob is not visible. Decision: reminders on or off by default. |
| H5 | todo | H2 | new `Sources/RTProfile/LevelCalibration.swift`, tests | (M) Calibration model and staleness rules (pure logic): offset dB SPL(A) − dB(A)FS per output, method, uncertainty, assumption (knob marked / knob max / no analog gain); states valid / adjusted / needs confirm / stale / none. Decision: how often to ask to confirm the knob. |
| H6 | todo | H5,H1 | `Sources/RTMeasure` (level step), `Sources/RTCurves` (sensitivity semantics), new `LevelCalibrationView` | (M) Calibrate with a measurement mic: band-limited pink noise at −30 dBFS through the corrected chain. Absolute only with a fixed-gain USB mic with a Sens Factor, a 94/114 dB calibrator step, or a typed meter reading; otherwise refuse and say why (preamp gain unknown, e.g. EMM-6 on a Scarlett). Needs the user's hardware to confirm. |
| H7 | todo | H5 | `LevelCalibrationView`, model | (S) Calibrate with an SPL meter or phone app: −20 dBFS pink noise per speaker, user types dB(A) or dB(C); uncertainty ±1–2 dB. |
| H8 | todo | H5 | `Sources/RTProfile` (headphone spec on the profile), headphone library / profile editor | (M) Headphone calibration from sensitivity + impedance + source voltage (MacBook Pro 2021+ jack table, or a user-entered maximum → upper bound). Unknown source: no estimate. Decision: unknown headphones = no estimate or H.870 worst case. |
| H9 | todo | H5,H6 | `RTAppKit` state display and prompts | (M) Staleness UX: confidence chip on the meter (calibrated ± x / assumes knob at mark / upper bound / stale / not calibrated), confirm-knob sheet, 30-day re-verify, 5 s quick check when the saved USB calibration mic is connected. |
| H10 | todo | H3,H5 | new `Sources/RTProfile/ExposureDose.swift`, `ListeningHistoryModel`, `ListeningView` | (M) Dose accounting: estimated L_A → Pa²h per day, rolling 7 days, % of the H.870 allowance (mode 1 or 2); optional NIOSH / OSHA / EU daily views. Only calibrated or upper-bound outputs accumulate; shows the ± band; never "safe" or green. Decision: default standard. |
| H11 | todo | H10,H4 | `Services/Notifications.swift`, `MenuBarView`, `ListeningView`, docs | (M) H.870 warnings at 80 % and 100 % weekly, then each further 100 %, with cues for action (lower Roomtone's level / remind me later / continue). Decision: default on; attenuate automatically when ignored. |
| H12 | todo | H1,H5 | `Sources/RTEngine` (gain stage before the safety limiter), engine API, app toggle | (L) Loudness ceiling in the DSP: slow gain ride on A-weighted Leq over 180 s (settle ≤ 10 s), also in bypass, visible gain reduction; dB(A) SPL cap when calibrated, dB(A)FS / LUFS cap otherwise. Never touches device volume; copy explains the knob can override it. Decision: allow automatic attenuation, default cap. |
| H13 | todo | H12,H10 | `RTAppKit` settings | (S) Per-output policy and guest / child mode (H.870 mode 2 + locked cap, unlocked with Touch ID or password). Decision: in scope at all? |
| H14 | todo | H3–H12 | `docs/user-guide.md`, `docs/app.md`, `README.md` | (S) Docs and wording review: measured vs estimated, uncertainty, the analog-knob limitation, coverage gaps, privacy, no medical claims. Needs the user's sign-off on wording. |

### Wave 7 — hearing support (user asked to build, 2026-12-19)

Design and defaults: `docs/hearing-support.md`. One per-listener "My hearing" layer (audiogram → capped half-gain EQ, per ear on headphones; optional experimental tinnitus notch) composed after the tone trims through `ProfileResolver.renderTransform`; never stored in or exported with a profile; never raises the peak level. Independent of Wave 6.

| ID | Status | Deps | Owns | Task |
|---|---|---|---|---|
| HL1 | review (17 tests; bank Q 1.3, minimax-reweighted solve ≤ 1 dB 250 Hz–8 kHz except very steep audiograms (~3.7 dB at the corner); per-ear layers share one preamp drop; not heard) | T35 | new `Sources/RTProfile/HearingSettings.swift`, new `Sources/RTProfile/HearingLayer.swift`, new `Tests/RTProfileTests/HearingLayerTests.swift` | (M) Pure logic: `HearingSettings` / `Audiogram` / `TinnitusNotch` (lenient Codable, clamped); gain rule (half-gain over 20 dB HL, cap +10 dB, tapers per the doc); fixed peaking-bank solver (≤ 1 dB error 250 Hz–8 kHz); notch filter; `Profile.applyingHearing(_:headroom:)` per ear (headphones) or averaged (speakers), preamp lowered like trims, never raised. |
| HL2 | review (10 tests; transform = trims then hearing, cached; exports byte-identical with the layer on/off; hotkey `toggleHearing` + `ToggleHearingAdjustmentIntent`; live engine re-apply relies on the existing `renderTransform` setter, not seen live) | HL1 | new `Sources/RTAppKit/Library/HearingLayering.swift`, new `Sources/RTAppKit/Models/HearingModel.swift`, `Support/AppSettings.swift` (field), `Models/AppModel.swift` (install line + model), `Library/ToneTrimming.swift` (install), `Models/HotkeyModel.swift` + `Intents/*` (toggle), tests | (M) App wiring: persist `AppSettings.hearing`; render transform = trims then hearing, scoped by profile kind and `applyToSpeakers`; exports unchanged; `HearingModel` (observable: enabled, edits, `isActive(for:)` for the current output, preview gain curves per ear); hotkey + App Intent "Toggle hearing adjustment". |
| HL3 | review (8 tests; offscreen renders only — sheet typing, Save/Cancel and the Accessibility → Audio `?Audio` anchor not tried live; first Save with values switches the layer on; popover curve includes the layer (left channel)) | HL2 | new `Sources/RTAppKit/Views/HearingViews.swift`, `Views/MoreWindowView.swift` (Settings section), the plot legend in `Views/MenuBarView.swift` / `ResponsePlotView.swift`, new `Previews/HearingPreviews.swift`, preview tests | (M) UI per the doc's UI budget: one Settings row, setup sheet (audiogram grid, same-for-both, gain preview, speakers toggle, notch marked experimental, link to macOS Accessibility → Audio), "+ hearing" legend tag. Offscreen renders. |
| HL4 | done — don't build: macOS has no HealthKit store (`isHealthDataAvailable()` false, entitlement iOS/iPadOS/visionOS only); manual entry stays; revisit via a Health-export parser if users ask | — | `docs/hearing-support.md` (Health section only) | (S) Spike, research only: can a macOS 14.4+ app read `HKAudiogramSample` (AirPods hearing test) — framework availability, `isHealthDataAvailable` on Mac, entitlement, sandbox/signing implications. Recommend build / don't build; no code. |
| HL5 | done (wording: "adjusts the sound to the audiogram you enter; isn't a hearing aid or a treatment" — user to sign off) | HL3 | `docs/user-guide.md`, `docs/app.md`, `README.md` status table | (S) Docs: what the layer does and doesn't do, no medical claims, exports exclude it, bypass removes it. |
| HL6 | done (checklist §8a written; the checks themselves need the user) | HL3 | `docs/first-run-checklist.md` | (S) Live verification items (needs the user): the layer heard on headphones; macOS Mono Audio / balance / Background Sounds survive the tap; notch pitch-matcher tone (audible, so not built until the user is present); outputs with no profile get no layer. |

### Wave 8 — subwoofers and multi-speaker setups (user asked to build, 2026-12-20)

Design: `docs/subwoofers.md`. A profile can carry subwoofers on other outputs of its device: crossover (LR2/LR4/LR8/BW2,
30–250 Hz), high-passed or full-range mains, per sub its channel, EQ, level, delay, polarity. Subs are extra channels of
the primary renderer; the crossover and sub trims survive bypass. T25 pairs stay as they are.

| ID | Status | Deps | Owns | Task |
|---|---|---|---|---|
| SB1 | done (6 tests; offline) | — | new `Sources/RTCore/Crossover.swift`, `Tests/RTCoreTests/SB1CrossoverTests.swift` | (S) Crossover model: LR2/LR4/LR8/BW2 as RBJ low/high-pass sections, complex/summed response, lenient Codable. Accept: LR sides −6 dB at fc and sum flat (±0.01 dB) with the documented polarity. |
| SB2 | done (7 tests; offline) | SB1 | new `Sources/RTProfile/BassManagement.swift`, `Sources/RTProfile/RTProfile.swift` (field), `Tests/RTProfileTests/SB2BassManagementTests.swift` | (S) `BassManagement` / `Subwoofer` on `Profile` (JSON `bassManagement`, absent when nil, lenient, clamped), usable-sub check per device, export warning. |
| SB3 | done (11 tests; offline; not heard) | SB2 | `Sources/RTEngine/EQRenderer.swift`, new `Tests/RTEngineTests/SB3BassManagedRendererTests.swift` | (M) Renderer: per-channel source (input or mean of L/R) and a system stage (crossover + sub level/polarity) on the dry path, kept through both bypass modes; `setProfile` renders mains + subs; `expectedResponse` includes it. Accept: LR4 mains + sub sum flat offline; bypass keeps the crossover; profiles without subs are bit-identical to before; no IO-thread allocations. |
| SB4 | done (5 tests; IO-cycle and plan offline; the live restart-on-change path and a real sub not run) | SB3 | `Sources/RTEngine/CorrectionEngine.swift`, new `Tests/RTEngineTests/SB4SubwooferEngineTests.swift` | (M) Engine: usable subs' channels added to the primary output list (restart when they change), problems in status, device-stream taps, inserts/loudness/spectrum on the mains only. Accept: IO-cycle tests write the sub channel from the main input; unusable sub → no high-pass and a problem. |
| SB5 | done (7 tests; synthetic responses only, not RTSim rooms or real measurements) | SB1 | new `Sources/RTFit/SubwooferAlignment.swift`, new `Tests/RTFitTests/SB5SubwooferAlignmentTests.swift` | (M) Level, delay and polarity of a sub from timing-referenced mains and sub measurements (grid search ±10 ms, both polarities, loss vs coherent sum over fc/2…2fc), predicted sum; refuses without phase. Accept: recovers a known delay/polarity on synthetic and simulated rooms within 0.05 ms. |
| SB6 | done (5 tests; synthetic measurement files, not real ones) | SB2,SB5 | `Sources/rtcal` (new `sub` command), `docs/cli.md`, new `Tests/rtcalTests/SB6SubCommandTests.swift` | (S) `rtcal sub show/set/remove/align`: edit a stored profile's bass management; align from two measurement JSON files and optionally apply. |
| SB7 | todo | SB4 | `Sources/RTAppKit` (profile editor "Subwoofer" section, model), previews, tests | (M) App: subwoofer section in the profile editor (output, crossover, slope, high-pass mains, level, delay, polarity), predicted sum plot; wizard sub step later. Not started. |
| SB8 | todo | SB2 | `Sources/RTProfile` codecs | (S) Exports with subs: EqualizerAPO `Copy:` + per-channel sections, CamillaDSP mixer; until then the warning. Not started. |
| SB10 | review (8 wizard tests on a simulated room with ideal speakers; offscreen renders `wizard-sub-*`; not run in the app, no real subwoofer or loopback cable) | SB5,T23 | `Sources/RTAppKit` (`MeasurementWizardModel+Subwoofer.swift`, `WizardSubwooferStep.swift`, wizard model/view), `SubwooferAlignment.matchedLevel`, `Profile.setMainsDelay(forSubwoofer:)`, `Tests/RTAppKitTests/SB10WizardSubwooferTests.swift`, docs | (M) Wizard Subwoofer step: a sub output and crossover chosen in Setup add a step after Fit that sweeps the sub alone (plus the loopback output), fits its EQ, and sets level, delay and polarity against the corrected mains (level only without a timing reference); saved as the profile's bass management. Not built: a level check on the sub, verification through the crossover, several subs, refitting the sub's EQ on a retarget. |
| SB11 | review (5 advisor tests, 3 wizard tests on a simulated room with switchable mains and sub; offscreen renders `wizard-subhw-*`; not run in the app, no real subwoofer) | SB10 | `Sources/RTFit/SubwooferHardwareAdvisor.swift`, `Sources/RTAppKit` (`MeasurementWizardModel+SubwooferHardware.swift`, `SubwooferHardwareStep`, `SubwooferHardwarePreviews.swift`, wizard model/view), `Tests/RTFitTests/SB11HardwareAdvisorTests.swift`, `Tests/RTAppKitTests/SB11WizardSubwooferHardwareTests.swift`, docs | (M) Wizard Sub setup step for a subwoofer on the main speakers' outputs: sweeps of the mains alone and the sub alone give advice for the sub's own low-pass, volume and phase switch (least deviation of the sum from the target), and a sweep of both reads the controls back and says what to turn. Nothing saved but a profile note. Not built: a continuous phase knob, a high-pass on the mains, more than one sub. |
| SB9 | todo | — | — | Decision needed: surround layouts (5.1/7.1, LFE input, stereo upmix) and multi-sub optimisation, see the design doc's "Not built". |

### Wave 9 — phase correction (2026-12-19; design in docs/phase-correction.md)

Opt-in only, per profile; the default path stays bit-identical. Competitors: autoREQ (optional phase), Flatroom
(linear-phase FIR), SoundID Reference and Dirac (paid).

| ID | Status | Deps | Owns | Task |
|---|---|---|---|---|
| T81 | done | T30 | `docs/phase-correction.md` | Design note: weigh L/R sub-sample alignment, low-frequency excess-phase correction and linear-/mixed-phase FIR (latency, pre-ringing, what the sweeps support); pick the smallest defensible set. Picked: excess-phase only. |
| T82 | review (offline + simulator tests pass; not verified with real audio: never listened to or measured through hardware; exercised on one simulated room only; CPU cost measured in tests only) | T81,T43 | new `Sources/RTCore/PhaseFIR.swift`, `Sources/RTFit`, `Sources/RTProfile`, `Sources/RTEngine`, their tests, `Tests/ConformanceTests`, `docs/engine.md` | Low-frequency excess-phase correction, core: fitter from multi-position sweep phase that refuses with a reason (no phase, < 3 positions, failed measurement, positions disagree, < 90° to correct, latency cap, one side of a pair unsupported); backward-compatible profile field (`phaseCorrection`, absent = off); all-pass FIR in the engine (Accelerate, no allocation, crossfaded swaps, reported latency, never in sidetone/passthrough renderers, skipped above 96 kHz with a reason); export warnings for formats that cannot carry it, FIR WAV carries it; test that the off path is bit-identical. As built vs the note: agreement is judged on phase change, not absolute phase (docs/phase-correction.md "As built"). |
| T83 | review (model and CLI tests pass; the wizard switch has not been clicked in the running app or rendered offscreen; a fitted correction saved through the wizard is covered only at the fit function, the test audio fake has no all-pass) | T82 | `Sources/rtcal`, fit step in `Sources/RTAppKit`, `docs/user-guide.md`, `docs/cli.md`, `CHANGELOG.md` | Surfaces for T82: `rtcal fit --phase` (positions from an `average`'s inputs; `phase` object in JSON; `profile show` line) and one switch in the wizard's fit step, each showing the added latency or the refusal reason; Options → Audio shows the running phase latency or why it is off; auditioning a profile edit keeps its phase correction. Not built: a switch to turn an existing profile's correction off without refitting (one control was asked for). |
| T84 | rejected (docs/phase-correction.md) | T43 | — | Sub-sample L/R delay. The whole-sample delay is within 10.4 µs at 48 kHz; mic placement is ≈ 3× worse, so it cannot be verified and would cost the bit-exact delay path. |
| T85 | rejected (docs/phase-correction.md; docs/discovery.md §b) | — | — | Linear-/mixed-phase FIR correction in the engine. Latency (40 ms and up), pre-ringing on room modes, position-specific phase above the transition. FIR WAV export stays. |

### Stretch — host + sidetone

| ID | Status | Deps | Owns | Task |
|---|---|---|---|---|
| S01 | done (virtual devices + Apple AUs only) | T05,T12 | `Sources/RTHost` | AU host: scan components, instantiate effect AUs into ordered chains on the output path and on an input path; state save/restore in profiles; plugin UI window. |
| S02 | done (virtual devices only) | S01 | `Sources/RTHost/Passthrough*` | Input→output passthrough route with low-latency buffer config and its own effect chain. |
| S03 | done (virtual devices only) | S02 | `Sources/RTHost/Sidetone*` | Sidetone: mic → headphones monitor with gain, HPF, optional delay compensation readout, mute-on-speakers safety. |
| S04 | review (offline tests + 4 installed plug-ins without sound; not heard, not seen in the live app) | T06,S01 | `Sources/RTVST3Shim`, `Sources/rtvst3scan`, `Sources/RTHost/VST3*` | VST3 hosting: vendored Steinberg SDK 3.8.1 (MIT), ObjC++ shim, scan/probe in the `rtvst3scan` helper with quarantine, VST3 effects in the same `PluginChain` as AUs (state in profiles, own editor), Scan VST3 / Allow again in the Effects tab. Runs in process: a crash after load still takes the app down. Adds the `disable-library-validation` entitlement. Open: listen with real audio and use the UI live; out-of-process rendering. See docs/host.md "VST3 (S04)". |
| S05 | todo | T18,S02 | TBD | Input interception: route processed mic to other apps via the T18 virtual input device (T06 verdict: impossible without a driver; apps pinned to the physical mic still get the raw signal). |
| T18 | review (built + offline-tested; awaiting user install via `Driver/install.sh`, then post-install checklist in docs/driver.md) | T06 | `Driver/` | Optional virtual audio device (AudioServerPlugIn built on libASPL, MIT): virtual input for processed mic, and fallback virtual output if tap coverage proves insufficient. Needs admin install + coreaudiod restart. Relaxes the "no HAL driver" decision only for this optional component. |

## Host requirements (waiting on user)

See the coordinator's first report. Track answers here:

- [x] Git: commit locally to main after each verified task (answered 2026-11-29). No push.
- [~] Audible test signals: user requested one test sweep on 2026-11-29 to judge loudness (played −30 dBFS, 3 s). Awaiting their verdict on an acceptable level/time before any further audible runs.
- [~] Physical loopback cable: no longer required for silent I/O tests — "Wing Simulator" loops out N → in N bit-exact (128-frame delay). Still useful for real-DAC/ADC checks.
- [x] Mic: Dayton EMM-6, cal file `/Users/sam/Downloads/29652.txt` (parses: dayton format, sens −39.3 dB @ 1 kHz, 256 points). On Scarlett input 2 (0-based ch 1), at listening position, aimed at R monitor = Scarlett output 2 (ch 1).
- [ ] Permissions: Microphone already granted to the Claude app. System Audio Recording is NOT determined — user must allow it for the Claude app (tests) and later for Roomtone.app. Until then the tap IOProc never fires.
- [ ] Sign with the Developer ID identity in the keychain, or ad-hoc only?

## Agent brief template

> You are implementing task **<ID>** of Roomtone (`/Users/sam/code/monitorpower`). Read `BACKLOG.md`
> (Decisions + Module map + your task row) first. You own only: <paths>. Do not edit anything else —
> other agents are editing sibling targets in this same checkout right now; if a file outside your
> paths needs changing (incl. `Package.swift`), say so in your report instead.
> Build/test with your own scratch dir so you don't fight over locks:
> `swift build --scratch-path .build-<ID> --target <Target>` and
> `swift test --scratch-path .build-<ID> --filter <Target>Tests`. If the build fails in a target you
> don't own, wait a minute and retry; don't fix it.
> No git commits, no network installs, no audible audio output, nothing needing sudo.
> Done = public API documented with doc comments, tests pass, report lists: public API summary,
> test count, anything you could not verify, and requested changes outside your paths.
> If you were given more than one task, list the files changed **per task** (a file touched for two
> tasks: say which hunks belong to which), so each task can be committed on its own.

### Commits: one job per commit

- The coordinator commits; agents don't. **One task (one backlog row) per commit**: its code, its tests, its docs
  and its `BACKLOG.md` status change together. Subject line starts with what changed and ends with the task id,
  e.g. `Remove the Output tab; output monitor moves into Profiles (T69)`.
- Don't lump unrelated jobs into one commit because they finished at the same time. Tasks that can't build
  apart (one change, two rows) may share a commit — say so in the body. Never mix a feature with a CI fix, a
  test-infrastructure change or a docs-only sweep.
- Every commit builds and passes the tests it touches on its own (no "fix previous commit" follow-ups; a commit
  that only builds with its neighbour is the T21/T22 mistake noted below).
- When two agents edited the same file for different tasks, split by hunk (`git add -p`) rather than combining.
- Plan the split before delegating: give agents disjoint files per task where possible, so the commits fall out
  of the ownership boundaries.

## Follow-ups noted during review

- RTCurves has a private `LogInterpolator` duplicating RTCore resampling — consolidate (small cleanup task after wave 2).
- Built-in Harman-style room, B&K 1974 and X-curve targets are approximations (`isApproximation = true`), not digitised from sources. Harman headphone CSVs come from AutoEq (MIT repo; Harman has not separately licensed the curves) — recheck before any commercial distribution.
- Mic-cal parsers are tested against hand-written fixtures only; validate with the user's real calibration file when provided.
- `BiquadProcessor` realtime safety is by inspection only; T12 should add an allocation check.

## Research outcomes (T06, see docs/research.md)

- Verdict: build custom. No free macOS tool does measure → fit → system-wide apply → per-device in one.
- Reference implementations to read before T12/T13 (permissive): OnlyEQ (Unlicense), MacEQ (MIT). Never copy from GPL projects (FineTune, CamillaDSP, BlackHole, Background Music, Element, Carla).
- AutoEq: code MIT; measurement data, results and Harman target CSVs carry NO licence. T15 must fetch on demand (pinned commit, cached index) and never bundle. The two Harman CSVs bundled by T03 are a redistribution risk — fine for personal use; replace with fetch-on-demand before distributing. Name targets "Harman-style" in UI.
- Tap coverage: normal apps covered; hog-mode apps likely not; system sounds, DRM playback, AirPlay untested → coverage matrix belongs in T16.
- Run tap code from the bundled .app (a bare CLI gets its TCC prompt attributed to the terminal/host app).
- T07 defaults to check on review: correct up to transition frequency, cut-only above, capped boosts, skip nulls.
- REW filter text: import-only is acceptable. Mic cal: subtract by default, invert toggle for Dayton.
- VST3 SDK is MIT since 3.8.0; deferred at the time (AU first), built in S04 on 2026-12-19.

## T05 outcomes (see docs/process-tap.md)

- Hardware-in-loop without sound: use Wing Simulator (UID lookup by name) as the loopback device for measure/verify integration tests; X32 Simulator for two-device aggregate path.
- `RT_HW_TESTS=1` without `--filter` plays at −40 dBFS on the default output (Scarlett). Never set it unattended without a filter.
- Tap unverified until permission: captured audio, mute behaviours, render to physical device, latency, default-device switch, sleep/unplug. All belong to T12/T16.
- `AudioPermissions.systemAudioCapture()` uses private `TCCAccessPreflight` via dlsym (diagnostic only) — remove or gate before any distribution.
- Info.plist (T14) needs `NSAudioCaptureUsageDescription` and `NSMicrophoneUsageDescription`.

## T02 outcomes

- Responses from RTMeasure are unsmoothed; callers smooth with RTCore. Clock drift between separate playback/capture devices is not handled in analysis (PlayRecordSession's aggregate drift compensation covers capture).
- Frequency-dependent window droops near the sweep end frequency (~−4 dB at 20 kHz): sweep to ≥22 kHz or trust only ≤18 kHz.
- `Sources/RTMeasure/DSPSupport.swift` duplicates RTCore helpers (grids, dB, phase wrap) — same consolidation cleanup as RTCurves.

## Hardware rig (user, 2026-11-29)

- Scarlett 2i4: output 1 → input 1 is a physical loopback cable (ch 0 → ch 0). Output 2 → R monitor; input 2 = EMM-6.
- `rtprobe` (Sources/rtprobe) plays one sweep and prints levels: `rtprobe Scarlett <dBFS> <secs> 0,1 0,1 <cal>`. Audible — only run when the user has said so.
- First probe (−30 dBFS): loopback flat within 0.5 dB 32 Hz–16 kHz at −12 dB loop gain, latency 243 samples (reported 176). Mic channel peaked −46.7 dBFS with rms ≈ noise floor (−58 dBFS): unusable; needs more mic gain / phantom power check before raising speaker level.
- Bugs seen: band SNR printed −3000 dB for the 62.5 Hz band (sentinel leaking from RTMeasure Quality); leading-silence noise floor reads −58 dBFS even on the cable loopback — check whether the estimate window is contaminated (warm-up / latency) or the interface really is that noisy.
- User OK'd louder (2026-11-29). Probes at −20 and −12 dBFS: mic response repeats within 0.1 dB across all three levels above 100 Hz (acoustic, linear), but mic peak is only −36.7 dBFS at −12 dBFS drive → preamp gain on input 2 is the limit, not speaker level. Working level for now: −12 dBFS, 3 s; do not exceed without asking. Mic arrives 60 samples (~0.43 m) after loopback.
- Noise-floor estimate on the cable loopback moved −58 → −51 dBFS as drive rose 18 dB, so the leading-silence window is contaminated by signal (or playback pre-roll). Fix in RTMeasure Quality before trusting SNR verdicts on hardware.
- Gain raised by user (+14.5 dB on input 2): mic peak −22 dBFS at −12 dBFS drive. Saved recording analysed offline: mic-channel noise is low-frequency room rumble and 50 Hz hum (97% of noise power below 95 Hz); above ~105 Hz the measurement is clean. LF needs longer sweeps/repeats, not more volume. Noise-floor "bug" on loopback = DC/infrasonic drift counted as noise → T19.
- User (2026-11-29): directional usability is enough for now; proper calibration runs (noise sources off, higher volume) are deferred until everything is built. Monitors are 5" — little output below ~100 Hz, so LF SNR there is expected and not worth chasing; never boost the roll-off. Use the saved `measurements/*.wav` for development; no further audible sweeps needed until the user schedules final calibration.

## T07/T09 outcomes

- `ProfileStore.delete` uses `removeItem`; switch to `FileManager.trashItem` (recoverable) — small follow-up.
- `FitResult` has no public memberwise init (add if a caller needs one).
- Format codecs verified against Equalizer APO / CamillaDSP source and docs only, never against the running apps. REW export layout is unverified (import is tolerant).
- Coordinator rule: while agents have work in progress, verify a finished module with exit status checked (not a grep in an && chain), in an isolated scratch package if the shared build is broken.
- User (2026-11-29): green light to request System Audio Recording (user clicks Allow on the prompt — agents never approve it) and to build/set up an audio driver if required. Driver install still needs the user's admin password: deliver an install script, never run sudo.

## T08 outcomes

- RTMeasure's default 500 ms half-Hann gate smooths high-Q LF modes (up to 2.6 dB error <300 Hz in a boomy room; exact when ungated). Room measurements for fitting should use the frequency-dependent window or a long/rectangular gate at LF — decide the product default in T10.
- Sim verified at 48 kHz only; reverberant tail has no frequency-dependent decay.

## T15 outcomes

- `AutoEqCatalog` (actor) fetches on demand at pinned commit 7ae0f56 (8,850 entries, 23 sources), caches under ~/Library/Caches/Roomtone/AutoEq, no AutoEq data in the repo. Build the search index off the main thread (0.2 s debug).
- Follow-ups: first-class attribution field on `Profile` (currently in `unknownFields["autoEqAttribution"]`); CLI `profile autoeq search|import` (asked of T11); app headphone search UI (T14); fetch the two bundled Harman target CSVs through this catalog instead of shipping them; `.latest` commit mode untested against the live API.

## T11 / T18 / T19 outcomes

- CORRECTION: the mic-channel noise is NOT 50 Hz mains hum. It is a harmonic series of 27.06 Hz (~1623 rpm rotating machinery: fan/HVAC/compressor) plus broadband rumble (90% of in-band noise below 59 Hz). Earlier "50 Hz hum" notes above are wrong.
- T19: quality verdict is now per-band with effective (post-deconvolution) SNR; real mic recording = warn, usable 69 Hz–22 kHz; 62.5 Hz band needs ~15 s sweep or 5×3 s repeats; 31 Hz unreachable. `noiseFloorDBFS` now means in-band noise (`rawNoiseFloorDBFS` = old meaning).
- Device latency: loopback 243 samples vs 176 reported (67 unreported) — use loopback timing reference for absolute delay.
- Mic IR shows reflections at 0.35/1.04/1.54 ms (desk bounce likely) — relevant to windowing default (T10).
- T11: `rtcal` complete incl. `profile autoeq search|import`; exit codes 0/1/3 (audio safety)/4 (verify fail)/64.
- T18: driver = two loopback pairs (visible "Roomtone Mic" input + hidden feed; visible "Roomtone Output" + hidden return), UIDs `com.roomtone.device.{mic,mic.feed,output,output.return}`, libASPL v3.1.2 vendored (MIT). Ad-hoc signing believed sufficient locally (existing ad-hoc HAL plug-ins load on this Mac). App must restore previous default input on quit/crash and mirror Output volume/mute.

### T20 — library friction cleanup (done; owner: one agent, touches RTCore/RTMeasure/RTCurves/RTFit/RTProfile/RTAudio/rtcal/rtprobe sequentially)

- RTFit: merge near-duplicate filters pinned at transition limits (three −3 dB Q0.5 at ~14 kHz on the real recording).
- RTProfile: `delete` → trashItem; first-class attribution field; REW export per channel; AutoEq single-call name→entry helper, `fetchProfile` should keep warnings.
- RTCore: `WAV.write` mono dropped 34 trailing frames (223232 vs 223266) — investigate.
- RTMeasure: Codable/stable `QualityReport` (verdict as string), loopback timing-reference option in `MeasurementAnalyzer`, SNR-gate harmonic estimates; rename one of the two `LevelAlignment` types.
- RTAudio: public init for `PlayRecordResult`; Swift constants for driver UIDs (`VirtualDevice.swift`, snippet in docs/driver.md); gate/remove private TCC preflight.
- RTCurves/RTMeasure: replace duplicated interpolation/grid helpers with RTCore; public "parse response file → FrequencyResponse" helper.
- rtcal/rtprobe: surface effectiveSNR, usableRange, recommendation, tonal noise.

## T10 / T12 outcomes (docs/conformance.md, docs/engine.md)

- Conformance: 41 matrix cases — 14 pass, 3 correctly refused, 24 strict expected failures tracing to five fitter/integration defects:
  - D1 (RTFit): boosts at/below the speaker's −3 dB corner; roll-off protection ends early and boost skirts leak in.
  - D1b (RTFit): roll-off protection triggers on the *target's* bass shelf, so Harman-style shelves are never realised on a flat speaker.
  - D2 (RTFit preamp): steady-state preamp lets a full-scale sweep peak at +0.77 dBFS on ringing filter sets. Engine limiter stays regardless.
  - D3 (integration): fit band must be clamped to `QualityReport.usableRange`; verification sweep must compensate preamp.
  - D4 (RTFit): `predicted` should be smoothed(measurement + correction).
- Recommended measurement gate for room fitting: `FixedGate(leftWidth: 0.125, rightWidth: 0.5, leftShape: .halfHann, rightShape: .tukey(taper: 0.5))` → make it the RTMeasure default (T20).
- T21 (done): fix D1, D1b, D2, D4 + duplicate-filter merge in RTFit; D3 in harness; convert expected failures to passes. Owns `Sources/RTFit`, `Tests/RTFitTests`, `Tests/ConformanceTests`, `docs/conformance.md`.
- Engine: EQRenderer exact vs analytic (<1e-6 dB), 0 allocations on the audio thread, 0.25% CPU for 10 biquads stereo/512 frames (release), click-free swaps. Live tap path never ran: permission still notDetermined. After the user allows it: `swift test --filter LiveEngineTests`. Product-path test needs `RT_LIVE_ENGINE_TEST=1` with the user present.
- RTAudio requests from T12 (in T20): `SystemAudioTap` custom tap description + buffer size before start, public `RenderContext` init; then delete RTEngine's `DescribedTapBackend` duplicate (later).
- New targets: `RTAppKit` (testable app logic/view models), `RoomtoneApp` (SwiftUI menu-bar executable), `RTHost` (AU host).

## S01–S03 outcomes (docs/host.md)

- RTHost: AU catalogue, slots/chains (state in `Profile.pluginChain` key `au.chain.<role>`), `AudioInsert` seam, `PassthroughEngine`, `Sidetone` with loudspeaker policy and auto-mute. 42 tests, verified on Wing/X32 simulators with Apple AUs only. Passthrough 5.3 ms at 128 frames on the virtual loop.
- Unverified: real hardware/headphones, AUv3, third-party plugin editors, Mic Feed as aggregate sub-device (driver not installed), real unplug/rate changes. Ducking is a stub.
- T22 (done): integration — RTEngine `RenderInsert` + `CorrectionEngine.setInserts(pre:post:)` + latency field (spec in docs/host.md); RTAudio public aggregate/duplex helper so `HostHAL.swift` can go, `VirtualDevice` constants replace `RoomtoneDeviceUID`; drop RTEngine `DescribedTapBackend`; app UI for effects chain, sidetone, processed-mic toggle.
- Safety note: on the Scarlett, monitors and headphones share outputs 1–2, so sidetone there can only be made safe by the user (policy asks for confirmation).

## T14 / T20 outcomes (docs/app.md)

- App: `dist/Roomtone.app` via `scripts/bundle.sh [--release] [--sign <identity>]` (ad-hoc default). Safe mode `RT_APP_SAFE_MODE=1` (inert engine, no playback, no prompts); `RT_APP_SUPPORT_DIR` relocates data. 59 view-model tests. Nothing visual has been verified.
- Ad-hoc signature changes on every rebuild → TCC grants (mic, system audio) may reset per build; Developer ID signing would stabilise this (user decision pending).
- T20: WAV "truncation" was AVAudioFile.read stopping on 1024-frame boundaries; now native RIFF I/O. New default gate lowers reported effective SNR ~2 dB; real mic recording still warn, usable from 70 Hz.
- T22 scope (integration, one agent): RTCurves resource accessor that works inside a signed .app; RTEngine `RenderInsert`/`setInserts`, output level in `Status`, public `Status` init, drop `DescribedTapBackend` for the new `SystemAudioTap` options, rely on first-cycle watchdog (release builds report permission unknown); RTAudio input level metering + public aggregate/duplex helper; RTHost adopt `RoomtoneVirtualDevice`, delete `HostHAL.swift` duplicate; RTAppKit adopt T20 APIs (store trash, attribution, Codable report), Effects section (chain editor pre/post EQ), Sidetone toggle, processed-mic toggle (only when driver installed), continuous input meter in the wizard.

## T21 outcomes

- Conformance matrix now 36 pass / 3 correctly refused / 2 strict expected failures (was 14/3/24), criteria unchanged. Remaining: D5 boomySubwooferRoom + Harman-style (48 Hz mode 3.22 dB vs 3.0 limit, fitter near-miss), D6 noisyEnvironment + Harman-style (noise shifts the detected corner 53→63 Hz so shelf is under-applied).
- Roll-off protection now derives from the measurement's own shape; realised cascade gain is capped in the protected region. Preamp covers full-scale sweeps (not arbitrary signals → engine limiter stays).
- Room preset above 300 Hz is now genuinely limited to ~3 dB cut per region (no stacking); raise `TransitionLimits.maxCutDB` for deeper treble correction.
- Callers: `config.restricted(to: usableRange)`; verification must compensate preamp (rtcal has both; app wizard has both).

## T22 outcomes

- Full suite: 570 tests, 0 failures, 5 gated skips (clean build, 2026-11-30).
- Engine inserts (`RenderInsert`, `setInserts(pre:post:)`) swap lock-free on a running stream; output meter in `Status`. Effects tab, Monitoring tab (sidetone, processed mic when driver installed), live input meter in wizard, output meter in menu.
- `scripts/verify-bundle.sh [--launch]` checks a bundle; `RT_APP_SAFE_MODE=1 Roomtone --render-previews <dir>` renders the UI offscreen to PNG (18 images in dist/previews, gitignored).
- Coordinator note: commit 135c835 (T21) accidentally included a staged deletion of `Sources/RTHost/HostHAL.swift` from T22's index, so that single commit does not build on its own; the T22 commit restores a building tree. Use `git commit <paths>` (not index-wide commits) while agents share the checkout.
- Remaining work: T17 user docs/README; T16 hardware verify + tap coverage matrix (needs user + System Audio Recording); post-install driver checklist (needs user install); real multi-position calibration; D5/D6 conformance near-misses; VST3 (S04, deferred).

## T17 outcomes and T23 gap list (README.md, docs/first-run-checklist.md, docs/user-guide.md, docs/cli.md, LICENSES.md)

T23 (done 2026-11-30) — gaps found while documenting, all nine closed:
1. `rtcal measure` drives one output channel only → cannot feed the loopback (out 1) and the monitor (out 2) together; add multi-channel output.
2. Wizard sweeps limited to 3/6/12 s, no repeats; level steps cannot hit −12 → add longer sweeps (up to 30 s), repeats, 1 dB fine steps.
3. No separate left/right measurement and fit (Profile supports per-channel overrides) → wizard + rtcal per-channel flow.
4. `verify` does not clamp to the usable range (fit does) → clamp by default, flag to disable.
5. `--level` above −6 exits 64 not 3; `verify --help` prints a raw Swift default.
6. Mic-cal invert toggle (research recommended for Dayton files) missing in RTCurves/app/CLI.
7. No consumer for the driver's "Roomtone Output" fallback device → app must refuse/explain if it is the default output until a fallback path exists (do not build the fallback yet).
8. AutoEq imports use AutoEq's own fit; optional "refit to my target" using the fetched raw curve.
9. Stale text: T11 row mentions `simulate` (never built); LF advice now 23 s / 8×3.2 s for the 62.5 Hz band; docs/conformance.md "Not verified" section.
- Not fixable in software: Scarlett headphones share outputs 1–2 with the monitors (same device, no data source) → manual profile pick there.

## State at loop stop (2026-11-30)

Full suite on a clean build: **603 tests, 0 failures, 5 gated skips** (live AutoEq, two live-engine tests, two RT_HW_TESTS). Conformance: 36 pass / 3 refused / 2 expected failures (D5, D6).

T23 added: multi-channel `rtcal measure`; wizard sweeps 3–30 s × 1–8 repeats, 1 dB level steps, "use suggested settings"; separate L/R calibration (`RTFit.StereoFit`, per-channel EQ in one profile; Profiles editor keeps the right channel but only edits the left → follow-up: right-channel PEQ editor); `verify` clamps to usable range; `--level` > −6 exits 3; mic-cal invert (`MicCalibration.inverted`; judgement: the EMM-6 file 29652.txt stores the mic *response*, invert off — shape reasoning only); guard against correcting into "Roomtone Output"; AutoEq `--refit-target`. Current LF advice for this room: 23 s sweep or 8×3.2 s for the 62.5 Hz band (older "15 s / 5×3 s" notes above are superseded).

Everything remaining needs the user (see docs/first-run-checklist.md):
   (2026-11-30: user allowed it for Claude.app, but tests still see notDetermined — Claude.app launches the agent via a
   `disclaimer` helper, so the TCC-responsible app is `com.anthropic.claude-code`
   (`~/Library/Application Support/Claude/claude-code/<version>/<hash>/claude.app`), not Claude.app. Grant that, or run
   the tests from Terminal.app.)
   T24 (2026-11-30): added `Roomtone.app --live-selftest <abs.json>` (inaudible X32→Wing simulator loopback under
   the app's own TCC identity; see docs/engine.md). Run 1: mic prompt answered, but starting the tap showed NO System
   Audio prompt in 120 s → added an explicit private `TCCAccessRequest` call. Run 2: nobody answered the prompts
   (rebuild reset the ad-hoc grant). Still unverified: needs the user present. Open question for the product: the
   normal app may also need the explicit request; ad-hoc signing loses grants on every rebuild (a stable signing
   identity would fix it — user decision).
1. Allow System Audio Recording → run `swift test --filter LiveEngineTests`, then first launch of `dist/Roomtone.app` and the tap coverage matrix (T16).
2. Real calibration run: multi-position, 20–30 s sweeps, L and R separately, verify step.
3. `Driver/install.sh` (admin) → post-install checklist → processed mic (S05).
4. Sidetone with headphones (monitors off first: Scarlett shares outputs 1–2), third-party Audio Units.
5. Decisions: Developer ID signing; project licence; whether to push to origin.
Open software follow-ups (not blocking): D5/D6 conformance near-misses; right-channel PEQ editor; driver fallback output path; VST3 host (S04) (bundled Harman CSVs: removed in T79).

## State 2026-11-30 (later)
- App is signed with the user's self-signed identity "Roomtone (Dev)": always build with `scripts/bundle.sh --sign "Roomtone (Dev)"` or TCC grants (Microphone + System Audio Recording, both granted) are lost. The user gets a keychain password prompt per build until they allow codesign permanently — keep rebuilds few.
- 661 tests pass (4 gated skips). T25–T30 all done (713 tests pass, 4 gated skips). Nothing left to build unattended. Waiting on user: pick from docs/discovery.md, allow codesign in keychain, live product-path test at the speakers (`RT_LIVE_ENGINE_TEST=1`), real calibration, driver install. T31–T47 in docs/discovery.md are proposals only — wait for the user's pick.

## State 2026-11-30 (evening)
- Discovery picks T31–T40, T42, T43, T48 and follow-ups T49, T50 are built and committed; 1001 tests pass, 5 gated skips (after T51).
- Verified live with the user at the speakers: product path (muted device-stream tap → Scarlett) at unity gain (T49), a wizard calibration ("SMPRO RM5" profile), setup assistant, signed rebuilds without a keychain prompt, driver installed.
- Found live and fixed: wizard plots overflowed their fixed-height box and drew over the form (plots now use minHeight; null captions grouped).
- Still unverified on screen/hardware: hotkeys, Shortcuts actions, trims, per-channel alignment, moving-mic in a real room, target editor dragging, History, coverage rows, outs 3–4 passthrough, processed-mic route, T39 iPhone test.
- Open follow-ups: streaming play+record API in RTAudio (smoother moving-mic); wizard `arrivalAlignmentChoice` reset on re-measure; pair-input choice UI (T49); blind A/B (T31); `rtcal` export preamp parity (T35); HeadphoneLibraryModel refit ignores custom target limit (T48)

## State 2026-12-04 (Wave 5 — UI refinements after live use)
- Full suite after integration: **1110 tests, 0 failures, 37 skipped** (`swift test`, 2026-12-04); driver CTest 4/4 (agent's scratch build).
- T52–T65 built by parallel Opus agents and integrated by the coordinator; all rows are `review`: nothing in Wave 5 has been seen in the live signed app or heard on hardware. Only offscreen renders, fakes, the Wing/X32 simulators and the driver's in-process tests.
- Needs the user: rebuild the signed bundle (`scripts/bundle.sh --sign "Roomtone (Dev)"`); rerun `Driver/build.sh` + `Driver/install.sh` (driver 0.2.0, devices only while the app runs — checklist in docs/driver.md); Input FX on the Scarlett (checklist in the T55 report: status line, meters, QuickTime recording "Roomtone Mic", 44.1 kHz, Airwindows generic editor); in-app uninstall through the real admin prompt; menu-bar VU meter with a running engine (CPU, reference level 0 VU = −10 dBFS RMS); icon in Finder.
- Open decisions: project licence (repo is public); Developer ID + notarisation for releases; when to tag `v0.1.0` (fill in the CHANGELOG date first); private TCC calls before any public release (bundled Harman CSVs: removed in T79).
- Follow-ups: `bundle.sh` should read `VERSION` and take a dist dir (T65); universal app build; Icon Composer `.icon` for macOS 26; merge the near-identical `toggleCorrection`/`toggleBypass` hotkeys; tests for the T64 launch/quit wiring in `AppModel`; `docs/app.md`/`docs/engine.md` sections for T56 (RTA, output monitor) and the `--output` bundle flag; unused `LiveProcessedMicHost`; `DBMeterBar` still lives in `EffectsViews.swift`.
