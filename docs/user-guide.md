# Roomtone user guide

A task-oriented guide to the menu-bar app. For the command line see [cli.md](cli.md). For the things that still need
to be checked with you present, start with [first-run-checklist.md](first-run-checklist.md).

> **Status.** The app's logic is tested, but **no one has used the live app yet**. Nobody has looked at its windows or
> heard it correct audio, and the system-wide correction path has not run on real hardware (it waits on the System
> Audio Recording permission). This guide describes what the code does. Where behaviour is unverified, it says so.

Illustrations: `dist/previews/` contains offscreen renders of each window made with sample data (`menu.png`,
`menu-dark.png`, `wizard-1-setup.png` … `wizard-7-verify.png`, the separate left/right flow `wizard-lr-1-setup.png`,
`wizard-lr-2-level.png`, `wizard-lr-4-result.png`, `wizard-lr-5-fit.png`, `wizard-lr-7-verify.png`, the subwoofer flow `wizard-sub-1-setup.png`,
`wizard-sub-6-subwoofer.png`, `wizard-sub-6-subwoofer-result.png`, `wizard-sub-7-save.png`, the sub-setup flow `wizard-subhw-*.png`, `headphone-library.png`, `more-profiles.png`,
`more-devices.png`, `more-effects.png`, `more-monitoring.png`, `more-monitoring-levels.png`, `more-monitoring-inputs.png`, `more-settings.png`, `sidetone-confirm.png`,
`menu-sidetone-confirm.png`, `more-effects-dark.png`, the setup assistant `setup-1-subject.png` …
`setup-4-headphones-dark.png`). That directory is git-ignored. Regenerate it with
`RT_APP_SAFE_MODE=1 RT_APP_SUPPORT_DIR=$(mktemp -d) dist/Roomtone.app/Contents/MacOS/Roomtone --render-previews dist/previews`.
Offscreen renders show controls in their inactive-window (grey) look.

---

## The menu

The menu-bar icon is a small peak meter while the correction runs. The scale runs from −40 dB at the left stop to
0 dB at the right stop, with more room at the top (−20 at about a third, −10 past the middle, −3 near the end) and a
heavy segment from −1 dB. The needle shows the corrected output's true peak in dBTP (the highest point of the
waveform, including peaks between samples): it jumps up at once and falls back at 20 dB per second. The short tick just
outside the scale marks the integrated loudness (LUFS-I, the same figure as in the output monitor) on the same numbers,
so −14 LUFS sits where −14 dB would; it appears once there is something to integrate. The dot top right lights when
the true peak reaches −1 dBTP or the safety limiter acts. The needle rests at the left stop when nothing plays and
starts moving within about a tenth of a second when audio begins. While
bypassed the dial is dimmed and struck through; while the correction starts (or restarts after a device change for
longer than a few seconds) it shows the dial without a needle; a warning triangle means it failed. With Reduce Motion on,
the needle stays still at mid-scale.

Click the menu-bar icon (there is no Dock icon). From top to bottom (`menu.png`):

