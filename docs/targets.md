# MonitorPower's own target curves (T78)

MonitorPower ships seven target curves that it owns outright. None is digitised from, copied from or fitted to a
published target. Each is **computed** from physical models of the room, the loudspeaker, the head, the outer ear
and the ear canal, using parameters taken from published measurements of those things. The models are in
`Sources/MPCurves/AcousticModels.swift` and the curves in `Sources/MPCurves/ModelledTargets.swift`. The sources for
every number are in [target-research.md](target-research.md).

Why: no well-known target is openly licensed (Harman, ISO 11904-2, Rtings, Crinacle, SoundGuys, the 5128 DF
curves). AutoEq's code is MIT, but the Harman CSVs it carries are third-party data its licence cannot relicense
(target-research.md §5). These curves replace the two Harman CSVs that earlier builds bundled (removed in T79).

| Id | Name | For | What it models |
|---|---|---|---|
| `room.mp-near-field` | MonitorPower near-field | Speakers | A neutral two-way monitor 1 m away in a small treated room |
| `room.mp-far-field` | MonitorPower far-field | Speakers | A neutral loudspeaker 2.7 m away in a furnished living room |
| `headphone.mp-over-ear` | MonitorPower over-ear | Over-ear | Speakers-in-a-room at the eardrum, plus the modest extra bass listeners prefer |
| `headphone.mp-flat-diffuse` | MonitorPower perceptually flat (diffuse field) | Over-ear | Eardrum response to sound from every direction: the classic neutral reference |
| `headphone.mp-flat-room` | MonitorPower perceptually flat (speakers in a room) | Over-ear | Eardrum response to a neutral stereo pair in a typical room |
| `headphone.mp-in-ear` | MonitorPower in-ear | In-ear | Speakers-in-a-room at the eardrum, plus a larger bass lift for sealed IEMs |
| `headphone.mp-flat-room-in-ear` | MonitorPower perceptually flat in-ear (speakers in a room) | In-ear | Same eardrum pressure as the over-ear version |

![MonitorPower targets, with the Harman curves dashed for comparison](targets.svg)

Solid lines are MonitorPower's targets. Dashed lines are for comparison only: the built-in parametric Harman-style
in-room approximation, and the Harman over-ear 2018 and in-ear 2019 curves (AutoEq's CSVs, normalised at 1 kHz and
clipped at −15 dB). The Harman CSVs are no longer bundled (T79); `scripts/plot-targets.py` downloads them to a local
cache when it redraws the chart.

Levels relative to 1 kHz, dB (from the shipped tables):

| Hz | near-field | far-field | over-ear | flat (diffuse) | flat (room) | in-ear |
|---:|---:|---:|---:|---:|---:|---:|
| 20 | +4.2 | +7.5 | +5.4 | −3.6 | +4.0 | +7.8 |
| 50 | +4.0 | +6.8 | +4.5 | −3.6 | +3.3 | +6.5 |
| 100 | +3.5 | +5.0 | +2.3 | −3.6 | +1.5 | +3.6 |
| 200 | +2.0 | +3.2 | 0 | −3.5 | −0.3 | +0.5 |
| 500 | +0.6 | +1.4 | −1.2 | −2.7 | −1.2 | −1.1 |
| 1k | 0 | 0 | 0 | 0 | 0 | 0 |
| 2k | −0.5 | −0.9 | +6.1 | +7.1 | +6.1 | +6.1 |
| 3k | −0.2 | −0.3 | +11.0 | +11.4 | +11.0 | +11.0 |
| 5k | −0.1 | −0.3 | +7.4 | +7.6 | +7.4 | +7.3 |
| 8k | −0.5 | −1.0 | +4.8 | +5.9 | +4.9 | +4.8 |
| 10k | −0.8 | −1.7 | +3.4 | +5.1 | +3.4 | +3.4 |
| 16k | −1.8 | −4.2 | −4.4 | −0.1 | −4.3 | −4.4 |
| 20k | −2.2 | −5.6 | −9.0 | −3.3 | −9.0 | −9.0 |

## Loudspeaker targets: what a good speaker measures in your room

A room target is the steady-state response a calibration microphone sees at the listening position when the
*loudspeaker* is right: flat on axis, with smoothly rising directivity. Correcting towards it fixes the speaker and
the room's coloration without trying to cancel the room's natural, audible spectrum.

