# End-to-end conformance (T10, updated by T21)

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
   preset (the fitter smooths internally with the preset's 1/12 octave), **band clamped to the
   measurement's trustworthy band** (D3): `config.restricted(to: QualityReport.usableRange)`,
   intersected over all positions (recorded as `usableRange` in the report).
7. **Profile**: `Profile` (filters, preamp, target id + aligned target snapshot, measurement
   snapshot with `predictedCorrected`), round-tripped through `NativeProfileCodec` (must be equal)
   and `EqualizerAPOCodec` export → parse (must match the fitted EQ within 0.05 dB). **The EQ parsed
   back from the Equalizer APO text is what gets applied**, so export precision is exercised end to end.
8. **Re-measure** through `process(through: filters, preampDB:)` (MPCore's realtime
   `BiquadProcessor`, i.e. the engine's code path) at every position, mic-calibrate, average.
   **Preamp-compensated** (D3): the verification sweep is played |preamp| dB louder (capped at
   0 dBFS) and analysed with the sweep actually played, so the speaker sees the same level — and
   the measurement the same SNR — as the uncorrected one; the response level is unchanged
   (deconvolution is amplitude-normalised) and the preamp keeps the post-EQ peak ≤ −margin dBFS.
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
- T21: **no criterion or tolerance changed.** The loop changed as D3 prescribes (fit band clamped
  to `usableRange`, preamp-compensated verification sweep), the D2/D4 evidence tests now assert
  the fixed behaviour, and the windowing study names the old half-Hann gate explicitly because T20
  made the Tukey gate `FixedGate()`'s default.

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
the ground truth passed (true RMS 1.25 dB uncalibrated vs 0.50 dB calibrated).

## Results of the final run

41 recorded cases: **36 pass**, **3 correctly refused** (clipping), **2 expected failures** (strict,
see *Remaining expected failures*), 0 unexpected failures; plus the windowing study, codec/cal-file,
latency, clipping-refusal, headroom-repro and prediction-order tests. Generated by
`MP_CONFORMANCE_REPORT=… swift test --scratch-path .build-T21 --filter ConformanceTests`
(2026-11-29T13:45:10Z, with T20's library changes incl. the new default gate; an isolated build against
the pre-T20 libraries gave the same verdicts).

Before T21 (T10's final run): 14 pass, 3 refused, 24 expected failures (D1 ×16, D1b ×7, D4 ×2,
D3 ×3 — some cases had two).

Columns: dB at 1/6 octave vs the level-aligned target, by-design exclusions removed; *Pred.* = `FitResult.predicted` vs re-measurement at 1/12 octave.

| Case | Verdict | Tight band rms before→after (max after) | Loose band rms before→after | Overall rms before→after | Filters | Preamp dB | Pred. rms/max | Result |
|---|---|---|---|---|---|---|---|---|
| bookshelfSmallRoom/flat | pass | 2.90→0.57 (2.27) | 1.38→0.92 | 1.96→0.83 | 8 | -4.39 | 0.00/0.00 | PASS |
| bookshelfSmallRoom/room.bk-1974 | pass | 2.84→0.61 (2.41) | 3.06→0.80 | 3.00→0.75 | 10 | -4.48 | 0.00/0.00 | PASS |
| bookshelfSmallRoom/room.harman-style | pass | 2.16→1.14 (2.47) | 3.32→0.78 | 3.10→0.87 | 10 | -6.17 | 0.00/0.00 | PASS |
| boomySubwooferRoom/flat | pass | 7.02→0.86 (1.91) | 1.38→0.95 | 4.27→0.92 | 10 | -3.29 | 0.06/0.43 | PASS |
| boomySubwooferRoom/room.bk-1974 | pass | 6.91→1.13 (2.71) | 2.91→0.91 | 4.69→0.99 | 10 | -3.08 | 0.05/0.34 | PASS |
| boomySubwooferRoom/room.harman-style | pass | 3.61→1.45 (3.22) | 3.05→0.90 | 3.25→1.12 | 10 | -6.49 | 0.05/0.34 | XFAIL |
| brightSpeaker/flat | pass | 0.53→0.09 (0.27) | 2.60→0.59 | 2.20→0.50 | 5 | -1.73 | 0.00/0.00 | PASS |
| brightSpeaker/room.bk-1974 | pass | 0.41→0.41 (0.81) | 4.56→3.30 | 3.83→2.78 | 1 | -0.50 | 0.00/0.00 | PASS |
| brightSpeaker/room.harman-style | pass | 3.01→0.46 (0.84) | 4.76→2.40 | 4.34→2.04 | 6 | -5.92 | 0.00/0.00 | PASS |
| brightSpeakerDrift100ppm/flat | pass | 0.53→0.07 (0.24) | 2.60→0.59 | 2.20→0.50 | 5 | -0.99 | 0.00/0.00 | PASS |
| brightSpeakerDrift20ppm/flat | pass | 0.53→0.18 (0.31) | 2.60→0.60 | 2.20→0.51 | 5 | -1.40 | 0.00/0.01 | PASS |
| clippingInterface/flat | fail | — | — | — | — | — | — | PASS (refused) |
| clippingInterface/room.bk-1974 | fail | — | — | — | — | — | — | PASS (refused) |
| clippingInterface/room.harman-style | fail | — | — | — | — | — | — | PASS (refused) |
| closedBackHeadphone/flat | pass | 2.52→0.04 (0.25) | — | 2.52→0.04 | 6 | -5.49 | 0.00/0.00 | PASS |
| closedBackHeadphone/headphone.harman-oe-2018 | pass | 3.09→0.19 (0.58) | — | 3.09→0.19 | 5 | -10.18 | 0.00/0.00 | PASS |
| colouredMic/flat | pass | 0.53→0.12 (0.30) | 2.60→0.59 | 2.20→0.50 | 6 | -1.77 | 0.00/0.00 | PASS |
| colouredMic/flat/calibrated | pass | 0.53→0.12 (0.30) | 2.60→0.59 | 2.20→0.50 | 6 | -1.77 | 0.00/0.00 | PASS |
| colouredMic/flat/uncalibrated | pass | 1.01→1.01 (3.33) | 3.95→2.65 | 3.36→2.29 | 1 | -0.50 | 0.00/0.00 | PASS |
| colouredMic/room.bk-1974 | pass | 0.41→0.41 (0.81) | 4.56→3.30 | 3.83→2.78 | 1 | -0.50 | 0.00/0.00 | PASS |
| colouredMic/room.harman-style | pass | 3.01→0.43 (0.81) | 4.76→2.39 | 4.34→2.04 | 6 | -5.91 | 0.00/0.00 | PASS |
| distortingSpeaker/flat | pass | 1.33→0.19 (0.84) | 0.92→0.92 | 1.05→0.79 | 1 | -0.50 | 0.01/0.04 | PASS |
| distortingSpeaker/room.bk-1974 | pass | 1.20→0.06 (0.18) | 1.73→0.53 | 1.61→0.46 | 4 | -1.39 | 0.02/0.13 | PASS |
| distortingSpeaker/room.harman-style | pass | 2.17→0.47 (2.18) | 1.93→0.47 | 1.99→0.47 | 5 | -4.92 | 0.03/0.20 | PASS |
| driftingClock/flat | pass | 0.00→0.00 (0.01) | 0.00→0.00 | 0.00→0.00 | 0 | -0.50 | 0.00/0.00 | PASS |
| driftingClock/room.bk-1974 | pass | 0.15→0.15 (0.16) | 2.01→0.28 | 1.57→0.24 | 2 | -0.50 | 0.00/0.00 | PASS |
| driftingClock/room.harman-style | pass | 3.66→0.32 (0.44) | 2.26→0.30 | 2.75→0.30 | 8 | -7.42 | 0.01/0.04 | PASS |
| idealFlat/flat | pass | 0.00→0.00 (0.01) | 0.00→0.00 | 0.00→0.00 | 0 | -0.50 | 0.00/0.00 | PASS |
| idealFlat/room.bk-1974 | pass | 0.15→0.15 (0.16) | 2.01→0.28 | 1.57→0.24 | 2 | -0.50 | 0.00/0.00 | PASS |
| idealFlat/room.harman-style | pass | 3.66→0.31 (0.49) | 2.26→0.19 | 2.75→0.23 | 7 | -7.50 | 0.01/0.04 | PASS |
| noisyEnvironment/flat | warn | 3.30→0.40 (1.67) | 1.57→1.02 | 2.19→0.90 | 7 | -1.90 | 0.03/0.11 | PASS |
| noisyEnvironment/room.bk-1974 | warn | 3.19→0.42 (1.80) | 3.38→1.01 | 3.33→0.89 | 8 | -1.88 | 0.03/0.10 | PASS |
| noisyEnvironment/room.harman-style | warn | 2.53→1.62 (4.76) | 3.67→0.98 | 3.43→1.17 | 9 | -3.11 | 0.03/0.10 | XFAIL |
| openBackHeadphone/flat | pass | 3.28→0.07 (0.19) | — | 3.28→0.07 | 4 | -12.52 | 0.00/0.00 | PASS |
| openBackHeadphone/headphone.harman-oe-2018 | pass | 3.71→0.27 (0.96) | — | 3.71→0.27 | 6 | -12.50 | 0.00/0.01 | PASS |
| smallMonitorRoom/flat | pass | 2.02→0.29 (0.78) | 1.39→0.85 | 1.46→0.81 | 7 | -0.92 | 0.00/0.00 | PASS |
| smallMonitorRoom/room.bk-1974 | pass | 1.88→0.46 (1.02) | 3.71→0.92 | 3.57→0.88 | 7 | -0.72 | 0.00/0.00 | PASS |
| smallMonitorRoom/room.harman-style | pass | 1.81→0.79 (1.74) | 3.92→0.94 | 3.76→0.92 | 7 | -3.40 | 0.00/0.00 | PASS |
| spatial5/bookshelfSmallRoom/flat | pass | 2.24→0.98 (2.81) | 1.31→1.31 | 1.55→1.25 | 3 | -3.10 | 0.00/0.00 | PASS |
| spatial5/bookshelfSmallRoom/room.bk-1974 | pass | 2.19→0.81 (1.82) | 1.97→1.01 | 2.02→0.97 | 6 | -3.13 | 0.00/0.00 | PASS |
| spatial5/bookshelfSmallRoom/room.harman-style | pass | 1.76→0.35 (0.73) | 2.22→0.94 | 2.15→0.87 | 10 | -6.65 | 0.00/0.01 | PASS |

Reasons:

- **boomySubwooferRoom/room.harman-style**: tight band 20–300 Hz: max deviation 3.22 dB @ 48 Hz > 3.0 dB — expected failure: D5
- **noisyEnvironment/room.harman-style**: tight band 20–300 Hz: max deviation 4.76 dB @ 70 Hz > 3.0 dB; tight band 20–300 Hz: RMS 1.62 dB > 1.5 dB — expected failure: D6

**Headroom reproduction (D2)**

    max cascade gain 0.56 dB, full-scale sweep peak through the filters 1.83 dBFS
    old steady-state preamp -1.06 dB; new preamp -2.33 dB = −(max of the two + 0.5 dB margin)
    full-scale sine at max-gain frequency: -1.77 dBFS
    full-scale 10 Hz–20 kHz 2 s sweep: -0.50 dBFS
    full-scale-peak white noise: -2.39 dBFS; L1 worst case: 6.26 dBFS (not bounded; engine limiter)

**Mic calibration (colouredMic, flat target, true response 20 Hz–20 kHz, 1/6 oct)**

    calibrated:   true RMS 0.50 dB, max 1.69 dB
    uncalibrated: true RMS 1.25 dB, max 3.90 dB (measured RMS 2.29 dB — looks fine, is not)

**Prediction smoothing order (boomySubwooferRoom, flat, ≤ 300 Hz, 1/12 oct)**

    FitResult.predicted      vs re-measured: RMS 0.07 dB, max 0.42 dB @ 31 Hz
    smooth(meas + corr.)     vs re-measured: RMS 0.07 dB, max 0.42 dB @ 31 Hz
    old smooth(meas) + corr. vs re-measured: RMS 0.30 dB, max 1.64 dB @ 32 Hz

Worst cases over the matrix: full-scale sweep through the correction ≤ −0.49 dBFS, full-scale
sine ≤ −0.49 dBFS (C5); realised filter gain at/below the true −3 dB corner ≤ +0.02 dB in every
passing room case (C4; boomySubwooferRoom/Harman ≈ 0 dB thanks to the edge guard); prediction
error ≤ 0.43 dB max (C6, was 7.8 dB).

**Windowing study (flat target, .room preset; dB)**

scenario window lf rms lf max outcome rms outcome max pred rms/max hf rms
    bookshelfSmallRoom halfHannGate      0.09      0.55        0.57        2.26  0.10/0.55    0.01
    bookshelfSmallRoom frequencyDependent      0.13      0.54        0.59        1.76  0.08/0.26    1.05
    bookshelfSmallRoom ungated      0.00      0.01        0.57        2.27  0.00/0.01    0.00
    bookshelfSmallRoom tukeyGate500      0.00      0.03        0.57        2.27  0.01/0.03    0.00
    bookshelfSmallRoom longTukeyGate      0.00      0.01        0.57        2.27  0.00/0.01    0.00
    boomySubwooferRoom halfHannGate      0.35      1.95        0.59        1.53  0.41/1.89    0.05
    boomySubwooferRoom frequencyDependent      0.96      5.82        0.67        1.73  0.24/0.89    1.25
    boomySubwooferRoom ungated      0.00      0.02        1.15        2.28  0.00/0.01    0.00
    boomySubwooferRoom tukeyGate500      0.11      0.63        0.86        1.92  0.11/0.47    0.00
    boomySubwooferRoom longTukeyGate      0.00      0.02        0.60        1.28  0.00/0.01    0.00
    smallMonitorRoom halfHannGate      0.09      0.57        0.29        0.79  0.12/0.57    0.01
    smallMonitorRoom frequencyDependent      0.11      0.41        0.49        0.98  0.06/0.28    1.04
    smallMonitorRoom ungated      0.01      0.05        0.29        0.78  0.01/0.05    0.00
    smallMonitorRoom tukeyGate500      0.01      0.03        0.29        0.78  0.01/0.03    0.00
    smallMonitorRoom longTukeyGate      0.01      0.03        0.29        0.78  0.01/0.03    0.00
    noisyEnvironment halfHannGate      0.40      2.57        0.67        1.87  0.48/2.57    0.04
    noisyEnvironment frequencyDependent      0.49      2.07        0.58        1.65  0.57/2.07    1.01
    noisyEnvironment ungated      0.94      4.21        0.36        1.60  1.14/4.21    0.07
    noisyEnvironment tukeyGate500      0.47      2.07        0.37        1.61  0.57/2.07    0.04
    noisyEnvironment longTukeyGate      0.66      3.16        0.37        1.59  0.79/3.16    0.06
    MEAN halfHannGate      0.23      1.41        0.53        1.61  0.28/1.40    0.03
    MEAN frequencyDependent      0.42      2.21        0.58        1.53  0.24/0.88    1.09
    MEAN ungated      0.24      1.07        0.59        1.73  0.29/1.07    0.02
    MEAN tukeyGate500      0.15      0.69        0.52        1.65  0.17/0.65    0.01
    MEAN longTukeyGate      0.17      0.80        0.45        1.48  0.20/0.80    0.02

## Defects: what T21 changed

Every failing case runs under a strict `XCTExpectFailure` keyed in `KnownIssues.swift`; when a fix
lands, the case passes, the strict expectation fails, and the entry must be removed. T21 removed
all 24 T10 entries; two cases remain under new diagnoses (below).

### D1 — boosts at/below the speaker's −3 dB corner — **fixed** (MPFit)

T10: the protected region ended where the 1/3-oct deficit vs the *target* dropped below
threshold/2 (a room mode in the knee or the target level ended it early), and only the desired
correction was clamped, not the skirts of boosts placed just above. Now (`RolloffProtection`):
- **Detection from the measurement alone**: 1/6-oct response → ±1/3-oct running median ("trend",
  exact on a monotonic roll-off, ignores modes/dips narrower than ~1/3 oct); passband reference =
  mean trend 200 Hz–2 kHz; an edge > 3 dB below it is a roll-off whose corner is the first
  frequency (moving inward) from which the trend stays within 3 dB for 1/3 octave — so a mode in
  the knee does not end it (bookshelfSmallRoom: corner 63 Hz measured, true 53 Hz).
- **Realised cascade gain is constrained**: per-point ceilings (0 dB up to corner + 1/12 oct, then
  an 18 dB/oct ramp) enter the optimiser as a stiff one-sided penalty on the fit grid *and* on
  constraint-only points one octave outside the band (skirts count), and are trimmed exactly
  afterwards (`enforceCeiling`, 0.2 dB tolerance). Inside the hard part the requirement is
  one-sided (low error weight where the target wants boost), so the optimiser may cut there; boost +
  cut pairs are proposed for regions bordering the protected zone (a shelf right above the knee).
- **Edge guard** (`.room`: `unverifiedEdgeOctaves = 1/6`): when the measurement does not reach
  below the band edge, nothing shows whether the speaker rolls off just below, so the bottom
  1/6 octave is protected the same way (boomySubwooferRoom's sub: in-room +2…+3 dB at 20–25 Hz
  while −3 dB anechoically at 22 Hz).
- Regression tests: `T21RegressionTests.testNoRealisedBoostAtOrBelowCornerDespiteModeInKnee`,
  `testBoostSkirtsAreConstrained`, `testEdgeGuardWhenNothingIsMeasuredBelowTheBand`.

Limit (documented): a mode that lifts the knee above −3 dB over more than about half of the
±1/3-oct window *is* treated as response — the in-room response there genuinely is within 3 dB.

### D1b — protection triggered by the target's bass shelf — **fixed** (MPFit)

Detection never looks at the target. idealFlat/driftingClock + Harman-style: no warning, shelf
realised within the 6 dB cap (tight RMS 3.19 → 0.31 dB). Speakers with a real roll-off now get the
shelf above their knee (brightSpeaker/Harman tight RMS 2.38 → 0.46 dB, smallMonitorRoom/Harman
1.84 → 0.79 dB). Below the transition, two +3 dB filters may still stack to +6 dB (the total-boost
limit governs there). Test: `testFlatSpeakerGetsHarmanStyleShelf`.

### D2 — full-scale sweep exceeded 0 dBFS despite the preamp — **fixed** (MPFit)

`PEQFitter.preamp(for:sampleRate:marginDB:)` (used by `fit`) = −(max(steady-state peak, sweep peak)
+ margin): the steady-state peak is the cascade's maximum gain up to Nyquist (bounds every settled
sine), the sweep peak is the sample peak of full-scale synchronised log sweeps 10 Hz–20 kHz of 1,
2 and 4 s (`PEQFitter.sweepPeak`, `MPMeasure.LogSweep` waveform, 0.3 s tail for ringing). Both
figures are exposed (`FitResult.maxCascadeGainDB`, `sweepPeakDB`, `steadyStatePreampDB`). Repro:
preamp −1.06 → −2.33 dB, sweep +0.77 → −0.50 dBFS. **Limit**: no magnitude- or sweep-based preamp
bounds arbitrary signals (L1 worst case still +6.3 dBFS), so the engine's limiter stays. Cost: a
few dB of extra preamp on ringing filter sets (matrix preamps −0.5…−7.5 dB). Tests:
`RobustnessTests.testPreampKeepsFullScaleSweepBelowClipping`, `T21RegressionTests.testPreampCoversFullScaleSweep`.

### D3 — noise-limited measurements fitted full-band — **fixed in the harness**; integration owed

MPFit adds `FitConfig.restricted(to:)`; the harness clamps the fit band to
`QualityReport.usableRange` and compensates the preamp in the verification sweep (see *The loop*).
noisyEnvironment/flat and /B&K now pass (prediction max 7.8 → 0.11 dB; the verification sweep
passes the gate). **mpcal and the app must do the same** (owners T11/T14/T16):
1. after analysis, `config = config.restricted(to: report.usableRange)` when `usableRange` is
   non-nil (intersect over positions when averaging); refuse when it is nil/empty or narrower than
   the user's band by more than they accept;
2. verification (`mpcal verify`, the wizard's check step, T16): play the sweep `−preampDB` dB louder
   (`min(0, amplitudeDBFS − preampDB)`) through the live EQ and analyse it with that same sweep
   object, *or* measure with the preamp bypassed and add `preampDB` back in analysis. Never judge a
   verification by its absolute SNR without that compensation.

### D4 — prediction smoothed before adding the correction — **fixed** (MPFit)

`FitResult.predicted` (and `after`) = smooth(raw measurement + filters) on the measurement grid,
then resampled. boomySubwooferRoom/flat: max 1.56 → 0.42 dB vs re-measurement. Tests:
`RobustnessTests.testPredictionSmoothingOrder`, `T21RegressionTests.testPredictionIsSmoothedAfterAddingTheCorrection`.

### Duplicate filters at the transition limits — **fixed** (MPFit)

The user's recording produced three near-identical −3 dB Q 0.5 cuts at 14.1–14.3 kHz: stacking to
get past the transition's per-filter cap. Near-duplicates (same kind, centres within max(1/6 oct,
¼ bandwidth), Q within ×1.5) are merged when both sit above the transition (merged gain held to the
cap) or when their summed gain fits one filter; such candidates are never added (the greedy looks
further down the error list instead), and a joint refinement that slides a new filter onto an
existing one is undone. Below the transition a stack past the per-filter limit stays allowed.
Tests: `testNoStackedNearDuplicatesAboveTransition` (a fixture that gave 14 028/14 223 Hz before),
`testMergeCombinesPinnedStack`. **Consequence**: above 300 Hz the room preset now really is
"≤ 3 dB per region"; HF targets are approached less closely where the old fitter stacked cuts
(brightSpeaker/B&K loose band 4.56 → 3.30 dB, was 0.58 with six stacked cuts; still "no worse",
C2). If deeper HF correction is wanted, raise `TransitionLimits.maxCutDB` instead.

