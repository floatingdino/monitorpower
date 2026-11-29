# End-to-end conformance (T10)

`Tests/ConformanceTests` proves, without any audio hardware, that the whole calibration pipeline
does what the UI will claim: measure → mic-calibrate → (average) → fit → export/import → apply →
re-measure → compare with the target. Run it with

    swift test --scratch-path .build-T10 --filter ConformanceTests
    MP_CONFORMANCE_REPORT=/path/report.json swift test --filter ConformanceTests   # also writes report.json.md

Every run writes the machine-readable report to `$TMPDIR/MonitorPowerConformance/conformance-report.json`
(+ `.md`), and to `$MP_CONFORMANCE_REPORT` when set. Each row records scenario, target, preset,
window, verdict, per-band before/after RMS and max deviation, ground-truth RMS, filter list and
count, preamp, prediction error, roll-off boost, peak levels of full-scale test signals, codec
round-trip results, exclusions, fit warnings, pass/fail with reasons, and the known-issue diagnosis.

## The loop (`Harness.swift`, `Conformance.run`)

1. **Sweep**: 2 s synchronised log sweep, 15 Hz–22 kHz (past 20 kHz so MPMeasure's top-octave
   droop stays out of band), −12 dBFS, 0.5 s lead, 1.2 s tail, 48 kHz.
