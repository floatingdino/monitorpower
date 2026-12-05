# Hearing exposure management — research (2026-12-04)

Background for backlog tasks H1–H14. Research only; nothing here is built. Items marked *unverified* were not
confirmed against a primary source.

## The core problem

MonitorPower knows the digital level of the corrected output (dBFS, LUFS, true peak). The level at the ear also
depends on everything after the DAC: macOS volume (readable on some devices), an interface's analog monitor or
headphone knob (invisible to software — on a Focusrite Scarlett the macOS volume is greyed out and the knob is in
control), monitor controllers, amp gain, speaker sensitivity, listening distance, headphone sensitivity and impedance.

**Verdict.** From software alone, true ear SPL is not knowable when gain after the DAC is analog and unreported. No
API, standard or competitor solves this. What is feasible and honest:

1. **Always correct:** digital exposure (time × A-weighted dBFS / LUFS), session timers, "louder than your usual"
   hints, and a digital loudness ceiling in the app's own DSP.
2. **Calibrated estimate under a stated assumption** ("knob at the marked position", or "knob at max → upper bound"):
   about ±2–3 dB with a mic or SPL meter at a fixed seat, ±3–6 dB for datasheet headphones. 3 dB of error is a 2×
   dose error, so it can only be shown as an estimate with a band.
3. **Measured truth for speakers** only with a permanently placed calibrated USB mic (the Genelec model): optional and
   privacy-heavy. For headphones on an analog-knob interface the best available is an upper bound from the
   spec-sheet maximum output.

The digital ceiling protects against the app's own output and content loudness. It cannot stop the user turning the
knob up, and the UI must say so.

## Standards and dose models

| Criterion | Level | Exchange rate | Notes |
|---|---|---|---|
| WHO–ITU H.870 mode 1 (adults) | 80 dB(A) for 40 h/week = 1.6 Pa²h | 3 dB | rolling 7 days; the right model for consumer playback |
| WHO–ITU H.870 mode 2 (children) | 75 dB(A) for 40 h/week = 0.51 Pa²h | 3 dB | |
| NIOSH REL | 85 dB(A), 8 h | 3 dB | workplace |
| OSHA PEL | 90 dB(A), 8 h (action level 85) | 5 dB | workplace |
| EU 2003/10/EC | 80 / 85 action, 87 limit dB(A), 8 h; peaks 135 / 137 / 140 dB(C) | 3 dB | workplace |

- H.870 dose = ∫ p_A² dt, A-weighted, L/R power-averaged, ~1 s segments, daily buckets over 7 days, captured after
  volume and all processing. If captured upstream of a volume control, the downstream system is accounted for on a
  "best-effort" basis — MonitorPower's position.
- H.870 on uncertainty: "an error of 3 dB constitutes a 100% dose error"; it recommends not signalling "safe" or
  "green".
- H.870 warnings: at a predetermined level (e.g. 80 %) and at 100 %, followed by a cue for action (lower volume,
  remind me later, continue); if ignored, reduce volume below 80 / 75 dB(A).
- H.870 allowance by level (3 dB rule): 80 dB(A) → 40 h, 83 → 20 h, 86 → 10 h, 89 → 5 h, 92 → 2.5 h, 95 → 75 min,
  98 → 37.5 min, 101 → ~19 min.
