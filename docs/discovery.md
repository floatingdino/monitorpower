# MonitorPower discovery pass (T30)

Research only. Nothing here is built or scheduled; the user picks what goes on the backlog. Sources were checked on
2026-11-30. Third-party pages are summarised in my own words with links. Forum posts are opinions, not studies.

**What was reviewed**

- Our side: README.md, BACKLOG.md (incl. T25–T28, T30, S04, S05 and the follow-ups), docs/user-guide.md, docs/app.md,
  docs/research.md, and the offscreen renders `dist/previews/menu.png`, `wizard-1-setup.png`, `wizard-2-level.png`,
  `wizard-3-measure.png`, `wizard-4-result.png`, `wizard-5-fit.png`, `wizard-7-verify.png`, `more-profiles.png` and
  `more-devices.png`. I also read a little code to check a few claims (noted where it matters).
- Other tools: REW, Sonarworks SoundID Reference, Dirac Live, HouseCurve, eqMac, Rogue Amoeba SoundSource 6,
  CamillaDSP/CamillaGUI, AutoEq (repo and web app), Peace/Equalizer APO, MathAudio Room EQ, and miniDSP-style
  workflows (REW alignment tool, MSO). docs/research.md §1 already compares them at a high level. This pass looks only
  for features and UI.

**Already exists or already on the backlog, so excluded:** per-pair profiles (T25), mic transfer calibration
(T26), per-input FX (T27), switching target without re-measuring and instant A/B between fitted targets (T28), the
live hardware verify and tap coverage matrix (T16), VST3 (S04), the processed mic (S05/T18), the right-channel PEQ
editor, the driver fallback output, AutoEq refit, L/R level match, suggested sweep settings, safe headroom
(preamp + limiter), per-device and per-data-source auto-switching, and AU effects.

---

## Top 5 recommendation

These five give the most trust and ease for the least work, and none of them adds a concept the user has to learn.
The pattern is to make the existing flow honest and easy to judge before adding capability.

1. **Loudness-matched A/B (bypass that compensates the preamp).** Effort S. Today "Bypass (compare)" is
   bit-transparent, so with the sample profile's −7 dB preamp the uncorrected sound is 7 dB *louder*. Every A/B is
   then biased towards "off". That one flaw can make a good correction lose the comparison.
2. **Honest scoring and an explanation of the result.** Effort S. Verify and the Fit numbers count bands the
   fitter deliberately leaves alone. The preview reads "Fail — 4 octave bands", and two of those bands are below the
   speaker's roll-off and outside the shaded trusted range. The Fit step shows 5.63 → 5.02 dB RMS because the
   unreachable bass shelf dominates the error. Users will read both as "it didn't work".
3. **First-run setup assistant.** Effort S–M. It asks "What are you correcting? Speakers with a measurement mic /
   headphones / no mic yet", checks readiness (permissions, sample rates, interface present), and then opens the right
   flow. Today the first contact is an on/off switch that does nothing audible until a profile exists.
4. **Guided multi-position measurement.** Effort M. Show a position map, overlay each position's curve as it
   lands, check how consistent the positions are, and let the user redo or drop a position. Dirac and SoundID both
   treat placement guidance as core. Our Measure step is a sentence and a button.
5. **Preference trims on top of the correction ("tone").** Effort S–M. Bass and treble tilt sliders in the menu,
   applied live as two shelves on top of the fitted EQ, with no refit. Users don't all like the same bass and treble
   balance. That is the reason AutoEq's web app, SoundID's custom target and Dirac's curve editor all exist. T28
   (re-fit to another target) is the heavyweight version of this. Trims are the five-second version.

---

## (a) Ranked shortlist

Effort: **S** ≈ a day or two for one agent, **M** ≈ up to a week, **L** = more than that or needs hardware/research.
Fit means fit with the product goal "simple, universal, slot-in".

### 1. Loudness-matched A/B — S

- **What.** While bypassed, apply the profile's preamp (or the measured mean level change over 200 Hz–2 kHz) as a
  plain gain, so on and off play at the same loudness. Optionally add a "blind A/B" mode that hides which is which and
  shows the answers at the end.
