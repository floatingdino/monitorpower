# MonitorPower app (T14, with T13; T22 integration)

Code: `Sources/MPAppKit/` (all logic, state, view models, SwiftUI views — testable),
`Sources/MonitorPowerApp/` (a small `@main` launcher), `scripts/bundle.sh`, `scripts/verify-bundle.sh`. Tests: `Tests/MPAppKitTests/`.

## Shape

```
MonitorPowerApp (@main) ── AppLifecycleDelegate ── AppModel (main actor, @Observable)
                                                    ├─ ProfileStore  (~/Library/Application Support/MonitorPower)
                                                    ├─ ProfileResolver ──attached──► EngineControlling
                                                    ├─ TargetLibrary (built-ins + Targets/*.json)
                                                    ├─ MicCalLibrary (MicCalibrations/*)
                                                    ├─ SettingsStore (app-settings.json)
                                                    ├─ AutoEqCatalog (actor; ~/Library/Caches/MonitorPower/AutoEq)
                                                    ├─ SidetoneModel, ProcessedMicModel, InputFXModel (MPHost via HostServices)
                                                    └─ effects sync: active profile's AU chains → engine
   windows:  MenuBarView · WizardView(MeasurementWizardModel) · HeadphoneLibraryView(HeadphoneLibraryModel)
             · MoreWindowView(ProfileManagerModel, EffectsModel) · MicCalibrationView(MicTransferCalibrationModel)
             · SetupAssistantView(SetupAssistantModel)
```

Every system dependency is behind a protocol in `Services/Protocols.swift`, bundled in `AppEnvironment`:

| Seam | Live | Safe mode | Tests |
|---|---|---|---|
| `EngineControlling` | `LiveCorrectionEngine` = `CorrectionEngine(.followDefault, .global(mute: .mutedWhenTapped), allowPhysicalOutput: true, ioBufferFrames: 256)` + `resolver.attach(to:)` | `InertEngine` (start throws) | `FakeEngine` (same resolver contract) |
| `AudioDeviceProviding` | `AudioDevice` + `AudioDeviceMonitor` | same (read-only) | `FakeDevices` |
| `MeasurementAudioRunning` | `PlayRecordSession` (+ own −6 dBFS check) | `RefusingAudioRunner` | `FakeAudioRunner` (simulated loopback/room/noise/clipping) |
| `PermissionProviding` | AVCaptureDevice (+ private TCC preflight, diagnostics only) | never prompts | `FakePermissions` |
| `FileTrashing` | `FileManager.trashItem` | same | moves into a scratch dir |
| `LoginItemControlling` | `SMAppService.mainApp`, only with `MP_ENABLE_LOGIN_ITEM=1` and the app in /Applications | deferred | fake |
| `AutoEqTransport` | `URLSessionAutoEqTransport` | same (only on user action) | in-memory routes |
| `HostServices.effects` (`EffectsHosting`) | `LiveEffectsHost`: `PluginCatalogue` + `OutputEffects` → `EngineControlling.installEffects` | `InertEffectsHost` (nothing instantiated) | `InertEffectsHost(catalogue:)` records applies |
| `HostServices.sidetone` (`SidetoneProviding`) | MPHost `Sidetone` | refuses | `FakeSidetoneProvider` |
| `HostServices.processedMic` | `PassthroughEngine` → Mic Feed | not installed, refuses | fake |
| `HostServices.defaultInput` (`DefaultInputSwitching`) | sets `kAudioHardwarePropertyDefaultInputDevice` (explicit click only) | reads, never writes | in-memory fake |
| `HostServices.inputMetering` | MPAudio `InputLevelMeter` (input-only IOProc) | refuses | fake meter |
| `DeviceConditionProviding` (T33, passed to `makeSetupAssistant`, not in `AppEnvironment`) | `LiveDeviceConditions`: `AudioDevice.hogModeOwnerPID` + app name, read-only | same | `FakeConditions` / `PreviewHogConditions` |
| `HostServices.inputFX` (`InputFXHosting`, T27) | `LiveInputFXHost`: one MPHost `InputFXSession` per input device | `InertInputFXHost` (refuses) | `InertInputFXHost(simulateRunning: true)` records applies |

T13 (auto-switching) is the resolver attached to a follow-default engine: on every default-output or
data-source change the engine asks the resolver before audio starts on the new output; every store
change (save, assignment) re-resolves the current output. The app only writes assignments
(`DeviceMatch` with UID + name + optional data source) through the store.

## Channel pairs on multi-output devices (T25)

`DeviceSummary` carries `defaultPair` (live: `AudioDevice.preferredStereoChannels`), `stereoPairs` and a
`resolverOutput` with the pair information; `EngineStatus.pairs` mirrors the engine's `Status.pairs`.

- **Devices tab → Channel pairs** (only devices with more than two outputs): `ProfileManagerModel.pairRows(for:)` —
  one row per pair: the main (default) pair (toggle fixed on; its profile picker writes the device's pair-less rule,
  i.e. the same rule as the assignment table above), then each other pair with **On** (`setPairEnabled` →
  `AssignmentTable.setEnabled`), profile (`setPairProfile`; on a pair without a rule this creates an enabled rule)
  and **Bypass** (`setPairBypass`). Rules are written device-wide (UID + name, no data source) with `pair` set;
  pairs the device doesn't have (rules from another device or hand-written) are shown with a red problem and can't
  be switched on.
