# Phase correction — design note (T78)

Decision record for opt-in phase correction. `docs/discovery.md` §b rejected full-band FIR / mixed-phase correction
as the default (latency, video sync, sidetone, above-transition caution). That stands: everything here is **off by
default, per profile**, and the default path does not change.

## What the sweep measurements can support

- `RTMeasure` deconvolves each sweep to an impulse response and reports phase per position, referenced to the IR
  peak (`MeasurementResult.response.phaseDeg`, 48 points/octave). `rtcal measure` documents keep it.
- Everything after that drops it: multi-position averages are power averages, the fitter is magnitude-only, the
  wizard's stored positions are documented as magnitude only, and moving-mic (T38), AutoEq and file imports never had
  phase.
- One position cannot tell the loudspeaker from the room. Below the transition frequency the phase at a single point
  is mostly modes and reflections, which change within a few tens of centimetres. Only what is **the same at every
  position** is a property of the speaker and worth correcting for a listening area.
- Low-frequency SNR is the weak spot of real recordings here (usable from ≈ 70 Hz on the user's rig). Phase is only
  meaningful inside `QualityReport.usableRange`.
- Left/right timing against a loopback is already measured (`TimingReferenceResult`, sub-sample by parabolic
  interpolation of the IR peak).

## Options

| | (a) L/R time alignment, sub-sample delay | (b) Low-frequency excess-phase correction | (c) Linear- or mixed-phase FIR |
|---|---|---|---|
| What it fixes | The last ≤ ½ sample of the T43 delay | Phase the speaker adds beyond its minimum-phase response (crossover all-pass, sub/mains crossover), where positions agree | Everything: magnitude and phase from the inverted impulse response |
| Latency | ≈ 0 (a few samples of interpolator) | 1–20 ms, chosen by the fitter, capped | ≥ half the filter: 40–170 ms for useful LF resolution (linear-phase); mixed-phase somewhat less |
| Pre-ringing | None | Only where the correction does not match the speaker; bounded by the latency | Linear-phase EQ of room modes pre-rings at every corrected mode; audible at LF |
| Measurement support | Yes, but the measurement is the limit: mic placement of ±1 cm is ±29 µs, three times the ≤ 10.4 µs rounding error it would remove | Yes for stepped multi-position sweeps; not for one position, moving-mic or imports | Magnitude part: yes. Phase part: same limits as (b), and full-band phase above ~500 Hz is position-specific |
| Cost | Fractional-delay filter in the render path (not bit-exact, HF droop or more taps) | One FIR per channel, a fit step, storage | Replaces the IIR engine; long convolution; breaks the zero-latency default if it leaks |
| Verdict | **Left out** | **Build** | **Left out** |

## Decision: build (b) only

**Low-frequency excess-phase correction**, as a unity-magnitude (all-pass) FIR per channel in front of the existing
biquad cascade.

- *Excess phase* per position = measured phase − minimum phase of the measured magnitude − a pure delay (fitted in a
  reference band above the corrected band). The minimum-phase part is left alone on purpose: where the PEQ corrects
  the magnitude it already corrects that phase, and where it does not (the speaker's own roll-off) linearising it
  costs tens of milliseconds and pre-rings.
- *Supported* means: at least three sweep positions with phase, inside every position's usable range, and the
  positions agree on how the excess phase *changes* with frequency (see "As built"). The correction is the negated
  shared change, weighted to zero where the positions disagree and limited to 20–500 Hz.
- *Magnitude is untouched*, so the PEQ fit, targets, scoring and conformance criteria do not move.
- *Latency* is the same for both channels and for the level-matched dry path, picked by the fitter as the smallest
  value whose realised filter stays within tolerance (magnitude ripple, phase error), capped at 20 ms. The filter is
  symmetric around that delay (2·latency + 1 taps), so pre-ringing can never start earlier than the latency.
- *The fitter refuses with a reason* instead of degrading: no phase data, fewer than three positions, failed
  measurements, positions disagree, nothing worth correcting, needs more than the latency cap, or the left/right
  pair cannot both be supported.
- *Engine*: the stored curve (frequency, phase, latency in ms) is rate-independent; the FIR is designed on the
  control side for the running rate and convolved with `vDSP` from the existing input history ring. Swaps crossfade
  like any program swap. A renderer only has the path when its configuration asks for it; the correction engine's
  renderers do, sidetone and passthrough (their own default-configured renderers) never do.

## Left out, and why

- **(a) Sub-sample delay.** T43's whole-sample delay is within 10.4 µs (3.6 mm) at 48 kHz. Mic placement and head
  position are an order of magnitude worse, so finer delay cannot be verified with these measurements and would only
  cost the bit-exact delay path.
- **(c) Linear-/mixed-phase FIR.** The reasons in `docs/discovery.md` hold: latency against video and monitoring,
  pre-ringing on room modes, and position-specific phase above the transition. FIR WAV export stays for people who
  run their own convolver.
- **Linearising the speaker's roll-off** (its minimum-phase group delay). Needs 30 ms or more and pre-rings in the
  bass.
- **Phase above 500 Hz.** Tweeter crossover all-pass is well under 1 ms of group delay; no agreed audibility, and
  the pure-delay estimate limits accuracy there.
- **Phase for single-position, moving-mic, headphone and imported profiles.** No data that separates speaker from
  room (or no phase at all): refused.
- **Rates above 96 kHz.** The direct convolution would cost too much; the engine leaves the correction out there and
  says so.

## As built (T79), where it differs from the plan above

- **Agreement is judged on phase change, not absolute phase.** The first version compared the positions' absolute
  excess phase and refused every simulated room: reflections leave each position with its own constant offset (a
  whole or half turn from a non-minimum-phase zero further up, an unreliable polarity and arrival estimate from the
  ragged 1–8 kHz reference band). The fitter now compares, per frequency, the phase change across the surrounding
  2/3 octave between positions (phasor resultant, full weight at 0.85 ≈ 30° of spread) and builds the correction
  from the positions' median change per step, summed from the top of the agreed band down. Constant offsets drop
  out; they are not corrected and polarity is not reported.
- **The arrival-time trim is capped at 50 µs.** The phase is already referenced to the impulse-response peak; the
  regression over the reference band suggested 100–600 µs in the simulated room, which is the reflections talking.
- **Threshold for "worth correcting" is 90°** (a quarter turn), not the 20° first tried: the simulated small room
  alone leaves 43° of shared excess phase, while a crossover or filter all-pass is 180° or 360°.
- **The filter's phase lands on a multiple of 180° at DC** (a real filter is ±1 there). What the correction lacks
  at its bottom edge is made up between DC and the lowest corrected frequency, which is what sets the filter length:
  a band cut short by disagreeing positions can need more than the 20 ms cap and is then refused as "needs more
  latency", even though the correction itself is small.
- **Numbers on the simulator** (`T79PhaseCorrectionSimTests`: bookshelf speaker with a 100 Hz second-order all-pass,
  five positions of the small room): band 20–349 Hz, agreement 0.99, 12 ms latency, all-pass ripple 0.27 dB; shared
  excess phase 309° before, 21° after, magnitude within 0.27 dB. The same room without the all-pass is refused
  (43° < 90°); five positions with five different all-passes are refused.

## Honest limits

Audibility of low-frequency group delay of this size is debated; this is an opt-in for people who want it, not a
claimed improvement. Nothing here has been verified with real audio until the backlog row says so.
