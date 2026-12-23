# Roomtone app (T14, with T13; T22 integration)

Code: `Sources/RTAppKit/` (all logic, state, view models, SwiftUI views — testable),
`Sources/RoomtoneApp/` (a small `@main` launcher), `scripts/bundle.sh`, `scripts/verify-bundle.sh`. Tests: `Tests/RTAppKitTests/`.

## Shape

```
RoomtoneApp (@main) ── AppLifecycleDelegate ── AppModel (main actor, @Observable)
                                                    ├─ ProfileStore  (~/Library/Application Support/Roomtone)
                                                    ├─ ProfileResolver ──attached──► EngineControlling
                                                    ├─ TargetLibrary (built-ins + Targets/*.json)
                                                    ├─ MicCalLibrary (MicCalibrations/*)
                                                    ├─ SettingsStore (app-settings.json)
                                                    ├─ AutoEqCatalog (actor; ~/Library/Caches/Roomtone/AutoEq)
                                                    ├─ SidetoneModel, ProcessedMicModel, InputFXModel (RTHost via HostServices)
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
| `LoginItemControlling` | `SMAppService.mainApp`, only with `RT_ENABLE_LOGIN_ITEM=1` and the app in /Applications | deferred | fake |
| `AutoEqTransport` | `URLSessionAutoEqTransport` | same (only on user action) | in-memory routes |
| `HostServices.effects` (`EffectsHosting`) | `LiveEffectsHost`: `PluginCatalogue` + `OutputEffects` → `EngineControlling.installEffects` | `InertEffectsHost` (nothing instantiated) | `InertEffectsHost(catalogue:)` records applies |
| `HostServices.sidetone` (`SidetoneProviding`) | RTHost `Sidetone` | refuses | `FakeSidetoneProvider` |
| `HostServices.processedMic` | `PassthroughEngine` → Mic Feed | not installed, refuses | fake |
| `HostServices.defaultInput` (`DefaultInputSwitching`) | sets `kAudioHardwarePropertyDefaultInputDevice` (explicit click only) | reads, never writes | in-memory fake |
| `HostServices.inputMetering` | RTAudio `InputLevelMeter` (input-only IOProc) | refuses | fake meter |
| `DeviceConditionProviding` (T33, passed to `makeSetupAssistant`, not in `AppEnvironment`) | `LiveDeviceConditions`: `AudioDevice.hogModeOwnerPID` + app name, read-only | same | `FakeConditions` / `PreviewHogConditions` |
| `AppEnvironment.coverage` (`CoverageProbing`, T42; nil = live) | `LiveCoverageProbe`: RTAudio `AudioCoverage.snapshot` + `AudioCoverageMonitor` listeners, app names/icons from `NSRunningApplication`, read-only | same | `FakeCoverageProbe` / `StaticCoverageProbe` |
| `HostServices.inputFX` (`InputFXHosting`, T27) | `LiveInputFXHost`: one RTHost `InputFXSession` per input device | `InertInputFXHost` (refuses) | `InertInputFXHost(simulateRunning: true)` records applies |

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
correction switch (T53: the bypass — on = corrected, off = bypassed; `AppModel.isCorrecting` / `setCorrected(_:)`;
"on" also starts a stopped or failed engine, the first time via the explanation card; there is no master off), with
the output's headphones/speaker icon (tinted by engine state) next to the title and, under it, the output + data source
plus a short state when not simply correcting (T73, `MenuBarView.headerSubtitle`: "Name · Bypassed", "· No profile",
"· Starting…", "· Not running", "· Stopped — see message", "· Safe mode"; "Waiting for an output device") · profile
picker for this output (assigns; scoped to the data source when the device has one, e.g. built-in "Headphones" vs
"Internal Speakers"; a warning line only when the profile has a problem, no "assigned to…" caption) · while bypassed
with loudness matching, a caption saying how many dB quieter bypass plays · compact plot (measured / target /
predicted, or the EQ curve, live spectrum behind) · output level meter (momentary loudness bar, sample-peak extension,
LUFS-I tick (T75) after correction and effects; LUFS-I and its reset on the meter's tooltip / click; the
limiter, DSP load, latency and effects are on the menu-bar icon, T60) · coverage line (T42/T50) and, on the global
fallback tap, "Level may be reduced (compatibility tap)" (T50) · **Hear yourself (sidetone)** switch, right-aligned
(with the headphone confirmation prompt, latency and the "Muted: …" auto-mute state) · **Options…** · **Quit
Roomtone**. Edges (T73): every block shares the popover's 12 pt content insets; the compact meter's bar starts
at the plot well (`ResponsePlotView.leadingGutter(compact:)`, "OUT" sits in that gutter flush left like the Y tick
labels), or on the left edge under the standalone spectrum; switches end on the right edge.

**Empty state** (T54, `AppModel.showsEmptyState`: an output, no profile resolved for it, no error, no first-run card):
instead of the profile details the menu shows one line (the header names the output, "· No profile") and **Set up correction…** (opens the setup
assistant), plus the profile picker ("Or use a profile") when profiles exist.

T52 moved out of the menu: the target submenu and the tone trims (both in Options → Profiles, which opens on the
active profile; the Profiles tab's top bar names the current output's profile with **Edit** to select it, and has
**New calibration…** / **Headphone library…** / **Setup assistant…**) and "Match loudness when bypassed" (Options →
Settings → Bypass; `AppSettings.levelMatchedBypass`, default on → `AppModel.setLevelMatchedBypass` →
`EngineControlling.setLevelMatchedBypass` → `CorrectionEngine.bypassMode`).

**Setup Assistant** window (T33, `WindowID.setupAssistant`, `SetupAssistantModel` + `Views/SetupAssistantView.swift`):
What (speakers / headphones, plus two direct buttons — **Measure speakers…** / **Find headphones…**,
`takeShortcut(_:)`: marks the assistant seen, preselects the default output for the wizard, opens the window; T54) →
Microphone (with cal file / without / not yet; input picker when there is a mic) →
Output → Next step. `SetupAssistantModel.Destination.route(subject:mic:)`: speakers + mic → **Measure** (the chosen
output/input are written to `AppSettings.lastMeasurementOutputUID/InputUID`, so the wizard preselects them); headphones →
**Headphones**; speakers without a mic → "no mic yet" page (recommended mic, correction stays off until you measure);
headphones without a mic → the same page with the AutoEq path (opens Headphones). The readiness checklist
(`readiness: [ReadinessItem]`, states ok / warning / problem / unknown / notNeeded, one-line fix, optional
`RecoveryAction` → `x-apple.systempreferences:` pane) covers System Audio Recording (`.unknown` shown honestly in release
builds), Microphone, output/input sample-rate match, the default output (hog mode via `DeviceConditionProviding`,
aggregate/multi-output, Roomtone Output, chosen ≠ default) and the mic calibration file for the chosen input. Live:
`observeChanges()` (device stream) in the window's `.task`, refresh on app activation and "Check again". Read-only by
construction: only `microphone()` / `systemAudioRecording()` are called (never `requestMicrophone()`), no engine start,
no audio I/O. First run: `AppSettings.setupAssistantSeen` (false until the window appeared once; settings files from
before T33 decode as not seen, so existing installs see it once). Auto-open: `opensSetupAssistantOnFirstLaunch` on the
menu-bar label (`.task` → `openWindow`) with the menu view as fallback; **never verified on screen**. Skippable on every
step.

**Measure** window (wizard): Setup → Level → (Sub setup, SB11: only with a subwoofer on the main speakers' outputs; [subwoofers.md](subwoofers.md#wizard-step-for-a-sub-on-the-main-outputs-sb11)) → Measure → Result → Fit → (Subwoofer, SB10: only with a subwoofer output chosen in Setup; [subwoofers.md](subwoofers.md#wizard-step-sb10)) → Save → Verify.

1. *Setup*: output device; **Calibrate** = all ticked channels together (the sweep plays on every ticked channel,
   e.g. loopback output + speaker) or **left and right separately** (left speaker, right speaker and optional loopback
   output channels; each pass drives one speaker + the loopback output); input device + mic channel, optional
   loopback reference channel, mic calibration (import; remembered per input device; **Invert** toggle for files
   that store the correction, remembered per file in `AppSettings.invertedMicCalibrations`), target (built-ins,
   import, bass/tilt sliders for parametric room targets), sweep length (3/6/12/20/30 s), repeats (1–8,
   synchronously averaged), number of mic positions (1 "centre only", 3, 5, 9), and the estimated total playback time. A physical output needs
   the explicit "sound will play through X, volume is down" checkbox (cleared whenever the device changes).
2. *Level*: "Play test signal" (1 s sweep 50 Hz–10 kHz) at the shown level; input peak/RMS meter with a
   verdict: clipping (blocks), no signal (blocks), low (warns), good, hot (warns). Level starts at
   −40 dBFS; ± in 3 dB or (segmented "Step" control) 1 dB steps, never above the ceiling; "Allow 6 dB louder"
   raises the ceiling up to −6 dBFS. Left/right mode plays the burst on both speakers + loopback output at once
   (reads at least as hot as each single-speaker sweep). The estimated playback time is repeated here.
   Any change of level or signal path invalidates the reading. "Show live input level" (explicit click; may ask for
   the microphone permission once) runs RTAudio's `InputLevelMeter` on the mic (and loopback) channel: an input-only
   IOProc, nothing is played; it stops when leaving the step, changing the input or starting a sweep.
3. *Measure* (T34, `GuidedMeasureStep` in `Views/MeasurePositionViews.swift`): position-count picker (Centre only /
   3 / 5 / 9) and a top-down `PositionMapView` of numbered spots from `RTMeasure.MeasurementSpotLayout` (centre first,
   then left, right, front, behind, diagonals; 40 cm apart, clamped to 30–50 cm), the next spot highlighted, with the
   spot's instruction, an ear-height hint and a mic-angle reminder from the selected cal file's `orientation`
   (90° → point at the ceiling; 0° → at the speakers / the midpoint in left/right mode; unknown → "same way at every
   spot"). One click per position (left/right mode sweeps left then right, and keeps the pair only when both passes
   succeeded). Every finished position (`PositionTake`) updates the running power average (`outcome`, and
   `rightOutcome`) and the overlay plot (`positionOverlayPlot(right:)`: each position thin, the average bold, target).
   `RTMeasure.PositionConsistency.check` compares each position with the dB average of the others (1/3-octave
   smoothed, level-aligned over 200 Hz–1 kHz, within the common usable range up to 16 kHz): more than 6 dB above
   1 kHz flags the spot ("check the mic is pointing the same way"); more than 6 dB below 1 kHz is reported as normal
   for bass. Each position can be **Redo**ne (replaces it) or **Drop**ped (skipped; "Measure again" brings it back);
   any change recomputes the average and clears the fit. "Centre only" goes straight to Result as before; with
   several positions the step stays until **Next: Result** (or "Continue with N of M" early). Analysis averages
   repeats, uses the conformance study's room gate (125 ms half-Hann / 500 ms Tukey 0.5), applies the mic calibration
   and, with a loopback channel, reports the acoustic delay.
4. *Result*: plot with the trusted (usable) range shaded and a plain-language verdict: trusted range,
   noisy bands, the T19 sweep recommendation, mains hum / tonal noise (fans, HVAC), dropouts, mic distance.
   Refused (no fit possible) when the recording clipped, the sweep wasn't found, or less than two octaves
   are above the noise. When the verdict isn't pass and the analyser recommends more sweep energy, **Use suggested
   settings** adopts the cheapest offered length × repeats reaching it (`WizardAnalysis.suggestedSettings`) and
   returns to the level step; it never changes level or ceiling and plays nothing.
5. *Fit*: type (room / headphones, from the target's category), max filters, max boost, "only correct the
   trustworthy range" (default on → `FitConfig.fmin/fmax` clamped to `QualityReport.usableRange`, D3; left/right:
   the intersection of both). Left/right adds separate vs linked (`RTFit.StereoFit`), the mid-band (300 Hz–3 kHz)
   level match and per-channel preamps sharing one headroom figure. Shows predicted plot, RMS error before → after,
   preamp, fitter warnings; name/kind/assignment. T32 honest scoring: the RMS figures cover the **correctable band**
   only (`FitResult.correctableBefore/After`: fit band minus `FitResult.regions`, the roll-off/edge-guard regions,
   skipped nulls, no-correction zone and parts outside the band; T51: also `.boostLimited` spans still > 1 dB below
   the target where a boost limit — per-filter Boost, total boost, the roll-off ramp or a null's boost limit (not the
   transition's) — is used up or well below what the target needs; `PEQFitter.boostLimitedRegions`, only on
   `FitResult.regions`, never on `PEQFitter.regions(measurement:config:)`); the full-band figure stays as a secondary
   caption.
   Regions are shaded on the plot (`PlotModel.withRegions`, outside-band ones excluded) with one caption line each,
   and a plain change summary (`FitResult.summary`, `ChangeSummary.make(for:)`; per channel for separate L/R) is shown
   and appended to the profile notes.
6. *Save*: profile with measurement + target snapshots (T34: with several positions each snapshot also keeps the
   per-position responses, `MeasurementSnapshot.positions`, magnitude only; optional and omitted when nil, so older
   profiles decode unchanged and retargeting still fits `raw`, the average) and the fit recipe (`Profile.fitRecipe`, T28: mode, the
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
   "fail" (a partly lifted boost-limited span reads "left short by design"; several share one plot caption line). The
   plot shades the regions; the correctable-band RMS/max is shown next to the full-band RMS. On the preview room the
   62.5 Hz (ramp zone above the roll-off) and 125 Hz (dip beyond the boost limits) octaves are now judged only on
   their correctable part and pass.

**Calibrate a Microphone** window (T26, `WindowID.micCalibration`; opened from the wizard's
mic-calibration row, **No file? Calibrate a mic…**; the Options tab for calibration files was removed in T67): `MicTransferCalibrationModel` + `MicCalibrationView`, Method → Setup → Level → Measure → Result → Save.

- *Method*: side by side, substitution, loopback, known speaker response (one-line explanation each).
- *Setup*: output device + channels, physical-output confirmation (cleared on device change), input device, DUT channel
  (+ reference channel for side by side; must differ), reference cal from `MicCalLibrary` (import; **Invert** remembered
  per file in `AppSettings.invertedMicCalibrations`, as in the wizard), known source (profile `MeasurementSnapshot`s,
  with the usable range/SNR from the stored quality report; imported `rtcal` measurement JSON with its quality data;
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
- *Result*: `MicTransferCalibrator.derive` (the core `rtcal miccal` uses; no maths in the app) → trusted range, offset,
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

**Options** window (`WindowID.more`, titled "Roomtone Options"; "More" before T52): Profiles (top bar: current
output's profile + Edit, New calibration… / Headphone library… / Setup assistant…; under it the full output monitor
(T69: `OutputMonitorView(compact: false, showsSpectrum: false)` — meter, peak (dBTP, T76), LUFS-I (T75: click or
the accessibility action "Reset" restarts it; tooltip shows how long it has integrated), latency, DSP load, effects, limiter;
the live spectrum is drawn behind the editor's plot when the profile shown is the one playing); list, rename, duplicate, move to Trash, **Target** picker (T28, below), manual PEQ table + preamp with live plot,
headroom warning, live audition through the running engine, export as Equalizer APO / REW / CamillaDSP /
.rtprofile / FIR WAV, import text or .rtprofile) · Devices (assignment table incl. data source, per-rule
bypass, default profile, global bypass) · Targets (list, import, remove) · **Effects** (per-profile Audio Unit chain: pick a profile, rows "before the correction EQ" /
"after the correction EQ" with on/off, mix, move up/down, move before/after EQ, Edit… (plug-in window or generic
parameter list, only on click), remove; "Add effect" menu from the catalogue grouped by manufacturer, Apple first,
others "runs isolated"; missing plug-ins keep their settings) · **Microphones** (tag `monitoring`; called "Monitoring" before T70. Sidetone: toggle, level, low cut,
mute, latency + guidance, confirmed outputs; processed microphone, shown only when the T18 driver is installed:
microphone + channel, "Send to Roomtone Mic", input effects, "Use for all apps" = make Roomtone Mic the
default input, restored on disable/quit/next launch; **input effects**, T27: per-input strips, below) · Settings (launch at login, **Match loudness when bypassed**, keyboard shortcuts, **About** (T61: version from
`CFBundleShortVersionString`/`CFBundleVersion`, "Development build" unbundled; SwiftUI `Link`s from `Support/AppLinks.swift`
to the GitHub releases, new issue and repository pages — no network request by the app, no auto-update), sample rate / buffer / latency /
effects latency / load, diagnostics export, load problems).

Effects reach the engine through `AppModel.syncEffects` whenever the active profile (or its chain) changes while
correction is on: bypass/mix edits go to the live units; other edits re-load the chain off the main thread
(serialised; the newest wins). Sidetone safety: refused outputs (speakers) never start; any physical output needs the
user's explicit "I'm using headphones on this output" once per device + data source (persisted), and only then is
`allowPhysicalOutput` set for that start (never persisted as true).

### Input effects (T27)

Options → Microphones → **Input effects** (`InputFXModel`, `Views/InputFXViews.swift`, `more-monitoring-inputs.png`): pick
an input device; group its inputs with **All mono** / **Stereo pairs** or add mono/stereo strips on free inputs (each
strip's channel menu offers only free inputs); per strip: name, channels, live meter (post-effects, pre-mute; 10 Hz),
**FX** on/off (whole-chain bypass), mute, trim, pan (mono) / balance (stereo), latency per destination ("6.0 ms →
Headphones"), its own effect chain (same rows and plug-in editor as the Effects tab), and routes: **Monitor** (output
device + pair or single channel, follows pan), **Sidetone** (no pan), **Processed mic** (only with the driver), each
with level and on/off. "Not processed: In 5, …" lists inputs in no strip. **Run input effects** starts/stops the device.

* Persistence: `input-strips.json` in the support directory (`AppPaths.inputStripsFile`, RTHost `InputStripStore`),
  every edit saved at once; separate from profiles. Never started automatically (not at launch, never in safe mode).
* While running, every edit goes to the host (serialised, newest wins); RTHost applies controls lock-free, edits
  chains in place and swaps strip programs without restarting I/O. An invalid grouping (e.g. a channel in two
  strips) is shown and not handed over; the last valid setup keeps running.
* Safety, stricter than the policy (like the sidetone): routes to a physical output are left out of what the engine
  gets until the user confirmed that output ("I'm using headphones on this output", per device + data source;
  **shared with the sidetone's confirmations**); outputs the policy refuses (built-in speakers, speaker names) are
  dropped with "Refused: …"; virtual outputs need nothing. The engine re-checks on data-source changes and auto-mutes.
* Quit stops every input device (`AppModel.shutdown`).

## State diagram (engine intent)

```
  launch, intro not acknowledged          Continue
  [Off] ─────────────────► [Intro shown] ─────────► [Starting] ──ok──► [Running | waitingForDevice] ◄─► [Bypassed]
    ▲  ◄──── Not now ────────────┘                     │  ▲                 │      (menu switch / hotkey / intent)
    │   (switch on → intro again)                     fail │ switch on,      │
    │                                                  ▼  │ Try Again       Quit / SIGTERM
    └──────── error + recovery button ◄──── [Failed: permission, hog, …]     ▼
                                                                         engine.stop()
  launch, intro acknowledged && !safe mode → [Starting] directly, every time (T53: no master off; the old
  persisted AppSettings.engineEnabled is ignored). Default output = Roomtone Output → refused, started by itself
  once a real output becomes the default.