2. **Play/record**: `SimulatedSystem.process` (scenario's speaker, room, mic, interface, noise, latency, drift).
3. **Analyse**: `MeasurementAnalyzer.analyze`, 20 Hz–20 kHz at 48 points/octave, window = product
   window (see *Windowing*). **Quality gate**: verdict `.fail` ⇒ the case is *refused* and nothing is fitted.
4. **Mic calibration** through the real file path: `Microphone.calibrationData` is written as a
   miniDSP-style cal file (`"Sens Factor =…dB, SERNO: …"` + freq/dB lines), parsed with
   `MicCalibration.parse`, then `apply(to:)` (subtract). Flat mics go through the same path.
5. **Spatial average** (optional): positions from `SimScenario.positions(count:)`, power average
   (`ResponseAverager`, `.power`).
6. **Fit**: `PEQFitter.fit` against `TargetCurve.response(on:)` with the `.room` or `.headphone`
   preset (the fitter smooths internally with the preset's 1/12 octave).
7. **Profile**: `Profile` (filters, preamp, target id + aligned target snapshot, measurement
   snapshot with `predictedCorrected`), round-tripped through `NativeProfileCodec` (must be equal)
   and `EqualizerAPOCodec` export → parse (must match the fitted EQ within 0.05 dB). **The EQ parsed
   back from the Equalizer APO text is what gets applied**, so export precision is exercised end to end.
8. **Re-measure** through `process(through: filters, preampDB:)` (MPCore's realtime
   `BiquadProcessor`, i.e. the engine's code path) at every position, mic-calibrate, average.
9. **Compare** the preamp-compensated corrected response with the fitter's level-aligned target.
   Also computed: the analytic ground truth `trueResponse(components: .withoutMicrophone, correction:)`
   (what the listener hears, mic excluded), used for the mic-calibration and windowing decisions.

Measurements are memoised and cases run concurrently (`DispatchQueue.concurrentPerform`; the
libraries are value-typed and re-entrant); assertions run serially on the test thread.

## Criteria

All judgements are made on **1/6-octave** smoothed curves (a common resolution for judging in-room
EQ; finer than the 1/3 octave often used for "smoothed" in-room curves, coarser than the 1/12 octave
the fitter works at, so the criterion does not reward chasing fine structure). Levels: corrected
response + |preamp| vs `FitResult.alignedTarget`, i.e. the same level alignment the UI shows.

| # | Criterion | Room preset (`.room`) | Headphone preset (`.headphone`) | Why |
|---|---|---|---|---|
| C1 | **Tight band** — full correction expected | 20–300 Hz: max \|dev\| ≤ 3 dB, RMS ≤ 1.5 dB | 20 Hz–16 kHz: max \|dev\| ≤ 3 dB, RMS ≤ 1.0 dB | ±3 dB is the usual in-room LF tolerance; 300 Hz is the preset's transition frequency (above it the preset only makes gentle cuts by design). Headphones: no room, shelves allowed, 16 kHz = preset `fmax`; AutoEq-class fits reach ≈ 1 dB RMS. |
| C2 | **Loose band** — "no worse" | 300 Hz–20 kHz: after RMS ≤ before RMS + 0.1 dB | — | The preset is deliberately cut-only, ≤ 3 dB, Q ≤ 1.5 above the transition: the target is *not* expected to be reached there. 0.1 dB = re-measurement repeatability (observed ≤ 0.01 dB on noiseless scenarios). |
| C3 | **Never worse overall** | 20 Hz–20 kHz: after RMS ≤ before RMS + 0.1 dB | 20 Hz–16 kHz, same | Correction must never degrade the response. |
| C4 | **No boost into the roll-off** | filter gain (preamp excluded) ≤ +0.5 dB at and below the speaker's −3 dB LF corner | n/a (headphone bass extension is intended) | User requirement (5" monitors, "never boost the roll-off"). The corner comes from the sim's anechoic speaker truth, so the fitter's heuristic is under test, not trusted. |
| C5 | **Headroom** | full-scale (0 dBFS) 2 s 10 Hz–20 kHz sweep and full-scale sine at the cascade's max-gain frequency through the correction (`BiquadProcessor`): peak ≤ 0 dBFS | same | "Preamp guarantees no clipping". Full-scale white noise and the L1 worst case are reported, not asserted (no magnitude-based preamp can bound them). |
| C6 | **Prediction = reality** | `FitResult.predicted` vs re-measured corrected response, both at 1/12 oct, over the fit band, nulls excluded: max ≤ 1 dB, RMS ≤ 0.25 dB | same | What the UI shows must be what the user gets; 1 dB is about the smallest broadband difference worth showing on a 1/12-oct plot. |
| C7 | **Codecs** | native round trip equal; Equalizer APO round trip ≤ 0.05 dB | same | Exported profiles must play the same EQ. |
| C8 | **Quality gate** | clipped recording ⇒ refused, no filters; noisy recording ⇒ refused *or*, if accepted, all criteria above | — | A bad measurement must never silently produce a "correction". |

### By-design exclusions (not judged by C1–C3)

- **Nulls**: narrow deep dips, found with the rule `FitConfig.nullProtection` documents (1/48-oct
  response > depth/2 below its ±1/3-oct running median, deepest ≥ 6 dB, narrower than 1/3 oct);
  margin = half width + fitter smoothing + 1/48 + judging half-width. EQ cannot fill nulls.
- **Roll-off region**: below the speaker's **−1 dB** LF point (from truth). C4 forbids boosting
  below −3 dB, and lifting the knee between −3 and −1 dB is not expected, so the target is
  unreachable there.
- **Boost cap**: where target − measurement exceeds the preset's `maxTotalBoostDB` (6 dB room,
  12 dB headphone).
- **Outside the fit band** (e.g. above 16 kHz for headphones).

Excluded spans are listed per case in the report (`exclusions`, `excludedOctaves`).

### Criteria adjusted during development (honest log)

- C2/C3 started as strict "after ≤ before"; `idealFlat`/`driftingClock` (0 filters) differed by
  0.0003 dB of measurement noise ⇒ 0.1 dB repeatability slack. *Criterion was unreasonable.*
- The roll-off exclusion first replicated the fitter's own `RolloffProtection` region; that hid
  defect D1b (the heuristic misfires), so it was replaced by the speaker's true corner — this made
  *more* cases fail, not fewer.
- The roll-off exclusion moved from the −3 dB to the −1 dB point after the 5" monitor + Harman
  case failed by 1.1 dB at 77 Hz, just above the corner, where neither the fitter nor the user wants
  a boost. *Criterion was unreasonable there.*
- Headphone + Harman OE at 20 Hz needed ≈ 17 dB, the preset caps at 12 dB ⇒ boost-cap exclusion.
  *Design limit.*

## Matrix

- All speaker scenarios of `SimScenario.all` (room and anechoic kinds: `idealFlat`,
  `bookshelfSmallRoom`, `boomySubwooferRoom`, `brightSpeaker`, `noisyEnvironment`,
  `clippingInterface`, `colouredMic`, `distortingSpeaker`, `driftingClock`) × {flat, Harman-style
  in-room, B&K 1974} with `.room`.
- Headphone scenarios × {Harman OE 2018, flat} with `.headphone`.
- Spatial average: `bookshelfSmallRoom` at 5 positions × 3 room targets (re-measured at all 5).
- Robustness: noisy (gate or converge), clipping (must be refused), coloured mic with and without
  calibration (judged on the truth), latency (256 / 1234 / 700.5 samples found within 0.6 / 0.6 / 3
  samples), clock drift (`driftingClock` plus `brightSpeaker` behind a 20 ppm and a 100 ppm drifting
  clock with 700.5-sample latency), and a **5" monitor** (`smallMonitorRoom`: 70 Hz 4th-order
  roll-off, port bump, desk in the small room) × 3 targets.

Note on the `colouredMic/flat/uncalibrated` row: its *measured* columns look fine by construction
(the same coloured mic is used before and after); its PASS means the "calibration matters" check on
the ground truth passed (true RMS 1.34 dB uncalibrated vs 0.50 dB calibrated).

## Results of the final run

41 recorded cases: **14 pass**, **3 correctly refused** (clipping), **24 expected failures** (strict, see Defects), 0 unexpected failures; plus the windowing study, codec/cal-file, latency, clipping-refusal, headroom-repro and prediction-order tests. Generated by `MP_CONFORMANCE_REPORT=… swift test --filter ConformanceTests` (2026-11-29T12:44:34Z).

Columns: dB at 1/6 octave vs the level-aligned target, by-design exclusions removed; *Pred.* = `FitResult.predicted` vs re-measurement at 1/12 octave.

| Case | Verdict | Tight band rms before→after (max after) | Loose band rms before→after | Overall rms before→after | Filters | Preamp dB | Pred. rms/max | Result |
|---|---|---|---|---|---|---|---|---|
| bookshelfSmallRoom/flat | pass | 2.90→0.34 (1.03) | 1.38→0.92 | 1.96→0.79 | 10 | -5.80 | 0.11/0.68 | XFAIL |
| bookshelfSmallRoom/room.bk-1974 | pass | 2.84→0.58 (1.75) | 3.06→0.79 | 3.00→0.74 | 10 | -5.99 | 0.09/0.66 | XFAIL |
| bookshelfSmallRoom/room.harman-style | pass | 2.16→1.12 (2.93) | 3.32→0.78 | 3.10→0.86 | 10 | -6.07 | 0.07/0.41 | PASS |
| boomySubwooferRoom/flat | pass | 7.02→0.91 (1.92) | 1.38→0.99 | 4.27→0.96 | 9 | -2.56 | 0.22/1.56 | XFAIL |
| boomySubwooferRoom/room.bk-1974 | pass | 6.91→0.55 (1.28) | 2.91→0.91 | 4.69→0.81 | 10 | -2.81 | 0.17/0.99 | PASS |
| boomySubwooferRoom/room.harman-style | pass | 3.61→1.07 (1.87) | 3.05→0.88 | 3.25→0.95 | 10 | -6.46 | 0.21/1.53 | XFAIL |
| brightSpeaker/flat | pass | 0.53→0.11 (0.38) | 2.60→0.59 | 2.20→0.50 | 5 | -3.12 | 0.01/0.19 | XFAIL |
| brightSpeaker/room.bk-1974 | pass | 0.41→0.11 (0.39) | 4.56→0.58 | 3.83→0.49 | 7 | -3.02 | 0.02/0.30 | XFAIL |
| brightSpeaker/room.harman-style | pass | 3.01→2.38 (5.40) | 4.76→0.45 | 4.34→1.32 | 6 | -3.02 | 0.02/0.34 | XFAIL |
| brightSpeakerDrift100ppm/flat | pass | 0.53→0.11 (0.38) | 2.60→0.59 | 2.20→0.50 | 5 | -3.11 | 0.01/0.19 | XFAIL |
| brightSpeakerDrift20ppm/flat | pass | 0.53→0.11 (0.40) | 2.60→0.59 | 2.20→0.50 | 5 | -3.14 | 0.02/0.19 | XFAIL |
| clippingInterface/flat | fail | — | — | — | — | — | — | PASS (refused) |
| clippingInterface/room.bk-1974 | fail | — | — | — | — | — | — | PASS (refused) |
| clippingInterface/room.harman-style | fail | — | — | — | — | — | — | PASS (refused) |
| closedBackHeadphone/flat | pass | 2.52→0.04 (0.25) | — | 2.52→0.04 | 6 | -5.49 | 0.01/0.07 | PASS |
| closedBackHeadphone/headphone.harman-oe-2018 | pass | 3.09→0.19 (0.58) | — | 3.09→0.19 | 5 | -10.18 | 0.01/0.04 | PASS |
| colouredMic/flat | pass | 0.53→0.11 (0.39) | 2.60→0.59 | 2.20→0.50 | 5 | -3.11 | 0.01/0.19 | XFAIL |
| colouredMic/flat/calibrated | pass | 0.53→0.11 (0.39) | 2.60→0.59 | 2.20→0.50 | 5 | -3.11 | 0.01/0.19 | XFAIL |
| colouredMic/flat/uncalibrated | pass | 1.01→0.43 (2.44) | 3.95→0.58 | 3.36→0.54 | 7 | -2.86 | 0.02/0.25 | PASS |
| colouredMic/room.bk-1974 | pass | 0.41→0.12 (0.42) | 4.56→0.58 | 3.83→0.49 | 7 | -3.05 | 0.02/0.29 | XFAIL |
| colouredMic/room.harman-style | pass | 3.01→2.38 (5.40) | 4.76→0.45 | 4.34→1.32 | 6 | -3.02 | 0.02/0.34 | XFAIL |
| distortingSpeaker/flat | pass | 1.33→0.09 (0.26) | 0.92→0.93 | 1.05→0.79 | 2 | -2.55 | 0.04/0.14 | XFAIL |
| distortingSpeaker/room.bk-1974 | pass | 1.20→0.10 (0.33) | 1.73→0.54 | 1.61→0.46 | 4 | -2.80 | 0.04/0.18 | XFAIL |
| distortingSpeaker/room.harman-style | pass | 2.17→1.63 (4.82) | 1.93→0.47 | 1.99→0.93 | 3 | -1.96 | 0.03/0.18 | XFAIL |
| driftingClock/flat | pass | 0.00→0.00 (0.01) | 0.00→0.00 | 0.00→0.00 | 0 | -0.50 | 0.00/0.00 | PASS |
| driftingClock/room.bk-1974 | pass | 0.15→0.15 (0.16) | 2.01→0.28 | 1.57→0.24 | 2 | -0.50 | 0.01/0.14 | PASS |
| driftingClock/room.harman-style | pass | 3.66→3.19 (5.80) | 2.26→0.43 | 2.75→1.78 | 3 | -2.95 | 0.01/0.17 | XFAIL |
| idealFlat/flat | pass | 0.00→0.00 (0.01) | 0.00→0.00 | 0.00→0.00 | 0 | -0.50 | 0.00/0.00 | PASS |
| idealFlat/room.bk-1974 | pass | 0.15→0.15 (0.16) | 2.01→0.28 | 1.57→0.24 | 2 | -0.50 | 0.01/0.14 | PASS |
| idealFlat/room.harman-style | pass | 3.66→3.19 (5.80) | 2.26→0.43 | 2.75→1.78 | 3 | -2.95 | 0.01/0.17 | XFAIL |
| noisyEnvironment/flat | warn | 3.30→0.50 (1.20) | 1.56→1.03 | 2.18→0.92 | 8 | -6.24 | 0.96/7.79 | XFAIL |
| noisyEnvironment/room.bk-1974 | warn | 3.19→0.50 (1.21) | 3.36→0.94 | 3.32→0.84 | 10 | -6.24 | 0.96/7.78 | XFAIL |
| noisyEnvironment/room.harman-style | warn | 2.53→1.59 (4.77) | 3.66→0.98 | 3.42→1.16 | 9 | -3.22 | 0.47/4.04 | XFAIL |
| openBackHeadphone/flat | pass | 3.28→0.07 (0.18) | — | 3.28→0.07 | 4 | -12.50 | 0.01/0.04 | PASS |
| openBackHeadphone/headphone.harman-oe-2018 | pass | 3.71→0.14 (0.32) | — | 3.71→0.14 | 6 | -12.50 | 0.01/0.04 | PASS |
| smallMonitorRoom/flat | pass | 2.02→0.29 (0.78) | 1.39→0.85 | 1.46→0.81 | 7 | -0.50 | 0.03/0.23 | PASS |
| smallMonitorRoom/room.bk-1974 | pass | 1.88→0.46 (0.90) | 3.71→0.90 | 3.57→0.87 | 8 | -0.75 | 0.02/0.16 | PASS |
| smallMonitorRoom/room.harman-style | pass | 1.81→1.84 (3.00) | 3.92→0.87 | 3.76→1.01 | 6 | -0.50 | 0.01/0.14 | XFAIL |
| spatial5/bookshelfSmallRoom/flat | pass | 2.24→0.99 (2.92) | 1.31→1.31 | 1.55→1.25 | 3 | -5.99 | 0.03/0.25 | XFAIL |
| spatial5/bookshelfSmallRoom/room.bk-1974 | pass | 2.19→0.72 (1.29) | 1.97→1.01 | 2.02→0.96 | 6 | -6.20 | 0.04/0.33 | XFAIL |
| spatial5/bookshelfSmallRoom/room.harman-style | pass | 1.76→0.64 (2.29) | 2.22→0.98 | 2.15→0.93 | 5 | -3.15 | 0.03/0.40 | PASS |

Reasons:

- **bookshelfSmallRoom/flat**: boosts 4.74 dB into the speaker roll-off (below 53 Hz) — expected failure: D1
- **bookshelfSmallRoom/room.bk-1974**: boosts 4.90 dB into the speaker roll-off (below 53 Hz) — expected failure: D1
- **boomySubwooferRoom/flat**: prediction disagrees with re-measurement: RMS 0.22 dB, max 1.56 dB @ 32 Hz — expected failure: D4
- **boomySubwooferRoom/room.harman-style**: prediction disagrees with re-measurement: RMS 0.21 dB, max 1.53 dB @ 32 Hz; boosts 4.87 dB into the speaker roll-off (below 22 Hz) — expected failure: D4, D1
- **brightSpeaker/flat**: boosts 1.61 dB into the speaker roll-off (below 39 Hz) — expected failure: D1
- **brightSpeaker/room.bk-1974**: boosts 1.06 dB into the speaker roll-off (below 39 Hz) — expected failure: D1
- **brightSpeaker/room.harman-style**: tight band 20–300 Hz: max deviation 5.40 dB @ 57 Hz > 3.0 dB; tight band 20–300 Hz: RMS 2.38 dB > 1.5 dB — expected failure: D1b
- **brightSpeakerDrift100ppm/flat**: boosts 1.58 dB into the speaker roll-off (below 39 Hz) — expected failure: D1
- **brightSpeakerDrift20ppm/flat**: boosts 1.61 dB into the speaker roll-off (below 39 Hz) — expected failure: D1
- **colouredMic/flat**: boosts 1.58 dB into the speaker roll-off (below 39 Hz) — expected failure: D1
- **colouredMic/flat/calibrated**: boosts 1.58 dB into the speaker roll-off (below 39 Hz) — expected failure: D1
- **colouredMic/room.bk-1974**: boosts 1.05 dB into the speaker roll-off (below 39 Hz) — expected failure: D1
- **colouredMic/room.harman-style**: tight band 20–300 Hz: max deviation 5.40 dB @ 57 Hz > 3.0 dB; tight band 20–300 Hz: RMS 2.38 dB > 1.5 dB — expected failure: D1b
- **distortingSpeaker/flat**: boosts 0.91 dB into the speaker roll-off (below 53 Hz) — expected failure: D1
- **distortingSpeaker/room.bk-1974**: boosts 0.94 dB into the speaker roll-off (below 53 Hz) — expected failure: D1
- **distortingSpeaker/room.harman-style**: tight band 20–300 Hz: max deviation 4.82 dB @ 66 Hz > 3.0 dB; tight band 20–300 Hz: RMS 1.63 dB > 1.5 dB — expected failure: D1b
- **driftingClock/room.harman-style**: tight band 20–300 Hz: max deviation 5.80 dB @ 51 Hz > 3.0 dB; tight band 20–300 Hz: RMS 3.19 dB > 1.5 dB — expected failure: D1b
- **idealFlat/room.harman-style**: tight band 20–300 Hz: max deviation 5.80 dB @ 51 Hz > 3.0 dB; tight band 20–300 Hz: RMS 3.19 dB > 1.5 dB — expected failure: D1b
- **noisyEnvironment/flat**: prediction disagrees with re-measurement: RMS 0.96 dB, max 7.79 dB @ 20 Hz; boosts 4.99 dB into the speaker roll-off (below 53 Hz) — expected failure: D3, D1
- **noisyEnvironment/room.bk-1974**: corrected re-measurement failed the quality gate: Measurement unreliable: effective SNR below 20 dB in 31.25 Hz (19 dB), 16 kHz (20 dB). Trustworthy range ≈ 446.06 Hz–10.2 kHz. To reach 20 d; prediction disagrees with re-measurement: RMS 0.96 dB, max 7.78 dB @ 20 Hz; boosts 5.09 dB into the speaker roll-off (below 53 Hz) — expected failure: D3, D1
- **noisyEnvironment/room.harman-style**: tight band 20–300 Hz: max deviation 4.77 dB @ 70 Hz > 3.0 dB; tight band 20–300 Hz: RMS 1.59 dB > 1.5 dB; prediction disagrees with re-measurement: RMS 0.47 dB, max 4.04 dB @ 20 Hz — expected failure: D3, D1b
- **smallMonitorRoom/room.harman-style**: tight band 20–300 Hz: RMS 1.84 dB > 1.5 dB — expected failure: D1b
- **spatial5/bookshelfSmallRoom/flat**: boosts 4.02 dB into the speaker roll-off (below 53 Hz) — expected failure: D1
- **spatial5/bookshelfSmallRoom/room.bk-1974**: boosts 3.79 dB into the speaker roll-off (below 53 Hz) — expected failure: D1

**Headroom reproduction (D2)**

    preamp -1.06 dB (max cascade gain 0.56 dB + 0.5 dB margin)
    full-scale sine at max-gain frequency: -0.50 dBFS
    full-scale 10 Hz–20 kHz 2 s sweep: 0.77 dBFS
    full-scale-peak white noise: -1.12 dBFS; L1 worst case: 7.53 dBFS

**Mic calibration (colouredMic, flat target, true response 20 Hz–20 kHz, 1/6 oct)**

    calibrated:   true RMS 0.50 dB, max 1.69 dB
    uncalibrated: true RMS 1.34 dB, max 2.96 dB (measured RMS 0.54 dB — looks fine, is not)

**Prediction smoothing order (boomySubwooferRoom, flat, ≤ 300 Hz, 1/12 oct)**

    FitResult.predicted   vs re-measured: RMS 0.30 dB, max 1.56 dB @ 32 Hz
    smooth(meas + corr.)  vs re-measured: RMS 0.07 dB, max 0.41 dB @ 31 Hz

**Windowing study (flat target, .room preset; dB)**

    scenario window lf rms lf max outcome rms outcome max pred rms/max hf rms
    bookshelfSmallRoom defaultGate      0.09      0.55        0.34        1.04  0.20/0.85    0.01
    bookshelfSmallRoom frequencyDependent      0.13      0.54        0.58        1.30  0.18/0.90    1.05
    bookshelfSmallRoom ungated      0.00      0.01        0.34        1.03  0.16/0.67    0.00
    bookshelfSmallRoom tukeyGate500      0.00      0.03        0.34        1.03  0.16/0.67    0.00
    bookshelfSmallRoom longTukeyGate      0.00      0.01        0.57        1.29  0.13/0.65    0.00
    boomySubwooferRoom defaultGate      0.35      1.95        0.84        2.04  0.53/2.16    0.05
    boomySubwooferRoom frequencyDependent      0.96      5.82        0.67        1.73  0.43/1.45    1.25
    boomySubwooferRoom ungated      0.00      0.02        1.15        2.28  0.23/1.00    0.00
    boomySubwooferRoom tukeyGate500      0.11      0.63        0.91        1.94  0.37/1.64    0.00
    boomySubwooferRoom longTukeyGate      0.00      0.02        0.60        1.28  0.22/0.60    0.00
    smallMonitorRoom defaultGate      0.09      0.57        0.30        0.79  0.13/0.57    0.01
    smallMonitorRoom frequencyDependent      0.11      0.41        0.49        0.98  0.08/0.35    1.04
    smallMonitorRoom ungated      0.01      0.05        0.29        0.78  0.04/0.23    0.00
    smallMonitorRoom tukeyGate500      0.01      0.03        0.29        0.78  0.04/0.23    0.00
    smallMonitorRoom longTukeyGate      0.01      0.03        0.29        0.78  0.04/0.23    0.00
    noisyEnvironment defaultGate      0.40      2.57        0.38        0.95  0.49/2.57    0.04
    noisyEnvironment frequencyDependent      0.49      2.07        0.38        0.95  0.58/2.07    1.01
    noisyEnvironment ungated      0.94      4.21        0.44        1.20  1.15/4.21    0.07
    noisyEnvironment tukeyGate500      0.47      2.07        0.45        1.23  0.58/2.07    0.04
    noisyEnvironment longTukeyGate      0.66      3.16        0.44        1.20  0.80/3.16    0.06
    MEAN defaultGate      0.23      1.41        0.46        1.21  0.33/1.54    0.03
    MEAN frequencyDependent      0.42      2.21        0.53        1.24  0.32/1.19    1.09
    MEAN ungated      0.24      1.07        0.56        1.32  0.40/1.53    0.02
    MEAN tukeyGate500      0.15      0.69        0.50        1.24  0.29/1.15    0.01
    MEAN longTukeyGate      0.17      0.80        0.48        1.14  0.30/1.16    0.02

## Defects and design limits

Every failing case runs under a strict `XCTExpectFailure` keyed in `KnownIssues.swift`; when a fix
lands, the case passes, the strict expectation fails, and the entry must be removed.

### D1 — boosts at/below the speaker's −3 dB corner (pipeline defect; MPFit, `PEQFitter.fit` roll-off protection)

*Repro*: `brightSpeaker` (45 Hz 2nd-order roll-off, −3 dB at 39 Hz) + flat target + `.room`:
`PEQFitter.fit` warns "response falls off below 39 Hz; not boosting there" and then places
`peaking 41.7 Hz +2.83 dB Q 5.4` — 1.6 dB of boost at 39 Hz. `bookshelfSmallRoom` (−3 dB at 53 Hz)
gets `+2.98 dB @ 53.4 Hz Q 4.6` and `+3.0 dB @ 57 Hz Q 6.2` (4.7 dB at the corner, filling a room
dip in the knee); `boomySubwooferRoom` + Harman boosts the sub's roll-off at 22 Hz by 4.9 dB.
*Diagnosis*: (a) the protected region ends where the 1/3-oct deficit vs the *target* drops below
`thresholdDB/2`; a room mode in the knee (43 Hz +8 dB) or the target level ends it early;
(b) only the desired correction `d` is clamped — the skirts of boosts placed just above the region are
not constrained. *Suggested fix*: detect the roll-off from the measurement's own shape (1/3-oct
response vs its 200 Hz–2 kHz mean; protect everything below the frequency where it first falls ≥ 3 dB
and stays down, plus ~1/6 oct), and penalise realised cascade gain > 0 dB inside that region in
`FitEngine` (or reject boosts whose −3 dB skirt reaches it). *Owner*: MPFit.
*Good news*: the 5" monitor case is **not** boosted (max filter gain below the corner −0.001 dB)
with flat and B&K targets — its roll-off is steep and unmasked.