- **Why.** `EQRenderer` documents bypass as bit-transparent (`Sources/MPEngine/EQRenderer.swift`). Profiles carry
  −7 dB preamps (`more-profiles.png`), so "off" is much louder. Level matching before any on/off comparison is
  standard advice, because louder reliably wins casual comparisons
  ([Headphonesty room-correction listening guide](https://www.headphonesty.com/2026/01/songs-test-room-correction-system-sound/),
  [Audiogon level-matching thread](https://forum.audiogon.com/discussions/experiment-level-matching-frequencies)).
  Several "room correction sounds worse" reports in forums trace back to unmatched comparisons or to over-correction
  ([AV Nirvana](https://www.avnirvana.com/threads/why-i-caution-against-the-use-of-rew-or-similar-to-calculate-correction-filters-above-transition.3859)).
- **Fit.** Excellent. It is invisible, needs no new controls, and the toggle stays where it is.
- **Dependencies and risks.** EQRenderer bypass ramp (MPEngine). The default should be "matched", with a setting for
  true bit-transparent bypass. The bypass label should say "level-matched".

### 2. Honest scoring and an explanation of the result — S

- **What.**
  - Verify and the Fit RMS figures assess only the band the fitter is *allowed* to correct (the trusted range, minus
    the protected roll-off region and nulls that were deliberately skipped). Those bands are listed as "left alone by
    design", never as "fail".
  - Shade the roll-off and null regions on the plots, and give a one-line reason for each.
  - Give a plain summary of the change, e.g. "bass peak at 50 Hz tamed by 4 dB; dip at 120 Hz left alone (room null —
    try moving the speaker)".
- **Why.** In the previews, `wizard-7-verify.png` fails on 15.6 Hz and 31.2 Hz. The trusted range starts at 20 Hz
  and the fitter refuses to boost below 41 Hz by design. `wizard-5-fit.png` shows 5.63 → 5.02 dB RMS, which
  undersells a fit whose own warnings explain the residual. Dirac and REW both say plainly that narrow nulls aren't
  corrected
  ([Audioholics interview with Dirac](https://www.audioholics.com/editorials/room-acoustics/dirac-room-correction-interview),
  [REW EQ window help](https://www.roomeqwizard.com/help/help/html/eqwindow.html)), but neither scores the user against
  them.
- **Fit.** Excellent. It explains rather than adds.
- **Dependencies and risks.** Needs FitResult to expose its protected/skipped regions (MPFit already computes them
  for its warnings), plus the verify logic in MPAppKit/mpcal. Conformance tests use their own criteria and should
  stay unchanged.

### 3. First-run setup assistant — S–M

- **What.**
  - A three-question sheet on first launch: speakers or headphones; whether you have a measurement mic and interface;
    which output you use.
  - It routes to the Measure wizard, the Headphones library, or "no mic yet": AutoEq for headphones, or a
    recommended-mic note and a plain "correction is off until you measure" message.
  - A readiness checklist: System Audio Recording and Microphone permission state, matching sample rates, a
    hog-mode/aggregate default output warning, and whether the cal file is loaded.
- **Why.**
  - Today the first contact is the on/off switch and a permission card (docs/app.md). With no profile the switch
    changes nothing audible ("Correction on but sounds identical" is in our own troubleshooting table).
  - SoundID's Measure app is an explicitly staged process with a setup stage before any sound plays
    ([Sonarworks support](https://support.sonarworks.com/hc/en-us/articles/360020113139)).
  - SoundSource groups the setup per device in one "Quick Config"
    ([SoundSource 6 announcement](https://weblog.rogueamoeba.com/2025/12/04/soundsource-6-is-here/)).
- **Fit.** Core to "simple".
- **Dependencies and risks.** The permission flow (T24 learnings: an explicit TCC request may be needed). Keep it
  skippable. It must not play sound or prompt for permissions on its own.

### 4. Guided multi-position measurement — M

- **What.**
  - On the Measure step: a top-down diagram of the listening position with numbered mic spots (centre first, then
    around it at the recommended 30–50 cm spacing). Optionally an ear-height and pointing hint, and a reminder about
    the mic angle that matches the cal file (0° or 90°).
  - Each finished position's curve is overlaid live.
  - A consistency check per position ("position 3 differs by 8 dB at 70 Hz — normal for bass; above 1 kHz it differs
    by 6 dB, so check the mic is pointing the same way").
  - Redo or drop a position. A "measure centre only" quick mode.
- **Why.**
  - Dirac relies on several positions and gives spacing rules (too tight over-corrects, too wide blurs)
    ([Dirac help desk: how many positions](https://helpdesk.dirac.com/de/dirac-room-correction/How-many-positions-do-I-need-to-measure-a82),
    [order of positions](https://helpdesk.dirac.com/en/dirac-room-correction/In-what-order-should-I-measure-the-positions-cbe)).
  - SoundID uses a fixed pattern of 37 points with mic-location tracking
    ([Sonarworks support](https://support.sonarworks.com/hc/en-us/articles/360020113139)).
  - MathAudio asks for points spread evenly over the listening area
    ([MathAudio Room EQ](https://mathaudio.com/room-eq.htm)).
  - Our `wizard-3-measure.png` is one sentence and a button, with no plot of what was captured.
- **Fit.** Good. It is guidance, not more settings.
- **Dependencies and risks.** Wizard model and views only. The averaging already exists. Per-position responses must
  be kept (they are averaged now). Mic-location tracking as SoundID does it is out of scope (patented, and complex).

### 5. Preference trims ("tone") on top of the correction — S–M

- **What.** Two sliders in the menu (and in Profiles): *Bass* (low shelf, ±6 dB around 105 Hz) and *Treble* (high
  shelf or tilt, ±3 dB). They are applied live as extra biquads after the fitted EQ, stored per profile, and preamp
  and headroom are recomputed. A "reset" link puts them back to the target.
- **Why.**
  - AutoEq's web app exists largely so people can add bass boost or tilt to taste
    ([head-fi thread](https://www.head-fi.org/threads/autoeq-app-is-a-web-application-for-equalizing-headphones-the-easy-way.968185)).
  - SoundID's Custom Target lets you shape the goal with EQ and limit the corrected range
    ([Sonarworks target options](https://www.sonarworks.com/blog/learn/what-are-the-target-curve-options-available-in-soundid-reference)).
  - Dirac's target editor is drag-a-node
    ([Marantz Dirac manual](https://manuals.marantz.com/DiracLiveRC/ALL/EN/DRDZSYdgbiqwvc.php)).
  - Our bass/tilt sliders exist only in the wizard Setup, before measuring, and changing them means a new fit.
- **Fit.** Very good. Two familiar controls, no re-measure.
- **Dependencies and risks.** Profile model (a trim field), EQRenderer program build, preamp recompute (MPFit
  headroom helper). It overlaps T28 conceptually. Keep it as a layer, not a retarget, so it also works for imported
  profiles. On small monitors, bass trim must respect the roll-off protection (cap or warn).

### 6. Keyboard shortcuts and Shortcuts.app actions — S

- **What.**
  - User-configurable global hotkeys for correction on/off, bypass (A/B) and next profile.
  - App Intents ("Set MonitorPower profile", "Toggle correction", "Get current profile") for Shortcuts, Focus filters
    and automation.
- **Why.**
  - SoundSource 6 added keyboard device switching and Shortcuts actions
    ([announcement](https://weblog.rogueamoeba.com/2025/12/04/soundsource-6-is-here/)).
  - Peace makes hotkeys per configuration a headline feature
    ([Peace wiki](https://sourceforge.net/p/peace-equalizer-apo-extension/wiki/How%20to%20use%20Peace)).
  - A/B by ear works much better with a key than with a menu that closes.
- **Fit.** Very good for slot-in: control without opening anything.
- **Dependencies and risks.** Global hotkeys need either a Carbon `RegisterEventHotKey` or an Accessibility
  permission. Prefer the former (no permission). App Intents need the bundled .app (already the case).

### 7. Measurement history and before/after overlays — M

- **What.**
  - Keep every measurement (date, mic, positions, quality) per output.
  - The plots can overlay any two, e.g. "last month vs today" or "before vs after moving the speaker".
  - A drift note when a re-measure differs from the profile's snapshot by more than 3 dB in the corrected band.
- **Why.**
  - REW and HouseCurve both rely on overlays and averaging of stored measurements
    ([HouseCurve on the App Store](https://apps.apple.com/us/app/housecurve/id1470695018)).
  - Moving furniture or speakers silently invalidates a room profile.
  - It also helps T28: a stored measurement becomes a first-class object.
- **Fit.** Good if kept to "History" in Profiles.
- **Dependencies and risks.** It builds on `Profile.measurements` and T28's storage guarantee. Storage size is small
  (log-grid curves, not WAVs).

### 8. Moving-mic measurement (pink-noise RTA average) — M

- **What.** An alternative to stepped positions. Play continuous pink noise (or a periodic sweep) at the checked level
  while the user slowly moves the mic around the listening area for 20–30 s, with a live averaged spectrum and a
  progress ring. The result goes into the same Result/Fit steps.
- **Why.** HouseCurve 6 added moving-mic measurement as its biggest change: an area average just by walking the mic
  around ([developer's Roon forum thread](https://community.roonlabs.com/t/room-correction-using-your-iphone-and-housecurve/217335?page=28)).
  It is faster and less fiddly than nine numbered spots for a home user.
- **Fit.** Good for "simple". It is one take instead of N.
- **Dependencies and risks.** New analysis path in MPMeasure (RTA averaging with a loopback/reference spectrum).
  There is no phase or IR, so delay and quality reports differ. The noise and SNR logic (T19) needs a counterpart.
  Simulator support in MPSim is needed for tests.

### 9. "No measurement mic" path: iPhone mic via Continuity — M (research spike first)

- **What.** Let the wizard use an iPhone's microphone (macOS Continuity Camera exposes it as an input) with a generic
  per-model calibration. The verdict text is honest about reduced accuracy.
- **Why.** HouseCurve's whole premise is that a phone mic is good enough for room bass correction
  ([HouseCurve download page](https://housecurve.com/download)). "Universal" includes people without an EMM-6.
  T26 (mic transfer calibration) could produce the per-phone cal from a reference mic.
- **Fit.** Strong for "universal". Risk to "simple" if accuracy surprises users.
- **Dependencies and risks.** Unknown whether the Continuity mic path applies voice processing or AGC (which would
  ruin sweeps), and its latency and clock behaviour are unknown. A spike must measure this first. Depends on T26 for
  calibration.

### 10. Chart accessibility and readability — S

- **What.**
  - VoiceOver descriptions for every plot (Swift Charts `accessibilityChartDescriptor`, or a text summary such as
    "measured peaks +6 dB at 50 Hz, dips −7 dB at 120 Hz").
  - Audio Graph support.
  - A colour-blind-safe palette with distinct dash patterns for every series (in `wizard-7-verify.png`, Predicted and
    Verified overlap exactly).
  - A smoothing selector (1/3 oct, 1/6 oct, psychoacoustic) for display.
  - Larger hit targets in the PEQ table.
- **Why.** Only nine accessibility modifiers exist in `Sources/MPAppKit`. The product is chart-driven, so a VoiceOver
  user currently gets nothing from the core screens. REW users rely on variable/psychoacoustic smoothing to read
  in-room curves ([AV Nirvana smoothing thread](https://www.avnirvana.com/threads/which-smoothing-to-use-before-autoeq.17339/)).
- **Fit.** Good. No new concepts.
- **Dependencies and risks.** MPAppKit views only. Previews need regenerating.

### 11. Auto-bypass or exclusion during calls — M

- **What.** Detect call apps (FaceTime, Zoom, Teams, Meet in a browser, or any process using voice-processing I/O)
  and either exclude them from the tap or bypass correction while a call is active. It is shown in the menu as
  "Paused for call".
- **Why.**
  - The README lists "Excluding call apps from the tap" as not built, but there is no backlog row.
  - MacEQ treats it as a robustness feature (docs/research.md).
  - Bluetooth headsets drop to the hands-free profile during calls, so a music EQ applied to call audio sounds wrong.
  - eqMac's tracker shows device-switch and sleep issues as the most common complaints
    ([eqMac issues](https://www.github.com/bitgapp/eqMac/issues)).
- **Fit.** Good. It is invisible when it works.
- **Dependencies and risks.** Tap exclusion lists (CATapDescription by process) need T16 live verification first.
  Detecting "in a call" reliably is heuristic.

### 12. Coverage indicator ("what isn't being corrected") — S–M

- **What.** A menu line and a popover listing audio-producing processes that bypass correction: hog-mode apps, apps
  excluded by #11, and an aggregate/multi-output default. Each has a one-line fix.
- **Why.** Our troubleshooting table already lists these silent failure modes. SoundSource shows a per-app "recent
  noise" indicator for the same reason ([announcement](https://weblog.rogueamoeba.com/2025/12/04/soundsource-6-is-here/)).
  "Universal" is the product promise, and the UI should say when it isn't being met.
- **Fit.** Good.
- **Dependencies and risks.** Needs the T16 coverage matrix to know what is detectable. Process audio-activity
  properties exist on macOS 14.2+.

### 13. Per-channel trims: level, delay, polarity — S–M

- **What.** Small per-channel controls in a profile: level (±6 dB), delay (0–10 ms) and polarity. They can be
  pre-filled from the wizard's loopback-referenced distances, so off-centre desks get a centred image.
- **Why.** The wizard already measures mic distance per speaker against the loopback but throws the delay away.
  Desk setups are often asymmetric. Every miniDSP/REW workflow starts with alignment
  ([AV Nirvana time-alignment thread](https://www.avnirvana.com/threads/time-alignment-tool-question.9079/latest)).
  The level part partly exists (L/R level match). Delay and polarity don't.
- **Fit.** Moderate. Keep it inside the L/R flow, defaulted from measurements.
- **Dependencies and risks.** EQRenderer needs a per-channel delay line (realtime-safe, allocation-free). Profile
  model and codecs (EAPO `Delay:`, CamillaDSP Delay are currently skipped on import).

### 14. Volume-dependent loudness compensation — M

- **What.** An optional equal-loudness bass/treble lift that grows as the output device's volume goes down
  (reference level set once, e.g. "I master at this volume"). It reads the device volume scalar and never changes it.
- **Why.** CamillaDSP ships a loudness filter tied to its volume control
  ([CamillaDSP](https://www.github.com/HEnquist/camilladsp)). Hearing-compensation EQ apps exist for macOS
  ([EQer](https://www.gingerbeardman.com/apps/eqer/)). Home listening at low level is where a corrected but thin
  sound gets noticed.
- **Fit.** Moderate. It is "set once", but it is an extra concept.
- **Dependencies and risks.** Device volume-change listener (MPAudio). Some devices have no software volume.
  Glitch-free program updates exist.

### 15. Output ceiling and hearing-safety cap for headphones — S

- **What.** A per-profile maximum output level (in dBFS after correction, using the existing limiter), with a
  "headphone safety" preset.
- **Why.** SoundSource 6 added a per-device maximum volume to protect hearing
  ([announcement](https://weblog.rogueamoeba.com/2025/12/04/soundsource-6-is-here/)). AutoEq headphone profiles can
  carry +12 dB boosts. The limiter is already present at −0.3 dBFS.
- **Fit.** Good. It is a single control.
- **Dependencies and risks.** The limiter threshold must become per-profile. This is not true SPL limiting (the
  device volume is downstream).

### 16. Shareable calibration report — S

- **What.** "Export report…" writes one HTML (or PDF) page per profile: the measured, target, predicted and verified
  plots; filters; mic and cal; positions; quality verdict; date. It can be attached to a forum post or kept with the
  setup.
- **Why.** Forum help threads (AV Nirvana, Roon community) revolve around posting graphs and settings. REW users
  export images by hand. It also gives the user a record before changing the room.
- **Fit.** Neutral to good (one button).
- **Dependencies and risks.** It reuses the PreviewRenderer image pipeline. Strip the user's file paths from the
  report.

### 17. Subwoofer (2.1) integration — L

- **What.** Measure the sub and the mains separately, then suggest a crossover (HP for mains and LP for the sub, if
  the sub is on its own output channel), sub delay and polarity for the best sum at the listening area, and EQ for the
  summed response.
- **Why.** It is the core job of miniDSP/REW/MSO workflows, and forum users find MSO hard to use
  ([Audioholics MSO beginners thread](https://forums.audioholics.com/forums/threads/mso-multi-sub-optimizer-beginners-thread.115836/post-1458922)).
  A simple guided version would be distinctive.
- **Fit.** Weak to moderate. Many home Macs don't have a separately addressable sub, and the sub's own amp controls
  are outside our reach.
- **Dependencies and risks.** It needs T25-style per-channel routing, #13 delay, and crossover filter types in the
  engine and codecs. Optimisation across positions is research-heavy. Defer until T25 lands.

---

## (b) Considered and rejected

| Idea | Seen in | Why not |
|---|---|---|
| Per-app EQ / per-app volume | SoundSource, eqMac, FineTune | Calibration is a property of the output, not the app. It adds a second axis of profiles and conflicts with "universal". SoundSource already does it well. |
| Full-band FIR / mixed-phase "impulse response" correction | Dirac, HouseCurve FIR, REW inversion | Adds latency (bad for video sync, impossible for sidetone). Above-transition correction is widely cautioned against ([AV Nirvana](https://www.avnirvana.com/threads/why-i-caution-against-the-use-of-rew-or-similar-to-calculate-correction-filters-above-transition.3859)). FIR WAV export already serves those who want it. |
| Waterfalls, RT60, spectrograms, distortion plots | REW | Analysis tooling, not correction. REW is free and better at it. Our export formats let advanced users go there. |
| Free-form target curve node editor | Dirac, SoundID custom target | Preference trims (#5) plus target import cover ~90% of the need with two controls. Revisit after T28 if users ask. |
| Translation check / simulating other playback devices | SoundID Reference | A mixing-engineer feature, out of scope for home calibration. |
| 10/31-band graphic EQ | eqMac, Peace | Duplicates the PEQ editor with a worse model. Tone trims serve casual users. |
| Headphone crossfeed and virtualisation built in | Various | AU effects already host crossfeed plug-ins. Building one adds no calibration value. |
| Grouped/multi-output playback, AirPlay groups | SoundSource 6 | Taps cannot nest aggregates (our own constraint). It is a different product. |
| Mic-location tracking with locating signals | SoundID (patented) | Complex, patent risk. A position map (#4) gets most of the benefit. |
| Cloud sync and online profile sharing | — | Leaves the machine and needs an account. Export/import already covers moving profiles. |
| Mobile companion app for remote control while measuring | Dirac apps | Large surface for a convenience. Keyboard shortcuts plus a bigger "Measure" hotkey cover standing at the mic. |

---

## (c) Proposed backlog rows (not added to BACKLOG.md)

IDs start at T31, so they won't collide with T29 (mentioned as reserved but not yet in the table).

| ID | Status | Deps | Owns | Task |
|---|---|---|---|---|
| T31 | proposed | T12 | `Sources/MPEngine`, `Sources/MPAppKit` | Loudness-matched bypass: while bypassed, apply the active program's preamp (or its measured mean 200 Hz–2 kHz level change) as a ramped gain so on/off compare at equal loudness. Default on, setting for bit-transparent bypass, label "level-matched". Optional blind A/B mode (hidden labels, reveal after N trials). Tests: rendered RMS on/off within 0.5 dB on pink noise for a −7 dB preamp profile; ramp stays click-free. |
| T32 | proposed | T21 | `Sources/MPFit`, `Sources/MPAppKit`, `Sources/mpcal` | Honest scoring: expose protected roll-off and skipped-null regions from `FitResult`. Fit RMS and verify pass/fail assess only the correctable band (trusted range minus protected regions); other octaves are "left alone by design". Shade these regions on the plots with one-line reasons, plus a plain-language change summary (largest peaks tamed, dips left alone). `mpcal fit/verify` JSON gains the same fields. Conformance criteria unchanged. |
| T33 | proposed | T14, T24 | `Sources/MPAppKit` | First-run setup assistant: three questions (speakers or headphones / measurement mic available / which output), routes to Measure, Headphones or a "no mic yet" page. Readiness checklist (System Audio Recording + Microphone state, sample-rate match, hog/aggregate default output, cal file). Skippable, plays nothing, never prompts by itself. Preview renders + view-model tests. |
| T34 | proposed | T14 | `Sources/MPAppKit`, `Sources/MPMeasure` | Guided multi-position measurement: position map (centre first, 30–50 cm spacing, mic-angle reminder matching the cal orientation), live overlay of each position, per-position consistency check (flag >6 dB spread above 1 kHz), redo or drop a position, "centre only" quick mode. Keep per-position responses in the profile snapshot. |
| T35 | proposed | T12, T09 | `Sources/MPProfile`, `Sources/MPEngine`, `Sources/MPAppKit` | Preference trims: per-profile bass (low shelf ±6 dB) and treble (high shelf/tilt ±3 dB) applied after the fitted EQ, live from the menu and the Profiles editor; preamp/headroom recomputed; bass trim capped by the roll-off protection region; reset to target. Works for imported profiles too. Exported as extra filters. |
| T36 | proposed | T14 | `Sources/MPAppKit`, `Sources/MonitorPowerApp` | Global hotkeys (Carbon hot keys, no Accessibility permission) for correction on/off, bypass and next profile; App Intents for Shortcuts (toggle correction, set/get profile, toggle bypass). |
| T37 | proposed | T28 | `Sources/MPProfile`, `Sources/MPAppKit` | Measurement history per output: keep every saved measurement (date, mic, positions, quality), overlay any two on the plots, drift warning when a re-measure differs from the profile snapshot by >3 dB in the corrected band. |
| T38 | proposed | T19, T08 | `Sources/MPMeasure`, `Sources/MPSim`, `Sources/MPAppKit` | Moving-mic measurement: continuous pink noise at the checked level, a 20–30 s averaged RTA referenced to the loopback/played spectrum while the user moves the mic, live spectrum + progress, SNR/quality counterpart to T19, result feeds Result/Fit. Simulator support for tests. |
| T39 | proposed (spike first) | T26 | `docs/`, then `Sources/MPAudio`, `Sources/MPCurves` | iPhone-as-mic spike: check whether a Continuity iPhone microphone input is free of voice processing/AGC, its latency and clock behaviour, and the accuracy of a T26-derived calibration. Go/no-go report; if go, wizard support with an accuracy notice. |
| T40 | proposed | T14 | `Sources/MPAppKit` | Chart accessibility: VoiceOver chart descriptors and text summaries for every plot, Audio Graph support, colour-blind-safe palette with distinct dashes for every series, display smoothing selector (1/3, 1/6, psychoacoustic), larger PEQ table hit targets. Regenerate previews. |
| T41 | proposed | T16 | `Sources/MPEngine`, `Sources/MPAudio`, `Sources/MPAppKit` | Calls: detect active call apps / voice-processing clients; either exclude them from the tap or bypass correction while a call is active ("Paused for call" in the menu); user setting. Needs live tap verification first. |
| T42 | proposed | T16 | `Sources/MPAudio`, `Sources/MPAppKit` | Coverage indicator: menu line and popover listing audio-producing processes not being corrected (hog mode, excluded, unsupported default output), each with a fix. |
| T43 | proposed | T12, T23 | `Sources/MPEngine`, `Sources/MPProfile`, `Sources/MPAppKit` | Per-channel level, delay (0–10 ms) and polarity trims in a profile, pre-filled from the L/R wizard's loopback-referenced distances; realtime-safe delay line; EAPO `Delay:` / CamillaDSP Delay import and export instead of skipping. |
| T44 | proposed | T12 | `Sources/MPEngine`, `Sources/MPAudio`, `Sources/MPAppKit` | Optional volume-dependent loudness compensation: reads (never sets) the output device volume, applies an equal-loudness shelf pair that grows below a user-set reference volume; glitch-free updates. |
| T45 | proposed | T12 | `Sources/MPEngine`, `Sources/MPProfile`, `Sources/MPAppKit` | Per-profile output ceiling (limiter threshold) with a "headphone safety" preset. |
| T46 | proposed | T14 | `Sources/MPAppKit` | "Export report…": one self-contained HTML page per profile (plots, filters, mic/cal, positions, quality, verify), with no user file paths. |
| T47 | proposed (after T25) | T25, T43 | TBD | 2.1 subwoofer integration: separate sub/mains measurement, suggested crossover, sub delay/polarity for the best summed response across positions, summed EQ. Research first. |