```

Wizard: `setup → levelCheck → measure(×N) → result → fit → (subwoofer) → save → verify` (`MeasurementWizardModel.steps`); `goTo` refuses forward steps
whose preconditions fail (setup problems, stale/clipping/silent level, unusable measurement, no fit),
"Back" always works when idle, "Measure again" returns to the level step.

## Moving-mic measurement (T38)

- **Method switch**: `MeasurementWizardModel.measureMethod` (`MeasureMethod.positions` / `.movingMic`), on the Measure
  step (segmented picker) and in Setup. Switching discards the measurement so far. In moving-mic mode the Level step's
  button only goes to the Measure step; the capture starts from its own **Start** (`startMovingMic()`;
  `measureNextPosition()` is an alias). **Stop** (`stopMovingMic()`) ends after the current segment and keeps the
  result if ≥ 2 frames were captured (else a plain error, nothing kept); **Redo** (`redoMovingMic()`) captures again.
- **Signal** (`RTMeasure.PeriodicPinkNoise`): one 32768-sample period (0.68 s at 48 kHz, 65536 at 96 kHz) whose line
  spectrum is set exactly (power ∝ 1/f from 20 Hz to min(22 kHz, 0.95·Nyquist), random phases, 12 rounds of clip +
  magnitude restore → crest ≈ 10 dB), peak scaled to the checked level and hard-limited to it.
- **Capture** (`MovingMicPlan`): 1.5 s silent pre-roll, then ≈ 1.22 s play+record segments (0.2 s settle + 2 frames),
  each through the same `makeRequest` as a sweep (session ceiling = level, setup refusals, physical-output
  confirmation, safe mode, the `LiveAudioRunner` −6 dBFS hard check), the noise continuing across segments. Left/right
  mode alternates the speakers segment by segment so both are averaged over the same path. Segments exist because
  `PlayRecordSession` has no streaming callback; the live spectrum therefore updates once per segment (≈ 1 Hz, not
  2 Hz) and each segment loses 0.2 s to settling plus the device start-up time. A streaming capture API in RTAudio
  would remove both.
- **Estimator** (`MovingMicAverager`): rectangular frames of exactly one period (hop ½ period, mean removed), so a
  steady-state frame is the exact line spectrum H·C. |H(f)|² = Σ_bins Σ_frames |Y|² ÷ Σ_bins Σ_frames |R|² over the
  bins within ±1/24 octave of f (≥ 3 bins), R = the loopback channel when every segment has one, else frames × the
  exact |C_k|². Output on the sweep path's 48 points/octave grid, `phaseDeg == nil`. Mic calibration is applied by
  `WizardAnalysis.movingMicMeasurement` exactly like the sweep path (`MicCalibration.apply`).
- **Quality** (`QualityReport`, RTA counterpart of T19): clipping (mic or loopback), level, background noise from the
  pre-roll (in-band floor, DC, hum/tonal lines), per-band SNR = (P_signal − P_noise)/P_noise of the averaged
  spectrum (no deconvolution gain: fail < 10 dB = +0.4 dB bias, warn < 20 dB), usable range = longest run of the
  1/3-octave-smoothed SNR ≥ 10 dB; `recommendation` and `irPeakToNoiseDB` are nil. "Moved too little/too fast" is not
  detected.
- **Accuracy** (`Tests/RTSimTests/T38MovingMicSimTests`): `RTSim.MovingMicSimulation` cross-fades six positions of
  `bookshelfSmallRoom` (modes, reflections, reverberant tail) along a 12 s loop; its exact spatial average is the time
  average of |Σ wₖ(t)Hₖ(f)|². A 24.5 s capture (20 segments) matches it within 0.06 dB max / 0.02 dB RMS from 30 Hz
  to 16 kHz on the 1/12-octave grid (test tolerance 0.5 dB max, 0.2 dB RMS). Not verified in a real room.
- **Result**: the capture becomes one `PositionTake` (spot 1) per speaker, so Result/Fit/Save are unchanged;
  `MeasurementOutcome.movingMic` adds a line to the result details, the snapshot gets `method: .movingMic`
  (`RTProfile.MeasurementMethod`; sweeps record `.sweep`) and the label "Moving-mic average (N s)". **Verify** keeps
  using a sweep at the mic's current position, compared against a fit made from the area average (the step says so).
- Not for iPhone mics: stationary-noise suppression would attack exactly this signal (`docs/iphone-mic-spike.md` §3).

## Safety behaviours

- **Engine off until the first-run explanation is acknowledged** (Continue). From then on it starts at every launch
  (T53: no master on/off; bypass or quit). A failed start shows the error with its fix; nothing is retried in a loop
  (the next attempt is the user's Try Again / switch on, or the next launch).
- **Never without audio.** The tap uses `.mutedWhenTapped`: originals are muted only while our IOProc
  runs. `stop()` (Quit, `applicationWillTerminate`, SIGTERM/SIGINT handler) tears down tap +
  aggregate and normal playback resumes. On a crash or `kill -9` the private tap/aggregate die with the
  process and the HAL unmutes — nothing persistent is changed. The app never changes default devices,
  volumes, sample rates or (beyond its own aggregate's per-client buffer) buffer sizes.
- **Playback only on explicit clicks**, at the displayed level, capped by the ceiling (default −40 dBFS,
  user-raised in 6 dB steps, hard max −6 dBFS) which is passed as `PlayRecordSession.maxOutputGainDB`
  (scales louder signals down) and re-checked by `LiveAudioRunner`.
- **Physical outputs** need the confirmation checkbox; only then is `allowPhysicalOutput` set on the
  request. Virtual devices never set it.
- **"Roomtone Output" is never corrected into** (T23): when it is the default output the menu shows a warning,
  `startEngine` refuses before calling the engine ("Pick your real output" + Sound settings), and `CorrectionEngine`
  itself refuses it (`unsupportedOutputDevice` with `virtualOutputRefusalReason`, mapped to the same message) if
  the default switches to it while running. The driver fallback path is not built.
- **Microphone permission** is requested only when the user clicks a play button.
- **System Audio Recording** prompt only after the first-run explanation and the user's "Continue".
- **Deletes go to the Trash** (profiles, targets, mic calibrations).
- **Safe mode** `RT_APP_SAFE_MODE=1`: engine, audio runner and permission requests are replaced in
  `AppEnvironment.live`, so no code path can reach them; `RT_APP_SUPPORT_DIR=<dir>` points all app data
  (store, settings, targets, AutoEq cache) elsewhere.

## First-run permission flow

1. User flips the switch → explanation card ("needs System Audio Recording … audio never leaves your Mac …
   if it stops, normal playback").
2. "Continue" → `introAcknowledged` saved → `engine.start()` → `AudioDeviceStart` makes coreaudiod ask
   TCC → macOS shows the System Audio Recording prompt for Roomtone.app (text from
   `NSAudioCaptureUsageDescription`).
3. Allowed: the first IO cycle arrives within the 2 s watchdog → running.
   Not answered in time / denied: `.systemAudioPermissionMissing` → card "Allow System Audio Recording"
   with "Open Privacy Settings" (deep link, best effort) and "Try Again"; audio keeps playing uncorrected.
4. Microphone: asked the first time the user clicks "Play test signal" in the wizard.

Ad-hoc signatures change on every rebuild, so TCC grants can be lost between builds (docs/process-tap.md).

## Bundling

`scripts/bundle.sh [--release] [--sign <identity>] [--scratch-path <dir>] [--no-build]` →
`dist/Roomtone.app`: `Contents/MacOS/Roomtone`, Info.plist (bundle id `com.roomtone.app`,
`LSUIElement`, `LSMinimumSystemVersion` 14.4, both usage strings, version = git tag or 0.1.0, build =
commit count, `RTGitCommit`), `Contents/Resources/Roomtone_RTCurves.bundle`, hardened runtime with
`com.apple.security.device.audio-input`, ad-hoc unless `--sign` is given (timestamped then). Verifies with
`plutil -lint` and `codesign --verify --strict --deep`.

RTCurves resolves its resources itself (`RTCurvesResources`, T22): `Bundle.main.resourceURL` (`Contents/Resources`
of the signed, relocated app) first, then SwiftPM's locations (next to `Bundle.main`, next to the binary/xctest),
never trapping; `TargetCurve.availableBuiltIns()` is the non-trapping list the app uses (`BuiltInTargets.load()` is now
a thin wrapper; the app's own CSV loader is gone).

`scripts/verify-bundle.sh [--launch]` checks a built bundle: structure (executable, Info.plist keys, resources in
`Contents/Resources`, nothing at the root, signature), `Roomtone --list-targets` inside the bundle (all six
built-ins load from `Contents/Resources`), and with `--launch` a real safe-mode launch (scratch support dir) whose
stderr must list the targets with "problems: none", then SIGTERM. Last run (T22, debug build): all checks pass.

## Switching targets without recalibrating (T28)

A measured profile keeps its raw (mic-corrected, pre-target, multi-position-averaged) response per channel
(`Profile.measurements`) and its `fitRecipe`. The **Target** picker in Options → Profiles and the menu's **Target**
submenu switch the profile's target:

- **Instant** (section "Instant — fitted before"): every target the profile was fitted to is cached in
  `Profile.targetFits` (EQ per channel, target snapshot, predicted curves; most recent first, at most 8). Switching
  applies the cached EQ at once — A/B between targets. Hand edits made in the editor are kept: the current EQ is
  stashed under the current target before switching (shown as "(edited)").
- **Refit from the measurement**: the other targets for the profile's kind (speakers: room / cinema / custom;
  headphones: headphone / custom). `AppModel.retargetProfile` refits the stored measurement off the main thread
  through `ProfileRetargeting.refit` → `RTFit.CalibrationFit.run`, the function the wizard's fit runs, with the
  stored settings, so the result is identical to a fresh fit of that measurement to that target (tested for single,
  separate and linked L/R). **Refit** fits the active target again (replaces its cached fit).
- The result is saved through `AppModel.save`; the store observer makes the resolver re-resolve, and a running engine
  swaps to the new EQ with its usual glitch-free profile swap.
- Refused while the editor has unsaved edits. A note under the picker says what a refit uses: the calibration's
  settings; preset defaults for profiles saved before T28 (kind → `room`/`headphone`, usable range from the stored
  quality report) and AutoEq imports (headphone preset on AutoEq's raw curve = "Refit to my target"); an estimate
  (original target − filters) when only the target is known; otherwise why it can't refit (imported EQ files, hand-made
  profiles) — their cached fits (e.g. "AutoEq's own filters") still switch.

## Measurement history and drift warning (T37)

- **Store** (`RTProfile.MeasurementHistoryStore`, `<support>/History/<uuid>.json`, next to `Profiles/`): one
  `MeasurementHistoryEntry` per saved measurement — output (`HistoryOutput`: device UID + name, data source, channel
  pair when it is one of the device's other aligned pairs), driven channels, date, origin (wizard / rtcal / profile /
  imported), label, mic calibration (+ inverted), input device, sweep settings, quality summary (verdict, usable range,
  up to 5 notes), the profile it produced (id, name, target) and the mic-corrected response(s) per channel with their
  T34 per-position curves. Curves are magnitude-only log-grid curves (≤ 48 points/octave), never recordings. JSON with
  `schemaVersion` 1, lenient decoding. Curve ids equal the profile snapshot ids they were saved as.
- **Cap / prune**: at most 50 entries per output (`HistoryOutput.key`); saving one more removes that output's oldest
  entries permanently (small derived files; profiles keep their own snapshots). A user's delete goes to the Trash
  (`environment.trash`). Deleted/pruned curve ids are kept in `History/retired.json`.
- **Migration**: `migrate(profiles:assignments:)` adds an entry (origin `profile`) for each *measured* profile whose
  snapshots no entry holds and that weren't retired; output = the profile's first assignment rule, else "Not assigned to
  an output". It only reads profiles (tested byte-for-byte) and is idempotent; the History tab and `rtcal history` run it
  on every load.
- **Hooks**: `MeasurementWizardModel.saveProfile()` calls `recordHistory()` after a successful save
  (`MeasurementWizardModel+History.swift`; a failure never blocks the save); `rtcal fit --save-profile` calls
  `HistorySupport.recordFit`.
- **Drift** (`RTProfile.MeasurementDrift`, pure): both curves 1/3-octave power-smoothed, level-aligned by their mean
  difference over 200 Hz–2 kHz, then the max |difference| inside the profile's corrected band (its stored `FitConfig`
  `fmin`…`fmax` ∩ usable range, else the usable range, else 20 Hz–20 kHz) against the measurement the profile was fitted
  to (`fitRecipe.measurementIDs`). Channels pair by channel; a together curve vs an L/R reference uses their dB average.
  Over 3 dB → "the room or speaker position seems to have changed — consider refitting". Shown in the wizard's Result
  step (`driftNote`, vs the profile assigned to the measured output) and in History (each output's latest entry vs its
  assigned profile; nothing when the latest entry *is* that profile's measurement).
- **History tab** (Options → History, `HistoryView` / `MeasurementHistoryModel`): outputs on the left (drift badge),
  entries newest first; tick one to view it or two to overlay (A = first ticked, B = second; a third tick replaces A).
  The overlay uses `PlotModel`/`PlotTrace` with roles measurement (A) / reference (B), so T40 gives each trace its own
  colour, dash and marker; each entry is level-aligned on its own (first curve's 200 Hz–2 kHz mean at 0 dB) so a change
  of recording level doesn't hide the shape. Below: "B vs A: max … dB at … Hz, RMS …, level …" (same drift rule over
  20 Hz–20 kHz). Delete (Trash) per entry. **Use → As "<profile>"'s measurement and refit**: offered for the entry's own
  profile and the output's assigned profile when the channels fit its fit mode and its target is in the library;
  `Profile.replacingMeasurement(with:)` swaps the snapshots (recipe settings kept, usable range from the entry, cached
  target fits dropped) and `AppModel.useHistoryEntry` refits through the T28 path (`ProfileRetargeting.retarget(…,
  refit: true)`), then saves.
- Preview: `more-history.png`, `more-history-dark.png` (`HistoryPreviews`: two invented measurements a month apart).

## Tone trims (T35)

Per-profile **Bass** (low shelf 160 Hz, Q 0.71, ±6 dB) and **Treble** (high shelf 2.5 kHz, Q 0.71, ±3 dB — at this
corner it acts as a gentle tilt of the top octaves) and **Tilt** (T77 tilt filter, pivot 1 kHz, Q 0.4, ±6 dB end to
end, positive = brighter) on top of the fitted correction, 0.5 dB steps, with a **Reset**
link. Shown in the menu under the Target submenu (`ActiveProfileToneTrims`, active profile of the current output) and
in Options → Profiles under the Target picker (`ProfileToneTrimSection`); views in `Views/ToneTrimViews.swift`.

- Model: `Profile.trims` (`RTProfile/ToneTrims.swift`). The pure composition `Profile.applyingTrims(headroom:)` gives
  fitted EQ + trim shelves per channel with the preamp lowered by `max(0, headroom(fitted) − headroom(fitted+shelves))`
  (never raised by a cut); zero trims return the profile unchanged. `ToneTrimming.effective` (RTAppKit) passes RTFit's
  `PEQFitter.preamp(for:sampleRate:)` (memoised).
- Live path: `AppModel.setTrims(_:forProfile:)` / `setActiveTrim` / `ProfileManagerModel.setTrim` save the profile at
  once (editor: independent of the draft's Save, the draft's trims follow without marking it dirty). The store
  observer → `ProfileResolver` → engine crossfade (20 ms). `ToneTrimming.install(on:)` sets the resolver's
  `renderTransform`, so engines (main pair and T25 lanes) get the effective profile while `resolve(_:)` — and therefore
  the menu/editor — keep the stored one. Level-matched bypass (T31) is computed from the effective program.
- Roll-off: when trims are set, `ToneTrimming.protectionEdge` stores the upper edge of the stored measurement's
  protected low region (`PEQFitter.regions`, `.rolloffLow`/`.edgeGuardLow`) in `trims.bassProtectionEdgeHz`. A positive
  bass trim then gets a cancelling low shelf at the lowest corner ≥ the edge that keeps the trim's gain ≤ 1 dB below it;
  the UI shows "Bass boost kept above … Hz". Imports (no measurement) apply as set.
- T28 retarget/cached fits only replace the fitted filters; trims never enter `targetFits`.
- Export (`ProfileIO.export`): filter formats and FIR get the shelves + recomputed preamp; `.rtprofile` keeps `trims`.
  The codecs' own `export(_ profile:)` compose trims too (`Profile.trimsAppliedForExport`, RTCore-only steady-state
  headroom), so `rtcal profile export` includes them; its preamp can differ from the app's by the sweep-overshoot term.
- Tests: `RTProfileTests/T35ToneTrimTests`, `RTEngineTests/T35ToneTrimEngineTests`, `RTAppKitTests/T35ToneTrimAppTests`.
  Not previewed (no `PreviewRenderer` scene added) and not heard on real outputs.

## Hearing layer (HL1–HL3)

Per-listener "My hearing" layer, design and defaults in [`hearing-support.md`](hearing-support.md). Stored in
`AppSettings.hearing` (`HearingSettings`, RTProfile), never in a profile and never exported.

- Model: `RTProfile/HearingSettings.swift` (`Audiogram`, `TinnitusNotch`, `HearingSettings`, lenient Codable, clamped)
  and `RTProfile/HearingLayer.swift` (gain rule, tapers, a fixed peaking bank at the audiogram frequencies, Q 1.3, gains
  solved by minimax-reweighted least squares; −20 dB one-octave notch; `Profile.applyingHearing`: same filters on both
  channels compose in place, different ears go to `stereoEQ` with one shared preamp drop).
- Live path: `HearingLayering.install(on:hearing:)` (RTAppKit) sets the resolver's `renderTransform` = tone trims
  (`ToneTrimming.effective`) then the hearing layer when `HearingSettings.isActive(for: profile.kind)`. `HearingModel`
  (`AppModel.hearing`) persists edits and reinstalls the transform; filter banks are memoised (`FilterCache`, 16).
- UI: Options → Settings → Hearing (`HearingSettingsSection`, `HearingSetupSheet` in `Views/HearingViews.swift`), the
  "+ hearing" legend tag on the popover plots (`ResponsePlotView.legendTag`), and `AppModel.activePlot` adds the layer's
  left-channel filters to the corrected curve. Hotkey `toggleHearing`, intent `ToggleHearingAdjustmentIntent`.
- Tests: `RTProfileTests/HearingLayerTests`, `RTAppKitTests/HearingModelTests`, `RTAppKitTests/HearingViewsTests`
  (incl. exports byte-identical with the layer on/off, and offscreen renders `HearingPreviews`). Not heard, not seen live.

## Channel alignment (T43)

Per-channel **Level** (±6 dB), **Delay** (0–10 ms, with the cm equivalent at 343 m/s) and **Invert** in Options → Profiles
under the tone trims (`ProfileChannelAlignmentSection`, `Views/ChannelAlignmentViews.swift`; sliders/fields/checkboxes
with accessibility labels and values).

- Model: `Profile.alignment` (`RTProfile/ChannelAlignment.swift`, JSON key `alignment`, omitted when neutral). Engine
  behaviour, headroom and the bypass decision: docs/engine.md → Per-channel alignment.
- Live path (as T35): `AppModel.setAlignment(_:forProfile:)` (levels snapped to 0.5 dB, delays to 0.01 ms) and
  `ProfileManagerModel.setChannelLevel/Delay(ms:|centimetres:)/Inverted/resetAlignment` save at once without dirtying
  the draft; store observer → resolver → engine crossfade. Audition passes the draft's alignment
  (`EngineControlling.audition(_:alignment:profileID:)`, default implementation ignores it for fakes).
- Wizard prefill (left/right with loopback): `WizardAlignmentPrefill.suggestion(takes:)` takes the centre spot's
  `PositionMeasurement.acousticDelaySamples` (integer samples, mic − loopback) for both speakers →
  `ArrivalAlignment` (delay the nearer one; reliable = both verdicts not `.fail`, arrivals 0–30 ms, difference ≤ 10 ms).
  `ArrivalAlignmentOption` (Fit step, under the level-match note) toggles `appliesArrivalAlignment` (default =
  `reliable`); `saveProfile` applies it. The L/R level match stays in the fitted preamps (retarget recomputes it), so
  it is not copied into the level field. Moving-mic captures (no arrival times) offer nothing.
- Export: `ProfileIO.export` now returns warnings (REW: delay/polarity can't be written; one channel only), shown in the
  editor notice; `rtcal profile export` adds the REW warning.
- Tests: `RTProfileTests/T43ChannelAlignmentTests`, `RTEngineTests/T43ChannelAlignmentTests`,
  `RTAppKitTests/T43ChannelAlignmentAppTests`. Not previewed, not heard on real outputs.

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
`start()`; Options → Settings → **Keyboard shortcuts** (`Views/HotkeySettingsView.swift`) records with a *local*
`NSEvent` monitor (Esc cancels, ⌫ clears).

**Shared control surface.** `Models/AppControlActions.swift` (extension on `AppModel`): `setCorrection(_:)`,
`toggleCorrection()`, `toggleBypassFromControl()`, `selectProfileForCurrentOutput(id:)`, `nextProfile(after:)` /
`selectNextProfile()` (wraps through `profiles` order; first when none), `perform(_ HotkeyAction)`. Errors are
`AppControlError`. Neither path ever triggers the first-run explanation's permission prompt: before the explanation was
acknowledged once, the hotkey queues the explanation (shown when the menu opens) and the intent fails with
`.needsFirstRun`. T53: "correction on/off" (`toggleCorrection` hotkey, `ToggleCorrectionIntent`,
`SetCorrectionIntent` — identifiers unchanged so saved shortcuts keep working) means corrected vs bypassed; "on" also
(re)starts a stopped/failed engine; nothing stops the engine. `toggleBypass` / `ToggleBypassIntent` require running
correction.

**App Intents.** `Intents/RoomtoneIntents.swift`: `ToggleCorrectionIntent`, `SetCorrectionIntent(enabled:)`,
`ToggleBypassIntent`, `SetProfileIntent(profile:)` (assigns to the current output, like the menu picker),
`GetCurrentProfileIntent` (returns `ProfileEntity?`), `ToggleHearingAdjustmentIntent` (HL2), `ProfileEntity` + `ProfileEntityQuery` (`EntityStringQuery`
over `AppModel.profiles`: by id keeping order, case/diacritic-insensitive name match, suggestions = all) and
`RTAppKitIntentsPackage`; the app target declares `RoomtoneAppIntentsPackage` including it. Intents run in the
app process; `Intents/IntentAppBridge.swift` hands them the model: the delegate registers it at init and marks it
ready after `launch()`; an intent waits up to 10 s (`.appNotReady`). **When the app isn't running**, macOS launches
it (background, it is an `LSUIElement` agent) to perform the intent, so the normal launch runs first (including
starting the engine). No intent sets `openAppWhenRun`.

**Metadata.** SwiftPM has no App Intents step. `scripts/bundle.sh` (when `xcrun --find appintentsmetadataprocessor`
succeeds) builds with `-emit-const-values` + `-const-gather-protocols-file` (Xcode 26's protocol list), then runs the
processor twice like Xcode does for a static package: RTAppKit → `extract.actionsdata`, then RoomtoneApp with
`--static-metadata-file-list` → `Contents/Resources/Metadata.appintents` (before signing). Missing tool or const values
→ warning, bundle continues without metadata. Checked by hand against scratch builds (debug and release): the output
lists the 5 actions, `ProfileEntity` and `ProfileEntityQuery`, and the release binary keeps the intent types.

**Unverified:** hotkeys firing in the running app (Carbon registration was never exercised; tests use a fake
registrar), the recorder UI, the intents appearing in or running from Shortcuts (needs `bundle.sh` + signing and a
look at Shortcuts.app; if they don't appear, re-login so the metadata is re-indexed), whether the runtime accepts
intent types defined in the statically linked RTAppKit module, launch-on-demand by an intent.

## Coverage indicator (T42)

A menu line under the output section, shown only while correction is on: "All audio corrected" / "All audio on
<device> corrected" / "2 apps not corrected" / "Output can't be corrected". Clicking it opens a popover
(`CoverageListView`) with one row per uncorrected app (icon, name, one-line reason, one-line fix) and an informational
section (`CoverageModel.notesTitle`): "Playing to other outputs (not corrected)" on the device-stream tap, "Moved to
the corrected output" on the global fallback.

- **Classification** is RTAudio's pure `AudioCoverage.classify(Snapshot, context:)` over plain values (processes with
  PID, bundle ID, `IsRunningOutput`, output devices; output devices with transport and hog-mode owner; the default
  output). Rules, first match wins: ours (own PID, `com.roomtone.*`) → never listed; holds a device in hog mode →
  `hogMode`; idle → skipped; on the exclusion list → `excluded`; plays to an aggregate/Multi-Output default →
  `unsupportedOutput` (plus a device-level `unsupportedDefaultOutput` row); plays only to other devices →
  `otherDevice` when the tap is limited to the corrected device (`TapScope.correctedDeviceOnly`), `redirected` with the
  global tap (`.allProcesses`), which is expected to capture, mute and move them (docs/engine.md coverage matrix).
  `Finding.isProblem` is false for both: they are listed as notes and don't count in the headline.
- **Scope follows the running tap (T50).** `CoverageEngineState.tapKind` (= `EngineStatus.tapKind`) is read on every
  refresh; `CoverageEngineState.tapScope(for:)` maps `.outputDeviceStream`/`.outputDeviceOnly`/`.processesStream` and
  nil (not running yet: the configured device-stream tap) → `.correctedDeviceOnly`, `.global`/`.processesMixdown` →
  `.allProcesses`. A status change while the menu is open reclassifies the last snapshot at once (no new HAL read).
  **Headline decision:** an app on another device under the device-stream tap is a note, not a problem (correcting
  only the chosen output is the intended behaviour); while one is listed the all-clear names the output ("All audio on
  Speakers corrected") so it doesn't claim apps elsewhere are corrected. Its row reads "Not corrected: playing to
  <device>." with the fix "Switch <app>'s output to <corrected>, or make <device> the Mac's output to correct it
  instead."
- **Probe** (`AudioCoverage.snapshot`, `AudioCoverageMonitor`): HAL process objects (macOS 14.2+) and device
  properties, read-only; listeners on the process list, device list, default output, each process's
  `IsRunningOutput`/output `Devices`, each device's `HogMode`, debounced 0.25 s. It never starts I/O, creates a tap,
  acquires hog mode or prompts.
- **`CoverageModel`** (`AppModel.makeCoverageModel()`, owned by `CoverageMenuSection` in the menu) observes only while
  the menu line is on screen (`setVisible`) and correction is on; engine state comes from
  `AppModel.coverageEngineState` (corrected device = the engine's reported output, else the current output; tap kind).
  The app engine has no exclusion list, so `excluded` cannot occur in the product today.
- **Compatibility-tap warning (T50).** `TapFallbackMenuSection` (one line in `MenuBarView`, under the coverage line):
  "Level may be reduced (compatibility tap)", shown only while correction is on and `EngineStatus.tapGainUnknown`
  (`AppModel.tapFallbackWarning` → `TapFallbackWarning`, nil otherwise). Its popover (`TapFallbackDetailView`) gives
  `tapFallbackReason` in plain words (`TapFallbackWarning.plainReason`: split streams, unreadable stream layout, too
  many channels, tap start failed, generic), what it means (mixdown of unknown gain, may be quieter; on `.global` apps
  on other outputs are moved here), what to do, and the raw reason as selectable "Details".
- Previews (the `coverage-line-*` scenes show the line with the popover's list under it, since popovers don't render
  offscreen): `coverage-line-ok`, `coverage-line-uncorrected`, `coverage-list-ok`, `coverage-list-uncorrected`,
  `coverage-list-uncorrected-dark`, `coverage-list-other-device` (device-stream tap),
  `coverage-list-other-device-fallback` (global tap), `tap-fallback-warning`, `tap-fallback-warning-dark` (invented
  apps, PIDs above `pid_max`).
- **Unverified:** detection has only been tested offline (synthetic snapshots) and with a read-only live enumeration
  (29 clients, none playing, no findings). The fallback warning was never seen with a real fallback (no device here
  splits its main outputs across streams). The T16 live tap check against real outputs has not run, so whether each
  case really bypasses (or, for `redirected`, really is captured) is the documented expectation, not an observation.
  DRM, AirPlay and alerts on a separate system output can't be detected from process properties. Whether
  `onAppear`/`onDisappear` fire each time the menu-bar window opens/closes was not seen on screen.

## Chart accessibility and display smoothing (T40)

- **VoiceOver / Audio Graph.** Every `ResponsePlotView` chart is one accessibility element: label "Frequency response
  plot: Measured, Target, …", value = `PlotSummary.text(for:)` (pure; e.g. "Measured: peaks +6 dB at 50 Hz, dips −7 dB
  at 120 Hz; within ±1 dB of target from 200 Hz to 8 kHz. Target: flat. Trusted range 35 Hz – 18 kHz. Left alone by
  design: …"), and `accessibilityChartDescriptor` → `PlotAccessibility.chartDescriptor(for:)` (x: Frequency, log10,
  20 Hz–20 kHz; y: Level in dB over the plot's range; one continuous series per trace with its drawn points). Peaks and
  dips are measured against the target when the plot has one (else against 0 dB), only inside the trusted range, and
  named when ≥ 3 dB; the span is the widest ≥ 1 octave stretch within the tightest of ±1/2/3 dB. Legend and region
  captions are hidden from VoiceOver (the summary says the same).
- **Series styles.** `SeriesStyle` (pure, `PlotStyle.swift`): Okabe–Ito based palette with a darker light-mode and a
  brighter dark-mode variant of each colour (all ≥ 3:1 against the light and dark window backgrounds, checked in
  tests), a distinct dash pattern and legend marker per entry. `PlotModel.seriesStyles` gives each trace its role's
  style, or the next unused entry when roles repeat. Markers are also drawn sparsely on the curves, staggered per
  series, so curves lying exactly on top of each other (Predicted and Verified) stay distinguishable. Predicted changed
  from solid to long dashes (it used to share "solid" with Measured).
- **Display smoothing.** `DisplaySmoothing` = None / 1/6 octave (default, the previous look) / 1/3 octave /
  Psychoacoustic, persisted as `AppSettings.plotSmoothing`, shared by all windows through `PlotDisplayPreferences`
  (environment, created in `RoomtoneScenes`). Factories keep the unsmoothed, level-shifted curve in
  `PlotTrace.source` for Measured / Predicted / Verified / Left / Right (targets, EQ curves and mic calibrations are not
  re-smoothed); the view draws `model.displayed(with:)`. Display only: fitted, verified and stored data never change.
  1/6 and 1/3 reuse RTCore's power smoothing; psychoacoustic is `PsychoacousticSmoothing` (RTAppKit): 1/3 octave ≤
  100 Hz, 1/6 octave ≥ 1 kHz, linear in log-frequency between, cubic mean of linear pressure `(mean |H|³)^(1/3)`
  (REW's description). Long FFT responses are reduced by `PlotTrace.compact` (14 Hz–28 kHz; > 2048 points → 1/48
  octave, 96 points/octave), so "None" means plot resolution. The selector is a small menu under non-compact plots
  with smoothable curves; the menu-bar plot follows the setting.
- **Controls.** Accessibility labels/values added to unlabelled controls in Options (PEQ table, assignments, device pairs,
  targets, mic calibrations), Effects, Input effects and mic calibration. PEQ table rows use large controls, a 24 × 24
  pt checkbox (`HitTargetCheckboxStyle`) and 24 × 24 pt remove buttons (`minimumHitTarget()`).
- Previews: `plot-verify-overlap`, `plot-verify-overlap-dark`, `plot-psychoacoustic`, `plot-unsmoothed-dark`.
- **Unverified:** VoiceOver and Audio Graph have not been run against the live app; only the descriptor and summary
  values are tested. Contrast is checked numerically against fixed background colours, not on screen.

## Frequency axis and hover crosshair (T74)

- **Axis.** `FrequencyAxis` (pure, `Models/FrequencyAxis.swift`) is the one log-frequency axis of every frequency plot
  (`ResponsePlotView`, the live spectrum `SpectrumDrawing`, the target editor, the Targets tab detail graph). Grid
  lines at 1–9 × 10ⁿ inside 20 Hz–20 kHz (30…90, 100…900, 1k…9k, 10k; the edges are the well's border), decades
  `ChartChrome.gridMajor`, the rest the fainter `gridFine`. Labels come in tiers — 100/1k/10k, the edges 20/20k, then
  50/500/5k, then 200/2k — for the plot's actual width (`ticks(width:labelWidth:)`, measured in the axis font): the
  decades and each edge are placed one by one, the later tiers only whole, and every label keeps 6 pt from its
  neighbours; 20 and 20k are anchored inside the plot. At 650 pt all ten labels show; the ~295 pt menu plot drops 20k
  (it would touch 10k). The compact standalone RTA (no label row) keeps 100/1k/10k inside its well.
- **Gutter and legend.** Y labels have a fixed width (widest three-glyph label, "−88") and spacing, so the plot well
  starts exactly `ResponsePlotView.leadingGutter(compact:)` from the view's leading edge (22 pt compact, 23 pt full; the
  chart has no trailing inset). The legend has `legendGap(compact:)` (5/7 pt) of extra space under it, so the top Y
  label, centred on the well's top edge, no longer crowds it.
- **Crosshair.** `.onContinuousHover` on the chart writes the pointer into a `PlotHover` (`@Observable` reference in
  `@State`); only `PlotCrosshairLayer`, drawn in `chartOverlay`, reads it, so mouse moves re-render that layer and not
  the curves. It draws a vertical hairline, a dashed horizontal one, a dot snapped onto the hero curve, and a readout
  (frequency as "63 Hz" / "1.25 kHz", the level under the pointer, the hero's and — in the level view — the target's
  value at that frequency, all of the plot as drawn, so "vs Target" reads differences). The readout is placed by a
  `Layout` from `PlotCrosshair.readoutOrigin` (above-right, flipped left near the right edge and below near the top,
  clamped inside the well); the layer is not hit-testable and hidden from VoiceOver. Mapping and value logic
  (`PlotMapping`, `PlotCrosshair.value/frequencyText/levelText/readoutOrigin`) are pure and tested
  (`T74FrequencyAxisTests`). The target editor and the Targets tab detail graph use the same layer (the target's
  value). Previews inject a pointer with `ResponsePlotView.previewHover`: `plot-crosshair-level`,
  `plot-crosshair-diff-dark`, `plot-compact-crosshair`, `plot-compact-crosshair-edge-dark`.
- **Unverified:** hover in the real menu-bar popover (MenuBarExtra window) and in Options windows has not been tried
  live; previews only show the injected pointer.

## Target curve editor (T48)

**Edit target…** / **New custom target…** next to the Target picker in Options → Profiles, the row menu (⋯ Edit /
Duplicate / Rename / Export CSV) and **New custom target…** in Options → Targets, and **Edit…** next to the wizard's target
picker open a sheet (`TargetEditorView`, model `TargetEditorModel`).

- Model (`RTCurves.EditableTarget`): nodes (Hz, dB) joined by a monotone cubic (Fritsch–Carlson / PCHIP) in
  log2-frequency — through every node, continuous slope, never above/below the two nodes it joins (no overshoot), held
  flat outside the end nodes. Valid: 20 Hz–20 kHz, ±20 dB, ≥ 2 nodes, strictly ascending (≥ 1/96 octave apart).
  The fitter gets an ordinary tabulated `TargetCurve` sampled at 1/48 octave plus every node, refined on steep stretches (≈ 0.01 dB from the smooth
  curve). Starting from a built-in/imported target resamples it at 31 points (≈ 1/3 octave) and simplifies to the fewest
  nodes within 0.25 dB of that resampled curve (greedy refinement + pruning).
- Optional **Limit correction to** (`TargetCorrectionLimit`) is stored on the curve (`TargetCurve.correctionLimit`) and
  intersects the fit band of every fit to it (`ProfileRetargeting.settings(_:limitedTo:)`, rtcal `fit` and
  `profile retarget`); the stored fit recipe keeps its full band, so retargeting elsewhere is unaffected.
- Saved through `TargetLibrary.saveUserTarget` as `user.<8 hex>` JSON in `Targets/` (stable id; the nodes ride along in
  `TargetCurve.editorData`, so the curve reopens exactly); `rename`, `duplicate` (any target → editable copy),
  `exportCSV`; `importTarget` recognises an exported file and restores its nodes. `AppModel.removeTarget` refuses while
  a profile's active target is that curve (`TargetLibraryError.inUse`, naming the profiles); profiles that only cached a
  fit for it keep that fit (its curve snapshot is stored in the profile).
- Editing: drag a node (0.1 dB grid, between its neighbours), press on the curve to add a node, select + Delete, numeric
  Hz/dB fields (may re-sort), ↑↓ 0.5 dB (⌥ 0.1, ⇧ 2), ←→ select, ⌘←→ frequency (1/12 octave; ⌥ 1/48, ⇧ 1/3), undo/redo
  (a drag is one step), Reset to source, CSV import/export. VoiceOver: one adjustable element per node ("Node 3, 105 Hz,
  +4.5 dB", ±0.5 dB) with Raise/Lower frequency and Delete actions; the plot's value is the T40 target summary.
- Opened from a profile with a stored measurement: the measurement (and, 0.4 s after edits pause, a real refit's
  prediction, computed off the main thread) is drawn behind the target, level-aligned over 200 Hz–2 kHz. **Save and use
  for this profile** saves and calls `retargetProfile(refit: true)` (T28 path, no sweep). Tone trims are untouched.
- The plot is a dedicated Swift Charts view with `ResponsePlotView`'s axes/grid/colours (T74: the shared
  `FrequencyAxis` marks and the hover crosshair). Previews: `target-editor-profile`, `target-editor-profile-dark`,
  `target-editor-flat-dark`.

## Output monitor loudness (T75)

`OutputMonitorView`'s bar shows momentary loudness (`EngineStatus.outputLoudness.momentaryLUFS`, 400 ms) as the solid
part, the sample peak (dBFS) as the lighter extension and a thin tick at LUFS-I, all on the same −60…0 `MeterScale`
(LUFS ≈ dB of the channel-summed mean square: a stereo 1 kHz sine of peak A dBFS reads A LUFS). The full monitor's
"RMS" stat became "LUFS-I" (a plain button: click to reset → `AppModel.resetOutputLoudness()` →
`EngineControlling.resetOutputLoudness()`; protocol default no-op, `FakeEngine` counts calls). "—" until the engine has
a gated block. The engine's reset rules (silence ≥ 3 s then audio, output / profile / bypass change) are in
`docs/engine.md`. `outputRMSDBFS` / `outputFastRMSDBFS` stay in the status. Tests: `T75LoudnessMonitorTests`.

## Menu-bar icon (T60, T72, T76)

`MenuBarIconView` (the `MenuBarExtra` label) shows one `Image(nsImage:)` for every state: a 22 × 16 pt template image
with pre-rendered @1x and @2x bitmaps, cached per quantised `MenuBarMeterFace` (needle in 1.5° steps, LUFS-I tick in
3° steps, lamp; adjacent needle steps differ in pixels, so an equal face is an identical image). `MenuBarMeterDriver`
owns the face. While the kind is `.metering` a main-run-loop timer (`.common` modes) reads `AppModel.liveEngineStatus()`
at 30 fps while the needle moves and at 10 Hz while it rests (a face is published only when it changes, so at rest
the label re-renders only when the LUFS-I tick moves a step); every other kind has no timer. T76 (user): the dial is a
dB scale (`DialScale`: −40 at the left stop, −20 at 30 %, −10 at 60 %, −3 at 85 %, 0 at the right stop; heavy segment
from −1 dBTP; ticks −30/−20/−10/−3). The **needle** reads the corrected output's true peak
(`EngineStatus.outputTruePeakDBTP`, BS.1770-4 Annex 2; the sample peak from engines without it) with peak-programme
ballistics (`PeakNeedle`: rises at once — the engine value is already the maximum of each ≤ 10.7 ms buffer, polled at
30 fps — falls 20 dB/s, no hold); this replaced the VU needle on RMS (0 VU = −10 dBFS). The **tick** just outside the
arc marks LUFS-I (`outputLoudness.integratedLUFS`, T75) on the same numbers (−14 LUFS at the −14 dB angle); hidden only
while there is no integrated value, kept through the restart grace. Lamp: true peak ≥ −1 dBTP or the limiter counter
rising, held 1 s. A `.starting` /
`.waitingForDevice` phase while metering (an engine rebuild) keeps the meter up with the needle falling for up to 3 s
before showing the waiting dial. Tests: `T60MenuBarIconTests`, `T72MenuBarMeterTests` (scale, needle rise within one
frame and 20 dB/s fall without jumps, LUFS-I tick, every face has ink at both scales and the same size; state
transitions; wake from rest; no redraws at rest, one per LUFS-I step).

## Offscreen previews

`RT_APP_SAFE_MODE=1 RT_APP_SUPPORT_DIR=<scratch> <app binary> --render-previews dist/previews` renders the main views
with sample data to PNG (borderless windows never shown; `NSView.cacheDisplay` — no screen capture, no Screen Recording
permission) on an in-memory environment (`AppEnvironment.preview`: fake engine, devices, a simulated room for the
wizard, an invented AutoEq index, an invented plug-in catalogue). Files: `menu.png`, `menu-dark.png`,
`menu-sidetone-confirm.png`, `wizard-1-setup` … `wizard-7-verify.png`, `wizard-3-measure-map`, `wizard-3-measure-overlay` (position 3 flagged), `wizard-3-measure-done` (T34, own preview room whose bass changes per spot), `wizard-3-measure-moving-live` (T38: paused mid-capture: ring, live average) and `wizard-3-measure-moving-done`, `wizard-lr-1-setup`, `wizard-lr-2-level`, `wizard-lr-3-measure`,
`wizard-lr-4-result`, `wizard-lr-5-fit`, `wizard-lr-7-verify.png` (separate left/right flow), `wizard-sub-1-setup`, `wizard-sub-6-subwoofer`, `wizard-sub-6-subwoofer-result`, `wizard-sub-7-save` (SB10: left/right plus a subwoofer on output 4), `wizard-subhw-1-setup`, `wizard-subhw-3-start`, `wizard-subhw-3-advice`, `wizard-subhw-3-check-off`, `wizard-subhw-3-check-ok` (SB11: a subwoofer on the main outputs), `headphone-library.png`, `more-profiles.png`, `more-profiles-active.png` (T69: the playing profile, live spectrum behind its plot),
`more-devices.png`, `more-monitoring-inputs.png` (T27: an 8-input device as one stereo + two mono strips, three running), `more-devices-pairs.png` + `menu-pairs.png` (T25: outputs 3–4 of the 4-output preview interface on
with their own profile), `more-effects.png`, `more-effects-dark.png`, `more-monitoring.png`, `sidetone-confirm.png`,
`more-settings.png`, `more-profiles-retarget.png` (T28: the measured profile refitted to B&K 1974 from its stored
measurement, Harman one click away), `more-history.png` + `more-history-dark.png` (T37), and the mic-calibration flow (T26):
`miccal-1-method`, `miccal-2-setup`, `miccal-3-level`, `miccal-4-swap`, `miccal-4b-level-new-mic`, `miccal-5-result`,
`miccal-6-save`, `miccal-sidebyside-setup.png`, the setup assistant (T33: `setup-1-subject`, `setup-2-microphone`,
`setup-3-output`, `setup-4-measure`, `setup-4-nomic-speakers` (with an invented app hogging the interface),
`setup-4-headphones-dark.png`) (substitution with an invented 30 Hz–16 kHz reference file, so both ends are
shaded; the deterministic preview room makes the "new" mic measure like the reference, so the curve is that file's
shape). `LiveMeterAndT20Tests.testPreviewRendererWritesPNGs` renders them all in tests. Offscreen
rendering shows controls in their inactive-window look (grey switches/accents).

## Manual test script (with the user present)

Run from a fresh `scripts/bundle.sh` build; move it to /Applications first if testing launch at login
(`RT_ENABLE_LOGIN_ITEM=1`). Monitors at a low volume.

1. Launch `dist/Roomtone.app`. Menu-bar icon appears, no Dock icon, the menu shows the explanation card, current
   output shown.
2. Continue → System Audio Recording prompt → Allow. Status "Correcting
   all Mac audio". Play music: no doubled/comb-filtered sound; flipping the switch off (bypass) changes the sound audibly only if a profile is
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
7. Options: edit a filter with Live audition on (audible change, no clicks); export each format and open the
   files; delete a profile (appears in Trash); diagnostics export.
8. Visual check in light and dark mode: plot colours/dashes distinguishable, text readable, no clipped
   layouts at default sizes. Compare with `dist/previews/*.png`.
9. Effects: Options → Effects, profile = the one playing, Add effect → AUNBandEQ "after EQ", Edit… → pull a band down
   12 dB (audible), close the panel, toggle it off/on (no click), move it before the EQ; quit + relaunch → restored.
   Add a third-party effect → "runs isolated" (Activity Monitor shows `AUHostingService`); licence dialogs possible.
10. Wizard level step: "Show live input level" → the meter moves when you talk/clap, nothing plays; Back stops it.
11. Sidetone, **headphones only, monitors turned down, mic away from the headphones, level −20 dB**: menu toggle →
    the app asks "Are you listening on headphones on …?" (also for the built-in headphone jack) → confirm → you hear
    yourself; latency label shows (< 10 ms at 64 frames on the built-in jack). Unplug the headphones → "Muted: …" in
    red, no sound from the speakers; unmute stays refused until headphones are back. On the Scarlett (monitors share
    outputs 1–2!) confirm only with the monitors muted.
12. After installing the driver (`Driver/install.sh`): Options → Microphones shows "Processed microphone": pick the
    EMM-6 input, Send to Roomtone Mic, add AUNBandEQ, record "Roomtone Mic" in QuickTime (EQ audible).
    "Use for all apps" → System Settings → Sound → Input shows Roomtone Mic; turn it off / quit → your previous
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
- Effects, sidetone, processed mic and the live input meter are tested with fakes (and RTHost/RTAudio on the
  virtual simulators); never with the real tap (permission), real headphones, the driver, or third-party plug-ins.
- Effects are synced to the engine after the resolver switched profiles (the EQ switches first, plug-ins follow a
  moment later).
- The processed-mic route does not restart itself at launch (it starts on the user's click); its input chain is
  edited as persisted state (no editor window for input plug-ins yet).
- Verification applies the correction offline to the sweep (identical DSP), not through the system tap.
- Input effects (T27) are tested with a fake host (view model) and RTHost on offline buffers + the Wing simulator;
  never with a real interface, real headphones, the driver's Mic Feed or third-party plug-ins. The processed-mic
  section and an input strip routed to the processed mic both feed Roomtone Mic and are mixed there.
- Per-channel (L/R) profiles: the wizard and `rtcal fit --measurement-left/-right` create them. The Options → Profiles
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
RTCurves' own resource accessor replaces the app's CSV loader. `ResponseFileParser.measurement` has no caller in the
app (it only parsed response files in the removed loader).