### D1b — roll-off protection misfires on the target's bass shelf (questionable default; MPFit)

*Repro*: `idealFlat` (flat to 20 Hz) + Harman-style target + `.room` → warning "response falls off
below 138 Hz; not boosting there" on a perfectly flat speaker; the shelf is never realised (5.8 dB
short at 51 Hz, inside the 6 dB boost cap). Same on `brightSpeaker` (protected to 110 Hz),
`distortingSpeaker` (90 Hz), `smallMonitorRoom` (127 Hz, corner at 70 Hz).
*Diagnosis*: the trigger is (aligned target − measurement) at the band edge, so a target shelf looks
like a speaker roll-off. *Suggested fix*: same as D1 — key the protection on the measurement alone.
*Owner*: MPFit.

### D2 — preamp does not keep a full-scale sweep below 0 dBFS (defect vs the "no clipping" requirement; MPFit preamp, T12 limiter)

*Repro*: `RobustnessTests.testPreampKeepsFullScaleSweepBelowClipping` — a correction the fitter
produced for `boomySubwooferRoom`/B&K (high-Q +3 dB boosts beside −15/−10 dB cuts). Preamp −1.06 dB
(max cascade gain 0.56 dB + 0.5 dB margin): full-scale sine at the max-gain frequency −0.50 dBFS,
but a full-scale 2 s 10 Hz–20 kHz sweep peaks at **+0.77 dBFS** (ringing). The L1 bound (worst
possible full-scale signal) is +7.5 dBFS. None of the 41 matrix corrections clipped (worst −0.04 dBFS),
so the risk is real but narrow. *Suggested fix*: compute the preamp from max(steady-state peak, peak
of a full-scale log sweep through the cascade) — cheap offline — or raise the margin for high-Q
boosts; independently, T12's limiter guard must stay. *Owner*: MPFit (`PEQFitter.fit` preamp), T12.