### Remaining expected failures

- **D5 — boomySubwooferRoom/Harman-style** (fitter limit): the edge guard now keeps C4
  (≈ 0 dB at ≤ 22 Hz, was +4.9 dB), but the 10-filter solution leaves the 48 Hz mode 3.2 dB above
  target (limit 3.0; tight RMS 1.45 dB, 1.56 dB with the pre-T20 libraries) — a near miss of the non-convex greedy fit
  under the 6 dB boost cap, not a protection failure. Without the guard the case passes C1 but
  boosts the sub's roll-off by 4.7 dB, which no measurement-only detector can see (room gain
  fills it).
- **D6 — noisyEnvironment/Harman-style** (design limit): the measured corner is 63 Hz (true
  53 Hz; room dips keep the in-room trend ≥ 3 dB down), so the hard margin (to 67 Hz) and the
  18 dB/oct ramp allow ≈ +1.2 dB at 70 Hz where the target asks ≈ +4.8 dB and judging already
  applies (true −1 dB point 64 Hz): 4.8 dB @ 70 Hz > 3 dB. The noiseless bookshelfSmallRoom/Harman
  passes; the fit band is clamped (33 Hz–20 kHz) and the prediction agrees.

### 5" monitor (`smallMonitorRoom`)

Passes with all three room targets (flat, Harman-style, B&K), no realised boost at or below the
70 Hz corner (C4 ≤ 0.00 dB), measured corner 71 Hz. Harman-style was a D1b failure before.

