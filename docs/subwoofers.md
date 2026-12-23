# Subwoofers and multi-speaker setups

Wave 8 in [`BACKLOG.md`](../BACKLOG.md). This page is the design; the backlog rows say what is built.

## What a "speaker system" is

A profile already describes one stereo pair of one output device, and T25 lets other pairs of the same device play
the corrected Mac audio with their own profiles (desk monitors on outputs 1–2, a second pair on 3–4). Wave 8 adds
**subwoofers** to a profile: the profile's main pair plus up to four subs on other output channels of the same
device, split by a crossover.

```
L ─┬─ [high-pass, if "high-pass mains"] ─ main EQ ────────────────────────────────► main left
R ─┼─ [high-pass, if "high-pass mains"] ─ main EQ ────────────────────────────────► main right
   └─ (L + R) / 2 ─ low-pass ─ sub EQ ─ sub level, delay, polarity ───────────────► sub output channel(s)
```

- Stored in the profile as `bassManagement` (`Sources/RTProfile/BassManagement.swift`): crossover frequency and
  slope, whether the mains are high-passed, and per sub its device output channel, its own EQ, level (−20…+10 dB),
  delay (0–10 ms) and polarity. Absent (nil) on every existing profile; not part of any fit, so retargeting keeps it.
- The sub signal is the mono average of left and right, so a centred bass note plays at the same level from the sub
  as from the mains. LFE channels of multichannel content are not used (see "Not built").
- **Crossover** (`Sources/RTCore/Crossover.swift`): Linkwitz–Riley 12, 24 (default) and 48 dB/oct, and Butterworth
  12 dB/oct, 30–250 Hz (default 80 Hz). LR4 and LR8 sum flat with the sub in the same polarity; LR2 and BW2 need the
  sub inverted (their outputs are 180° apart), which the alignment step finds on its own.

## Bypass keeps the speaker system

The crossover, the sub's level, delay and polarity are the speaker system's setup, not room correction. Bypass
(level-matched or bit-transparent) removes the main and sub EQs only:

- the sub never receives full-range audio, and high-passed mains never lose their bass because a sub went quiet;
- the A/B still compares "corrected" against "uncorrected" with the same speakers and the same crossover.

For a profile without subwoofers nothing changes: bit-transparent bypass stays bit-transparent.

## Engine

The subs are extra output channels of the **primary renderer** (not T25 pair lanes), so that:

- mains and subs swap programs together: a crossover or delay change crossfades both sides at once and never plays
  a half-changed crossover;
- the safety limiter is linked across mains and subs (a sub peak lowers the mains with it, keeping the balance);
- one program holds the crossover, so the summed response the app predicts is exactly what is rendered.