### D3 — noise-limited measurements are accepted and fitted full-band (integration defect; MPMeasure verdict → fit band, mpcal/app)

*Repro*: `noisyEnvironment` (pink noise −38 dBFS): verdict `warn` (effective SNR 26 dB at 31 Hz),
fitted over 20 Hz–20 kHz; the prediction then disagrees with the re-measurement by 7.8 dB at 20 Hz
(the noise floor stays put while the correction lowers the signal), and for B&K the verification
sweep itself fails the gate because the −6.2 dB preamp costs 6 dB of SNR. *Suggested fix*: whoever
calls the fitter (mpcal `fit`, app wizard) clamps `FitConfig.fmin/fmax` to T19's new
`QualityReport.usableRange` (or refuses); verification (`verify`, T16) plays the sweep `|preampDB|`
louder (or compensates in analysis) so SNR does not drop. *Owner*: T11/T14 integration, T16; T19
provides the data. Criterion for noisy cases: **refused, or converges under C1–C7** — currently neither.

### D4 — `FitResult.predicted` smooths before adding the correction (pipeline defect, minor; MPFit `PEQFitter.fit`)

*Repro*: `boomySubwooferRoom` + flat: predicted vs re-measured differs by 1.56 dB at the 32 Hz Q12
mode (RMS 0.22 dB). `predicted = smooth(measurement) + correction`; smoothing does not commute with
adding narrow filters. `smooth(measurement + correction)` agrees within 0.41 dB
(`RobustnessTests.testPredictionSmoothingOrder`). *Suggested fix*: build `predicted` (and therefore
`after`) as `smooth(raw + correction)`. *Owner*: MPFit.