### Design limits (documented, not failures)

- `.room` above 300 Hz is cut-only (≤ 3 dB per region, Q ≤ 1.5, no stacking): HF targets are only
  approached.
- Bass-shelf targets are limited by the 6 dB total-boost cap (room) / 12 dB (headphones), and right
  above a roll-off by the hard margin + ramp.
- Nulls are not filled (by design).
- A magnitude/sweep-based preamp cannot bound arbitrary-signal peaks (L1 up to +6.3 dBFS in the
  repro); the engine's limiter is the real guarantee.
- The fitter is non-convex: a tiny input change moves single-scenario outcomes by ±0.3 dB RMS
  (D5 is such a near miss).

## Windowing decision

T08 found the then-default 125/500 ms half-Hann gate smooths high-Q LF modes. `WindowingStudyTests`
measures every room scenario with each option, fits flat with `.room`, and scores against truth
(numbers in the run output above; regenerated by T21 with the new fitter — the LF-accuracy column
is measurement-only and unchanged, the outcome/prediction columns moved with the fitter):

| Window (mean over 4 rooms) | LF accuracy 20–300 Hz rms / max | True outcome rms / max | Prediction vs truth rms / max | HF vs steady state rms |
|---|---|---|---|---|
| half-Hann gate (500 ms, pre-T20 default) | 0.23 / 1.41 | 0.53 / 1.61 | 0.28 / 1.40 | 0.03 |
| frequency-dependent (15 cycles, 1–500 ms) | 0.42 / **2.21** | 0.58 / 1.53 | 0.24 / 0.88 | 1.09 |
| ungated (1 s rectangular) | 0.24 / 1.07 | 0.59 / 1.73 | 0.29 / 1.07 | 0.02 |
| **500 ms Tukey(0.5) gate** (= `FixedGate()` since T20) | **0.15 / 0.69** | 0.52 / 1.65 | **0.17 / 0.65** | **0.01** |
| 1 s Tukey(0.25) gate | 0.17 / 0.80 | 0.45 / 1.48 | 0.20 / 0.80 | 0.02 |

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
  **Done in T20**: this is now MPMeasure's `FixedGate()` default, so `AnalysisConfig()` uses it. The
  study spells the old gate out (`Harness.Window.halfHannGate`) so the comparison survives the
  default change; T20's change did not alter any matrix verdict (same report with pre- and post-T20
  libraries). The conformance matrix uses it.

