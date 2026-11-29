# MonitorPower app (T14, with T13)

Code: `Sources/MPAppKit/` (all logic, state, view models, SwiftUI views — testable),
`Sources/MonitorPowerApp/` (a 10-line `@main`), `scripts/bundle.sh`. Tests: `Tests/MPAppKitTests/`.

## Shape

```
MonitorPowerApp (@main) ── AppLifecycleDelegate ── AppModel (main actor, @Observable)
                                                    ├─ ProfileStore  (~/Library/Application Support/MonitorPower)
                                                    ├─ ProfileResolver ──attached──► EngineControlling
                                                    ├─ TargetLibrary (built-ins + Targets/*.json)
                                                    ├─ MicCalLibrary (MicCalibrations/*)
                                                    ├─ SettingsStore (app-settings.json)
                                                    └─ AutoEqCatalog (actor; ~/Library/Caches/MonitorPower/AutoEq)
   windows:  MenuBarView · WizardView(MeasurementWizardModel) · HeadphoneLibraryView(HeadphoneLibraryModel)
             · MoreWindowView(ProfileManagerModel)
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

T13 (auto-switching) is the resolver attached to a follow-default engine: on every default-output or
data-source change the engine asks the resolver before audio starts on the new output; every store
change (save, assignment) re-resolves the current output. The app only writes assignments
(`DeviceMatch` with UID + name + optional data source) through the store.

## UX flow

**Menu bar** (MenuBarExtra, window style, `LSUIElement` — no Dock icon):
on/off switch · status line · current output + data source · profile picker for this output (assigns;
scoped to the data source when the device has one, e.g. built-in "Headphones" vs "Internal Speakers") ·
"Bypass (compare)" · compact plot (measured / target / predicted, or the EQ curve) · limiter indicator,
DSP load, added latency · Measure… · Headphones… · More… · Quit.

**Measure** window (wizard): Setup → Level → Measure → Result → Fit → Save → Verify.

1. *Setup*: output device + channel(s), input device + mic channel, optional loopback reference channel,
   mic calibration (import; remembered per input device), target (built-ins, import, bass/tilt sliders for
   parametric room targets), sweep length (3/6/12 s), number of mic positions. A physical output needs the
   explicit "sound will play through X, volume is down" checkbox (cleared whenever the device changes).
2. *Level*: "Play test signal" (1 s sweep 50 Hz–10 kHz) at the shown level; input peak/RMS meter with a
   verdict: clipping (blocks), no signal (blocks), low (warns), good, hot (warns). Level starts at
   −40 dBFS; ± in 3 dB steps, never above the ceiling; "Allow 6 dB louder" raises the ceiling up to −6 dBFS.
   Any change of level or signal path invalidates the reading.
3. *Measure*: one click per position (prompt between positions), progress bar. Analysis uses the
   conformance study's room gate (125 ms half-Hann / 500 ms Tukey 0.5), applies the mic calibration and,
   with a loopback channel, reports the acoustic delay. Positions are power-averaged.
4. *Result*: plot with the trusted (usable) range shaded and a plain-language verdict: trusted range,
   noisy bands, the T19 sweep recommendation, mains hum / tonal noise (fans, HVAC), dropouts, mic distance.
   Refused (no fit possible) when the recording clipped, the sweep wasn't found, or less than two octaves
   are above the noise.
5. *Fit*: type (room / headphones, from the target's category), max filters, max boost, "only correct the
   trustworthy range" (default on → `FitConfig.fmin/fmax` clamped to `QualityReport.usableRange`, D3).
   Shows predicted plot, RMS error before → after, preamp, fitter warnings; name/kind/assignment.
6. *Save*: profile with measurement + target snapshots, assigned to the measured output (optionally only
   for its current data source). A running engine applies it immediately via the resolver.
7. *Verify* (optional, explicit click): the same sweep with the fitted filters applied offline (same biquad
   DSP as the engine), renormalised to the checked level, i.e. |preamp| louder than the engine would play it
   (keeps SNR, D3). Pass = every octave in the fit band within ±3 dB of the level-aligned target; also shows
   RMS agreement with the prediction.

**Headphones** window: AutoEq search (index loaded by the catalog actor; "downloaded / cached / Offline —
showing the list cached on …" state, retry), form-factor filter, measurer picker, preview plot (raw,
AutoEq target, predicted), attribution + licence notice, import as profile, assign to an output/data source.

**More** window: Profiles (list, rename, duplicate, move to Trash, manual PEQ table + preamp with live plot,
headroom warning, live audition through the running engine, export as Equalizer APO / REW / CamillaDSP /
.mpprofile / FIR WAV, import text or .mpprofile) · Devices (assignment table incl. data source, per-rule
bypass, default profile, global bypass) · Targets (list, import, remove) · Microphones (calibration files,
which inputs use them) · Effects (placeholder — `SEAM(S01)` for MPHost AU chains) · Settings (launch at
login, sample rate / buffer / latency / load, diagnostics export, load problems).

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

MPCurves' generated `Bundle.module` only looks at the .app root (forbidden by code signing) and an absolute
build path; `BuiltInTargets.load()` therefore reads the CSVs from `Contents/Resources` itself and never
touches the Harman statics inside an app bundle (requested fix in MPCurves: a custom accessor that also
checks `Bundle.main.resourceURL`).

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
   layouts at default sizes.

## Known gaps

- **Nothing visual was seen**: the views compile and the view models are tested, but no window or the
  menu was looked at (no UI automation allowed). Layout, colours and dark mode are unverified.
- The live engine path (tap → EQ → output, muting, switching, permission prompt inside the .app) is
  unverified, as in docs/engine.md; the safe-mode launch only proves the bundle starts.
- Level check is a 1 s burst per click, not a continuous live meter (MPAudio has no input-metering API).
- Engine status has no output level meter; the menu shows limiter activity (`limitedFrames`) and DSP load.
- Verification applies the correction offline to the sweep (identical DSP), not through the system tap.
- Per-channel (L/R) profiles: the PEQ editor edits the shared filters and saving makes them linked; the
  wizard fits one response for all selected output channels.
- FIR WAV is export-only; REW text imports but REW can't read our export (format limitation).
- System Settings deep links are undocumented anchors (best effort).
- Launch at login is never registered by development builds.
- `AudioPermissions.systemAudioCapture()` (private preflight) is used only for diagnostics.