1. **Directivity.** A two-way speaker is two baffled pistons: a 6.5" woofer (radius 65 mm) below a 2 kHz crossover,
   a dome (effective radius 10 mm) above it. A piston's directivity factor is `Q = (ka)²/(1 − J₁(2ka)/ka)` (Kinsler
   et al.). A 4π→2π transition models the baffle (half-width 11 cm). Powers add through a power-complementary
   4th-order crossover. Result: DI ≈ 0 dB at 40 Hz, ≈ 5.5 dB at 2 kHz, ≈ 8 dB at 16 kHz. That matches typical
   two-way monitors (target-research.md §1).
2. **Room.** Barron & Lee's revised theory: direct energy `100/r²` plus reflected energy
   `(31200·T/V)·e^(−0.04r/T)·W(f)`. Here `W = boundary gain / Q` is the radiated power of a speaker that is flat on
   axis. Unlike plain Hopkins–Stryker, the reflected level falls with distance, as it does in real small rooms.
3. **Low frequency.** Two effects lift the bass, with no "preference" knob. The reverberation time rises below
   about 150 Hz (RT ratio 1.0 treated, 1.4 typical). Waterhouse's image-source power gain applies near the wall
   behind the speaker: `Σ sinc(k·d)` over the source and its images, → 2× (+3 dB) at low frequency. The gain is
   averaged over placements with the wall distance scaled by 0.5–1.5. That keeps the low-frequency gain, which is
   the same for every placement, and drops the interference ripples above it. Those ripples belong to one exact
   placement: a target that encoded them would make the fitter build a bump at, say, 280 Hz.

| Parameter | Near-field | Far-field | Source (target-research.md) |
|---|---|---|---|
| Distance | 1.0 m | 2.7 m | ≈ critical distance vs. well beyond it |
| Volume | 40 m³ | 50 m³ | domestic 30–80 m³ |
| RT60 mid / low | 0.30 / 0.30 s | 0.40 / 0.55 s | Díaz & Pedrero; BS.1116 |
| Wall behind speaker | 0.4 m | 0.7 m | Allison; typical placement |

Checks against the derived ranges: the far-field tilt is −0.5 dB/oct to 10 kHz and −1.05 dB/oct to 16 kHz
(derived −0.5 to −1.0). The near-field tilt is −0.3 dB/oct (0 to −0.4). The low-frequency rise below 100 Hz is
+5 dB far and +3.4 dB near (+3 to +6 and +2 to +4).

## Headphone targets: the pressure at the eardrum

Headphone rigs measure at (a simulator of) the eardrum, the drum reference point (DRP). A headphone sounds like a
given sound field if it produces the same eardrum pressure as that field. The eardrum model chains three physical
stages:

1. **Head: a rigid sphere** (radius 8.75 cm) in a plane wave, from Rayleigh's series as in Duda & Martens:
   `H = (1/μ²) Σ (−i)^{m−1}(2m+1) P_m(cos θ)/h_m'(μ)`. The ear sits at 100° from the front. For the diffuse field
   we use the closed form derived for this project, `|H|²_DF = (1/μ⁴) Σ (2m+1)/|h_m'(μ)|²`. It follows from
   Legendre orthogonality, rises from 0 to +3 dB, and agrees with a numerical angular average to 0.01 dB (unit
   test).
2. **Pinna and concha: damped resonators** acting on the blocked-entrance pressure. Concha mode at 5 kHz, Q 2,
   +8.3 dB. Smaller direction-averaged pinna modes at 12 kHz, Q 3, +1.9 dB. After Shaw & Teranishi; Shaw 1974.
3. **Ear canal: a uniform transmission line** 25 mm long, 7.4 mm across. Its opening's radiation impedance makes
   it a Thévenin source; it is terminated by the eardrum, modelled as a resistance of 3·ρc/S plus a 0.6 cm³
   compliance. The quarter-wave resonance lands at 2.7 kHz with +11 dB of canal gain (Wiener & Ross; Shaw).

Ears differ in size. Each target is the **power average over five listeners**, whose head, pinna and canal are
scaled by 0.88, 0.94, 1, 1.06 and 1.12. This makes the curve a population target and smooths the 8–16 kHz region,
where one ear's resonances are sharp and the published data spread ±5 dB. Finally the curves are power-smoothed
(1/48 octave in the bass, widening to 1/3 octave from 10 kHz) and normalised to 0 dB at 1 kHz.