## Runtime

12 XCTest methods, 41 recorded cases plus the windowing study (20 measurements), ≈ 60 s wall in a
debug build on this machine (≈ 450 s CPU across cores: cases run concurrently). On a 4-core machine
expect ≈ 2 minutes. Per case in debug: fit ≈ 1 s (the sweep-peak preamp adds ≈ 30 ms), sweep
processing + analysis ≈ 0.6 s.

## Not verified

- Sim at 48 kHz only; no frequency-dependent reverb decay (T08 limits).
- The Equalizer APO text is round-tripped through our own parser, not Equalizer APO itself.
- `BiquadProcessor` in the sim is the engine's DSP, but not the live tap/engine path (T12/T16).
- Single seed per scenario; the fitter's sensitivity means individual numbers can move ±0.3 dB.
- The roll-off criterion uses the sim's truth; on hardware the corner comes from the measurement
  (`RolloffProtection`), validated here only on simulated rooms. Not yet run on the user's real
  recordings (`measurements/*.wav`), incl. the 14 kHz duplicate-filter case (reproduced
  synthetically instead).
- The D3 integration is now in place outside the harness: `mpcal fit` and the wizard clamp the fit band to the
  usable range, `mpcal verify` (since T23) and the wizard's verify step clamp the checked band too and report the
  rest as "not assessed", and both compensate the preamp (`--compensate-preamp`; the wizard renormalises the
  corrected sweep). Only the harness exercises them on simulated rooms; none has run through the live tap (T16).
- Separate left/right fits (`MPFit.StereoFit`, T23) are tested with synthetic responses only; the matrix measures one
  channel per case.