- EN 50332-3 / IEC 62368-1: weekly CSD, warning at each 100 %; exposure limiter 100 dB(A) integrated over 180 s,
  settling ≤ 10 s (*from summaries, not the standard's text*).
- **Dose is A-weighted. LUFS is K-weighted** (reads bass-heavy content several dB hotter), so LUFS must not be the
  dose quantity; a separate A-weighted Leq is needed.
- **"Fatigue":** temporary threshold shift is real and recovers, but animal work (Kujawa & Liberman) shows permanent
  synapse loss after fully recovering TTS. There is no validated recovery or fatigue model for music listening.
  Honest claims: "estimated exposure compared with WHO–ITU H.870", "louder / longer = more risk", "take breaks". Not:
  "safe", a fatigue score, or anything diagnostic.
- Reference monitoring levels (context, not targets): Katz K-system 83 dB(C) per speaker at −20 dBFS RMS pink noise;
  EBU Tech 3276 82 dB(A) per channel for stereo at −18 dBFS; Dolby near-field 79–82 dB(C).

## Prior art

- **Apple (iPhone/Watch):** 7-day headphone notifications ("over 80 dB for 40 hours within the last 7 days"), Reduce
  Loud Audio; "most accurate with Apple or Beats headphones", otherwise estimated from volume. macOS exposes no
  headphone exposure API; HealthKit exposure samples on Mac are *unverified*.
- **Genelec 9320A + GLM** (closest prior art): SPL display and dose logging with selectable criteria (H.870 modes,
  NIOSH, OSHA, EU). Speakers: dose only from the measurement mic ("without the mic, dose does not accumulate").
  Headphones: from the signal plus a user-entered sensitivity; none set → not counted.
- **Grace m905:** built-in SPL meter. **Trinnov:** SPL during calibration only. **Sonarworks:** no hearing-safety
  feature. **NIOSH SLM app:** ±2 dB on an iPhone's built-in mic.
- No maintained open-source playback dosimeter worth adopting; A-weighting is a few biquads and the H.870 algorithm is
  simple.

## Calibration paths (digital → SPL)

| Path | Accuracy | Limits |
|---|---|---|
| USB measurement mic with fixed gain and a Sens Factor (UMIK-1/2) | ±1–2 dB at the mic position | the clean case |
| Analog mic through an interface preamp (e.g. EMM-6 on a Scarlett) | — | preamp gain unknown: needs a 94/114 dB calibrator or an SPL meter reading |
| SPL meter or phone app, reading typed in | ±1 dB (Type 2 meter), ±2 dB (phone) | works with any interface |
| Headphones from datasheet sensitivity + impedance + source voltage | ±3 dB at best | 0 dBFS voltage documented only for MacBook Pro 2021+ jacks (1.25 Vrms < 150 Ω, 3 Vrms 150 Ω–1 kΩ); interface outputs → upper bound at full knob; AutoEq carries no absolute sensitivity |
| Continuous mic-in-room dosimetry | true SPL incl. other sound | permanent calibrated mic, always-on mic indicator, useless for headphones |

**Staleness.** Software can see: output device, data source, channel pair, and macOS device volume where the device
has one (then the calibration is adjusted by the volume delta). It cannot see the interface knob, monitor controller,
amp gain, listening distance, or which headphones are plugged in. Mitigations: calibrate at knob max (upper bound) or
at a marked position with periodic "confirm knob" prompts; re-verify every N days; a 5 s quick check when the saved
calibration mic is connected; a confidence state per output (calibrated ± x / assumed / upper bound / stale / none).

## Protection options

- Independent of the knob: listening history, session and break timers, "louder than usual" hints, and a digital
  loudness ceiling (slow gain ride on A-weighted Leq over ~180 s, before the safety limiter, also in bypass).
- Valid only while calibration holds: dB SPL readouts, dose %, "cap at X dB(A)", H.870-style warnings.
- UX risks: false reassurance (never green / "safe"; uncalibrated = "no estimate", not 0 %), alarm fatigue, dose is
  personal (shared Macs), no medical claims, the exposure log is a behavioural timeline (local only, aggregates,
  retention, delete), and audio not captured by the tap is missing from the dose.

## Recommended not to do

- Ambient dosimetry with the built-in mic (uncalibrated, not at the ear, privacy).
- HealthKit on macOS (availability unverified).
- Peak dB(C) alarms (the chain is already true-peak limited; uncalibrated peaks mean nothing).
- A "fatigue score" or TTS prediction (no validated model).
- Scraping absolute headphone sensitivity (AutoEq has none; licensing).
- Reading or driving interface knobs, or writing device volume (proprietary; breaks "never changes volumes").

## Open decisions

1. Default standard: H.870 mode 1 (recommended); show workplace criteria too?
2. Keep exposure logs at all? Retention (suggested: 8 weeks of hourly aggregates).
3. Unknown headphones: no estimate (Genelec) or H.870 worst case.
4. Allow automatic digital attenuation, and default-on when a warning is ignored (H.870 says yes)?
5. Break reminders on or off by default.
6. Guest / child mode in scope?
7. Analog-knob outputs: calibrate at knob max (upper bound) or at a marked position with confirm prompts.

## Sources

- WHO/ITU safe listening standard (reproduces H.870 App. I): https://itu.int/en/ITU-D/Digital-Inclusion/Documents/Safe_listening_standard.pdf
- NIOSH: https://www.cdc.gov/niosh/noise/prevent/understand.html · OSHA: https://www.osha.gov/noise/standards
- EU 2003/10/EC art. 3: https://www.legislation.gov.uk/eudr/2003/10/article/3
- Genelec 9320A manual §8.8: https://www.hhb.co.uk/wp-content/uploads/Genelec_9320A_Reference_Controller_Operating_Manual.pdf
- Apple headphone notifications: https://support.apple.com/HT211903 · MacBook Pro jack voltages: https://support.apple.com/108351
- Focusrite, macOS volume with Scarlett: https://support.focusrite.com/hc/en-gb/articles/211632165-Adjusting-the-Output-volume-using-my-keyboard-on-macOS
- REW calibration files (Sens Factor): https://www.roomeqwizard.com/help/help/html/calfiles.html
- NIOSH SLM app: https://www.cdc.gov/niosh/noise/about/app.html
- Hidden hearing loss: https://pmc.ncbi.nlm.nih.gov/articles/PMC5438769
- Monitoring levels: https://www.soundonsound.com/techniques/establishing-project-studio-reference-monitoring-levels

Unverified: exact EN 50332-3 / IEC 62368-1 text, the H.870 2022 edition body, GLM dose without a 9320A, Apple USB-C
dongle voltage, HealthKit on macOS, and whether the engine's signal is before or after the device volume (task H2).