Checks against published human data (used only to check the model, never to fit it): diffuse-field peak +11.4 dB
re 1 kHz at about 3 kHz (published ≈ +12 dB at 2.5–3 kHz); diffuse field at 10 kHz +5.1 dB (published +0.5 to
+5.5 dB).

### The sound fields

- **Diffuse field** (`mp-flat-diffuse`): sound from every direction equally. This is Theile's (1986) argument for
  neutral headphones: hearing judges timbre relative to the diffuse field, so a DF-flat headphone sounds
  uncoloured.
- **Speakers in a room** (`mp-flat-room`, and the base of the preference targets): the far-field room model at the
  eardrum. Each speaker's direct sound arrives from ±30°, averaged over the near ear (70° on the sphere) and the far
  ear (130°). The room's reflected energy arrives as a diffuse field. The headphone then sounds like the calibrated
  far-field speakers above, room gain and gentle treble roll-off included.

### Perceptually flat vs preference

The "perceptually flat" targets add nothing to the physics. Rudmose (1982) found the famous "missing 6 dB" of
headphone bass to be under 0.2 dB once artefacts are controlled. So any extra bass is taste, not a correction, and
is kept out of the flat targets.

The preference targets add a second-order low shelf (half gain at 105 Hz) to the speakers-in-a-room reference:

| Target | Shelf | Bass vs diffuse field at 100 / 50 Hz | Published preference (target-research.md §4) |
|---|---|---|---|
| over-ear | +1.5 dB | +5.8 / +8.2 dB | ≈ +5 dB vs DF below ≈ 105 Hz (Olive 2022) |
| in-ear | +4 dB | +7.0 / +10.2 dB | ≈ +9.5 dB vs DF |

The shelves are small because the speakers-in-a-room reference already carries the room's natural bass lift.

The in-ear targets use the same eardrum pressure as the over-ear ones. Physically the DRP is the DRP: an IEM must
make the same pressure at the eardrum to sound the same. What differs is the measurement rig (the 711 coupler is
valid to about 8–10 kHz) and taste.

## Against the Harman curves

These comparisons are a sanity check, not a fit: no parameter was tuned towards a Harman curve.

- **Far-field vs Harman-style in-room:** within about 1 dB from 50 Hz to 2 kHz. The physics predicts a flatter
  2–8 kHz region, where a good two-way's directivity index plateaus above the crossover, and a steeper fall above
  10 kHz, where the dome beams. Harman-style is a straight −0.8 dB/oct line.
- **Near-field:** about half the bass lift and treble fall of far-field. No Harman equivalent exists.
- **Headphone bass:** "perceptually flat (speakers in a room)" lands within about 0.5 dB of Harman over-ear 2018
  below 100 Hz, and "in-ear" within about 1 dB of Harman in-ear 2019. The room physics alone reproduces Harman's
  bass shelf: it is mostly the room's own bass, not an added preference.
- **Headphone 2–10 kHz:** ours is about 2.5 dB higher at the 3 kHz peak, and 3–5 dB higher from 8 to 12 kHz, than
  Harman over-ear. Harman's curves were measured on a GRAS 45CA / 711 rig. Ours models a human ear, whose canal
  gain is a little higher than the rig's; the top octave is where rigs and ears differ most. See rig matching below.

## Limitations and open questions

- **Rig matching.** These are human-ear (DRP) targets. Headphone measurements come from specific rigs (GRAS
  43AG/45CA, 711 couplers, B&K 5128), whose canal gain and high-frequency behaviour differ from a real ear's and
  from each other. Our 2–10 kHz region sits about 3 dB above rig-derived targets such as Harman OE 2018 (+11 vs
  +8.3 dB at 3 kHz). A per-rig compensation (`rig → DRP`) is the next step before these are the default headphone
  targets.
- The pinna model is direction-averaged, so the frontal-incidence field (`EardrumModel.Field.frontal`, used by no
  shipped curve) lacks the pinna's front/back cues.
- The room model is steady-state and diffuse-ish. It ignores modes, which are the room's job to show and the
  fitter's job to treat. Boundary gain uses only the wall behind the speaker; the floor bounce varies too much
  between listening heights to model as one gain.
- Several input numbers are flagged UNVERIFIED in target-research.md: canal gain, the RT ratio, and the published
  preference shelves. They are all parameters, so a better source changes a constant, not the method.
