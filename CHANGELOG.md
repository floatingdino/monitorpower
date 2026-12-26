# Changelog

All notable changes to Roomtone are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/). The version being built lives in the `VERSION` file;
`scripts/release.sh` refuses to build a release whose version has no section below.

## [Unreleased]

### Added

- Subwoofer step in the calibration wizard: choose a subwoofer output and crossover in Setup, and after the fit one
  more sweep measures the sub on its own and sets its level, delay, polarity and EQ against the corrected main
  speakers. Delay and polarity need a loopback cable; without one only the level and EQ are set.
- Sub setup step in the calibration wizard, for a subwoofer fed from the same outputs as the main speakers: sweeps of
  the speakers alone and the subwoofer alone give advice for the subwoofer's own low-pass, volume and phase switch, and
  a check sweep reads back where the controls are and says what to turn. The phase switch needs a loopback cable.

### Changed

- The live spectrum follows the low end about twice as fast (shorter analysis window below 300 Hz). Pure tones
  below about 100 Hz spread slightly into the neighbouring bands as a result.
- The correction uses about a third of the processor time it did, with exactly the same sound.
- While running, the app no longer re-reads the active profile from disk and redraws its open windows every second.

## [0.1.1] - 2026-12-23

First public build. Roomtone is a personal project in development: much of it has been tested offline and on
virtual devices only (see the status table in the README).

### Added

- Menu-bar app that applies a parametric EQ to all Mac audio through a Core Audio process tap, with a separate
  profile for each output device. No driver is needed for playback correction.
- Speaker calibration wizard: test sweeps with a measurement mic and its calibration file, a quality report,
  guided multi-position and moving-mic measurement, separate left/right calibration, and a fit to a target curve.
- Target curves: flat, Harman-style room, B&K 1974, X-curve (approximations), imported
  targets, and a drag-a-node target editor.
- Headphone profiles imported from AutoEq (downloaded on demand) or from ParametricEQ.txt / measurement files,
  refit to your chosen target.
- Level-matched bypass, tone trims (bass/treble), per-channel level, delay and polarity, measurement history with a
  drift warning, and a coverage indicator for apps that are not being corrected.
- Profile import/export: Equalizer APO / AutoEq ParametricEQ.txt, REW filter text, CamillaDSP YAML, FIR WAV.
- Global hotkeys and Shortcuts actions; first-run setup assistant; VoiceOver descriptions and Audio Graphs for charts.
- Audio Unit effects before and after the EQ, input effects and sidetone for headphones.
- Optional virtual audio device ("Roomtone Mic") for a processed microphone, installed separately with an
  admin password.
- `rtcal` command-line tool covering measurement, fitting, verification and profile import/export (build from source).
- Tilt filter: a broad slope that brightens or darkens the whole band around a pivot frequency. Fits can use one
  when you turn on "Allow a tilt filter" in the wizard or pass `rtcal fit --tilt`; exports to Equalizer APO, REW and
  CamillaDSP write it as an equivalent shelf and preamp.
- Roomtone's own target curves, computed from physical models of the room, loudspeaker, head, outer ear and
  ear canal rather than copied from published curves: RT Near-Field and RT Far-Field for speakers, RT Over-Ear and
  RT In-Ear for headphones, and the flat headphone targets RT Over-Ear Flat (Diffuse), RT Over-Ear Flat (Room) and
  RT In-Ear Flat.
  See `docs/targets.md`.
- An ⓘ button next to every target picker that explains targets: why speakers in a room aren't flat, and why
  headphones need "ear gain" (with a chart of how the head, outer ear and ear canal shape sound at the eardrum).
- Tone: a Tilt slider next to Bass and Treble. It leans the whole range around 1 kHz, up to ±6 dB from the lowest to
  the highest frequencies (left is warmer, right is brighter).
- Phase correction (off by default): a switch in the wizard's fit step and `rtcal fit --phase` add a low-frequency
  phase correction (20–500 Hz) to a profile, fitted from at least three sweep positions per speaker. It leaves the
  frequency response alone and adds up to 20 ms of latency, shown in the wizard, in Options → Audio and by `rtcal`. When
  the measurement can't support it, Roomtone says why and saves the profile without it. Hear yourself (sidetone) never
  goes through it, it is not applied above 96 kHz or to a profile with subwoofers, and exports to Equalizer APO, REW and CamillaDSP warn that they
  cannot hold it (`.rtprofile` and FIR WAV keep it). Checked on the simulator only; not yet verified by listening or
  with a hardware measurement.
- VST3 effects. **Scan VST3** in the Effects tab finds installed VST3 effects; they go in the same chains as Audio
  Units (before or after the EQ, and on input strips), with on/off, mix, their own editor window, and settings saved
  in the profile. Scanning and a test run of each plug-in happen in a separate helper, and a plug-in that fails or
  crashes there is refused with the reason. A loaded VST3 effect runs inside Roomtone, so one that crashes later
  still takes the app down; it is then switched off until you choose "Allow again". Mono and stereo only. Tested
  offline; not yet verified by ear.
- The app is now signed with the `disable-library-validation` entitlement, which VST3 hosting needs to load plug-ins
  signed by other developers. This lets Roomtone load code that is not signed by Apple or by Roomtone's own identity.
- A one-line installer: `curl -fsSL https://raw.githubusercontent.com/floatingdino/roomtone/main/scripts/install.sh | bash`
  installs or updates Roomtone from the latest release, checks its SHA-256, and avoids the "Apple could not verify"
  block that a browser download meets. `--driver` also installs the audio driver.

### Changed since earlier development builds

- **Renamed from MonitorPower to Roomtone.** The app, the driver ("Roomtone Mic", "Roomtone Output"), bundle
  identifiers (`com.roomtone.*`) and the data folder (`~/Library/Application Support/Roomtone`) all use the new name.
  Existing data moves over the first time Roomtone or `rtcal` runs; measurement files saved under the old name still
  open. macOS treats Roomtone as a new app, so it asks for the Microphone and System Audio Recording permissions
  again, and keyboard shortcuts, window positions and Shortcuts actions set up under the old name need redoing.
  `Driver/install.sh` replaces the old driver, and `Driver/uninstall.sh` removes it too.
- The command-line tools are now `rtcal` and `rtprobe` (were `mpcal` and `mpprobe`), shared profile files use
  `.rtprofile` (`.mpprofile` files still import), and environment variables start with `RT_` or `RTCAL_`
  (were `MP_` and `MPCAL_`).
- The project's own code is now MIT-licensed.
- Tone: the Bass slider's shelf moved from 105 Hz to 160 Hz, so it reaches the upper bass too. Profiles with a bass
  trim will sound slightly different.
- Messages no longer linger: a correction error (output disconnected, failed start) disappears once correction runs
  again, a failed assignment save clears when the next save works, and confirmations such as "Saved" or "Imported"
  fade after a few seconds.
- Releases are signed with Roomtone's own certificate instead of an ad-hoc signature, so the Microphone and System
  Audio Recording permissions carry over when you update. Updating from an ad-hoc signed build asks for them one
  more time.

### Known issues

- Apple silicon only. The app is not notarised unless the release notes say so; see "Opening the app" in the release
  notes.
- The live correction engine and many app screens have only had limited testing on real hardware.

[Unreleased]: https://github.com/floatingdino/roomtone/compare/v0.1.1...HEAD
[0.1.1]: https://github.com/floatingdino/roomtone/releases/tag/v0.1.1