`EQRenderer` gets two per-channel program fields: a **source** (an input channel, or the mean of inputs 0 and 1) and a
**system stage** (crossover sections plus the sub's level and polarity) that runs on the dry path before the EQ, so
bypass hears it too. The engine adds the usable subs' device channels to the primary output list; a sub whose channel
is not on the device, overlaps the main pair or an enabled T25 pair, or repeats another sub is left out with a status
problem. If no sub is usable, bass management is dropped altogether (mains are not high-passed with nothing to carry
the bass). Changing which channels the subs use restarts the stream (like adding a T25 lane); every other change is a
crossfaded program swap.

With a device-stream tap (T49) the sub's own tapped channel is replaced by the sub feed. Inserts (AU effects), the
loudness meter (BS.1770 leaves out LFE) and the output spectrum see the main pair only; the output meter shows every
rendered channel.

## Measuring and aligning a sub

Mains and sub are measured separately at the listening position, each full range (no crossover), with the loopback
timing reference, so both responses share one time base and keep their phase (T20 `phaseReference: .timingReference`).
`rtcal measure --out-channel <sub channel>` already does this.

`SubwooferAlignment` (`Sources/RTFit`) then picks the sub's level, delay and polarity:

1. **Level**: the sub's mean level in the octave below the crossover is matched to the mains' mean level in the
   octave above it.
2. **Delay and polarity**: every delay from −10 to +10 ms (0.02 ms steps) and both polarities are tried; each candidate
   is scored by how much the summed response (mains × high-pass + sub × low-pass × gain × polarity × delay) loses
   against a perfect coherent sum over the crossover region (one octave each side of the crossover). The smallest loss wins (exact ties: the smallest |delay|). The loss is very flat near the optimum (0.004 dB at 0.14 ms off), so any tolerance band would bias the delay towards zero.
3. A positive delay goes to the sub; a negative one means the sub is late: the mains are delayed instead (both
   channels' T43 delay grows by the same amount, so their own left/right alignment is kept).

The result also reports the predicted summed response and the loss, so a bad crossover frequency (a room null at the
crossover) is visible before applying it. Without a timing reference on both measurements, the delay is unknown and
the step refuses (level only).

The sub's own EQ is fitted like any channel (T10 fitter) to the target below the crossover, from the sub measurement
with the low-pass applied.

## Wizard step (SB10)

Choosing a **Subwoofer output** in the wizard's Setup adds a Subwoofer step between Fit and Save
(`MeasurementWizardModel+Subwoofer.swift`). The crossover (frequency, slope, high-passed mains) is set in Setup and can
be changed on the step; the result follows without a new sweep.

1. The main speakers are measured and fitted as usual. In "all ticked channels together" mode the **Loopback output**
   chosen in the Subwoofer section plays along with them, so mains and sub share one timing reference (left/right mode
   already drives it).
2. **Measure subwoofer** plays one sweep on the sub's output (plus the loopback output), full range, at the checked
   level, through the same guarded request as every sweep. The mic is at the reference spot: the centre (1) when it
   was measured, else the first measured spot. A clipped sweep or one that isn't found is refused with the reason.
3. **Sub EQ** (optional, on by default): `PEQFitter` on the sub's measurement from 20 Hz (or the bottom of its usable
   range) to an octave above the crossover, to the wizard's target; at most 5 filters and +3 dB of boost.
4. **Level, delay, polarity**: `SubwooferAlignment.solve` on what will play, not on the raw sweeps: each main speaker's
   reference-spot measurement through its fitted EQ (preamp, level-match trim and arrival-alignment delay included),
   summed as complex values on the loopback time base, and the sub through its own EQ. Both are taken relative to the
   target, so the sub's level continues the target across the crossover rather than assuming it is flat there.
5. Without a timing reference (no loopback input or output, or a moving-mic measurement of the mains) only the level
   is set (`SubwooferAlignment.matchedLevel`, the speakers' magnitudes added), delay 0 and polarity normal, and the
   step says so.
6. **Save** stores `bassManagement` (one sub) and, for a late sub, the mains' delay
   (`Profile.setMainsDelay(forSubwoofer:)`, also used by `rtcal sub align --apply`). **Save without the subwoofer** is
   offered until the sub is measured. Measuring the mains again discards the sub's measurement.

The plot shows the corrected mains through the high-pass, the sub through the low-pass at its level, the target and
their predicted sum.

Not part of the step: a level check on the sub (the checked level is the mains'), verification through the crossover
(the Verify step sweeps the mains alone, full range), more than one sub, and refitting the sub's EQ when the profile is
retargeted. The mains' own fit is unchanged by the sub: it still corrects below the crossover, where a high-pass then
removes most of what it did.

## Wizard step for a sub on the main outputs (SB11)

For a subwoofer that is fed the same signal as the main speakers (a splitter, the sub's line-through, or speakers
daisy-chained from the sub) and does the split with its own low-pass. Roomtone has no crossover to apply here, so nothing
of this is saved as bass management: the step advises where to set the sub's own controls, so that the mains and sub
together sit as close to the target as the hardware can get them and the fitted correction has the least left to do.

Choose **Subwoofer: On the main speakers' outputs** in Setup, and the slope of the sub's low-pass (12 or 24 dB/oct). A
**Sub setup** step then sits between Level and Measure, with three sweeps on the main outputs at the checked level, mic
at the listening position:

1. **Main speakers alone** (sub switched off).
2. **Subwoofer alone** (mains switched off), with its low-pass fully open or bypassed, phase switch at 0° and volume
   as it normally is.
3. **Both together**, after setting the sub as advised.

After the first two, `SubwooferHardwareAdvisor.advise` searches the low-pass frequency (40–200 Hz in 5 Hz steps), the
volume change (−20…+10 dB in 0.5 dB steps) and the phase switch for the smallest RMS deviation of the predicted sum
from the target. The sum is judged from where the sub's response starts (within 6 dB of its 40–80 Hz level) up to
300 Hz, with the target placed at the mains' level over 300 Hz – 2 kHz, which the sub can't change. The low-pass is modelled
as a Butterworth 12 dB/oct or Linkwitz–Riley 24 dB/oct filter applied to the measured open response. The step shows the
three settings, the predicted deviation against the deviation as measured (low-pass open, volume unchanged), and a plot.

The third sweep is read back by `identify`: the same search, fitted to the measured sum (magnitude only, since the mic
has not moved), gives where the knobs actually are. Dial markings on subwoofers are rough, so the step says which way to
turn each control and by about how much until the reading is within 1.5 dB and 15 % (at least 10 Hz) of the advice. If
no setting explains the sweep to within 3 dB RMS, it says the three sweeps don't belong together instead.

The usual measurement, fit, save and verify follow with everything switched on, so the correction and the verification
are of the whole system. The advice and the last check are written to the profile's notes.

Limits:

- The **phase switch** is advised only with a loopback reference (both sweeps timed against it). Without one the sum is
  predicted from magnitudes alone and the step asks to try both positions.
- A continuous **phase knob** is not modelled, only 0°/180°.
- The **volume** is a change from where the knob was during the second sweep. If the knob is moved for any other
  reason, measure the subwoofer alone again.
- The main speakers stay full range. Speakers fed from a sub's high-passed outputs are not covered: they can't be
  measured with that filter in place while the sub is off.
- A real low-pass is not exactly the modelled filter. The check sweep shows what was reached, and the fit corrects the rest.
- Not run on real hardware: tested on simulated rooms.

## Multi-speaker setups

- **Several pairs**: T25 (one profile per pair, the main mix duplicated to each), unchanged.
- **Mains + subs**: this wave. Up to four subs, each with its own channel, EQ, level, delay and polarity; all fed the
  same mono bass.
- **Several pairs + subs**: subs belong to the main pair's profile; a T25 pair is not bass-managed (its profile's
  subwoofers are ignored, with a status note).

## Not built (decisions needed)

- Surround layouts (5.1 / 7.1: centre, surrounds, LFE as its own input, upmixing stereo). The tap delivers the stereo
  mix by default; native multichannel content only arrives through a device-stream tap. Needs a decision on whether
  upmixing is wanted at all.
- Multi-sub optimisation (MSO-style joint delay/gain/EQ over several seats). One sub at a time for now.
- Exports: EqualizerAPO (`Copy:`) and CamillaDSP (mixers) can express a sub output; for now exports write the main
  pair only and warn that the crossover and subs are not exported (`Profile.bassManagementExportWarning`).
- The app's profile editor for subwoofers (SB7). The wizard step is built (above); it sets up one sub.