- **Correction switch.** There is no separate on/off: while Roomtone is open, the correction is active. The switch
  is the bypass: **on** = corrected, **off** = bypassed (a ramped, click-free A/B against the uncorrected sound; by
  default at the correction's loudness, see Options → Settings → **Match loudness when bypassed**). To stop
  Roomtone completely, quit it. The very first time, the menu shows an explanation card; **Continue** starts the
  correction and macOS asks for System Audio Recording. After that the correction starts by itself at every launch.
  If it can't start, the menu shows why with a fix (e.g. **Try Again**); turning the switch on retries too.
- **Current output**, next to the switch: a headphones or speaker icon (green while correcting, orange while bypassed,
  yellow while starting or waiting, red after a failure) and, under the "Roomtone" title, the output device and
  its data source (e.g. "MacBook Pro Speakers · Headphones"). When it isn't simply correcting, a short state follows:
  "· Bypassed", "· No profile", "· Starting…", "· Not running", "· Stopped — see message", "· Safe mode", or "Waiting
  for an output device".
- **Profile picker for this output.** Choosing a profile *assigns* it to this output. When the device has data
  sources (the built-in jack's "Headphones" vs "Internal Speakers"), the assignment is scoped to the current one. A
  problem with the profile shows as a warning line under it.
- **No profile yet?** When the current output has no profile, the menu shows one line and **Set up correction…**,
  which opens the [setup assistant](#setup-assistant-first-launch): **Measure speakers** or **Find headphones**. An
  existing profile can still be picked right there.
- A small plot (measured / target / predicted, or the EQ curve, with the live spectrum behind it) and, right under it
  and lined up with the plot area, the output level meter ("OUT", with the held peak in dB on the right): the solid
  bar is the momentary loudness (LUFS), the lighter part the peak, the thin tick the integrated loudness (LUFS-I).
  Hover it to read LUFS-I; click it to start measuring LUFS-I afresh. The
  limiter, DSP load, latency and effects are on the menu-bar icon and in Options.
- **Coverage line** (only while correction is on): "All audio corrected", or e.g. "2 apps not corrected". Click it
  for a list of each app that bypasses the correction, why, and how to fix it (usually: turn off exclusive/hog mode
  in that app, or pick a real device instead of a Multi-Output device). Apps you set to play to a *different* output
  are listed under "Playing to other outputs (not corrected)" with the fix (switch the app to the corrected output, or
  make its output the Mac's output to correct that one instead). They don't count as "not corrected" in the line,
  because correcting only the chosen output is how Roomtone works; the line then reads e.g. "All audio on
  Scarlett 2i4 corrected". In compatibility mode (below) such apps are moved to the corrected output instead and
  listed under "Moved to the corrected output". The list is based on what macOS reports and hasn't yet been checked
  against every kind of app.
- **"Level may be reduced (compatibility tap)"** (only while correction is on, and only when needed): Roomtone
  couldn't capture this output's own audio stream and fell back to a stereo mixdown of every app. Correction still
  works, but it can sound a few dB quieter than with correction off, and apps playing to other outputs are moved to
  this one. Click it for the reason in plain words (e.g. the output's left and right channels are on separate
  streams) and the technical detail. Quitting and reopening Roomtone retries the normal capture.
- **Hear yourself** switch (on the right edge, like the Correction switch): your inputs, after their effects, in your headphones ([Hear yourself](#hear-yourself-sidetone)).
- **Options…** (the Options window: profiles with their target and tone controls, devices, targets, microphones,
  effects, monitoring, settings) and **Quit Roomtone**.

The target and tone (bass/treble) controls of the profile that is playing are in **Options → Profiles**: the window
opens on that profile, and the bar at the top says which profile the current output uses (**Edit** jumps back to it).
The same bar has **New calibration…** (the Measure window), **Headphone library…** and **Setup assistant…**.

What happens when correction is on: every app's audio going to the current default output is captured by a process
tap on that output's own stream, at the same level. The originals are muted only while Roomtone is reading the
tap. The audio is run through the assigned profile's EQ and played on the same output. Outputs of that device that the
correction doesn't use (e.g. outputs 3–4 of an interface whose main outputs are 1–2) pass the apps' audio through
unchanged. Apps you set to play to a different output are left alone: they play there, uncorrected. Quitting or a crash returns you to normal, uncorrected playback; bypass keeps Roomtone running with the uncorrected sound. Roomtone never
changes your default devices, volumes or sample rates.

---

## Setup assistant (first launch)

On the first launch a **Setup Assistant** window opens by itself, once. Reopen it from the menu's **Set up
correction…** (shown while the current output has no profile) or Options → Profiles → **Setup assistant…**. **Skip
setup** on every step closes it. The first page has two direct buttons, **Measure speakers…** (the Measure window)
and **Find headphones…** (the headphone library). Or click **Next** and it asks three questions:

1. **What do you want to correct?** Speakers or headphones.
2. **Do you have a measurement microphone?** Yes with its calibration file, yes without one, or not yet. With a mic,
   pick the input it is connected to.
3. **Which output** your speakers or headphones are on.

Then it shows the next step:

- Speakers with a mic: **Measure speakers** opens the Measure wizard with that output and input already chosen.
- Headphones: **Find headphones** opens the AutoEq library. Headphones never need a mic.
- Speakers without a mic: a short note on what mic to get. Correction stays off (changes nothing you can hear) until
  you have measured.

Below it, a **readiness checklist** that updates while the window is open (device changes, and when you come back
from System Settings; **Check again** re-reads it). Each item that needs attention has a one-line fix:

- **System Audio Recording**: allowed / not allowed / not asked yet. Release builds can't read this permission (macOS
  has no public way), so it shows "Can't be checked" rather than guessing. **Open Privacy Settings** opens the pane.
- **Microphone** (only when measuring): **Open Microphone Settings** when it is denied. Not asked yet is fine: macOS
  asks when you click "Play test signal".
- **Sample rates**: the output and the mic's input at the same rate (set them in Audio MIDI Setup).
- **Output**: a problem when another app holds the default output exclusively (hog mode) or it is Roomtone's own
  virtual output; a warning when it is an aggregate or multi-output device, or not the output you chose (correction
  follows the default output).
- **Mic calibration file** (only when measuring): whether a file is loaded for the chosen input.

The assistant only reads state. It never asks for a permission, never plays sound and never starts the correction.
Like the rest of the app, it has only been seen as offscreen renders.

---

## Correcting speakers (the Measure wizard)

You need a measurement mic on an audio interface input, ideally with its calibration file. A loopback cable from an
output to a spare input is optional. It gives an exact timing reference and reports the mic distance, but the response
doesn't need it.

The wizard has seven steps: **Setup → Level → Measure → Result → Fit → Save → Verify**.

### 1. Setup (`wizard-1-setup.png`)

- **Output device.** For a physical device you must tick "sound will play through …, volume is down". The tick clears
  whenever you change device. Channels are numbered from 1.
- **Calibrate**:
  - *All ticked channels together (one correction)*: the sweep plays on every ticked channel at once, e.g. a loopback
    output and a speaker output together. One fit, applied to both channels.
  - *Left and right speakers separately* (`wizard-lr-1-setup.png`): pick the **Left speaker** and **Right speaker**
    output channels and, optionally, the **Loopback output** (the output wired to the loopback cable). Each speaker is
    swept on its own, together with the loopback output, so the loopback reference works for both. Each gets its own
    correction (or one linked correction, chosen at the Fit step), and the two are level-matched.
- **Subwoofer (optional)** (`wizard-sub-1-setup.png`): the output a subwoofer is connected to, on the same device as
  the main speakers, and the **crossover** (30–250 Hz, slope, whether the main speakers are high-passed). Choosing one
  adds the [Subwoofer step](#subwoofer-optional-wizard-sub-6-subwooferpng) after the fit. In "all ticked channels
  together" mode the **Loopback output** is chosen here too. For a subwoofer fed from the same outputs as the main
  speakers, choose **On the main speakers' outputs** (`wizard-subhw-1-setup.png`) and the slope of its low-pass: that
  adds the [Sub setup step](#sub-setup-a-subwoofer-on-the-main-outputs-wizard-subhw-3-advicepng) after the level check.
- **Input device, mic channel**, optional **loopback reference** channel (must differ from the mic channel).
- **Mic calibration**: None, or Import… a file. It is remembered per input device. **Invert** (shown once a file is
  selected) is for files that store the correction rather than the mic's response; it is remembered with that file.
  See [Mic calibration files](#mic-calibration-files).
- **Target** ([Targets](#targets)), with bass/tilt sliders for the parametric room targets.
- **Sweep**: length 3, 6, 12, 20 or 30 s, **repeats per sweep** 1–8 (back-to-back sweeps, synchronously averaged;
  each doubling adds about 3 dB SNR), and **microphone positions**: *Centre only* (quick), 3, 5 or 9 (also
  changeable on the Measure step). The estimated total playback time
  (positions × passes × sweep, e.g. "≈ 54 s of playback (left + right, 2 × 12 s)") is shown here and on the Level step,
  before anything plays.

Both devices must already run at the same sample rate. Roomtone won't change it. Set it in Audio MIDI Setup.

### 2. Level (`wizard-2-level.png`)

The level starts at **−40 dBFS** with a ceiling of −40 dBFS. **Play test signal** plays a 1 s sweep (50 Hz–10 kHz)
and shows the input peak and RMS with a verdict:

| Verdict | Input peak | Meaning | Can continue? |
|---|---|---|---|
| Clipping | ≥ −1 dBFS or any clipped sample | input overloaded; lower level or input gain | no |
| Hot | above −6 dBFS | close to clipping; consider less input gain | yes |
| Good | −40 to −6 dBFS | | yes |
| Low | −60 to −40 dBFS | usable, bass may be noisy; raise level or mic gain | yes |
| No signal | below −60 dBFS | check cable, phantom power (48 V), channel | no |

Raise the level with **+** in 3 dB steps, or switch the step to **1 dB** to hit values such as −12 dBFS exactly. The
level never goes above the ceiling. Raise the ceiling with **Allow 6 dB louder** (up to the hard maximum of −6 dBFS).
In left/right mode the test signal plays on both speakers (and the loopback output) at once, so it reads at least as
hot as either speaker's own sweep. Any change to the level or the signal path invalidates the reading, so you have to play
the test signal again. **Show live input level** meters the mic (and loopback) without playing anything. It may ask
for the Microphone permission once.

### Sub setup: a subwoofer on the main outputs (`wizard-subhw-3-advice.png`)

Only when Setup says the subwoofer is **on the main speakers' outputs**: it gets the same signal as the speakers and
its own knobs do the crossover. Roomtone can't set those, but it can tell you where to set them so that the speakers
and the subwoofer together are as close to the target as possible before any correction. You need to be able to switch
the subwoofer and the main speakers off separately. Keep the mic at the centre of the listening position throughout.

1. **Main speakers alone**: switch the subwoofer off, then *Measure main speakers*.
2. **Subwoofer alone**: switch the speakers off and the subwoofer on. Turn its low-pass (crossover) knob as high as it
   goes (or to LFE/bypass), set its phase switch to 0°, leave its volume alone, then *Measure subwoofer*.
3. The step shows what to **set the subwoofer to**: the low-pass frequency, how far to turn the volume up or down from
   where it is, and the phase switch (0° or 180°). The plot shows the speakers, the subwoofer as advised, and the two
   together against the target.
4. **Both together**: set the subwoofer, switch everything on, then *Check*. Knob markings are rough, so the check
   reads back where the controls really are and says which way to turn each one (`wizard-subhw-3-check-off.png`).
   Adjust and check again until it says the controls match the advice (`wizard-subhw-3-check-ok.png`).

Then start the measurement with everything on: the correction is made for the speakers and subwoofer together.

The phase switch is only advised with a loopback cable (see below); without one, try both positions and keep the one
with more bass around the crossover. If your subwoofer's low-pass is 12 dB/oct rather than 24, say so under *Its
low-pass slope*. The step is optional: *Start measurement* works at any point. More in
[subwoofers.md](subwoofers.md#wizard-step-for-a-sub-on-the-main-outputs-sb11).

### 3. Measure (`wizard-3-measure.png`)

A map of the listening area shows numbered mic spots (`wizard-3-measure-map.png`): the centre (where your head is)
first, then around it 40 cm apart (left, right, in front, behind, then the diagonals). The next spot is highlighted,
with where to put the mic, a reminder to keep the capsule at ear height on a stand, and which way to point it: up at
the ceiling for a 90° calibration file, at the speakers for a 0° file (the file name or header says which; if it
doesn't, just point it the same way every time).

One click per position (in left/right mode one click sweeps the left speaker, then the right). Each finished
position's curve is drawn on a plot with the **running average** (`wizard-3-measure-overlay.png`). Each position is
compared with the others:

- *Bass differs* ("position 2 differs by 9 dB at 70 Hz — normal for bass"): expected. Room modes change from spot to
  spot; that is why positions are averaged.
- *Above 1 kHz it differs by more than 6 dB*: the spot turns orange. Usually the mic was pointing a different way.
  Check it and **Redo** the position.

**Redo** measures a position again and replaces it; **Drop** leaves it out (**Measure again** brings it back). The
average updates either way. With *Centre only* the wizard goes straight to the result; with several positions click
**Next: Result** when you're happy (`wizard-3-measure-done.png`), or **Continue with N of M** to stop early.
Positions are **power-averaged**, per speaker; the saved profile keeps every position's curve as well as the average.

**Moving mic** (the *Positions / Moving mic* switch at the top of the step, or *Measure with* in Setup;
`wizard-3-measure-moving-live.png`, `wizard-3-measure-moving-done.png`): instead of numbered spots, press **Start**
and move the mic slowly and steadily (10–20 cm per second) through the space your head occupies, within about 50 cm
of the centre, at ear height and pointing the same way, while pink noise plays at the level you checked (20, 25 or
30 s; left and right speakers take turns about every second). The room is first listened to in silence for 1.5 s.
A ring counts down the time and the averaged curve updates about once a second; **Stop** ends early and keeps what was
captured if it's enough, **Redo** starts over. The result goes to the same Result, Fit and Save steps; the saved
measurement is marked "moving mic". It measures the level at each frequency only — no delay — and noise in the room
counts against it directly (a longer capture doesn't help; raise the level or make the room quieter). **Verify**
still plays a sweep at wherever the mic is, so put it back at the centre first; expect larger bass deviations than
after a centre-only measurement, because the correction was fitted to the area average. Not recommended with an
iPhone mic (its noise suppression treats steady pink noise as noise; see `docs/iphone-mic-spike.md` §3).

<a id="reading-the-result"></a>

### 4. Result: reading the messages (`wizard-4-result.png`)

The plot shades the trusted range (in left/right mode it shows both speakers; messages are prefixed "Left:"/"Right:").

**Reading the plots.** Each curve has its own colour, dash pattern and marker (see the legend), so curves that lie on
top of each other stay visible. The **Smoothing** menu under a plot (None, 1/6 octave, 1/3 octave, Psychoacoustic)
changes how the measured curves are drawn everywhere in the app; it is display only and never changes the fit or what
is saved. With VoiceOver, a plot reads as a summary ("Measured: peaks +6 dB at 50 Hz, dips −7 dB at 120 Hz; …") and
supports Audio Graphs (VoiceOver rotor → Audio Graph). The frequency axis is a standard audio log scale: faint lines
every 10 Hz up to 100 Hz, every 100 Hz up to 1 kHz and every 1 kHz up to 10 kHz (100 Hz, 1 kHz and 10 kHz a little
stronger), labelled 20, 50, 100, 200, 500, 1k, 2k, 5k, 10k, 20k as far as space allows (small plots keep fewer labels).
Hover over any frequency plot — including the one in the menu-bar popover — to get a crosshair with the frequency and
level under the pointer and, where the plot has them, the corrected curve's value (a dot on the curve) and the
target's; in the **vs Target** view the values are differences from the target.
The messages, and what to do about them:

| Message | Meaning |
|---|---|
| "Trustworthy from X to Y." | The band where the effective (post-deconvolution) SNR is high enough. With "Only correct the trustworthy range" on, the fit stays inside it. |
| "Too noisy around … — the correction leaves those alone." | Octave bands below the SNR threshold. They are not corrected. |
| "To clean up …: use N repeats of a T s sweep / a T s sweep, or play X dB louder." | What it would take to make the noisy bands usable. When the measurement is marginal the step also offers **Use suggested settings (…)**: it picks the cheapest offered length × repeats (up to 30 s × 8) with that much sweep energy and starts over at the level check. It never changes the level; nothing plays until you click. "… can't be reached this way" means the speaker or the noise sets the limit. |
| "Mains hum at 50/60 Hz …" | Electrical hum (ground loop, nearby power supply). |
| "A steady tone at X Hz and its harmonics … likely a fan, pump or air-conditioning." | Rotating machinery. Switch it off for the measurement if you can. On this Mac's rig this is a 27 Hz series. |
| "The audio interface reported a dropout …" | Measure again. |
| "Microphone is … ms (≈ … m) from the speaker, measured against the loopback." | The loopback reference worked. A sanity check on the distance. |
| "Average of N microphone positions." | |

If the output already has a measured profile and this measurement differs from the one that profile was fitted to by
more than 3 dB (1/3-octave smoothed, level-matched, inside the range the profile corrects), the step says "the room or
speaker position seems to have changed — consider refitting".

The measurement is **refused** (no fit is possible) when the recording clipped, the sweep wasn't found (wrong input
channel, or the speaker didn't play), or less than two octaves are above the noise.

### 5. Fit (`wizard-5-fit.png`)

Choices: **Type** (room or headphones; the default comes from the target's category), **Filters** (up to 4/6/8/10/16,
default 10), **Boost** (cuts only, +3, +6, or for headphones +12 dB; room default +3), and **Only correct the
trustworthy range** (default on; turning it off fits noise). The step shows the predicted curve, the RMS error before
→ after, the preamp, and fitter warnings.

Some parts of the response are **left alone by design**: below the speaker's natural bass roll-off (boosting it only
costs headroom), narrow room nulls (EQ can't fill them; moving the speaker or the listening position can),
anything outside the trustworthy range, and dips the correction could only partly lift because they need more boost
than its limits allow (the **Boost** setting, the total-boost limit, or just above the bass roll-off, where boost may
only fade in). Raising Boost fills the latter if you want; otherwise they are "left short", not failed. They are shaded on the plot with a one-line reason each, and the error figures
count only the band the correction is allowed to change (the full-band figure is shown in small print). A plain summary
says what changed, e.g. "Bass peak at 70 Hz tamed by 4 dB; dip at 120 Hz left alone (room null — try moving the
speaker)."

In left/right mode (`wizard-lr-5-fit.png`) there is also **Left/right**: *Separate correction per speaker* or *Average
both, one linked correction*. The band is clamped to both speakers' trustworthy range. The step shows each channel's
error and preamp, and the level match: the mean left − right level over 300 Hz–3 kHz as measured, and how much the
louder channel is turned down. The preamps share one headroom figure (each channel at or below what its own fit
needs), so neither channel can clip. The saved profile stores left and right EQ separately (per-channel overrides);
the engine and the Equalizer APO export (`Channel: L` / `Channel: R`) apply them per channel.

**Phase correction** (off by default) also straightens the speakers' low-frequency phase, 20–500 Hz: the part a
crossover or a filter adds on top of what the frequency response implies, and only where your measured positions
agree on it. It does not change the frequency response. What it costs is **latency**: up to 20 ms added to everything you
play while the profile is active, shown under the switch and in Options → Audio. Leave it off for video and live
monitoring; Hear yourself (sidetone) never goes through it. It needs at least three positions per speaker, measured
with sweeps. When your measurement can't support it the wizard says why and saves the profile without it:

- *needs at least 3 microphone positions*: one or two positions can't tell the speaker from the room;
- *magnitude only*: a moving-mic average has no phase;
- *the positions' phase agrees over only …*: the phase belongs to the room, not the speaker;
- *not needed*: less than a quarter turn of phase to correct;
- *more than the 20 ms latency limit*: the correction would need a longer filter than Roomtone allows.

The verification sweep (step 7) checks the frequency response only, not the phase. Phase correction is not applied
when the output runs above 96 kHz. Whether low-frequency phase of this size is audible is debated, and this feature has
not been checked by listening or with a hardware measurement yet: treat it as an experiment.

**What the room fitter will do and won't do** (the `room` preset):

- **No boosting into the speaker's roll-off.** The low-frequency −3 dB corner is detected from your measurement. At and
  below it the *realised* filter gain is held at 0 dB, rising at most 18 dB/octave above the corner. The bottom 1/6
  octave is protected too when the measurement doesn't reach below the band. A Harman-style bass shelf is applied
  only above the speaker's own knee. On small monitors much of the target's bass lift is therefore simply not
  attempted.
- **No filling of nulls.** Narrow deep dips (narrower than 1/3 octave, at least 6 dB deep) are never boosted. They are
  usually cancellations that EQ can't fix. They show up as "narrow dip at … not boosted (likely a null)" warnings.
- **Gentle cuts only above the transition (300 Hz).** Above 300 Hz there are no boosts, at most 3 dB of cut per
  region, Q ≤ 1.5, and no stacking of near-identical filters. The treble is nudged, not forced onto the target.
- **Below 300 Hz:** peaking filters only, at most +3 dB per filter and +6 dB total boost, up to −15 dB cut, Q 0.5–10.
- **Preamp** is set so that a full-scale sweep through the EQ doesn't clip (with a 0.5 dB margin). Arbitrary music can
  still peak higher, so the engine's limiter (−0.3 dBFS) stays as the real guarantee.

**Changing these.** In the app you can change the filter count, the boost limit and the usable-range clamp. In `rtcal
fit` you can also set `--fmin/--fmax`, `--max-cut`, `--min-q/--max-q`, `--smoothing`, and `--transition <Hz>` or
`--transition none` (none removes the above-transition limits entirely), plus `--ignore-usable-range`
([cli.md](cli.md#fit)). The per-region cut above the transition (3 dB) and the roll-off/null protection rules are code
constants (`FitConfig.room` in `Sources/RTFit/FitConfig.swift`). They are not exposed in the app or CLI.

### Subwoofer (optional, `wizard-sub-6-subwoofer.png`)

Only when a subwoofer output is chosen in Setup. Not tried with a real subwoofer yet.

1. Put the mic back at the centre of the listening position (the step names the spot), pointing the same way.
2. On the subwoofer itself: leave its volume where you normally have it, set its phase switch to 0° and turn its own
   low-pass (crossover) knob as high as it goes, or to LFE/bypass. Roomtone does the crossover.
3. Click **Measure subwoofer**. One sweep plays on the subwoofer alone, full range, at the level you checked with the
   main speakers. If the subwoofer is much louder than they are, turn it down first; a clipped sweep is refused.

The step then shows (`wizard-sub-6-subwoofer-result.png`):

- **Level**: what the subwoofer is turned up or down by so that it continues the corrected main speakers below the
  crossover. If it needs more than −20…+10 dB, the step asks you to use the subwoofer's own gain knob.
- **Delay**: either the subwoofer or the main speakers are delayed, whichever is nearer, so both arrive together.
- **Polarity**: normal or inverted, whichever sums better.
- **Lost around the crossover**: how far the predicted sum falls short of a perfect one. More than about 1.5 dB brings
  a warning: try another crossover frequency or move the subwoofer.
- **Subwoofer EQ**: up to 5 filters for the subwoofer's own response, from the bottom of its range to an octave above
  the crossover. Turn **Correct the subwoofer's own response** off to leave it out.
- A plot of the main speakers and the subwoofer through the crossover, the target, and the two together (predicted).

Changing the crossover here updates everything without a new sweep.

**Delay and polarity need a loopback cable**: a spare output wired to a spare input, chosen as *Loopback output* and
*Loopback reference* in Setup. It is the common clock the two measurements are compared against. Without it (or with a
moving-mic measurement) only the level and the EQ are set, delay stays at 0 ms and polarity normal, and the step says so.

**Save profile** stores the crossover and the subwoofer with the profile. **Save without the subwoofer** (offered until
the subwoofer is measured) saves the main speakers' correction only. The crossover and the subwoofer's level, delay
and polarity stay on while correction is bypassed. The Verify step sweeps the main speakers alone, so it does not check
the crossover. More in [subwoofers.md](subwoofers.md).

### 6. Save (`wizard-6-save.png`)

Name, kind (speakers / headphones / other), and "Use for <output>" (optionally "Only when '<data source>' is
selected"). The profile stores snapshots of the measurement and target. If correction is running, it applies
immediately.

In left/right mode with a loopback cable the wizard knows when each speaker's sound reaches the mic. If one speaker
is nearer, the Fit step offers **Align arrival times: delay left by 0.42 ms (14 cm nearer)**: the nearer speaker is
delayed so both arrive together at the listening position (centre spot). It is on by default only when the estimate
is reliable (both sweeps passed their checks, plausible times, within 10 ms); otherwise it says why and stays off. The
delay is saved as the profile's channel delay (Options → Profiles → Channels). The left/right level match stays part of
the fit, as before.

### 7. Verify (`wizard-7-verify.png`, optional)

Plays the same sweep and applies the fitted filters **offline** (the same biquad code as the engine), compensating for
the preamp. **Pass** means every assessed octave in the fit band is within ±3 dB of the level-aligned target. Octaves
outside the verification sweep's own trustworthy range are listed as **not assessed** and never fail. Octaves that lie
(mostly) in a region the fit left alone by design (see Fit) are listed as **left alone by design** (or **left short by
design** for a dip the boost limits only partly lifted) with the reason, and never fail either. In left/right
mode each speaker is verified with its own correction. It also shows how
well the result agrees with the prediction. This is not yet a measurement through the live system tap (task T16 is not
built). For that, see the manual procedure in the [first-run checklist](first-run-checklist.md#verify-step).

**Limitations:** "together" mode fits one response for all ticked channels. Left/right mode measures each speaker
alone at the same mic positions; it has not been run on real speakers.

---

## Headphones

Headphones can't be measured with a room mic. Their profiles come from **AutoEq**'s published corrections.

Setup assistant → **Find headphones…**, or Options → Profiles → **Headphone library…** (`headphone-library.png`):

1. Search by model. The first use downloads AutoEq's index from GitHub (a pinned commit, so results are reproducible)
   and caches it in `~/Library/Caches/Roomtone/AutoEq`. Offline, it shows the cached list and its date.
2. Filter by form factor and pick a **measurer** (oratory1990, crinacle, Rtings, …). The preview shows AutoEq's raw
   measurement, AutoEq's target and the predicted result.
3. **Correction**: *AutoEq's own filters* (default: AutoEq's `ParametricEQ.txt`, its fit to its own target) or
   *Refit to <target>*: Roomtone's headphone fitter applied to AutoEq's raw measurement against one of its own
   headphone targets (needs AutoEq's result CSV; the preview then shows raw, your target and the refit's prediction).
4. **Import** creates a headphone profile. The profile records the attribution either way. The measurement data
   belongs to the measurer and is not licensed for redistribution.
5. **Assign** it to the output and data source the headphones use.

**Auto-switching** happens per output device and data source. Plugging headphones into the Mac's jack (data source
change), or switching to USB or Bluetooth headphones (device change), switches profiles automatically before audio
starts on the new output. The menu should update within about 0.5 s (unverified live). Headphones on an interface's
jack that mirrors its main outputs (the Scarlett 2i4) look identical to the speakers, so pick the profile manually in
the menu there.

CLI equivalent of the refit: `rtcal profile autoeq import "<Model>" --refit-target headphone.mp-over-ear`. Or fit
a measurement CSV you downloaded yourself: `rtcal fit --measurement <file.csv> --target headphone.mp-over-ear`.

---

## Targets

Built-in targets (Options → Targets; `rtcal targets list`):

| Id | Name | What it is |
|---|---|---|
| `flat` | Flat | 0 dB everywhere. Exact. |
| `room.mp-near-field` | RT Near-Field | What a neutral monitor measures about 1 m away in a small treated room. Roomtone's own, computed from physical models ([targets.md](targets.md)). |
| `room.mp-far-field` | RT Far-Field | The same speaker from about 2.7 m in a furnished room: more room gain, a gentle treble roll-off. Roomtone's own. |
| `room.harman-style` | Harman-style in-room (approx.) | Bass shelf + gentle downward tilt. **Approximation**, a parametric curve after Olive et al., not Harman data. Shelf and tilt are adjustable in the wizard. |
| `room.bk-1974` | B&K 1974 house curve (approx.) | Flat to 1 kHz, then −1 dB/octave. **Approximation**. |
| `cinema.x-curve` | X-curve (SMPTE ST 202) (approx.) | Flat to 2 kHz, −3 dB/oct to 10 kHz, −6 dB/oct above. **Approximation**, not checked against the standard. |
| `headphone.mp-over-ear` | RT Over-Ear | Speakers-in-a-room at the eardrum plus a little extra bass. Roomtone's own. |
| `headphone.mp-flat-diffuse` | RT Over-Ear Flat (Diffuse) | Eardrum response to sound from every direction: the neutral reference. No added bass. |
| `headphone.mp-flat-room` | RT Over-Ear Flat (Room) | Sounds like well-calibrated speakers. No added bass. |
| `headphone.mp-in-ear` | RT In-Ear | As over-ear, with the larger bass lift preferred from sealed IEMs. |
| `headphone.mp-flat-room-in-ear` | RT In-Ear Flat | The Over-Ear Flat (Room) curve, listed for in-ear profiles. No added bass. |

Earlier versions also shipped the Harman over-ear 2018 and in-ear 2019 curves. They are no longer included because
Harman has not licensed them (see [LICENSES.md](../LICENSES.md)). Profiles fitted to them keep their filters. To
use them again, import the CSV yourself (Options → Targets → Import).

Targets are level-aligned to your measurement (mean over 200 Hz–2 kHz), so only their *shape* matters.

The ⓘ button next to each target picker (Profiles, the calibration wizard, the headphone library and Options →
Targets) opens a short explainer. It covers what a target is, why speakers in a room measure with a downward tilt,
and why "flat" isn't flat for headphones: your head, outer ear and ear canal add 12–15 dB around 3 kHz at the
eardrum, and a neutral headphone has to reproduce that.

### Switching targets without measuring again

Changed your mind about the target? You don't need to measure again. A measured profile keeps its measurement (per
speaker for left/right calibrations, the average for several positions) and the fit settings, so Roomtone can fit
it to another target in a moment (`more-profiles-retarget.png`):

- Options → Profiles → **Target** (the window opens on the profile that is playing).
- Targets under **Instant** were fitted before: switching is immediate, so you can flip between two targets to compare
  them. Edits you made to the filters are kept with the target they were made for ("(edited)").
- Other targets are fitted from the stored measurement — the same fit as measuring and fitting to that target would
  give, with the same settings (number of filters, maximum boost, trusted range, left/right mode). **Refit** fits the
  current target again.
- The new filters play straight away if the profile is in use.
- Profiles made before this version use the preset defaults for the refit (the note under the picker says so). AutoEq
  imports are refitted from AutoEq's raw measurement with the headphone fitter, and "AutoEq's own filters" stay one
  click away. Imported EQ files and hand-made profiles have no measurement, so they can't be refitted (the picker says
  why): measure them, or import AutoEq's measurement in the headphone library.
- Command line: `rtcal profile retarget "<profile>" --target <id>` (see `docs/cli.md`).

### Measurement history (Options → History)

Every measurement you save is kept for the output it was measured on (`more-history.png`), so you can compare "last
month vs today" or "before vs after moving the speaker":

- Pick an output on the left, then tick one measurement to look at it or two to overlay them (A and B). Each curve has
  its own colour and dash; each measurement is level-matched on its own, so a different mic gain doesn't hide the shape.
  The line under the plot says how much B differs from A and where.
- A warning next to an output means its newest measurement differs from the one its profile was fitted to by more than
  3 dB — the room or the speaker position has probably changed; consider refitting.
- **Use → As "<profile>"'s measurement and refit** makes that measurement the profile's stored measurement and fits it
  to the profile's current target again (no new sweep). Other targets' cached fits are dropped, since they belonged to
  the old measurement.
- The bin button moves a measurement to the Trash. Up to 50 measurements are kept per output; older ones are removed
  when a new one is saved. Profiles measured before this version show up here automatically.
- Command line: `rtcal history list|show|compare|delete` (see `docs/cli.md`).

### Tone trims (bass, treble and tilt)

Want a bit more bass or a little less treble than the target gives? Use the **Bass**, **Treble** and **Tilt** sliders (Options →
Profiles, on the profile that is playing) instead of a new target: no refit, no measuring.

- Bass is a low shelf at 160 Hz (±6 dB); Treble a gentle high shelf from 2.5 kHz (±3 dB). Steps of 0.5 dB.
- Tilt leans the whole range around 1 kHz, up to ±6 dB from the lowest to the highest frequencies: left is warmer
  (more bass, less treble), right is brighter.
- Each profile keeps its own trims. They are a layer on top of the fitted filters, so switching targets keeps them.
- Roomtone lowers the preamp by exactly the headroom a boost needs, so trims never clip more than the correction
  alone. Turning something down never makes the rest louder.
- For a measured speaker, a bass boost stops above the speaker's natural bass roll-off (the same rule the fitter uses):
  the note under the sliders says from which frequency, and how much boost is left.
- Exports (Equalizer APO, REW, CamillaDSP, FIR) include the trims as extra shelf filters with the adjusted preamp;
  a `.rtprofile` keeps them as trims.

### My hearing (hearing adjustment)

If you have a hearing test result (an audiogram), Roomtone can lift the frequencies you hear less well. It
**adjusts the sound to the audiogram you enter; it isn't a hearing aid or a treatment**. Set it up once in
Options → Settings → **Hearing** → **Set up…**. It then applies on top of whichever profile is playing.

- Enter your thresholds in dB HL for each ear at 250 Hz–8 kHz (from your audiologist's report, or iPhone Health →
  Hearing → Audiogram; a Mac app can't read Health data, so type them in). Leave a frequency blank if it wasn't tested.
  Tick **Same for both ears** to enter one row.
- The lift is deliberately gentle: half of the loss above 20 dB HL, at most +10 dB at any frequency, nothing below
  ~250 Hz, and it fades out above 10 kHz. Nothing is ever cut. The sheet shows the resulting gain for each ear.
- On headphones each ear gets its own adjustment. **Also apply on speakers** uses the average of both ears, because on
  speakers both ears hear both channels.
- Roomtone lowers the overall level by the headroom the lift needs (the same amount on both channels, so the
  balance doesn't move), so it never clips more than the correction alone. Turning the volume back up is up to you:
  louder listening is still louder for your ears.
- **Tinnitus notch (experimental):** removes about one octave of sound around a frequency you enter (1–12 kHz), e.g.
  the pitch your audiologist matched. The evidence that this helps is mixed: try it if you like, don't expect much.
- **Bypass** removes it along with the correction. **Exports never include it**: it describes you, not the device.
- In the menu, the plot shows **+ hearing** when it is on for the current output, and its curve includes the lift.
  Toggle it with a keyboard shortcut or the *Toggle Hearing Adjustment* action in Shortcuts.
- Mono audio, left/right balance and Background Sounds (masking noise) are built into macOS: System Settings →
  Accessibility → Audio (there's a link in the sheet).
- It needs a profile playing on the output: an output with no profile gets no adjustment.

### Channels: level, delay and polarity

Options → Profiles → **Channels** has, per speaker: **Level** (±6 dB, 0.5 dB steps), **Delay** in ms (0–10 ms, with the
same delay as a distance in cm: sound travels 34.3 cm per ms) and **Invert** (polarity). Changes apply at once, crossfaded,
and are saved with the profile.

- Use delay for an off-centre seat: delay the speaker you sit nearer to by the extra distance to the other one.
- Levels are a balance: if you raise one channel, both are lowered by that amount so the louder one keeps its headroom
  (a note says so). Turning one side down never makes the other louder.
- Bypass (level-matched, the default) keeps the delay and polarity, so on/off compares the tone, not a shift of the
  stereo image. Bit-transparent bypass plays the input untouched.
- The delay is rounded to whole samples (about 0.02 ms at 48 kHz) and adds its length to the reported latency.
- Exports: Equalizer APO writes `Delay:` and `Copy: R=-1*R`, CamillaDSP a `Delay` filter and an inverted `Gain`, FIR
  bakes delay and polarity into the impulse; levels go into each channel's preamp. **REW text can't hold delay or
  polarity**: the export says so.

### Making your own target

**Edit target…** (Options → Profiles, next to Target), **New custom target…** (there and in Options → Targets) or **Edit…** in
the wizard opens the target editor:

- Drag a point (a *node*) to move it; press on the curve to add one; select one and press Delete to remove it. The
  curve between nodes is smooth and never bulges past them.
- Type the selected node's frequency and level, or use the arrow keys: ↑↓ ±0.5 dB (hold ⌥ for 0.1, ⇧ for 2), ←→ pick
  the next node, ⌘←→ move it in frequency. ⌘Z / ⇧⌘Z undo and redo; **Reset to source** goes back to where you started.
- **Limit correction to** leaves the measurement alone outside a range (for example below 30 Hz or above 16 kHz).
- Opened from a measured profile, the editor shows the measurement behind the curve and what a refit would give.
  **Save and use for this profile** refits the stored measurement to your curve — no new sweep; your bass/treble trims
  stay as they are.
- Starting from a built-in target copies it to a new custom target (the built-in stays). Custom targets can be renamed,
  duplicated and exported as CSV from Options → Targets (⋯). A target that a profile is using can't be deleted until that
  profile is switched to another target.

**Importing a target**: Options → Targets → Import target…, the wizard's Import…, or `rtcal targets import`. Accepted:
2- or 3-column CSV/TSV/whitespace tables (frequency, dB[, phase]), REW text exports (`*` comment header), and AutoEq
CSVs (`frequency,raw,…`). Imported targets are saved as JSON in `~/Library/Application Support/Roomtone/Targets/`
and can be removed from Options → Targets.

---

## Mic calibration files

Supported formats (auto-detected):

- **miniDSP UMIK-1 / UMIK-2**: first line `"Sens Factor =…dB, SERNO: …"`, then frequency/dB lines.
- **REW `.cal` / `.txt`**: lines starting with a number are `freq dB [phase]`.
- **Dayton EMM-6 / UMM-6 / iMM-6**: `*1000Hz -37.5`-style sensitivity header, then data. This Mac's EMM-6 file
  (`/Users/sam/Downloads/29652.txt`) parses as Dayton format, 256 points, sensitivity −39.3 dB at 1 kHz.
- **Generic** CSV/TSV/whitespace tables.

The serial number and orientation (0° vs 90°) are picked up from the file contents or name when present.

**Sign convention:** cal values are the mic's own deviation (how much it over-reads), and Roomtone **subtracts**
them from the measurement. A +2 dB entry at 10 kHz lowers the measurement by 2 dB there. This is REW's convention.
The sensitivity figure is read and shown but not applied. Absolute SPL is not used.

**Invert** (the wizard's mic-cal row; `rtcal measure|analyze --mic-cal-invert`): for files that store the
*correction* to add instead of the mic's response. The values are then added. It is remembered per calibration file.

**How to tell which convention a file uses.** A measurement mic's own response typically rolls off at the very bottom
(negative values below about 20–30 Hz) and has a small capsule rise somewhere in 5–15 kHz (positive values). A file
with that shape lists the response: leave Invert off. A file with the mirror image (positive at the bottom, a dip in
the treble) lists the correction: turn Invert on. If unsure, the right setting is the one that makes a known-flat
source (or a second, trusted mic) look flatter in the treble, not worse. This Mac's EMM-6 file (−1.8 dB at 20 Hz,
+2.7 dB around 8 kHz) has the response shape, so it most plausibly needs Invert **off** (a judgement from the curve's
shape, not verified against a reference). The parsers have been tested on hand-written fixtures plus that file.

Imported calibrations are copied to `~/Library/Application Support/Roomtone/MicCalibrations/`; the Measure
wizard's mic-calibration row lists them. To remove one, move its file from that folder to the Trash.

## Calibrating a mic from a reference

No cal file for a mic (a second measurement mic, a lavalier, an interface input)? Derive one by comparing it with
something already known. In the app: **No file? Calibrate a mic…** under the Measure wizard's mic-calibration row. On the command line: `rtcal miccal` (see the
[CLI reference](cli.md#miccal)).

**In the app** (`miccal-1-method.png` … `miccal-6-save.png`):

1. *Method*: pick one of the four below; each has a one-line explanation.
2. *Setup*: output device and channel(s) (the speaker, or the cabled output for loopback), the input device and the
   channel of the new mic (side by side: also the reference mic's channel), the reference mic's calibration file
   (import, with the same **Invert** option as the wizard), or, for a known speaker, the saved measurement: any
   measurement stored in a profile (the wizard saves one with every measured profile), an `rtcal` measurement JSON
   (keeps its trustworthy range) or a REW/CSV response export. Sweep length, repeats per sweep (averaged) and
   **sweeps per mic** (compared with each other: two or more enable the "sweeps disagree" warning). Placement advice
   for the method is shown underneath. A real output needs the same "sound will play" confirmation as the wizard.
3. *Level*: the wizard's rules: starts at −40 dBFS, ± 3 dB or 1 dB, never above the ceiling, "Allow 6 dB louder" up to
   −6 dBFS, and clipping or no signal blocks the sweep. Side by side checks both mics.
4. *Measure*: side by side, loopback and known speaker take one click. **Substitution** is guided in two stages:
   measure the reference mic → the app asks you to swap in the new mic at exactly the same spot → click **I've swapped
   the mics** → check the new mic's level (the output level is locked after the reference sweep, so both mics hear the
   same source) → measure the new mic.
5. *Result*: the trustworthy range, the level against the reference, the spread between sweeps and the comparison's
   ripple, the warnings and advice (level mismatch, reflections, sweeps that disagree, narrow range, reference file
   coverage), and a chart of the curve with the untrusted ends shaded grey. Changing the reference file, its Invert
   option or the known response re-derives from the same sweeps without playing again.
6. *Save*: name (the file name), optional serial number, REW/Dayton or miniDSP layout. **Save to calibration library**
   adds it to the list the Measure wizard offers; **Save a copy…** writes it anywhere. Then **Use this calibration for <input> now**
   makes it the input's calibration: the Measure wizard selects it for that input (with Invert off).

**Methods**

- **Reference mic, substitution**: measure the speaker with your calibrated mic, then put the uncalibrated mic (the
  "DUT") at exactly the same spot and measure again. The app guides both stages; on the command line `rtcal measure` twice, then
  `rtcal miccal derive --method substitution --dut dut.json --reference ref.json --reference-cal ref-cal.txt`.
- **Reference mic, side by side**: both mics on two inputs of the same interface, recorded by one sweep:
  `rtcal miccal measure --method side-by-side --reference-channel … --dut-channel … --reference-cal …`.
- **Loopback** (line/interface inputs): a cable from an output to the input; the source is electrically flat, so the
  result is the input chain's own response.
- **Known source**: a speaker whose response you measured earlier with a calibrated mic (keep that measurement JSON):
  measure it again with the DUT at the same position and level, `--method known-response --known speaker.json`.

**What it computes.** DUT response = DUT measurement minus the reference measurement corrected by the reference's cal
file (or minus the known response). The curve is smoothed (1/12 octave, finer at the bottom), set to 0 dB at 1 kHz and
written in the usual convention (the mic's own response, subtracted when used). The level difference at 1 kHz goes in
the file's `*1000Hz` header; it is the DUT's sensitivity *relative to the reference in your setup* (gain included), not
an absolute figure, and like every sensitivity header it is not applied.

**Trustworthy range.** A transfer calibration is only as good as both measurements. Roomtone takes the range where
both measurements' usable range and combined effective SNR (≥ 20 dB) are good and the reference cal has data. Outside
it the file just repeats the edge value (flat), and the report marks those points. Typical limits: the bottom octave
(speaker output and room noise) and the very top (reference cal coverage, speaker roll-off). Use measurement JSON files
rather than exported text: only they carry the quality data.

**Getting a good result**

- Same position, same orientation (both on-axis, or both 90°), nothing moved between the two measurements. A jig or a
  marked stand helps for substitution; for side by side, capsules as close together as possible and equidistant from
  the speaker, then swap them and repeat to average out the position difference.
- Measure close to the speaker (e.g. 30–50 cm) and keep surfaces away from the mics. Reflections that reach the two mics
  differently show up as ripple in the result; the report warns (`reflectionRipple`) when the unsmoothed comparison
  ripples by more than 1 dB. Gating the impulse response shorter or moving closer fixes it.
- Same gain, a healthy level and several repeats (`--repeats`, or several `--dut` files). The report warns when the
  levels differ a lot (`levelMismatch`) or repeats disagree (`inconsistentRepeats`).
- The result can never be better than the reference's own cal file, and only covers what the reference covers.

Verified only on simulated mics and rooms (the derived curve matches the simulated DUT within 0.15 dB inside the
trustworthy range; the app flow within 0.5 dB on its simulated chain); not yet tried with real microphones.

---

## Profiles and per-device assignment

A **profile** is a set of PEQ filters plus a preamp, with optional snapshots of the measurement and target, the fit
settings and the fits made for other targets, notes, attribution, and effects chains. Profiles live in `~/Library/Application Support/Roomtone/Profiles/` and are shared
with `rtcal`.

Options → **Profiles** (`more-profiles.png`): at the top, the current output's profile and the **output monitor**
(level meter with peak hold, true peak in dBTP, **LUFS-I** — integrated loudness per EBU R 128 of what is sent to
the speakers; it starts afresh after 3 s of silence, on another output, profile or bypass, and when you click it;
"—" until something was measured — added latency, DSP load, effects and limiter; the live spectrum is drawn
behind the plot when the profile you are looking at is the one playing). Below it: list, rename, duplicate, move to Trash, and a manual PEQ table with preamp,
a live plot and a headroom warning. **Target** switches the profile's target curve without measuring again
([details](#switching-targets-without-measuring-again)). **Live audition** plays your edits through the running
engine. Use Save or Revert. Import and export are below.

Options → **Devices** (`more-devices.png`) holds the **assignment rules**:

- A rule matches an output by UID (stable for a given device), or by name as a fallback, optionally qualified by a data
  source.
- Resolution order for the current output: **global bypass** → the most specific rule (UID + data source > UID > name
  + data source > name) → the **default profile** → no correction.
- Each rule can be bypassed individually. "Bypass all outputs" is the global bypass.
- Remove a rule with its trash icon. Add one with "Add output".

`rtcal profile resolve --device …` explains which rule wins for a device.

**Channel pairs** (`more-devices-pairs.png`): for an interface with more than two outputs the Devices tab lists its
stereo pairs, e.g. a Scarlett with monitors on outputs 1–2 and a headphone amp on outputs 3–4.

- The **main** pair (the device's default stereo outputs, usually 1–2) always plays and uses the rules above.
- Every other pair has an **On** switch, its own **profile** and **Bypass**. Switch a pair on and the corrected Mac
  audio also plays there, through that pair's profile. Picking a profile for a pair that has none also switches it on.
  Switching it off fades it out and keeps the profile choice for next time.
- The default profile is never used for an extra pair; "No correction" plays the plain Mac audio there.
- Changes apply while playing, without a dropout on the other pairs. The menu (`menu-pairs.png`) lists the extra pairs
  that are on under "Also playing on".
- Measuring: measure each pair separately in the wizard (pick that pair's output channels in Setup) and assign the
  saved profile to the pair here.
- From the command line: `rtcal profile assign <profile> --device <device> --pair 2,3` (0-based channels; see
  `docs/cli.md`).

---

## Import and export formats

| Format | Import | Export | Caveats |
|---|---|---|---|
| **Equalizer APO / AutoEq `ParametricEQ.txt`** | yes | yes | Follows Equalizer APO's parser: `PK/PEQ/Modal`, `LP/HP(Q)`, `LSC/HSC`, `LS/HS`, `Preamp` (summed), `Channel: L/R/1/2/all`, `Delay: x ms/samples`, `Copy: L=-1*L` (polarity only). `BP`, `NO`, `AP`, `IIR`, `GraphicEQ`, `Include`, `Device`, other `Copy` are skipped with a warning. Per-channel profiles export as `Channel: L` / `Channel: R` sections; channel delay/polarity as `Delay:` / `Copy:`. |
| **REW filter settings text** | yes (Generic/EAPO-style lines) | yes | **REW itself can't import its own text export.** Use the export to read, not to round-trip into REW. Our export layout is unverified against REW. No channel delay or polarity (export warns). |
| **CamillaDSP YAML** | yes | yes | Only `filters` + `pipeline` (Biquad peaking/shelves/passes, Gain incl. `inverted`, Delay in ms/samples/mm). `Conv`, mixers and processors are skipped with warnings. No `devices` section is written. |
| **Roomtone `.rtprofile`** (JSON) | yes (gets a fresh id) | yes | Lossless: includes snapshots, effects chains and attribution. |
| **FIR WAV** | no | yes | Minimum-phase impulse response, float WAV, 32768 taps by default (stereo if the channels differ). For convolution engines. |

A profile's **phase correction** is kept by `.rtprofile` and by FIR WAV (the impulse then starts its latency late, and
the file is stereo when left and right differ; above 96 kHz it is left out). Equalizer APO, REW and CamillaDSP exports
cannot hold it: they warn and write the EQ without it.

Tilt filters (T77) have no equivalent in Equalizer APO, REW or CamillaDSP: those exports write each one as the
equivalent shelf (a boost of the tilt's full gain) with half the gain taken off the preamp, which sounds identical and
imports back as that shelf. `.rtprofile` and FIR WAV keep the tilt as it is.

All codecs are checked against each format's published documentation and source and round-tripped through
Roomtone's own parsers. **None has been opened in Equalizer APO, REW or CamillaDSP themselves.**

---

## Effects (Audio Units and VST3)

Options → **Effects** (`more-effects.png`): per profile, two rows of effects, **before** and **after** the correction EQ.
Each effect has on/off, a mix control, move up/down, move before/after EQ, **Edit…** (the plug-in's own window or a
generic parameter list, opened only when you click), and remove. **Add effect** lists the installed effect Audio Units
(and VST3 effects once scanned, see below) grouped by manufacturer, Apple first. Third-party units are marked "runs isolated": they load out of process, so a
crashing plug-in can't take the app or your audio down.

- Chains are saved in the profile and follow it when the profile switches. The EQ switches first and the plug-ins
  follow a moment later.
- A plug-in that is no longer installed shows "Missing plug-in — settings kept".
- Effects add their own latency, shown in the menu. Bypassing a latent effect changes the timing slightly.

### VST3 effects

**Scan VST3** in the Effects tab looks in `~/Library/Audio/Plug-Ins/VST3` and `/Library/Audio/Plug-Ins/VST3`. Nothing is
scanned until you press it. Each plug-in is opened in a separate helper program, so one that crashes or hangs while
being scanned can't hurt Roomtone; it is listed under the button with the reason and left out. The effects found
appear in **Add effect** (and in the input-strip effect picker) marked "VST3, runs inside Roomtone". Press Scan VST3
again after installing a plug-in.

VST3 effects work like Audio Units in the chain: on/off, mix, reorder, **Edit…** (the plug-in's own window, or a
generic parameter list), remove, and their settings are saved in the profile.

- **A VST3 effect runs inside Roomtone, not isolated.** Roomtone test-runs each one in the helper before loading it,
  refuses plug-ins that fail there, and passes audio through unprocessed if an effect reports an error or produces
  invalid output. But a plug-in that crashes outright after it has loaded takes Roomtone with it, and your audio
  stops until you reopen the app. If you have the choice, the Audio Unit version of a plug-in is the safer one.
- If Roomtone quits while loading a VST3 effect or opening its window, that effect is switched off the next time and
  listed in the Effects tab with the reason. Its settings are kept. **Allow again** turns it back on.
- Mono and stereo effects only. No instruments, side-chain inputs, MIDI or VST3 preset files.
- To load other companies' plug-ins at all, Roomtone is signed so that macOS lets it load code signed by anyone
  (the "disable library validation" entitlement).

**Verified**: Audio Units only with Apple's built-in effects (AUNBandEQ, AUPeakLimiter, …) on virtual devices; third-party
Audio Units have never been loaded, AUv3 effects are untested. VST3: automated tests with a test plug-in, plus four
installed plug-ins (TONEX, THE SMOOTHER, LX480 Essentials, TONE3000) loaded, run on test noise and saved/restored
without sound. **Nobody has listened to a VST3 effect through Roomtone or used this part of the window in the running
app.** Commercial plug-ins may show licence dialogs on first load.

---

## Hear yourself (sidetone)

"Hear yourself" plays your microphone into your headphones **after its input effects** (T68): it is the **My
headphones** destination of the inputs in Options → **Microphones** (see [Input effects](#input-effects-a-separate-effect-path-per-input)),
switched from the menu. There is no separate, effect-less sidetone any more.

- **Menu switch on**: every input's "My headphones" send plays. If no input goes to your headphones yet, input 1 of
  the selected input device (or the channel your old sidetone used) gets one, at the old sidetone level (−20 dB unless
  you had changed it) and on your old sidetone output when it still exists; the inputs then start (microphone access
  and the headphone confirmation first).
- **Menu switch off**: the headphone sends are turned off; inputs going to other apps ("Roomtone Mic") keep
  running. Turning it on again brings back exactly those sends. The menu switch and the "My headphones" ticks in the
  Microphones tab always show the same state.
- Level, pan, effects and the headphone output/channels are set per input in the Microphones tab. Nothing starts by
  itself at launch.

Safety rules:

- **Refused outright** for built-in speakers, outputs named like speakers (HomePod, soundbar, Sonos, "TV", …) and
  Roomtone Output.
- **Any physical output needs your one-time confirmation** "I'm listening on headphones on …" per device and data
  source (`sidetone-confirm.png`, `menu-sidetone-confirm.png`). **Cancel** turns the switch back off.
- If the output changes to something not allowed (unplugging from the jack, a switch to speakers), the headphone send
  is **muted immediately** ("Muted: …" in the menu) and stays muted until you turn the inputs off and on again on
  headphones.
- Bluetooth headphones add 100–250 ms: hearing yourself over Bluetooth sounds like an echo. Use wired headphones.

Not carried over from the old sidetone: its fixed low cut (add a high-pass effect such as Apple's AUHipass to the
input instead) and its −6 dBFS safety limiter (add AUPeakLimiter if you want one).

> **Interfaces whose headphone jack mirrors the monitor outputs (the Scarlett 2i4: outputs 1–2) will play your
> microphone through the speakers too.** Roomtone can't detect this. Turn the monitors off before confirming.

Unverified on real headphones. Tested on virtual devices and with fakes only.

---

## Input effects (a separate effect path per input)

Options → Microphones (`more-monitoring-levels.png`, `more-monitoring-inputs.png`) shows the selected input device's
channels with **live level meters** as soon as the tab is open — before you set anything up. This only measures:
nothing is played, and the meters stop when you leave the tab. Without microphone access the tab says so and offers
**Allow Microphone Access…** (or **Open Microphone Settings** when it was turned off); with no input device connected it
says that too. The device menu marks your default input. Each input can then get its own
plug-ins, independent of the speaker correction. Typical uses: EQ and a compressor on a vocal mic you monitor in
headphones, a stereo keyboard on inputs 1–2 with its own reverb, a cleaned-up mic sent to other apps.

1. Pick the **input device** (its channels' levels show at once).
2. **Use inputs as**: **All mono** (one input per channel), **Stereo pairs** (1–2, 3–4, …), or **Add input** (mono or
   stereo) on free channels. An input's channel menu (e.g. "In 3 · mono") offers only channels no other input uses.
3. Per input: a name, In/Out meters, **Mute**, **Level** (before the effects), **Pan** (mono) or **Balance** (stereo,
   headphones only), and **Effects** (Audio Units, same editor as the Effects tab; an **On** switch bypasses them all).
4. **Goes to**: **Other apps (Roomtone Mic)** (only with the driver installed) and/or **My headphones** (an output
   device and channels, e.g. your interface's outputs 3–4, with its own level). The menu's **Hear yourself** switch
   turns all "My headphones" sends on or off ([Hear yourself](#hear-yourself-sidetone)).
5. Turn the device's inputs **On**. The status line says where they play; the latency per destination appears under
   each input ("6.0 ms → Headphones").

Mono plug-ins on mono strips: a mono strip runs its plug-ins in mono when they all support it; if one doesn't, the
strip runs them in "dual mono" (the mic feeds both sides, the left result is used) — you don't need to do anything.
A plug-in that only works in mono can't run on a stereo strip; it passes audio through unchanged.

Safety: built-in speakers and speaker-named outputs are **refused**, any other physical output is used only after you
confirm "I'm using headphones on this output" once (shared with Hear yourself), and a switch to speakers while running
**mutes** that destination. On the Scarlett 2i4 the headphone jack
mirrors the monitors (outputs 1–2): turn the monitors off before confirming. Input effects never start by themselves;
quitting stops them. Changes are saved immediately in `input-strips.json` (separate from your profiles) and applied
live while running.

Unverified on real interfaces and headphones; tested offline and on virtual devices only.

---

## Processed microphone (optional, needs the driver)

After installing the driver (`Driver/install.sh`, [first-run checklist step 6](first-run-checklist.md#6-optional-install-the-virtual-driver)),
Options → Microphones shows **Processed microphone**: pick the mic and channel, **Send to Roomtone Mic**, and add input
effects. Other apps then record "Roomtone Mic" with your processing applied.

- **Use for all apps** makes Roomtone Mic the system default input. Turning it off or quitting restores your
  previous input, and the next launch restores it after a crash.
- Apps set to a specific physical mic (an explicit choice in Zoom, a DAW) still get the raw mic. That is a macOS
  limit.
- While Roomtone isn't feeding it, Roomtone Mic delivers **silence**.
- The route doesn't restart itself at launch. Click Send again.
- "Roomtone Output" (the driver's other visible device) is **not used by the app yet**. Don't select it as your
  output. If it is the default output anyway, the menu shows a warning, correction refuses to start ("Pick your real
  output", with a button to Sound settings), and a running engine stops with the same message instead of correcting
  into it: the fallback path that would process audio sent there is not built.

The driver is built and tested offline only. It has never been installed on this Mac, so everything here is
unverified.

---

## Keyboard shortcuts and the Shortcuts app

**Keyboard shortcuts** work in any app: Options → Settings → **Keyboard shortcuts**. There are four: **Correction
on/off (bypass)** (corrected ↔ bypassed; "on" also restarts the correction if it stopped), **Bypass (A/B)** (the same
switch, but only while correction runs) **Next profile** (steps the current
output through your profiles) and **Hearing adjustment on/off**. None is set until you choose one. Click a field and press the keys: use ⌘, ⌥ or ⌃ with
a key, or a function key alone. Esc cancels, ⌫ clears. A shortcut already used by another of the four, or by another
app, is refused with a note. No special permission is needed.

**Shortcuts app** actions: *Toggle Correction*, *Set Correction* (on = corrected, off = bypassed; Roomtone keeps running — quit it to stop it), *Toggle Bypass*, *Set Profile* (for the
current output), *Get Current Profile* and *Toggle Hearing Adjustment*. Use them in shortcuts, Focus automations or from Spotlight. If Roomtone
isn't running, macOS starts it in the background first. The first time, open the menu and click **Continue** yourself
(macOS asks for System Audio Recording); until then the actions say so instead of starting it.

Both are new and not yet tried in the real app: if the actions don't show up in Shortcuts, rebuild the app with
Xcode installed (the bundle script needs Xcode's App Intents tool) and log out and in again.

---

## Troubleshooting

| Symptom | Likely cause / what to do |
|---|---|
| Card "Allow System Audio Recording" | Permission missing or denied. Click "Open Privacy Settings", switch Roomtone on under Screen & System Audio Recording → System Audio Recording Only, then "Try Again". Audio plays uncorrected meanwhile. |
| Permission was granted, now asked again after a rebuild | Ad-hoc signature changed. Allow again, or sign with a stable identity (README). |
| Switch on but it sounds identical, bypass does nothing | No profile assigned to this output/data source, or a bypass is on (rule or global). Check Options → Devices or `rtcal profile resolve`. Some sources may not be covered by the tap (hog mode, maybe DRM or AirPlay; see the coverage matrix in the checklist). |
| Doubled, phasey or comb-filtered sound | The original isn't muted. Quit Roomtone and report it: unexpected. |
| "Output device hogged" | Another app has exclusive access (Audirvana, Roon exclusive, some DAWs). Its audio can't be corrected. |
| Menu says "N apps not corrected" | Click the line: each app is listed with the reason and a fix (hog mode, a Multi-Output default). Apps playing to another output are listed separately ("Playing to other outputs") and aren't counted: switch the app to the corrected output, or make its output the Mac's output to correct it. |
| An app isn't corrected although correction is on | It probably plays to a different output (set in the app's own audio settings). Only the Mac's current output is corrected; the coverage list shows the app under "Playing to other outputs". |
| Menu says "Level may be reduced (compatibility tap)" | Roomtone fell back to its compatibility capture for this output (click the line for why). Correction works but may be a few dB quieter; turn the volume up, or quit and reopen Roomtone to retry. |
| Unsupported output device | A Multi-Output or aggregate device is the default. Taps can't nest aggregates. Pick a real device. |
| Wizard: sample rates differ | Set both devices to the same rate in Audio MIDI Setup. |
| Wizard: "No signal" | Wrong input channel (the app numbers from 1), no phantom power, mic cable. Use "Show live input level" and clap. |
| Wizard: measurement refused | See [Result](#reading-the-result). Usually clipping, the wrong channel, or too much background noise. |
| Fit leaves the bass below target | By design on small speakers: no boosting into the roll-off, boost caps of +3/+6 dB. |
| Fit ignores a deep dip | A null, deliberately not filled. Move the speaker or listening position, or average more positions. |
| Treble only roughly matches the target | By design: gentle cuts only above 300 Hz. Use `rtcal fit --transition none` if you really want full-band correction. |
| No sound at all | Quit Roomtone (see [If something goes wrong](first-run-checklist.md#if-something-goes-wrong)). |
| Headphone search "Offline" | No network. The cached list is shown. Retry later. |
| Mic missing after using the processed mic | Relaunch Roomtone, or choose your mic in System Settings → Sound → Input. |

**Updates and bug reports:** Options → Settings → **About** shows the version and links to **Check for updates…** (the
GitHub releases page), **Report an issue…** and **Roomtone on GitHub**. They open in your browser; Roomtone
never checks for updates or contacts GitHub by itself.

**Diagnostics:** Options → Settings → **Export diagnostics…** writes a JSON summary (devices, engine status, load
problems) you can attach to a bug report. **Data locations and full reset:** see the checklist's
[If something goes wrong](first-run-checklist.md#if-something-goes-wrong).

**Uninstalling:** Options → Settings → **Uninstall Roomtone…** removes the audio driver (administrator password),
settings and caches, and optionally moves your profiles and measurements to the Trash. Terminal route and the full
list of what Roomtone puts on your Mac: [README → Uninstalling](../README.md#uninstalling).