- **Menu**: `AppModel.activePairs` (resolver-based, so it works with any `EngineControlling`): "Also playing on —
  Outputs 3–4 · profile / bypassed / no correction", with a warning icon for a problem (missing profile).
- The live engine needs nothing extra: `ProfileResolver.attach` installs the pair provider, and every assignment
  change re-resolves through the store observer (crossfade / 20 ms fade, no stream restart for the device's aligned
  pairs). Engine details: `docs/engine.md` → "Several stereo pairs on one device".
- Not built: per-pair measurement in the wizard (the wizard already measures any output channels; the result is
  assigned to a pair in the Devices tab).

## UX flow

**Menu bar** (MenuBarExtra, window style, `LSUIElement` — no Dock icon):
on/off switch · status line · current output + data source · profile picker for this output (assigns;
scoped to the data source when the device has one, e.g. built-in "Headphones" vs "Internal Speakers") ·
**Target: …** submenu for the active profile (T28: "Instant" = targets fitted before, ✓ = active; "Refit from the
measurement" = the other targets for the profile's kind; disabled with "Can't refit (no measurement)" for imports) ·
"Bypass (level-matched)" (T31; reads "Bypass (compare with uncorrected)" when matching is off) with a small
"Match loudness when bypassed" switch (`AppSettings.levelMatchedBypass`, default on → `AppModel.setLevelMatchedBypass`
→ `EngineControlling.setLevelMatchedBypass` → `CorrectionEngine.bypassMode`; while bypassed a caption says how many dB
quieter bypass plays) · compact plot (measured / target / predicted, or the EQ curve) · output level meter (peak +
RMS after correction and effects, read from the engine 10× a second while the menu is open) · limiter indicator,
DSP load, added latency, "Effects" when plug-ins are in the path · **Hear yourself (sidetone)** toggle (with the
headphone confirmation prompt, latency and the "Muted: …" auto-mute state) · Measure… · Headphones… · More… ·
Setup assistant… · Quit.

**Setup Assistant** window (T33, `WindowID.setupAssistant`, `SetupAssistantModel` + `Views/SetupAssistantView.swift`):
What (speakers / headphones) → Microphone (with cal file / without / not yet; input picker when there is a mic) →
Output → Next step. `SetupAssistantModel.Destination.route(subject:mic:)`: speakers + mic → **Measure** (the chosen
output/input are written to `AppSettings.lastMeasurementOutputUID/InputUID`, so the wizard preselects them); headphones →
**Headphones**; speakers without a mic → "no mic yet" page (recommended mic, correction stays off until you measure);
headphones without a mic → the same page with the AutoEq path (opens Headphones). The readiness checklist
(`readiness: [ReadinessItem]`, states ok / warning / problem / unknown / notNeeded, one-line fix, optional
`RecoveryAction` → `x-apple.systempreferences:` pane) covers System Audio Recording (`.unknown` shown honestly in release
builds), Microphone, output/input sample-rate match, the default output (hog mode via `DeviceConditionProviding`,
aggregate/multi-output, MonitorPower Output, chosen ≠ default) and the mic calibration file for the chosen input. Live:
`observeChanges()` (device stream) in the window's `.task`, refresh on app activation and "Check again". Read-only by
construction: only `microphone()` / `systemAudioRecording()` are called (never `requestMicrophone()`), no engine start,
no audio I/O. First run: `AppSettings.setupAssistantSeen` (false until the window appeared once; settings files from
before T33 decode as not seen, so existing installs see it once). Auto-open: `opensSetupAssistantOnFirstLaunch` on the
menu-bar label (`.task` → `openWindow`) with the menu view as fallback; **never verified on screen**. Skippable on every
step.

**Measure** window (wizard): Setup → Level → Measure → Result → Fit → Save → Verify.

1. *Setup*: output device; **Calibrate** = all ticked channels together (the sweep plays on every ticked channel,
   e.g. loopback output + speaker) or **left and right separately** (left speaker, right speaker and optional loopback
   output channels; each pass drives one speaker + the loopback output); input device + mic channel, optional
   loopback reference channel, mic calibration (import; remembered per input device; **Invert** toggle for files
   that store the correction, remembered per file in `AppSettings.invertedMicCalibrations`), target (built-ins,
   import, bass/tilt sliders for parametric room targets), sweep length (3/6/12/20/30 s), repeats (1–8,
   synchronously averaged), number of mic positions, and the estimated total playback time. A physical output needs
   the explicit "sound will play through X, volume is down" checkbox (cleared whenever the device changes).
2. *Level*: "Play test signal" (1 s sweep 50 Hz–10 kHz) at the shown level; input peak/RMS meter with a
   verdict: clipping (blocks), no signal (blocks), low (warns), good, hot (warns). Level starts at
   −40 dBFS; ± in 3 dB or (segmented "Step" control) 1 dB steps, never above the ceiling; "Allow 6 dB louder"
   raises the ceiling up to −6 dBFS. Left/right mode plays the burst on both speakers + loopback output at once
   (reads at least as hot as each single-speaker sweep). The estimated playback time is repeated here.
   Any change of level or signal path invalidates the reading. "Show live input level" (explicit click; may ask for
   the microphone permission once) runs MPAudio's `InputLevelMeter` on the mic (and loopback) channel: an input-only
   IOProc, nothing is played; it stops when leaving the step, changing the input or starting a sweep.
3. *Measure*: one click per position (prompt between positions; left/right mode sweeps left then right, and keeps
   the pair only when both passes succeeded), progress bar. Analysis averages repeats, uses the
   conformance study's room gate (125 ms half-Hann / 500 ms Tukey 0.5), applies the mic calibration and,
   with a loopback channel, reports the acoustic delay. Positions are power-averaged.
4. *Result*: plot with the trusted (usable) range shaded and a plain-language verdict: trusted range,
   noisy bands, the T19 sweep recommendation, mains hum / tonal noise (fans, HVAC), dropouts, mic distance.
   Refused (no fit possible) when the recording clipped, the sweep wasn't found, or less than two octaves
   are above the noise. When the verdict isn't pass and the analyser recommends more sweep energy, **Use suggested
   settings** adopts the cheapest offered length × repeats reaching it (`WizardAnalysis.suggestedSettings`) and
   returns to the level step; it never changes level or ceiling and plays nothing.
5. *Fit*: type (room / headphones, from the target's category), max filters, max boost, "only correct the
   trustworthy range" (default on → `FitConfig.fmin/fmax` clamped to `QualityReport.usableRange`, D3; left/right:
   the intersection of both). Left/right adds separate vs linked (`MPFit.StereoFit`), the mid-band (300 Hz–3 kHz)
   level match and per-channel preamps sharing one headroom figure. Shows predicted plot, RMS error before → after,
   preamp, fitter warnings; name/kind/assignment. T32 honest scoring: the RMS figures cover the **correctable band**
   only (`FitResult.correctableBefore/After`: fit band minus `FitResult.regions`, the roll-off/edge-guard regions,
   skipped nulls, no-correction zone and parts outside the band); the full-band figure stays as a secondary caption.
   Regions are shaded on the plot (`PlotModel.withRegions`, outside-band ones excluded) with one caption line each,
   and a plain change summary (`FitResult.summary`, `ChangeSummary.make(for:)`; per channel for separate L/R) is shown
   and appended to the profile notes.
6. *Save*: profile with measurement + target snapshots and the fit recipe (`Profile.fitRecipe`, T28: mode, the
   exact `FitConfig` incl. the usable-range clamp, preset, sample rate, usable range, which snapshots), the fitted
   target as the first cached target fit, assigned to the measured output (optionally only
   for its current data source); left/right profiles store `Profile.stereoEQ` (base = left, right override) and one
   snapshot per channel. A running engine applies it immediately via the resolver.
7. *Verify* (optional, explicit click): the same sweep with the fitted filters applied offline (same biquad
   DSP as the engine), renormalised to the checked level, i.e. |preamp| louder than the engine would play it
   (keeps SNR, D3); left/right verifies each speaker with its own filters. Pass = every assessed octave in the fit
   band within ±3 dB of the level-aligned target; octaves outside the verification sweep's own usable range are
   "not assessed" (never fail); also shows RMS agreement with the prediction. T32: the fit's regions are passed to
   `WizardAnalysis.verify(…, regions:)`; octaves are judged on their correctable part, and octaves less than a third
   correctable are "left alone by design" with the region's reason (`VerificationOutcome.Band.leftAlone`), never
   "fail". The plot shades the regions; the correctable-band RMS/max is shown next to the full-band RMS.

**Calibrate a Microphone** window (T26, `WindowID.micCalibration`; opened from More → Microphones and from the wizard's
mic-calibration row): `MicTransferCalibrationModel` + `MicCalibrationView`, Method → Setup → Level → Measure → Result → Save.

- *Method*: side by side, substitution, loopback, known speaker response (one-line explanation each).
- *Setup*: output device + channels, physical-output confirmation (cleared on device change), input device, DUT channel
  (+ reference channel for side by side; must differ), reference cal from `MicCalLibrary` (import; **Invert** remembered
  per file in `AppSettings.invertedMicCalibrations`, as in the wizard), known source (profile `MeasurementSnapshot`s,
  with the usable range/SNR from the stored quality report; imported `mpcal` measurement JSON with its quality data;
  REW/CSV via `ResponseFileParser`), sweep length, repeats (synchronous), sweeps per mic (1–4, each analysed separately
  and combined by `MicTransferInput.combining`, which enables the repeat-spread check), placement guidance per method.
  No reference cal is a warning, not a refusal (same as the CLI).
- *Level*: `AudioSafety` exactly as the wizard (−40 dBFS start, ceiling raised explicitly in 6 dB steps to −6 dBFS,
  passed as `maxOutputGainDB`); one `LevelReading` per recorded channel; clipping / no signal on any channel blocks.
- *Measure*: the same `MeasurementAudioRunning` service and `WizardAnalysis.sweepConfig/analyze` as the wizard (room gate,
  no mic cal applied — the core wants uncalibrated responses); each recorded channel is analysed as its own take. Takes
  that `WizardAnalysis.combine` would refuse (clipping, sweep not found, < 2 octaves above noise) are refused.
  Substitution is a state machine `SubstitutionStage` reference → swap → dut → done: `confirmSwap()` is refused before the
  reference exists, measuring/level checks are refused during `swap`, the level/ceiling are locked once the reference was
  measured, and the new mic needs its own level check.
- *Result*: `MicTransferCalibrator.derive` (the core `mpcal miccal` uses; no maths in the app) → trusted range, offset,
  repeat spread, ripple, the core's warnings and notes; `PlotModel.micCalibration` draws the held curve, the unheld curve
  dotted and shades the untrusted frequencies (`PlotModel.shadeUntrusted`). Core errors (e.g. no trusted range,
  normalisation out of span) are shown instead of a result and block saving. Changing the reference cal / Invert / known
  source re-derives from the same sweeps.
- *Save*: name → file name (path separators replaced), serial, `MicCalibrationFileStyle` (REW/Dayton or miniDSP) via
  `MicCalibration.fileText` with comments (method, normalisation, trusted range, smoothing, reference). **Save to
  calibration library** = `MicCalLibrary.importFile` (now `@Observable`) and clears a stale invert flag; **Save a copy…**
  writes anywhere; **Use this calibration for <input> now** = `AppModel.assignMicCalibration` (per-input mapping, invert
  off, bumps `AppModel.micCalRevision`; an open wizard re-reads its mic cal through `reloadMicCalAssignment`).

**Headphones** window: AutoEq search (index loaded by the catalog actor; "downloaded / cached / Offline —
showing the list cached on …" state, retry), form-factor filter, measurer picker, preview plot (raw,
AutoEq target, predicted), **Correction**: AutoEq's own filters or "Refit to <headphone target>" (`HeadphoneRefit`:
`PEQFitter` `.headphone` on AutoEq's raw curve; the plot then shows raw / your target / refit prediction), attribution +
licence notice (kept either way), import as profile, assign to an output/data source.

**More** window: Profiles (list, rename, duplicate, move to Trash, **Target** picker (T28, below), manual PEQ table + preamp with live plot,
headroom warning, live audition through the running engine, export as Equalizer APO / REW / CamillaDSP /
.mpprofile / FIR WAV, import text or .mpprofile) · Devices (assignment table incl. data source, per-rule
bypass, default profile, global bypass) · Targets (list, import, remove) · Microphones (calibration files,
which inputs use them, **Calibrate a microphone…**, T26 below) · **Effects** (per-profile Audio Unit chain: pick a profile, rows "before the correction EQ" /
"after the correction EQ" with on/off, mix, move up/down, move before/after EQ, Edit… (plug-in window or generic
parameter list, only on click), remove; "Add effect" menu from the catalogue grouped by manufacturer, Apple first,
others "runs isolated"; missing plug-ins keep their settings) · **Monitoring** (sidetone: toggle, level, low cut,
mute, latency + guidance, confirmed outputs; processed microphone, shown only when the T18 driver is installed:
microphone + channel, "Send to MonitorPower Mic", input effects, "Use for all apps" = make MonitorPower Mic the
default input, restored on disable/quit/next launch; **input effects**, T27: per-input strips, below) · Settings (launch at login, sample rate / buffer / latency /
effects latency / load, diagnostics export, load problems).

Effects reach the engine through `AppModel.syncEffects` whenever the active profile (or its chain) changes while
correction is on: bypass/mix edits go to the live units; other edits re-load the chain off the main thread
(serialised; the newest wins). Sidetone safety: refused outputs (speakers) never start; any physical output needs the
user's explicit "I'm using headphones on this output" once per device + data source (persisted), and only then is
`allowPhysicalOutput` set for that start (never persisted as true).

### Input effects (T27)

More → Monitoring → **Input effects** (`InputFXModel`, `Views/InputFXViews.swift`, `more-monitoring-inputs.png`): pick
an input device; group its inputs with **All mono** / **Stereo pairs** or add mono/stereo strips on free inputs (each
strip's channel menu offers only free inputs); per strip: name, channels, live meter (post-effects, pre-mute; 10 Hz),
**FX** on/off (whole-chain bypass), mute, trim, pan (mono) / balance (stereo), latency per destination ("6.0 ms →
Headphones"), its own effect chain (same rows and plug-in editor as the Effects tab), and routes: **Monitor** (output
device + pair or single channel, follows pan), **Sidetone** (no pan), **Processed mic** (only with the driver), each
with level and on/off. "Not processed: In 5, …" lists inputs in no strip. **Run input effects** starts/stops the device.

* Persistence: `input-strips.json` in the support directory (`AppPaths.inputStripsFile`, MPHost `InputStripStore`),
  every edit saved at once; separate from profiles. Never started automatically (not at launch, never in safe mode).
* While running, every edit goes to the host (serialised, newest wins); MPHost applies controls lock-free, edits
  chains in place and swaps strip programs without restarting I/O. An invalid grouping (e.g. a channel in two
  strips) is shown and not handed over; the last valid setup keeps running.
* Safety, stricter than the policy (like the sidetone): routes to a physical output are left out of what the engine
  gets until the user confirmed that output ("I'm using headphones on this output", per device + data source;
  **shared with the sidetone's confirmations**); outputs the policy refuses (built-in speakers, speaker names) are
  dropped with "Refused: …"; virtual outputs need nothing. The engine re-checks on data-source changes and auto-mutes.
* Quit stops every input device (`AppModel.shutdown`).

## State diagram (engine intent)

```
            first enable                Continue
  [Off] ───────────────► [Intro shown] ─────────► [Starting] ──ok──► [On: running | waitingForDevice]
    ▲  ◄──── Not now ────────┘                       │                     │   │
    │                                               fail                 user off / Quit / SIGTERM
    │   (engineEnabled=false persisted,              ▼                     │   │
    └──────── error + recovery button ◄──── [Failed: permission, hog, …] ◄─┘   ▼
                                                                         engine.stop()
  launch: engineEnabled (persisted) && !safe mode → [Starting] directly (intro already acknowledged)
```

Wizard: `setup → levelCheck → measure(×N) → result → fit → save → verify`; `goTo` refuses forward steps
whose preconditions fail (setup problems, stale/clipping/silent level, unusable measurement, no fit),
"Back" always works when idle, "Measure again" returns to the level step.

## Safety behaviours

- **Engine off by default.** It starts only after the user enabled it once (then the choice is
  remembered). A failed start persists "off", so the next launch doesn't loop into the same failure.
- **Never without audio.** The tap uses `.mutedWhenTapped`: originals are muted only while our IOProc
  runs. `stop()` (menu off, Quit, `applicationWillTerminate`, SIGTERM/SIGINT handler) tears down tap +
  aggregate and normal playback resumes. On a crash or `kill -9` the private tap/aggregate die with the
  process and the HAL unmutes — nothing persistent is changed. The app never changes default devices,
  volumes, sample rates or (beyond its own aggregate's per-client buffer) buffer sizes.
- **Playback only on explicit clicks**, at the displayed level, capped by the ceiling (default −40 dBFS,
  user-raised in 6 dB steps, hard max −6 dBFS) which is passed as `PlayRecordSession.maxOutputGainDB`
  (scales louder signals down) and re-checked by `LiveAudioRunner`.
- **Physical outputs** need the confirmation checkbox; only then is `allowPhysicalOutput` set on the
  request. Virtual devices never set it.
- **"MonitorPower Output" is never corrected into** (T23): when it is the default output the menu shows a warning,
  `startEngine` refuses before calling the engine ("Pick your real output" + Sound settings), and `CorrectionEngine`
  itself refuses it (`unsupportedOutputDevice` with `virtualOutputRefusalReason`, mapped to the same message) if
  the default switches to it while running. The driver fallback path is not built.
- **Microphone permission** is requested only when the user clicks a play button.
- **System Audio Recording** prompt only after the first-run explanation and the user's "Continue".
- **Deletes go to the Trash** (profiles, targets, mic calibrations).
- **Safe mode** `MP_APP_SAFE_MODE=1`: engine, audio runner and permission requests are replaced in
  `AppEnvironment.live`, so no code path can reach them; `MP_APP_SUPPORT_DIR=<dir>` points all app data
  (store, settings, targets, AutoEq cache) elsewhere.

## First-run permission flow

1. User flips the switch → explanation card ("needs System Audio Recording … audio never leaves your Mac …
   if it stops, normal playback").
2. "Continue" → `introAcknowledged` saved → `engine.start()` → `AudioDeviceStart` makes coreaudiod ask
   TCC → macOS shows the System Audio Recording prompt for MonitorPower.app (text from
   `NSAudioCaptureUsageDescription`).
3. Allowed: the first IO cycle arrives within the 2 s watchdog → running.
   Not answered in time / denied: `.systemAudioPermissionMissing` → card "Allow System Audio Recording"
   with "Open Privacy Settings" (deep link, best effort) and "Try Again"; audio keeps playing uncorrected.
4. Microphone: asked the first time the user clicks "Play test signal" in the wizard.

Ad-hoc signatures change on every rebuild, so TCC grants can be lost between builds (docs/process-tap.md).

## Bundling

`scripts/bundle.sh [--release] [--sign <identity>] [--scratch-path <dir>] [--no-build]` →
`dist/MonitorPower.app`: `Contents/MacOS/MonitorPower`, Info.plist (bundle id `com.monitorpower.app`,
`LSUIElement`, `LSMinimumSystemVersion` 14.4, both usage strings, version = git tag or 0.1.0, build =
commit count, `MPGitCommit`), `Contents/Resources/MonitorPower_MPCurves.bundle`, hardened runtime with
`com.apple.security.device.audio-input`, ad-hoc unless `--sign` is given (timestamped then). Verifies with
`plutil -lint` and `codesign --verify --strict --deep`.

MPCurves resolves its resources itself (`MPCurvesResources`, T22): `Bundle.main.resourceURL` (`Contents/Resources`
of the signed, relocated app) first, then SwiftPM's locations (next to `Bundle.main`, next to the binary/xctest),
never trapping; `TargetCurve.availableBuiltIns()` is the non-trapping list the app uses (`BuiltInTargets.load()` is now
a thin wrapper; the app's own CSV loader is gone).

`scripts/verify-bundle.sh [--launch]` checks a built bundle: structure (executable, Info.plist keys, resources in
`Contents/Resources`, nothing at the root, signature), `MonitorPower --list-targets` inside the bundle (all six
built-ins load from `Contents/Resources`), and with `--launch` a real safe-mode launch (scratch support dir) whose
stderr must list the targets with "problems: none", then SIGTERM. Last run (T22, debug build): all checks pass.

## Switching targets without recalibrating (T28)

A measured profile keeps its raw (mic-corrected, pre-target, multi-position-averaged) response per channel
(`Profile.measurements`) and its `fitRecipe`. The **Target** picker in More → Profiles and the menu's **Target**
submenu switch the profile's target:

- **Instant** (section "Instant — fitted before"): every target the profile was fitted to is cached in
  `Profile.targetFits` (EQ per channel, target snapshot, predicted curves; most recent first, at most 8). Switching
  applies the cached EQ at once — A/B between targets. Hand edits made in the editor are kept: the current EQ is
  stashed under the current target before switching (shown as "(edited)").
- **Refit from the measurement**: the other targets for the profile's kind (speakers: room / cinema / custom;
  headphones: headphone / custom). `AppModel.retargetProfile` refits the stored measurement off the main thread
  through `ProfileRetargeting.refit` → `MPFit.CalibrationFit.run`, the function the wizard's fit runs, with the
  stored settings, so the result is identical to a fresh fit of that measurement to that target (tested for single,
  separate and linked L/R). **Refit** fits the active target again (replaces its cached fit).
- The result is saved through `AppModel.save`; the store observer makes the resolver re-resolve, and a running engine
  swaps to the new EQ with its usual glitch-free profile swap.
- Refused while the editor has unsaved edits. A note under the picker says what a refit uses: the calibration's
  settings; preset defaults for profiles saved before T28 (kind → `room`/`headphone`, usable range from the stored
  quality report) and AutoEq imports (headphone preset on AutoEq's raw curve = "Refit to my target"); an estimate
  (original target − filters) when only the target is known; otherwise why it can't refit (imported EQ files, hand-made
  profiles) — their cached fits (e.g. "AutoEq's own filters") still switch.

## Keyboard shortcuts and Shortcuts actions (T36)

**Global hotkeys.** `Support/GlobalHotkeys.swift`: `KeyCombo` (Carbon key code + Carbon modifier mask, Codable,
`displayString` "⌃⌥⇧⌘M" from a fixed US-ANSI key-name table, `accessibilityLabel`, `validationProblem`: needs ⌘/⌥/⌃
unless it is F1–F20), `HotkeyAction` (`toggleCorrection`, `toggleBypass`, `nextProfile`), the `HotkeyRegistering`
seam and `CarbonHotkeyRegistrar` (`RegisterEventHotKey` + one `InstallEventHandler` on the application target: no
Accessibility / Input Monitoring permission, no event tap; the key press is consumed). `Models/HotkeyModel.swift`
owns the shortcuts: no defaults, persisted in `AppSettings.hotkeys` (`[rawValue: KeyCombo]`), `assign` returns
`.assigned` / `.invalid` / `.conflict(otherAction)` / `.unavailable` (another app owns it; nothing saved, previous
combo re-registered), saved combos that fail at launch show a problem but are kept, `suspend()`/`resume()` while the
recorder listens. The delegate creates it with the Carbon registrar (`AppModel.hotkeys`, nil in tests) and calls
`start()`; More → Settings → **Keyboard shortcuts** (`Views/HotkeySettingsView.swift`) records with a *local*
`NSEvent` monitor (Esc cancels, ⌫ clears).

**Shared control surface.** `Models/AppControlActions.swift` (extension on `AppModel`): `setCorrection(_:)`,
`toggleCorrection()`, `toggleBypassFromControl()`, `selectProfileForCurrentOutput(id:)`, `nextProfile(after:)` /
`selectNextProfile()` (wraps through `profiles` order; first when none), `perform(_ HotkeyAction)`. Errors are
`AppControlError`. Neither path ever triggers the first-run explanation's permission prompt: before correction was
turned on once, the hotkey queues the explanation (shown when the menu opens) and the intent fails with
`.needsFirstRun`. Bypass requires running correction.

**App Intents.** `Intents/MonitorPowerIntents.swift`: `ToggleCorrectionIntent`, `SetCorrectionIntent(enabled:)`,
`ToggleBypassIntent`, `SetProfileIntent(profile:)` (assigns to the current output, like the menu picker),
`GetCurrentProfileIntent` (returns `ProfileEntity?`), `ProfileEntity` + `ProfileEntityQuery` (`EntityStringQuery`
over `AppModel.profiles`: by id keeping order, case/diacritic-insensitive name match, suggestions = all) and
`MPAppKitIntentsPackage`; the app target declares `MonitorPowerAppIntentsPackage` including it. Intents run in the
app process; `Intents/IntentAppBridge.swift` hands them the model: the delegate registers it at init and marks it
ready after `launch()`; an intent waits up to 10 s (`.appNotReady`). **When the app isn't running**, macOS launches
it (background, it is an `LSUIElement` agent) to perform the intent, so the normal launch runs first (including
restoring the engine choice). No intent sets `openAppWhenRun`.

**Metadata.** SwiftPM has no App Intents step. `scripts/bundle.sh` (when `xcrun --find appintentsmetadataprocessor`
succeeds) builds with `-emit-const-values` + `-const-gather-protocols-file` (Xcode 26's protocol list), then runs the
processor twice like Xcode does for a static package: MPAppKit → `extract.actionsdata`, then MonitorPowerApp with
`--static-metadata-file-list` → `Contents/Resources/Metadata.appintents` (before signing). Missing tool or const values
→ warning, bundle continues without metadata. Checked by hand against scratch builds (debug and release): the output
lists the 5 actions, `ProfileEntity` and `ProfileEntityQuery`, and the release binary keeps the intent types.

**Unverified:** hotkeys firing in the running app (Carbon registration was never exercised; tests use a fake
registrar), the recorder UI, the intents appearing in or running from Shortcuts (needs `bundle.sh` + signing and a
look at Shortcuts.app; if they don't appear, re-login so the metadata is re-indexed), whether the runtime accepts
intent types defined in the statically linked MPAppKit module, launch-on-demand by an intent.

## Offscreen previews

`MP_APP_SAFE_MODE=1 MP_APP_SUPPORT_DIR=<scratch> <app binary> --render-previews dist/previews` renders the main views
with sample data to PNG (borderless windows never shown; `NSView.cacheDisplay` — no screen capture, no Screen Recording
permission) on an in-memory environment (`AppEnvironment.preview`: fake engine, devices, a simulated room for the
wizard, an invented AutoEq index, an invented plug-in catalogue). Files: `menu.png`, `menu-dark.png`,
`menu-sidetone-confirm.png`, `wizard-1-setup` … `wizard-7-verify.png`, `wizard-lr-1-setup`, `wizard-lr-2-level`,
`wizard-lr-4-result`, `wizard-lr-5-fit`, `wizard-lr-7-verify.png` (separate left/right flow), `headphone-library.png`, `more-profiles.png`,
`more-devices.png`, `more-monitoring-inputs.png` (T27: an 8-input device as one stereo + two mono strips, three running), `more-devices-pairs.png` + `menu-pairs.png` (T25: outputs 3–4 of the 4-output preview interface on
with their own profile), `more-effects.png`, `more-effects-dark.png`, `more-monitoring.png`, `sidetone-confirm.png`,
`more-settings.png`, `more-profiles-retarget.png` (T28: the measured profile refitted to B&K 1974 from its stored
measurement, Harman one click away), `more-microphones.png`, and the mic-calibration flow (T26):
`miccal-1-method`, `miccal-2-setup`, `miccal-3-level`, `miccal-4-swap`, `miccal-4b-level-new-mic`, `miccal-5-result`,
`miccal-6-save`, `miccal-sidebyside-setup.png`, the setup assistant (T33: `setup-1-subject`, `setup-2-microphone`,
`setup-3-output`, `setup-4-measure`, `setup-4-nomic-speakers` (with an invented app hogging the interface),
`setup-4-headphones-dark.png`) (substitution with an invented 30 Hz–16 kHz reference file, so both ends are
shaded; the deterministic preview room makes the "new" mic measure like the reference, so the curve is that file's
shape). `LiveMeterAndT20Tests.testPreviewRendererWritesPNGs` renders them all in tests. Offscreen
rendering shows controls in their inactive-window look (grey switches/accents).

## Manual test script (with the user present)

Run from a fresh `scripts/bundle.sh` build; move it to /Applications first if testing launch at login
(`MP_ENABLE_LOGIN_ITEM=1`). Monitors at a low volume.

1. Launch `dist/MonitorPower.app`. Menu-bar icon appears, no Dock icon, correction off, current output shown.
2. Flip the switch → explanation → Continue → System Audio Recording prompt → Allow. Status "Correcting
   all Mac audio". Play music: no doubled/comb-filtered sound; Bypass toggles audibly only if a profile is
   assigned. Switch output in Control Centre (e.g. to headphones): the menu shows the new device and its
   profile within ~0.5 s. Unplug/replug the interface.
3. Deny path (on a second machine/user or after `tccutil`-free reset in System Settings): card with
   "Open Privacy Settings" opens the right pane; music keeps playing.
4. Quit from the menu while music plays → music continues uncorrected, no gap of silence > ~0.5 s.
   Relaunch: engine restarts automatically. `kill -9` the app while music plays → music continues.
5. Measure: choose Scarlett out 2 / in 2 (EMM-6), load `/Users/sam/Downloads/29652.txt`, target
   Harman-style; confirm physical output; Play test signal at −40, raise ceiling/level until "Good"
   (expect ≈ −12 dBFS per BACKLOG); 6 s sweep; check verdict text (trusted range ≈ 69 Hz–22 kHz, 27 Hz
   tonal note); fit; save + assign; verify. Check the profile shows in the menu plot.
6. Headphones: search "HD 600", preview, import, assign to the headphone output; plug headphones → switch.
7. More: edit a filter with Live audition on (audible change, no clicks); export each format and open the
   files; delete a profile (appears in Trash); diagnostics export.
8. Visual check in light and dark mode: plot colours/dashes distinguishable, text readable, no clipped
   layouts at default sizes. Compare with `dist/previews/*.png`.
9. Effects: More → Effects, profile = the one playing, Add effect → AUNBandEQ "after EQ", Edit… → pull a band down
   12 dB (audible), close the panel, toggle it off/on (no click), move it before the EQ; quit + relaunch → restored.
   Add a third-party effect → "runs isolated" (Activity Monitor shows `AUHostingService`); licence dialogs possible.
10. Wizard level step: "Show live input level" → the meter moves when you talk/clap, nothing plays; Back stops it.
11. Sidetone, **headphones only, monitors turned down, mic away from the headphones, level −20 dB**: menu toggle →
    the app asks "Are you listening on headphones on …?" (also for the built-in headphone jack) → confirm → you hear
    yourself; latency label shows (< 10 ms at 64 frames on the built-in jack). Unplug the headphones → "Muted: …" in
    red, no sound from the speakers; unmute stays refused until headphones are back. On the Scarlett (monitors share
    outputs 1–2!) confirm only with the monitors muted.
12. After installing the driver (`Driver/install.sh`): More → Monitoring shows "Processed microphone": pick the
    EMM-6 input, Send to MonitorPower Mic, add AUNBandEQ, record "MonitorPower Mic" in QuickTime (EQ audible).
    "Use for all apps" → System Settings → Sound → Input shows MonitorPower Mic; turn it off / quit → your previous
    input is back. Force-quit while it is the default, relaunch → previous input restored.

## Known gaps

- Setup assistant (T33): tested with fakes (routing, checklist states, first-run flag, no prompts/playback/engine) and
  seen only as offscreen renders. Whether the first-launch auto-open fires from the menu-bar label is unverified (the
  menu view is the fallback trigger). Multi-output devices are recognised by aggregate transport + name only.
- **Nothing visual was seen**: the views compile and the view models are tested, but no window or the
  menu was looked at (no UI automation allowed). Layout, colours and dark mode are unverified.
- The live engine path (tap → EQ → output, muting, switching, permission prompt inside the .app) is
  unverified, as in docs/engine.md; the safe-mode launch only proves the bundle starts.
- Seen only as offscreen renders (`dist/previews`), never as live windows or with real hardware.
- Effects, sidetone, processed mic and the live input meter are tested with fakes (and MPHost/MPAudio on the
  virtual simulators); never with the real tap (permission), real headphones, the driver, or third-party plug-ins.
- Effects are synced to the engine after the resolver switched profiles (the EQ switches first, plug-ins follow a
  moment later).
- The processed-mic route does not restart itself at launch (it starts on the user's click); its input chain is
  edited as persisted state (no editor window for input plug-ins yet).
- Verification applies the correction offline to the sweep (identical DSP), not through the system tap.
- Input effects (T27) are tested with a fake host (view model) and MPHost on offline buffers + the Wing simulator;
  never with a real interface, real headphones, the driver's Mic Feed or third-party plug-ins. The processed-mic
  section and an input strip routed to the processed mic both feed MonitorPower Mic and are mixed there.
- Per-channel (L/R) profiles: the wizard and `mpcal fit --measurement-left/-right` create them. The More → Profiles
  PEQ editor shows and edits only the left (base) channel; saving keeps the right channel's EQ unchanged (since T23;
  it used to make the profile linked). There is no editor for the right channel yet.
- Retargeting (T28) is tested with the simulated room and synthetic measurements only. Profile notes keep the text
  written at calibration ("Fitted to …"); the Target picker shows the active target. Refits of large room fits take
  a moment (debug builds: seconds), shown as "Fitting…"; the menu shows no progress.
- Mic transfer calibration in the app (T26) is tested with `FakeAudioRunner` capsules per input channel (each method end
  to end, the substitution stages, refusals, file round trips) and seen only as offscreen previews; never with real mics,
  a real swap, or a real loopback cable. The wizard's room gate (125 ms / 500 ms) is used as is; close placement keeps
  reflections out, and the core warns about ripple, but no shorter gate is offered.
- FIR WAV is export-only; REW text imports but REW can't read our export (format limitation).
- System Settings deep links are undocumented anchors (best effort).
- Launch at login is never registered by development builds.
- `AudioPermissions.systemAudioCapture()` (private preflight) is used only for diagnostics (`unknown` in release).

## T20 APIs adopted (T22)

`ProfileStore(trash:)` → profile deletes go through `environment.trash` (`store.delete`); `Profile.attribution`
(was `autoEqAttribution`); the worst position's `QualityReport` (Codable) is saved with a measured profile in
`unknownFields["measurementQuality"]`; `ResponseAverager.average(alignment: ResponseLevelAlignment.none)`;
`AutoEqIndex.resolve` (Return in the headphone search picks an exact/unique match: `selectBestMatch()`);
`fetchProfileWithWarnings` (preview keeps the import warnings); `RecordedTake.init(PlayRecordResult)` (public T20 init);
MPCurves' own resource accessor replaces the app's CSV loader. `ResponseFileParser.measurement` has no caller in the
app (it only parsed response files in the removed loader).
