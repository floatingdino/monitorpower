# `rtcal` command reference

`rtcal` is the command-line front end to the calibration libraries: measure, analyse, average, fit to a target, verify,
and manage profiles and per-device assignments. It uses the same profile store as the app, so profiles and assignments
made here show up there.

`rtcal` does **not** run the correction engine. System-wide correction only happens in `Roomtone.app`.

This reference was generated from `rtcal --help` and each subcommand's `--help` (version 0.1.0, 2026-11-30). If they
disagree, the built-in help wins: run `rtcal help <subcommand>` or `rtcal <subcommand> --help`.

```sh
swift build --product rtcal          # → .build/debug/rtcal
swift build -c release --product rtcal
.build/debug/rtcal --help
```

## Conventions

- **Channels are 0-based** device channel indices. The app numbers them from 1, so app "Input 2" is `--in-channel 1`.
- **Devices** can be given as a UID, a full name, or a unique part of a name (`rtcal devices` lists them).
- **Profiles** can be referenced by name (case-insensitive), full id, or a unique id prefix. Several commands also
  accept a `.rtprofile` file path.
- **Targets** can be referenced by id (`rtcal targets list`) or by a target file path.
- Errors go to stderr.

### Options every command accepts

| Option | Meaning |
|---|---|
| `--json` | Print one machine-readable JSON document on stdout. Notes and warnings go to stderr. Errors are printed to stderr as `{"error": {"code": …, "message": …, "exitCode": …}}`. |
| `--store <dir>` | Store directory for profiles, assignments and imported targets. Default: `$RTCAL_STORE` if set, else `~/Library/Application Support/Roomtone`. |
| `--version` | Print the version (0.1.0). |
| `-h`, `--help` | Help. `rtcal help <subcommand> [<subcommand>]` works too. |

### Environment variables

| Variable | Default when unset | Used by |
|---|---|---|
| `RTCAL_STORE` | `~/Library/Application Support/Roomtone` | `--store` default (all commands) |
| `RTCAL_AUTOEQ_CACHE` | `~/Library/Caches/Roomtone/AutoEq` | `--cache` default (`profile autoeq …`) |

Store layout: `Profiles/<uuid>.json`, `assignments.json`, `Targets/*.json`. To experiment without touching your real
profiles, point `--store` (or `RTCAL_STORE`) at a scratch directory.

### Exit codes

| Code | Meaning |
|---|---|
| 0 | success |
| 1 | failure (e.g. not found, analysis or I/O error) |
| 3 | refused for audio safety: a physical output without `--allow-physical-output`, or `--level` above −6 dBFS (both refused before anything plays, also with `--dry-run`) |
| 4 | verification failed (`verify`: at least one assessed octave band out of tolerance) |
| 64 | usage error (bad or missing option, e.g. a non-numeric or non-finite `--level`) |

## Audio safety rules (`measure`)

`measure` and `miccal measure` are the only commands that make sound.

- It plays **only on virtual devices** (transport `virtual`, e.g. Wing Simulator) unless you pass
  `--allow-physical-output`. With that flag, **sound comes out of your speakers.**
- `--level` is **mandatory**, given as peak dBFS, **at most −6** (louder is refused with exit code 3). Start at −40 and
  raise it gradually.
- Before playing it prints the exact signal, level and device. `--dry-run` resolves everything and prints that plan
  without playing or recording.
- It never changes default devices, volumes or sample rates. Both devices must already run at the same nominal rate.
- `miccal measure` reuses `measure`'s plan and checks, so the same rules apply to it (virtual outputs only unless
  `--allow-physical-output`, mandatory `--level` ≤ −6, announcement first, `--dry-run`).
- No other command does audio I/O. `devices` only enumerates. `analyze`, `verify` and `miccal derive` are offline.

The macOS Microphone permission for `measure` belongs to the terminal app you run it from, not to `rtcal`.

---

## Commands

```
rtcal devices                      List audio devices
rtcal targets list|show|import|export  Target curves
rtcal measure                      Play a sweep, record, analyse, save   (AUDIBLE on physical outputs)
rtcal analyze                      Analyse a saved sweep recording (offline)
rtcal average                      Spatially average measurements
rtcal fit                          Fit PEQ to a target
rtcal verify                       Check a measurement (optionally with a profile applied) against a target
rtcal miccal derive|measure        Derive a cal file for an uncalibrated mic from a reference   (measure: AUDIBLE on physical outputs)
rtcal profile list|show|delete|rename|duplicate|import|export|assign|unassign|bypass|resolve|default
rtcal profile autoeq search|import
rtcal history list|show|compare|delete|add   Measurement history per output, drift check
rtcal sub show|set|remove|align    Subwoofers and crossover of a profile; align a sub from two measurements
```