### Design limits (documented, not failures)

- `.room` above 300 Hz is cut-only (≤ 3 dB per filter, Q ≤ 1.5): HF targets (B&K slope, Harman tilt,
  bright-speaker shelf) are only approached, e.g. `brightSpeaker`/B&K loose band 4.56 → 0.58 dB RMS.
- Bass-shelf targets are limited by the 6 dB total-boost cap (room) / 12 dB (headphones).
- Nulls are not filled (by design).
- A magnitude-based preamp cannot bound arbitrary-signal peaks (L1 up to +7.5 dBFS in the matrix);
  the engine's limiter is the real guarantee.
- The fitter is non-convex: a tiny input change (e.g. rectangular vs Tukey tail on an IR that has
  decayed) moves single-scenario outcomes by ±0.3 dB RMS.

## Windowing decision

T08 found the default 125/500 ms half-Hann gate smooths high-Q LF modes. `WindowingStudyTests`
measures every room scenario with each option, fits flat with `.room`, and scores against truth
(numbers in the run output above):

| Window (mean over 4 rooms) | LF accuracy 20–300 Hz rms / max | True outcome rms / max | Prediction vs truth rms / max | HF vs steady state rms |
|---|---|---|---|---|
| default gate (500 ms half-Hann) | 0.23 / 1.41 | 0.46 / 1.21 | 0.33 / 1.54 | 0.03 |
| frequency-dependent (15 cycles, 1–500 ms) | 0.42 / **2.21** | 0.53 / 1.24 | 0.32 / 1.19 | 1.09 |
| ungated (1 s rectangular) | 0.24 / 1.07 | 0.56 / 1.32 | 0.40 / 1.53 | 0.02 |
| **500 ms Tukey(0.5) gate** | **0.15 / 0.69** | 0.50 / 1.24 | **0.29 / 1.15** | **0.01** |
| 1 s Tukey(0.25) gate | 0.17 / 0.80 | 0.48 / 1.14 | 0.30 / 1.16 | 0.02 |