There is no `simulate` command (BACKLOG's T11 row notes it was dropped).

### devices

List audio devices (name, UID, channels, sample rate, transport, defaults, data source). Read-only.

```
rtcal devices [--json] [--store <dir>] [--inputs] [--outputs] [--include-hidden]
```

| Option | Meaning |
|---|---|
| `--inputs` | Only devices with input channels. |
| `--outputs` | Only devices with output channels. |
| `--include-hidden` | Include devices the system hides (private aggregates). |

Devices with transport `virtual` are the only ones `measure` plays on without `--allow-physical-output`.

### targets

Imported targets are stored as JSON in `<store>/Targets` and can be used by id anywhere a target is accepted.

#### targets list (default)

```
rtcal targets list [--json] [--store <dir>] [--category <category>]
```

`--category`: `room`, `headphone-over-ear`, `headphone-in-ear`, `cinema`, `custom`.

Built-ins: `flat`, `room.mp-near-field`, `room.mp-far-field`, `room.harman-style`, `room.bk-1974`, `cinema.x-curve`
(the last three are marked approximations), `headphone.mp-over-ear`, `headphone.mp-flat-diffuse`,
`headphone.mp-flat-room`, `headphone.mp-in-ear`, `headphone.mp-flat-room-in-ear` (see [targets.md](targets.md)). The
retired ids `headphone.harman-oe-2018` and `headphone.harman-ie-2019` fail with a pointer to their replacement.

#### targets show

```
rtcal targets show [--json] [--store <dir>] <id> [--points-per-octave <n>]
```

`<id>` is a target id or target file. `--points-per-octave` sets the resolution of the printed/JSON curve (default 3).

#### targets import

Import a target curve file (CSV/TSV, REW text export, AutoEq CSV) into the store.

```
rtcal targets import [--json] [--store <dir>] <file> [--id <id>] [--name <name>] [--category <category>]
```

| Option | Meaning |
|---|---|
| `--id` | Id to register (default `custom.<file name>`). Built-in ids can't be replaced. |
| `--name` | Display name (default: file name). |
| `--category` | `room`, `headphone-over-ear`, `headphone-in-ear`, `cinema`, `custom` (default `custom`). |

#### targets export

Write a target as CSV (`frequency,dB` at 1/12 octave, readable by `targets import` and other programs). Custom targets
made in the app's target editor (`user.<id>`) also keep their nodes and correction limit in `# mp-node:` /
`# mp-limit:` comment lines, which `targets import` and the app restore.

```
rtcal targets export [--json] [--store <dir>] <id> [--output <file>]
```

Custom targets are used by id like any other (`--target user.1a2b3c4d`). A custom target's correction limit narrows
the fit band of `fit` and `profile retarget` (intersected with `--fmin`/`--fmax` and the usable range; it never widens
it); `targets list` marks such targets `custom` and lists `correctionLimit` in JSON.

### measure

Play a log sweep, record it, analyse it, apply the mic calibration and save the measurement. **Audible on physical
outputs.**

```
rtcal measure [<options>] --output <output> --out-channel <n[,n…]> ... --input <input> --in-channel <n> --level <dBFS>
```

| Option | Default | Meaning |
|---|---|---|
| `--output <output>` | required | Output device (name, unique part of a name, or UID). |
| `--out-channel <n[,n…]>` | required | 0-based output channel(s) to drive: one (`1`), a list (`0,1`), or repeat the option (`--out-channel 0 --out-channel 1`). **Every listed channel plays the same sweep at the same level**, so a loopback output and a speaker output can be driven together. JSON/plan: `outputChannels` (and `outputChannel` = the first, for older readers); saved in `capture.outputChannels`. |
| `--input <input>` | required | Input device. |
| `--in-channel <n>` | required | 0-based input channel to record (the microphone). |
| `--level <dBFS>` | required | Sweep peak level, ≤ −6. Example: `--level -40`. |
| `--start <Hz>` | 20 | Sweep start frequency. |
| `--end <Hz>` | 22000 | Sweep end frequency (≤ sample rate / 2; ≥ 22 kHz keeps 20 kHz accurate). |
| `--duration <s>` | 3 | Sweep duration (adjusted slightly for a synchronised sweep). Allowed range (0, 60]. |
| `--repeats <n>` | 1 | Back-to-back sweeps, synchronously averaged. Allowed 1–32. |
| `--lead <s>` | 0.5 | Leading silence (also the noise-floor window). |
| `--tail <s>` | 1.0 | Trailing silence. |
| `--gap <s>` | 1.0 | Silence between repeats. |
| `--mic-cal <file>` | — | Mic calibration file (miniDSP, REW .cal/.txt, Dayton, CSV). Subtracted from the response. |
| `--mic-cal-invert` | off | The calibration file stores the correction, not the mic's response: add it instead. Recorded as `micCalibration.inverted`. See the [user guide](user-guide.md#mic-calibration-files) for how to tell. |
| `--loopback-channel <n>` | — | 0-based input channel carrying a cable loopback **of one of the driven outputs**, used as a timing reference. The acoustic delay (measurement − loopback, sub-sample, immune to unreported device latency) is reported. Must differ from `--in-channel`. |
| `--compensate-preamp <profile>` | — | For re-measuring with that profile live in the app's engine: the sweep is played \|preamp\| dB louder (never above −6 dBFS) and −preamp dB is added to the response, so levels compare with the uncorrected measurement. |
| `--save <file>` | — | Save the measurement JSON: response (mic cal applied), uncalibrated response, quality report, device info, sweep config, calibration used. |
| `--save-wav <file>` | — | Save the raw recording (measurement channel, then loopback) as a float WAV that `analyze` can re-process. |
| `--label <text>` | — | Free-form label stored in the measurement. |
| `--allow-physical-output` | off | Allow a physical (non-virtual) output. Sound will come out of it. |
| `--dry-run` | off | Resolve devices and print the plan; don't play or record. |
| `--method sweep\|moving-mic` | sweep | T38. `moving-mic`: one continuous capture of silence (`--pre-roll`) then periodic pink noise (`--capture` s, peak = `--level`, 20 Hz–22 kHz, 32768-sample period at 48 kHz) while you move the mic slowly around the listening area. Same safety rules, announcement and `--dry-run` as a sweep; the sweep shape options are ignored and `--compensate-preamp` is refused. The response is the averaged recorded spectrum ÷ the played spectrum (÷ the loopback channel when `--loopback-channel` is given), 1/12-octave band averages on a 48-point/octave grid. **Magnitude only**: no latency, delay, phase or IR in the document. The JSON adds `method: "moving-mic"` and `movingMic` (noise, pre-roll, capture, `reference`, frames); the quality section uses the averaged-spectrum SNR (unreliable below 10 dB, marginal below 20 dB; no `recommendation`, since a longer capture doesn't raise an RTA's SNR). The file feeds `fit`/`verify` like any measurement. |
| `--capture <s>` | 25 | Moving-mic noise length, 5–60 s (20–30 recommended). |
| `--pre-roll <s>` | 1.5 | Moving-mic background-noise recording before the noise starts, 0.5–10 s. |

```
rtcal measure --method moving-mic --output Wing --out-channel 0 --input Wing --in-channel 0 --level -40 --dry-run
```

Loopback on a rig where the cable hangs off a different output than the speaker (as on this Mac's Scarlett: cable on
output 1, right monitor on output 2): drive both, `--out-channel 0,1 --loopback-channel 0`. The cable output carries
the same sweep as the speaker, so the timing reference works.

Separate left/right calibration: measure each speaker on its own (its channel plus the loopback output, if any), at
the same mic positions, and give the two files (or two `average` results) to `fit --measurement-left/--measurement-right`.

### analyze

Analyse a saved sweep recording (WAV) offline. No audio I/O.

```
rtcal analyze [<options>] --recording <wav>
```

The WAV must start at playback start (as written by `measure --save-wav` or the hardware probe), and the sweep options
must match what was played. The defaults match the probe recordings in `measurements/*.wav`: 20 Hz–22 kHz, 3 s,
−12 dBFS, 0.5 s lead, 1 s tail, one sweep. Alternatively, `--sweep-config` takes a measurement JSON (its `sweep`) or a
SweepConfig JSON. The sample rate always comes from the WAV.

| Option | Default | Meaning |
|---|---|---|
| `--recording <wav>` | required | Recorded WAV file. |
| `--channel <n>` | 0 | 0-based WAV channel to analyse. |
| `--sweep-config <json>` | — | Overrides the sweep options. |
| `--start`, `--end`, `--duration`, `--repeats`, `--lead`, `--tail`, `--gap` | 20, 22000, 3, 1, 0.5, 1.0, 1.0 | As for `measure`. |
| `--level <dBFS>` | −12 | Level the recording was made with. |
| `--loopback-channel <n>` | — | WAV channel holding a loopback (timing reference); must differ from `--channel`. |
| `--mic-cal <file>` | — | Mic calibration file. |
| `--mic-cal-invert` | off | As for `measure`. |
| `--save <file>` | — | Save the measurement JSON. |
| `--label <text>` | — | Label. |

The output covers: verdict, per-band SNR and effective SNR, usable range, unreliable and marginal bands, a sweep
recommendation (longer sweep, repeats or more level), tonal noise (mains hum vs machinery series), DC offset, latency,
delay vs loopback, and a 1/3-octave response summary.

### average

Spatially average several measurements (e.g. mic positions around the listening seat).

```
rtcal average [--json] [--store <dir>] <measurements> ... [--save <file>] [--method power|vector] [--align <lo:hi>] [--label <text>]
```

| Option | Default | Meaning |
|---|---|---|
| `<measurements>` | — | Two or more measurement JSON files. |
| `--save` | — | Save the averaged measurement JSON. |
| `--method` | `power` | `power` (robust across positions) or `vector` (needs phase; suits repeats at one position). |
| `--align lo:hi` | — | Level-align every response to the common mean over this band first, e.g. `200:2000`. |
| `--label` | — | Label for the result. |

Responses on different grids are resampled onto the first one's grid. The result's quality verdict is the worst input
verdict.

### fit

Fit parametric EQ that moves a measurement towards a target.

```
rtcal fit [<options>] --measurement <file> --target <target>
rtcal fit [<options>] --measurement-left <file> --measurement-right <file> [--link] [--no-level-match]
          [--level-match-band <lo:hi>] --target <target>
```

| Option | Default | Meaning |
|---|---|---|
| `--measurement <file>` | required (unless left/right) | Measurement JSON, or a REW/AutoEq/CSV response table. |
| `--measurement-left <file>`, `--measurement-right <file>` | — | Left and right speakers' measurements (both needed, instead of `--measurement`): fit each channel and save one profile with per-channel EQ. |
| `--link` | off | With left/right: average both (level-aligned, power average) and fit one linked correction. |
| `--no-level-match` | off | With left/right: don't trim the louder channel. |
| `--level-match-band lo:hi` | 300:3k | Band whose mean level is compared and matched between left and right. |
| `--target <target>` | required | Target id or target file. |
| `--preset room\|headphone\|generic` | from the target's category | See below. |
| `--max-filters <n>` | preset | Maximum number of filters. |
| `--max-boost <dB>` | preset | Maximum boost per filter. |
| `--max-cut <dB>` | preset | Maximum cut per filter (positive number). |
| `--fmin <Hz>`, `--fmax <Hz>` | preset | Correction band. |
| `--min-q`, `--max-q` | preset | Q range. |
| `--tilt`, `--no-tilt` | preset (off) | Let the fit use one broad tilt filter (T77: pivot frequency, total gain low to high, Q 0.3–0.6). |
| `--smoothing N\|variable\|none` | preset | Measurement smoothing before fitting (`N` = 1/N octave). |
| `--transition <Hz>\|none` | preset (300 for room) | Transition (Schroeder) frequency for the room preset; `none` disables the above-transition limits. |
| `--sample-rate <Hz>` | 48000 | Sample rate the filters are designed for. |
| `--name <name>` | `"<target> fit"` | Profile name. |
| `--kind speakers\|headphones\|other` | from preset | Profile kind. |
| `--save-profile` | off | Save the result as a profile in the store (with snapshots of the target and measurement, and the fit recipe, so `profile retarget` can switch its target later without a new sweep). |
| `--export <format>:<path>` | — | Write the result directly. Formats: `eqapo`, `rew`, `camilladsp`, `rtprofile`, `fir-wav`. Repeatable. |
| `--fir-length <taps>` | 32768 | FIR length for `fir-wav` exports. |
| `--ignore-usable-range` | off | Fit the full band even where the quality report says the SNR is too low. |
| `--phase` | off | Also fit the opt-in phase correction (see below). |

Presets:

- **room** (loudspeakers): peaking filters only, cut-biased (≤ +3 dB per filter, ≤ +6 dB total, ≤ −15 dB), Q 0.5–10,
  1/12-octave smoothing, 20 Hz–20 kHz, 10 filters. Above the 300 Hz transition only gentle cuts (≤ 3 dB per region,
  Q ≤ 1.5, no boosts). Narrow deep nulls (< 1/3 octave, ≥ 6 dB) are never boosted. There is no realised boost at or
  below the measured roll-off corner.
- **headphone**: peaking + low/high shelves, ±12 dB, Q 0.3–6, 20 Hz–16 kHz, 10 filters.
- **generic**: `FitConfig()`'s general defaults (no room protections; up to +6/−12 dB per filter).

The correction band is **clamped to the measurement's usable range** (from its quality report). A note is printed when
this narrows `--fmin/--fmax`. The output shows the filters, the preamp (set so a full-scale sweep doesn't clip), the
error before → after, and warnings (e.g. "narrow dip at … not boosted (likely a null)").

**Honest scoring (T32).** The fitter deliberately leaves some regions alone: the speaker's roll-off (and the edge guard
where nothing was measured beyond the band), narrow room nulls, a no-correction zone above the transition, and the parts
of 20 Hz–20 kHz outside the correction band. The text output lists them under "Left alone by design" with a one-line
reason, prints the error over the **correctable band** (band minus those regions) before the existing full-band
"Error vs target" line, and ends with a plain summary, e.g. "Bass peak at 70 Hz tamed by 4 dB; dip at 120 Hz left alone
(room null — try moving the speaker)". T51: spans still more than 1 dB below the target because a boost limit is used
up there (or is well below what the target needs) are `boost-limited` regions, e.g. "dip at 125 Hz lifted by 3 dB but
left 2 dB short (more boost than the +3 dB limit allows — raise the Boost setting to fill it)"; a fit that simply left
boost unused is still scored. They need the fit, so `verify --regions auto` (which refits the profile) includes them
and `--regions room|headphone|generic` (detection on the measurement alone) does not. Older JSON decodes unchanged;
regions with a reason a version does not know are skipped. JSON adds `regions` (`reason`: `rolloff-low`, `rolloff-high`, `edge-guard-low`,
`edge-guard-high`, `null`, `outside-band-low`, `outside-band-high`, `above-transition`, `boost-limited`; `lowHz`,
`highHz`, `frequencyHz`, `depthDB`, `explanation`; boost-limited regions add `boostLimit` (`max-boost`, `total-boost`,
`rolloff-ramp`, `null`), `boostLimitDB`, `shortfallDB`, `appliedBoostDB`), `correctableBefore`/`correctableAfter` (same shape as `before`/`after`) and
`summary` (`text`, `items`); left/right channels in `stereo` carry the same fields. Existing fields are unchanged.

**Phase correction (`--phase`, off by default).** Fits the low-frequency excess phase (20–500 Hz) that at least three
sweep positions of a speaker agree on, as an all-pass FIR, and stores it in the profile
([phase-correction.md](phase-correction.md)). The frequency response is not changed. It adds latency (up to 20 ms, printed)
to everything played through the profile. Pass the output of `average`: the positions are read from the files it was
made from (as written in the averaged file, else next to it), using each one's response before mic calibration. A
single measurement file is one position. With `--measurement-left/-right` each side is fitted on its own positions and
both must be supported (also with `--link`, which only links the EQ). When the measurements cannot support a
correction the fit still succeeds (exit 0), the line reads `Phase correction: not applied. <reason>` and the profile
has none. Reasons: fewer than 3 positions with phase; magnitude-only data (moving-mic, imported tables); a position
file that cannot be read; a failed measurement; positions whose phase does not agree over at least an octave; less
than 90° to correct; more than the 20 ms latency limit. JSON adds `phase` only with the flag: `applied`, `reason`
(when not applied), `latencyMS`, `bandMinHz`, `bandMaxHz`, `positions`, `agreement` (0…1), `maxCorrectionDeg`,
`maxGroupDelayMS`, `rippleDB`, `perChannel`. Exports: `rtprofile` and `fir-wav` carry the correction (`fir-wav` prints
that the impulse starts its latency late; left out above 96 kHz with a warning); `eqapo`, `rew` and `camilladsp` warn
that it is not exported. `profile show` prints a `Phase correction:` line. Not verified with real audio.

```
rtcal average p1.json p2.json p3.json --save avg.json
rtcal fit --measurement avg.json --target room.harman-style --phase --save-profile
```

**Left/right.** The band is clamped to the intersection of both usable ranges. Each channel is fitted on its own
(or, with `--link`, one fit of the average). The output reports the mean left − right level over the level-match band
as measured and after correction; the louder channel is trimmed by that difference (unless `--no-level-match`). The
preamps share one headroom figure: each channel's preamp is `S − trim`, with `S = min(fit preamp + trim)` over both
channels, so neither is above what its own fit needs (no clipping) and the trim is preserved. The saved/exported
profile stores left as the base EQ and right as a per-channel override; `eqapo` exports write `Channel: L` /
`Channel: R` sections, `rew` writes one file per channel, `fir-wav` a stereo file. JSON adds `stereo` (mode, level
differences, trims, shared headroom, per-channel filters/preamps/errors); the top-level filter fields describe the left
channel.

### verify

Check a (corrected) measurement against a target, per octave band. Offline.

```
rtcal verify [--json] [--store <dir>] --measurement <file> --target <target> [--band <lo:hi>] [--tolerance <dB>]
             [--rms-tolerance <dB>] [--smoothing <N|variable|none>] [--align <lo:hi>] [--profile <profile>]
             [--channel left|right] [--compensate-preamp <profile>] [--ignore-usable-range]
             [--regions auto|none|room|headphone|generic]
```

| Option | Default | Meaning |
|---|---|---|
| `--measurement`, `--target` | required | |
| `--band lo:hi` | the measurement's range within 20:20000 | Band to check; intersected with the measurement's usable range (see below). |
| `--tolerance <dB>` | 3.0 | Allowed maximum deviation per octave band. |
| `--rms-tolerance <dB>` | — | Also require per-band RMS within this. |
| `--smoothing` | `6` (1/6 octave) | Smoothing before comparing: N (1/N octave), `variable`, `none`. |
| `--align lo:hi` | 200:2000 (clipped to the band) | Level-alignment band. |
| `--profile <profile>` | — | Apply this stored profile (or `.rtprofile`) to the measurement first, i.e. predict the corrected response. |
| `--channel left\|right` | left | Which profile channel to apply. |
| `--compensate-preamp <profile>` | — | The measurement was taken with this profile live: add back its preamp before checking levels (reported as `targetOffsetDB`). Does **not** apply the filters (that's `--profile`). |
| `--ignore-usable-range` | off | Judge the whole requested band, even where the quality report says the SNR is too low (a warning is printed). |
| `--regions <source>` | auto | Regions left alone by design, not judged (T32). `auto`: from the fit of `--profile`'s (else `--compensate-preamp`'s) stored measurement and fit recipe; nothing when there is no such profile. `room`/`headphone`/`generic`: detected on the given measurement with that preset. `none`: judge every octave. |

Like `fit`, `verify` **clamps the checked band to the measurement's usable range** by default and prints a note when
that narrows it. Octave bands outside it are shown as `not assessed (outside usable range)` (JSON: `status:
"not-assessed"`, `assessed: false`, listed in `notAssessedBands`; the clamp is in `usableRangeClamp`) and never fail.
If the band and the usable range don't overlap, it exits 1. Exit status 4 when any assessed band fails. Since the room
preset deliberately makes only gentle cuts above 300 Hz, a ±3 dB check of a room fit above the transition can still
fail by design. Pass `--band` (e.g. `--band 70:300`) to check what the fit was meant to achieve.

With regions (T32), octaves are judged on their correctable part only; octaves less than a third correctable are shown
as `left alone by design (<reason>)` and never fail (JSON: `status: "left-alone"`, `leftAlone: true`,
`leftAloneReason`, `leftAloneExplanation`, listed in `leftAloneBands`). JSON also adds `regions`, `regionsSource`,
`correctable` (error over the correctable band; `rmsDB`/`maxAbsDB` stay full-band) and `summary` (a plain verdict,
e.g. "Pass: within ±3.0 dB of the target in every corrected octave; left alone by design: bass below 52 Hz (the
speaker's natural roll-off)."). The text output prints the regions, the correctable-band error and the summary.

### miccal

Mic transfer calibration (T26): derive a calibration file for an uncalibrated microphone (the DUT) from a known
reference. Background and how to measure well: [user guide](user-guide.md#calibrating-a-mic-from-a-reference).

| `--method` | Reference | Result |
|---|---|---|
| `substitution` | Calibrated reference mic measured first, then the DUT at exactly the same spot. | DUT − (reference − reference cal) |
| `side-by-side` | Reference mic and DUT recorded at the same time on two input channels. | same |
| `loopback` | Electrical loopback into a line/interface input: the source is flat (0 dB). | DUT (input chain) |
| `known-response` | A source whose response is already known, e.g. a speaker measured earlier with a calibrated mic (a measurement JSON or response file). | DUT − known |

The derived curve is smoothed (default 1/12 octave, narrowing to 1/24 octave below 50 Hz; dB-domain mean on a log
axis), normalised to 0 dB at 1 kHz (`--normalize-at`), resampled to 24 points/octave over the common span, and **held
flat outside the trustworthy range** (each held point is flagged in the JSON). The level removed at 1 kHz (DUT minus
corrected reference, i.e. relative sensitivity including any gain difference) is written as the `*1000Hz <dB>` header
(REW/Dayton layout) or as `Sens Factor` (miniDSP layout). It is relative, not an absolute sensitivity.

The **trustworthy range** is the longest contiguous range (preferring the one containing 1 kHz) where every input's
usable range (from its quality report) contains the frequency, the combined effective SNR of the two measurements
(`−10·log10(10^(−SNR_dut/10) + 10^(−SNR_ref/10))`, per octave band) is at least `--min-snr` (20 dB), the reference
calibration covers the frequency, and `--range` (if given) allows it. Plain response files carry no quality data: the
range is then just the data overlap (with a warning).

The written file stores the **mic's response** (what `--mic-cal` subtracts), like vendor files and REW. With
`--write-correction` it stores the negated curve instead and says so in a comment; load such a file with
`--mic-cal-invert`. Both layouts round-trip through the importer (`measure --mic-cal`, the app's mic-cal import).

Warnings (stderr; JSON `warnings[].code`): `levelMismatch` (reference-mic methods, > 12 dB apart at 1 kHz),
`inconsistentRepeats` (repeats of one side differ by > 1 dB in shape), `reflectionRipple` (the unsmoothed ratio ripples
by > 1 dB RMS: reflections reach the two measurements differently; gate shorter, measure closer), `narrowTrustedRange`
(narrower than 50 Hz–15 kHz), `normalizationOutsideTrustedRange`, `noQualityData`, `referenceCalibrationLimited`.
Exit 1 (`miccal-failed`) when no frequency is trustworthy or the inputs don't overlap; nothing is written then.

#### miccal derive (offline)

```
rtcal miccal derive --method <method> --dut <file> [--dut <file> …] [--reference <file> …]
                    [--reference-cal <file> [--reference-cal-invert]] [<derive options>]
```

| Option | Default | Meaning |
|---|---|---|
| `--method` | required | `substitution`, `side-by-side`, `loopback`, `known-response`. |
| `--dut <file>` | required | DUT measurement: measurement JSON (from `measure`/`analyze`/`average`; preferred, it carries the quality data) or a response table. Repeat to average several; their spread is checked. If the file was measured with a mic cal applied, its uncalibrated response is used. |
| `--reference <file>` | required except `loopback` | Reference mic measurement (reference-mic methods) or the known response (`known-response`). Repeatable. |
| `--reference-cal <file>` | — | Reference mic's calibration (reference-mic methods only). The reference's *uncalibrated* response is used with it. Without it, a reference measured with `--mic-cal` uses its saved calibrated response; a reference without any calibration gives a result relative to that uncalibrated mic (warning). |
| `--reference-cal-invert` | off | The reference cal file stores the correction (as `--mic-cal-invert`). |

Derive options (shared with `miccal measure`):

| Option | Default | Meaning |
|---|---|---|
| `--smoothing default\|none\|N` | `default` | 1/12 oct above 200 Hz → 1/24 oct below 50 Hz; `none`; or constant 1/N octave. |
| `--min-snr <dB>` | 20 | Minimum combined effective SNR for the trustworthy range. |
| `--range lo:hi` | — | Further limit the trustworthy range (e.g. `30:18k`). |
| `--normalize-at <Hz>` | 1000 | Normalisation frequency. |
| `--points-per-octave <n>` | 24 | Output grid density (3–96). |
| `--format rew\|minidsp` | `rew` | `rew`: `*1000Hz` header, `*` comments, `Freq(Hz)<TAB>dB` rows (parses back as Dayton). `minidsp`: `"Sens Factor =…dB, SERNO: …"` first line. |
| `--write-correction` | off | Store the correction instead of the response (load with `--mic-cal-invert`). |
| `--serial <s>` | — | DUT serial number, written into the file. |
| `--label <text>` | — | Comment line in the file. |
| `--save <file>` | — | Write the calibration file. Without it only the report is printed. |

JSON (`--json`): `method`, `offsetDB`, `normalizationFrequency`, `trustedRange {low, high}`, `smoothing`,
`repeatSpreadDB`, `reflectionRippleDB`, `warnings`, `notes`, `format`, `storesCorrection`, `savedTo`, and `points`
(`frequency`, `dB`, `trusted` for every written point).

#### miccal measure (AUDIBLE on physical outputs)

One sweep, then the same derivation. Substitution needs a mic swap between two sweeps, so it is not offered here: run
`rtcal measure` for each mic (reference with `--mic-cal`, or without and pass `--reference-cal` later), then
`miccal derive --method substitution`. The app's **Calibrate a microphone** window guides both sweeps and the swap
interactively (see the [user guide](user-guide.md#calibrating-a-mic-from-a-reference)).

```
rtcal miccal measure --method side-by-side|loopback|known-response --output <output> --out-channel <n[,n…]>
                     --input <input> --dut-channel <n> [--reference-channel <n>] [--known <file>] --level <dBFS>
                     [sweep options] [--save-dut <file>] [--save-reference <file>] [--allow-physical-output] [--dry-run]
                     [<derive options>] [--reference-cal <file>]
```

| Option | Meaning |
|---|---|
| `--dut-channel <n>` | 0-based input channel of the DUT. |
| `--reference-channel <n>` | Reference mic channel, recorded in the same capture (`side-by-side`, required), or a reference input (`loopback`, optional). |
| `--known <file>` | Known source response (`known-response`, required). |
| `--level`, `--output`, `--out-channel`, `--input`, sweep options, `--allow-physical-output`, `--dry-run` | As for `measure`; the plan and every safety check are `measure`'s own. |
| `--save-dut`, `--save-reference` | Save the analysed measurement JSONs (the reference with `--reference-cal` applied), to re-derive later with `miccal derive`. |

Example (side by side, reference UMIK on input 1, DUT on input 2 of a Scarlett, monitor on output 2):

```
rtcal miccal measure --method side-by-side --output Scarlett --out-channel 1 --input Scarlett \
  --reference-channel 0 --dut-channel 1 --reference-cal umik-7100000.txt --level -40 --dry-run
# then without --dry-run and with --allow-physical-output (AUDIBLE), raising --level step by step:
rtcal miccal measure ... --level -20 --repeats 4 --allow-physical-output \
  --serial 1234 --save dut-cal.txt --save-dut dut.json --save-reference ref.json
```

### profile

Manage stored profiles and which output uses which profile. Resolution order for an output: global bypass, then the
most specific rule (UID + data source > UID > name + data source > name), then the default profile.

Commands that address an output share these options:

| Option | Meaning |
|---|---|
| `--device <device>` | An output device present now (name, unique part of a name, or UID). Its UID is used. |
| `--match-uid <uid>` | Address an output by UID without looking it up (works for absent devices). |
| `--match-name <name>` | Address an output by name (fallback rule, case-insensitive, no lookup). |
| `--data-source <name>` | Data-source qualifier, e.g. `"Headphones"` vs `"Internal Speakers"`. |
| `--pair <l,r>` | Stereo pair of **0-based** output channels the rule is for (T25), e.g. `--pair 2,3` = the app's outputs 3–4. Omit for the device's default pair (every rule written before T25 means that). With `--device` the pair is checked against the device's output count. Also accepts `2-3`. |

**Channel pairs (T25).** On a multi-output interface each stereo pair can have its own profile: system audio is
duplicated to the default pair and to every *additional* pair that has an enabled rule. `assign --pair` creates (or
updates) an enabled rule for that pair; `unassign --pair` removes it, so the pair stops playing; `bypass on|off --pair`
bypasses only that pair; `resolve --pair` shows the pair's profile and whether it is rendered (`active`; JSON adds
`pair` and `active`). The default profile never applies to an additional pair. A rule naming the default pair
explicitly (`--pair 0,1` on a usual device) beats a pair-less rule of the same specificity. Turning an additional pair
off while keeping its profile is done in the app (Options → Devices → Channel pairs); such rules show `"enabled": false`
in the JSON. Example: Scarlett monitors on outs 1–2, headphone amp on outs 3–4:

```sh
rtcal profile assign "Studio monitors" --device Scarlett
rtcal profile assign "HD 650 (AutoEq)" --device Scarlett --pair 2,3
rtcal profile resolve --device Scarlett --pair 2,3
```

| Command | Usage | Notes |
|---|---|---|
| `list` (default) | `rtcal profile list` | Id prefix, name, kind, filter count, preamp, assignments. |
| `show` | `rtcal profile show <profile>` | Filters and assignments; also the targets it can switch to instantly and what a retarget would refit. |
| `delete` | `rtcal profile delete <profile> [--permanent]` | Moves the file to the **Trash** by default and removes its assignments. `--permanent` deletes it outright. |
| `rename` | `rtcal profile rename <profile> <new-name>` | |
| `duplicate` | `rtcal profile duplicate <profile> [--name <name>]` | Copy under a new id (default name "`<name>` copy"). |
| `import` | `rtcal profile import <file> [--format auto\|eqapo\|rew\|camilladsp\|rtprofile] [--name <name>] [--kind speakers\|headphones\|other] [--sample-rate <Hz>]` | `eqapo` = Equalizer APO / AutoEq ParametricEQ.txt; `rew` = REW filter settings text; `camilladsp` = YAML; `rtprofile` = Roomtone JSON (gets a fresh id). `auto` (default) detects from the content. `--sample-rate` (default 48000) converts bandwidth-in-octaves to Q. |
| `export` | `rtcal profile export <profile> --format eqapo\|rew\|camilladsp\|rtprofile\|fir-wav --out <file> [--sample-rate <Hz>] [--fir-length <taps>]` | `fir-wav` writes the EQ's minimum-phase impulse response as a float WAV (stereo when the channels differ). Defaults 48000 Hz, 32768 taps. |
| `assign` | `rtcal profile assign <profile> (--device … \| --match-uid … \| --match-name …) [--data-source …] [--pair l,r]` | Use a profile for an output (or one of its stereo pairs). |
| `unassign` | `rtcal profile unassign (--device … \| --match-uid … \| --match-name …) [--data-source …] [--pair l,r]` | Remove the rule. |
| `bypass` | `rtcal profile bypass on\|off [--device … \| --match-uid … \| --match-name …] [--data-source …] [--pair l,r]` | Global bypass, or for one output's (pair's) rule. |
| `resolve` | `rtcal profile resolve (--device … \| --match-uid … \| --match-name …) [--data-source …] [--pair l,r]` | Which profile would apply, and why (e.g. `via rule:name`, `no correction (no-match)`; for a pair without an enabled rule: `not rendered`). |
| `default` | `rtcal profile default <profile>\|none` | Profile for outputs no rule matches. |
| `retarget` | `rtcal profile retarget <profile> --target <id\|file> [--refit] [--dry-run]` | Switch the target curve without measuring again (T28); see below. |

**Switching the target without recalibrating (`retarget`, T28).** A profile from `fit --save-profile` (or the app's
Measure wizard) stores the raw measurement per channel (mic calibration applied, before any target) and its fit
recipe: mode (single, separate left/right, linked left/right), the final fit configuration (preset, overrides and the
usable-range clamp), sample rate and usable range. `retarget` refits that stored measurement to the new target — no
sweep — with the same function and settings `fit` used, so the result equals a fresh `fit` of the same measurement
to that target. Every target's fit is kept with the profile (most recent first, up to 8), so switching back to a
target fitted before is instant and A/B between targets is cheap; `--refit` fits again anyway (it replaces that
target's fit, including hand edits). `--dry-run` shows the result without saving. `--target` is a target id, a
target file, or the id of a fit the profile already has (`original` = the filters an AutoEq import came with).

What is refitted depends on the profile:

| Profile | Refit basis (`basis` in JSON) |
|---|---|
| Measured with this version (`fit`, wizard) | The stored measurement with the calibration's own settings (`measurement`). |
| Measured before T28 | The stored measurement with the preset implied by the kind (`room`, `headphone` for headphones) and the usable range from the stored quality report, if any (`measurement-defaults`). |
| AutoEq import with the raw curve | AutoEq's raw measurement with the headphone preset — the same result as `autoeq import --refit-target` (`measurement-defaults`). |
| No measurement, but the target its filters were made for | An estimate: that target − the filters, refitted with the preset defaults (`filter-response`). |
| Imported EQ file / hand-made, neither of the above | Refused: exit 1, code `cannot-retarget`, with a message saying to measure it. |

JSON output: `profile` (summary), `target`, `targetName`, `previousTarget`, `alreadyActive`, `fromCache`, `basis`,
`saved`, `stereoLinked`, `left` / `right` (`filters`, `preampDB`), `instantTargets`, `warnings`. Exit codes: 0 success
(also when the target was already active: nothing changes), 1 profile/target not found or not refittable, 64 usage.

```sh
rtcal profile retarget "Desk" --target room.bk-1974      # refit from the stored measurement (no sweep)
rtcal profile retarget "Desk" --target room.harman-style  # back: instant (fitted before)
rtcal profile retarget "HD 650 (oratory1990)" --target headphone.mp-over-ear --json
```

Format caveats: the codecs are checked against each format's documentation and source, never against the real
applications. REW can't re-import its own filter-text export. `fir-wav` is export-only. See the
[user guide](user-guide.md#import-and-export-formats).

### profile autoeq

Search AutoEq's published headphone corrections and import one as a profile. Data is fetched on demand from the AutoEq
GitHub repository at a pinned commit and cached (`--cache`). This needs the network the first time. AutoEq measurement
data belongs to its measurers and is not licensed for redistribution. Imported profiles keep an attribution, which is
printed on import.

#### profile autoeq search

```
rtcal profile autoeq search [--json] [--store <dir>] [--cache <dir>] <query> [--form-factor <ff>] [--limit <n>]
```

| Option | Default | Meaning |
|---|---|---|
| `<query>` | — | Model name or part of it (fuzzy; case, spacing and punctuation are ignored). |
| `--cache <dir>` | `$RTCAL_AUTOEQ_CACHE`, else `~/Library/Caches/Roomtone/AutoEq` | Download cache. |
| `--form-factor` | — | `over-ear`, `in-ear`, `earbud` (`unknown` is also accepted). |
| `--limit <n>` | 20 | Maximum number of models. |

#### profile autoeq import

```
rtcal profile autoeq import [--json] [--store <dir>] [--cache <dir>] <model> [--source <measurer>] [--form-factor <ff>]
                            [--name <name>] [--assign-device <device>] [--data-source <name>] [--refit-target <target>]
```

`<model>` must match one model exactly (as listed by `search`), or be the only search hit.

| Option | Default | Meaning |
|---|---|---|
| `--source` | preferred measurer (e.g. oratory1990) | Measurer, e.g. `oratory1990`, `crinacle`, `Rtings`. |
| `--form-factor` | — | Only consider this form factor. |
| `--name` | `"<Model> (<source>)"` | Profile name. |
| `--assign-device` | — | Also assign the profile to this output (name or UID of a present device). |
| `--data-source` | — | Data-source qualifier for `--assign-device`, e.g. `"Headphones"`. |
| `--refit-target <target>` | — | "Refit to my target": fit `PEQFitter`'s headphone preset to AutoEq's raw measurement curve (from the result CSV) against this Roomtone target (id or file) instead of using AutoEq's own filters. The attribution and raw snapshot are kept; the notes say it was refitted. Resolved before any download; fails (exit 1) when AutoEq has no CSV for the result. JSON adds `refit` (target, filter count, preamp, band, error before/after). |

### history

Measurement history per output (T37), stored in `<store>/History/` next to the profiles. `fit --save-profile` (and the
app's wizard) adds the saved measurement automatically: output (device UID/name, data source, channel pair for a
non-default pair), date, mic calibration, positions, quality, sweep settings, the profile it produced and the
mic-corrected response(s) as small log-grid curves. Measured profiles saved before the history existed are added on
first use (read only; profiles are never rewritten). At most 50 entries per output: saving one more removes that
output's oldest. Entries are referenced by id, a unique id prefix, or `latest`.

| Command | What it does |
|---|---|
| `history list [--device …\|--match-uid …\|--match-name … [--data-source …] [--pair l,r]]` | Entries per output, newest first (default subcommand). JSON: `outputs[]` with `output`, `outputKey`, `entries[]` (summaries without curves), `drift`/`driftNote` (latest entry vs the profile assigned to that output), plus `migrated` and `issues`. |
| `history show <entry>` | One entry; JSON `entry` includes the curves. |
| `history compare <A> <B> [--band lo:hi]` | How B differs from A: per channel max/RMS difference and the level offset removed (1/3-octave, level-aligned 200 Hz–2 kHz). JSON: `report`, `summary`, `exceedsThreshold` (> 3 dB). |
| `history compare <A> --profile <p>` | Drift check: A against the measurement the profile was fitted to, inside its corrected band; prints "… consider refitting" over 3 dB, else "no drift". |
| `history delete <entry> [--permanent]` | To the Trash by default. `latest` is refused (name the entry). |
| `history add <file> [<right file>] [--label …] [output options]` | Adds measurement file(s) (one, or left then right) to the history; the output comes from the files' capture info unless given. |

### sub

Subwoofers of a stored profile (SB6; design in [subwoofers.md](subwoofers.md)). A profile drives its main pair plus up
to 4 subwoofers on other output channels of the same device: each sub gets the mean of left and right through the
crossover low-pass (and its own EQ, level, delay and polarity); the mains are high-passed unless
`--no-high-pass-mains`. The crossover and the subs' level, delay and polarity stay on while correction is bypassed.
Every command prints the profile's bass management afterwards (JSON: `profile`, `active`, `crossoverHz`, `slope`,
`highPassMains`, `subwoofers[]`, `mainsDelayMS`, `summary`).

| Command | What it does |
|---|---|
| `sub show <profile>` | Default subcommand. |
| `sub set <profile> [--index i] [--channel ch] [--name …] [--crossover Hz] [--slope lr2\|lr4\|lr8\|bw2] [--[no-]high-pass-mains] [--level dB] [--delay ms] [--[no-]invert]` | Changes sub `i` (default 0) and the crossover; options not given keep their value. `--index` one past the last sub adds one and needs `--channel` (0-based device output). Two subs on one output are refused. Negative values need `=`: `--level=-4.5`. |
| `sub remove <profile> --index i\|--all` | Removing the last sub removes bass management. |
| `sub align <profile> --mains m.json --sub s.json [--index i] [--apply]` | Finds the sub's level, delay and polarity (see below). |

`sub align` needs two full-range measurements at the listening position, the mains (both or one) and the sub alone,
each taken with the same loopback timing reference (`measure --loopback-channel`, cable output driven too): files without phase or without
`acousticDelaySeconds` are refused (exit 1, `no-phase` / `no-timing-reference`). Each file's phase is put back on the
loopback's time base, then every relative delay within ±10 ms (0.02 ms steps) and both polarities are tried against the
profile's crossover; the one whose predicted sum loses least against a perfect sum over fc/2…2fc wins. The level
matches the sub's octave below the crossover to the mains' octave above it. A sub that arrives late delays the mains
instead: with `--apply` the earlier main gets that delay and the other keeps its own left/right offset (so applying
twice changes nothing). JSON: `levelDB`, `relativeDelayMS` (+ delays the sub, − the mains), `subDelayMS`,
`mainsDelayMS`, `inverted`, `lossDB`, `worstLossDB`, `worstLossHz`, `otherPolarityLossDB`, `predictedSum`, `warnings`,
`applied`, `profile`.

```sh
rtcal sub set Desk --channel 2 --crossover 80 --slope lr4
# loopback cable: output 3 → input 1; mic on input 0; mains on outputs 0,1; sub on output 2
rtcal measure … --out-channel 0,1,3 --in-channel 0 --loopback-channel 1 --save mains.json
rtcal measure … --out-channel 2,3 --in-channel 0 --loopback-channel 1 --save sub.json
rtcal sub align Desk --mains mains.json --sub sub.json --apply
```

---

## Worked examples

`M=.build/debug/rtcal` below. To try these without touching your real profiles, add `--store /tmp/mp-store` (or
`export RTCAL_STORE=/tmp/mp-store`).

### 1. Offline: saved recording → analysis → fit → Equalizer APO file

This uses the probe recording already on disk (`measurements/` is git-ignored, so it exists only on this Mac).
Channel 0 is the loopback and channel 1 the EMM-6. It was recorded at −12 dBFS with a 3 s sweep, which matches
`analyze`'s defaults. Nothing is played.

```sh
M=.build/debug/rtcal
$M analyze --recording measurements/rec-1795954494--12dBFS.wav --channel 1 --loopback-channel 0 \
  --mic-cal /Users/sam/Downloads/29652.txt --save listening.json
```

When this was run on 2026-11-30 it reported: verdict WARN, usable range ≈ 70 Hz–22 kHz, 31 Hz and 62.5 Hz unreliable
("a 23 s sweep, or 8 repeats of 3.2 s, or +8.6 dB"), a 27.06 Hz machinery harmonic series, and the mic about 0.43 m
behind the loopback.

```sh
$M fit --measurement listening.json --target room.harman-style --name "Desk R" \
  --save-profile --export eqapo:desk-r.txt
```

The band is clamped to the usable range (70.3 Hz–20 kHz). The result is a handful of filters, a preamp, a list of
"narrow dip … not boosted (likely a null)" warnings, and an Equalizer APO file like:

```
# Desk R
Preamp: -3.11 dB
Filter 1: ON PK Fc 79.75 Hz Gain 3 dB Q 0.82
Filter 2: ON PK Fc 153.96 Hz Gain -10.21 dB Q 4.146
...
```

Check the prediction in the band the fit targets, and export other formats from the stored profile:

```sh
$M verify --measurement listening.json --target room.harman-style --profile "Desk R" --band 70:300
$M profile export "Desk R" --format camilladsp --out desk-r.yml
```

This recording was a 3 s level probe from a single position, so treat the result as a demonstration, not a
calibration.

### 2. AutoEq headphone import and assignment (network on first use)

```sh
M=.build/debug/rtcal
$M profile autoeq search "HD 600" --form-factor over-ear
$M profile autoeq import "Sennheiser HD 600" --source oratory1990 \
  --assign-device "MacBook Pro Speakers" --data-source "Headphones"
$M profile resolve --device "MacBook Pro Speakers" --data-source "Headphones"
```

Use the exact model name that `search` prints. The data-source name must be what macOS reports while the headphones are
plugged in: check `rtcal devices` with them plugged in (the DATA SOURCE column). The app switches to this profile
automatically when that output and data source become active, provided correction is on (unverified live). This
example has not been run, because it needs the network.

### 3. Hardware measurement with a loopback reference (AUDIBLE)

> **This plays a sweep through your speakers.** It needs `--allow-physical-output`. Turn the monitors down first and
> start low.

This uses this Mac's wiring (BACKLOG "Hardware rig"): Scarlett output 1 → loopback cable → input 1, output 2 → right
monitor, EMM-6 on input 2. Both outputs play the same sweep, so the loopback reference works:

```sh
M=.build/debug/rtcal; CAL=/Users/sam/Downloads/29652.txt
$M devices                                                        # find names/UIDs, check both run at the same rate
$M measure --output "Scarlett 2i4 USB" --out-channel 0,1 \
  --input "Scarlett 2i4 USB" --in-channel 1 --loopback-channel 0 \
  --level -40 --duration 6 --mic-cal "$CAL" \
  --allow-physical-output --dry-run                                # prints the plan, plays nothing
# then the same without --dry-run (AUDIBLE); raise --level step by step (≤ −6) while the input peak stays well below 0:
$M measure --output "Scarlett 2i4 USB" --out-channel 0,1 \
  --input "Scarlett 2i4 USB" --in-channel 1 --loopback-channel 0 \
  --level -12 --duration 20 --mic-cal "$CAL" \
  --allow-physical-output --save right-pos1.json --save-wav right-pos1.wav
```

For left/right: repeat with the left monitor's output (plus output 0 for the loopback) and save `left-pos1.json`,
then `rtcal fit --measurement-left left-pos1.json --measurement-right right-pos1.json --target room.harman-style`.
(On this rig the left monitor isn't wired yet; see the checklist.) See the
[first-run checklist](first-run-checklist.md#4b-with-the-cli-longer-sweeps-repeats-left-and-right) for the full
multi-position procedure (`average` → `fit` → `profile assign`). Without `--allow-physical-output`, or with `--level`
above −6, the command is refused with exit code 3 before anything plays.