- **Frequency-dependent window: not for room fitting.** 15 cycles at 63 Hz is 240 ms, which
  truncates a Q 14 mode's decay — 5.8 dB error in the boomy room. It is the right *display* choice
  above the transition, not the fitting input.
- **Ungated**: exact on clean data, but integrates 1 s of noise — worst LF error in the noisy room
  (0.94 / 4.21 dB).
- **Recommendation: 125 ms half-Hann left / 500 ms Tukey(0.5) right gate** (rectangular for 250 ms,
  cosine taper to 500 ms) — `FixedGate(leftWidth: 0.125, rightWidth: 0.5, leftShape: .halfHann,
  rightShape: .tukey(taper: 0.5))`. Same length as today (same noise exposure, ~0.07 dB more LF error
  than the half-Hann in the noisy room), but the flat top keeps 250 ms ≥ 3.5 τ of the boomiest mode:
  boomy-room LF max error 1.95 → 0.63 dB, prediction error 2.16 → 1.64 dB. True outcomes are within
  the fitter's ±0.3 dB sensitivity of the default. For very reverberant rooms (RT60 ≳ 0.6 s) the
  1 s Tukey(0.25) gate is better still (boomy LF max 0.02 dB) at a noise cost.
  *Owner*: callers (mpcal `measure`/`fit`, app wizard) should pass this `AnalysisConfig.windowing`;
  MPMeasure could make it the default once T19 lands. The conformance matrix uses it.

## Runtime

12 XCTest methods, 41 recorded cases plus the windowing study (20 measurements), ≈ 50 s wall in a
debug build on this machine (≈ 400 s CPU across cores: cases run concurrently). On a 4-core machine
expect ≈ 2 minutes. Per case in debug: fit ≈ 1 s, sweep processing + analysis ≈ 0.6 s.

## Not verified

- Sim at 48 kHz only; no frequency-dependent reverb decay (T08 limits).
- The Equalizer APO text is round-tripped through our own parser, not Equalizer APO itself.
- `BiquadProcessor` in the sim is the engine's DSP, but not the live tap/engine path (T12/T16).
- Single seed per scenario; the fitter's sensitivity means individual numbers can move ±0.3 dB.
- The roll-off criterion uses the sim's truth; on hardware the corner must come from the measurement.
