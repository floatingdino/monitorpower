# Own target curves from first principles — research (2026-12-19)

Background for building MonitorPower's own loudspeaker (near-field, far-field) and headphone (over-ear, in-ear,
"perceptually flat") targets from physical models, so that we can own and redistribute them. Research only; nothing here
is built. Rule for the models: **no digitised third-party curve data and no copied ISO tables.** Published numbers are
used only as *checks* on our own physics (peak frequency, rough level), never as a data source.

**UNVERIFIED** marks a claim not confirmed against a primary source in this session (from memory, a secondary site, or a
paywalled paper whose text could not be read). AES E-Library full texts and the AAU/eScholarship PDFs could not be read
here (paywall, or the PDF text was compressed or scanned), so several values rest on abstracts plus textbook knowledge
and are marked as such. The rigid-sphere numbers in §3.4 were **computed in this session** from the series solution and
can be reproduced.

---

## 1. Loudspeaker in-room steady-state response

### 1.1 Room equation (Hopkins–Stryker / Sabine)

Steady-state SPL at distance `r` from a source of sound power level `Lw`, directivity factor `Q`, in a room with room
constant `R`:

```
Lp(f) = Lw(f) + 10·log10( Q(f)/(4π r²) + 4/R(f) )            [dB re 20 µPa, Lw re 1 pW]
R     = S·ᾱ / (1 − ᾱ)                                          [m²]
Sabine: T60 = 0.161·V / (S·ᾱ)   ⇒   S·ᾱ = 0.161·V / T60
Critical distance (direct = reverberant): r_c = sqrt(Q·R / (16π)) ≈ 0.057·sqrt(Q·V / T60)   (ᾱ small, R ≈ Sᾱ)
Total relative to direct alone: ΔL(r) = 10·log10(1 + (r/r_c)²)
```

- Sources: Hopkins & Stryker (1948), "A proposed loudness-efficiency rating for loudspeakers and the determination of
  system power requirements for enclosures", *Proc. IRE* 36(3):315–335, doi:10.1109/JRPROC.1948.233741. Kuttruff,
  *Room Acoustics*, 6th ed. (CRC, 2016), ch. 5 (Sabine, diffuse field, reverberation distance). Beranek, *Acoustics*
  (1954; ASA reprint 1986), ch. 10. The 0.057 constant is derived here from 0.161/(16π) and agrees with Kuttruff's
  "reverberation distance" `r_c ≈ 0.057·sqrt(γ²V/T)` (γ² = Q).
- **Caveat (important for the model):** the 4/R term assumes a diffuse reverberant field. Small domestic rooms below a
  few hundred m³ are not diffuse: the "reverberant" level is dominated by a handful of early reflections and keeps
  falling with distance (≈ −3 dB per doubling beyond 1–2 m, not flat). Toole, *Sound Reproduction*, 3rd ed. (Routledge,
  2018), ch. 7 and 10; Toole (2015) below. So the equation is a good *shape* model (direct vs. power-weighted energy),
  not an absolute-level model. **UNVERIFIED** exact −3 dB/dd figure (book not accessible here).

Worked examples (from the formula; our numbers):

| Room | V (m³) | T60 mid (s) | Q (DI) | r_c (m) |
|---|---|---|---|---|
| Small study | 30 | 0.3 | 2 (3 dB) | 0.81 |
| Typical living room | 50 | 0.4 | 2 (3 dB) | 0.90 |
| Typical living room | 50 | 0.4 | 5 (7 dB) | 1.42 |
| Large lounge | 80 | 0.5 | 5 (7 dB) | 1.61 |

So at **1 m (near-field)** the listener is at or inside `r_c` across the mid and treble (direct ≥ reverberant; total ≈
direct + 0–3 dB). At **3 m (far-field)**, `r/r_c ≈ 2–3.5`, so the room term exceeds direct by 6–11 dB and the curve
follows the **sound-power** (energy) response, not on-axis.

### 1.2 Schroeder (transition) frequency

`f_S ≈ 2000·sqrt(T60 / V)` Hz. Above it modes overlap (statistical/diffuse regime, above equation applies to the
shape); below it individual modes and boundary effects dominate. Example: V = 50 m³, T60 = 0.4 s → **≈ 180 Hz**; range
for domestic rooms ≈ 120–250 Hz. Schroeder & Kuttruff (1962), "On frequency response curves in rooms. Comparison of
experimental, theoretical, and Monte Carlo results for the average frequency spacing between maxima", *JASA*
34(1):76–80, doi:10.1121/1.1909022; Schroeder (1996), "The 'Schroeder frequency' revisited", *JASA* 99(5):3240–3241,
doi:10.1121/1.414868. Toole (2018) places the room-dominated / loudspeaker-dominated transition at roughly 300–500 Hz
in small rooms (**UNVERIFIED** exact range).

### 1.3 Domestic room volume and RT60

- **ITU-R BS.1116-3 (2015)**, listening room for critical tests: nominal mid-band reverberation time
  `Tm = 0.25·(V/V0)^(1/3)` s, `V0 = 100 m³`, 200 Hz–4 kHz bands; floor area 20–60 m² for stereo; quoted in EBU Tech
  Review 274 (Hoeg et al., 1997), https://tech.ebu.ch/files/live/sites/tech/files/shared/techreview/trev_274-hoeg.pdf.
  At V = 50 m³ this gives **0.20 s**; at 80 m³, 0.23 s. This is a *treated* critical-listening room, not a home.
  Standard: https://www.itu.int/dms_pubrec/itu-r/rec/bs/R-REC-BS.1116-3-201502-I!!PDF-E.pdf (tolerance-mask values not
  re-read here: **UNVERIFIED**).
- **Real dwellings:** Díaz & Pedrero (2005), "The reverberation time of furnished rooms in dwellings", *Applied
  Acoustics* 66(8):945–956, doi:10.1016/j.apacoust.2004.11.008. 11,457 furnished rooms (3,211 living rooms); living
  rooms and bedrooms of similar size have similar RT, and **RT falls as frequency rises** (abstract). Furnished
  apartment living room average **0.48 s** (Korean study, Jeong et al. 2015 via KoreaScience, **UNVERIFIED** details);
  ISO/KS reference value 0.5 s for dwellings (EN ISO 12354 / ISO 10052 convention, T0 = 0.5 s).
- **Model values to use:** V = 30–80 m³ (default **50 m³**, ≈ 4.5 × 4.0 × 2.6 m). T60 at 500 Hz–4 kHz = **0.3–0.5 s**
  (default 0.4 s); 125 Hz ≈ 1.2–1.6 × mid (0.45–0.7 s); 63 Hz ≈ 1.5–2 × mid; 8 kHz ≈ 0.8–0.9 × mid (air absorption,
  soft furnishings). The LF ratios are our modelling assumption consistent with Díaz & Pedrero's trend
  (**UNVERIFIED** exact ratios).

### 1.4 Directivity of a 2-way monitor (cone + dome)

- **Piston theory** (rigid circular piston in an infinite baffle, radius `a`): directivity factor
  `Q(ka) = (ka)² / (1 − J1(2ka)/(ka))`, `DI = 10·log10 Q`. Limits: ka→0 → Q = 2 (DI 3 dB, half-space); ka = 1 → DI ≈
  4.3 dB; ka = 2 → DI ≈ 5.9 dB; large ka → Q ≈ (ka)², i.e. DI rises 6 dB/oct. Kinsler, Frey, Coppens & Sanders,
  *Fundamentals of Acoustics*, 4th ed. (Wiley, 2000), §7.4–7.5; Beranek & Mellow, *Acoustics: Sound Fields and
  Transducers* (Academic Press, 2012), ch. 13. A box loudspeaker in free space is omnidirectional below ~150–300 Hz
  (Q ≈ 1, DI ≈ 0 dB), not half-space.
- **Typical 2-way (165 mm woofer, 25 mm dome, crossover ≈ 1.5–2.5 kHz)**: sound-power DI (SPDI, CTA-2034 definition
  = listening window − sound power) ≈ **0–1 dB at 100 Hz**, rising to **≈ 4–6 dB at 1.5–2.5 kHz** (woofer beaming:
  effective radius ≈ 6.5 cm → ka = 1 at ≈ 840 Hz), a **1–3 dB dip at crossover** where the dome is wide, then rising to
  **≈ 7–10 dB at 10–16 kHz**. Waveguide designs flatten the crossover dip (smooth ≈ 3 → 8 dB). ERDI (listening window −
  early reflections) is about half to two-thirds of SPDI. Source: Toole (2018) ch. 5/12 spinorama examples; Devantier
  (2002) below. Values read from typical published spinoramas: **UNVERIFIED** exact numbers.
- Harman's preference-model patent (Olive, US 8,311,232 B2, "Method for predicting loudspeaker preference",
  https://patents.google.com/patent/US8311232) gives the mean slopes of the top-rated loudspeakers over 100 Hz–16 kHz,
  fitted as `y = b·ln(f) + a`: PIR **−1.75**, SP **−1.0**, ERDI **+0.8**, SPDI **+1.4** (all 70 loudspeakers). Units
  are not stated; if dB per ln(Hz), multiply by ln 2 = 0.693 for dB/oct (PIR −1.21, SP −0.69, SPDI +0.97 dB/oct).
  **Caution:** as read, PIR is steeper than SP, which cannot follow from PIR being a blend of LW/ER/SP; treat these
  values as **UNVERIFIED** and do not build on them. SPDI ≈ +1 dB/oct (≈ +7 dB over 100 Hz–16 kHz) is consistent with
  the typical values above.

### 1.5 Predicted / estimated in-room response (Spinorama)

- Devantier (2002), "Characterizing the amplitude response of loudspeaker systems", AES 113th Convention, paper 5638,
  https://www.aes.org/e-lib/browse.cfm?elib=11234: spatially averaged curves from 70 anechoic measurements (10°
  horizontal and vertical orbits), two DIs, and a predicted in-room response from anechoic data (abstract).
- Standardised in **ANSI/CTA-2034-A (2015)** (previews: https://webstore.ansi.org/preview-pages/CEA/preview_ANSI+CEA+2034-A-2015.pdf).
  Estimated in-room response **PIR = 0.12·LW + 0.44·ER + 0.44·SP**. Early reflections = average of floor (20–40°
  down), ceiling (40–60° up), front wall (0–30° horizontal), side walls (40–80°), rear wall (90–180°) groups; LW =
  average of 0°, ±10° vertical, ±10/20/30° horizontal; SP = area-weighted average over the full sphere. The weights are
  confirmed by several secondary sources; the formula text and whether it is averaged in dB or in energy are
  **UNVERIFIED** against the standard text (the difference is < 0.5 dB when the curves lie within a few dB).
- **First-principles slope.** With on-axis/LW flat, ER ≈ LW − ERDI and SP ≈ LW − SPDI, so in dB
  `PIR ≈ −0.44·ERDI − 0.44·SPDI`. With SPDI rising ≈ 1 dB/oct and ERDI ≈ 0.6·SPDI: PIR tilt ≈ −0.44 × 1.6 ×
  1 ≈ **−0.7 dB/oct**; the plausible range is **−0.5 to −1.0 dB/oct** (≈ 5–10 dB from 100 Hz to 16 kHz). This matches
  the usual description of a good forward-firing speaker's in-room curve as "a gentle downward tilt" (Toole 2015).
- Toole (2015), "The measurement and calibration of sound reproducing systems", *JAES* 63(7/8):512–541,
  doi:10.17743/jaes.2015.0064, open access (https://www.aes.org/e-lib/browse.cfm?elib=17839): the in-room
  steady-state curve is a *result* of loudspeaker directivity plus the room, not a target to force; equalise above
  transition only to correct the loudspeaker (anechoic data), below transition to tame modes. PDF text could not be
  read here; the summary is from the abstract and Toole's published position (**UNVERIFIED** exact wording).

### 1.6 Listener-preferred in-room target

- Olive, Welti & McMullin (2013), "Listener preferences for in-room loudspeaker and headphone target responses",
  AES 135th Convention, paper 8994, https://www.aes.org/e-lib/browse.cfm?elib=17042: listeners adjusted bass and treble
  of a loudspeaker equalised to a flat-ish in-room target, then the same over headphones matched at the eardrum. On
  average they **preferred ≈ 2 dB more bass and more treble from loudspeakers than from headphones**; trained vs.
  untrained listeners and individuals differed significantly (abstract). Absolute shelf values in that paper:
  **UNVERIFIED** (paywalled).

## 2. Low-frequency room gain and near- vs far-field

- **Boundary loading** (Allison 1974, "The influence of room boundaries on loudspeaker power output", *JAES*
  22(5):314–320, https://www.aes.org/e-lib/browse.cfm?elib=2645): a constant-volume-velocity source placed close
  (distance ≪ λ/4) to one, two, three rigid boundaries radiates **+3, +6, +9 dB more power** (half, quarter, eighth
  space; Q = 2, 4, 8). At real distances the gain is partial and the coherent boundary images cause dips near
  `f ≈ c/(4d)` (d = distance to the boundary; 0.5 m → 170 Hz; 1 m → 86 Hz). The image-source model is ours to build.
  **UNVERIFIED** Allison's exact numeric results (paywalled).
- **Pressure-zone ("cabin") gain** below the lowest axial mode `f_1 = c/(2·L_max)` (e.g. L = 5 m → 34 Hz; 6 m →
  29 Hz): in a perfectly sealed rigid room the response *rises* at **+12 dB/oct** below f_1 (compliance of the trapped
  air; the room behaves as a pressure chamber). Real domestic rooms leak (doors, windows, flexible plasterboard walls),
  so measured gain is much less, typically **0 to +6 dB/oct** and often absent above 20 Hz. Physics: Kuttruff (2016)
  ch. 3; Beranek (1954). Typical measured magnitudes for homes: **UNVERIFIED** (known from car-cabin work, where it is
  strong; homes are weak).
- **Modal region** (f < f_S ≈ 120–250 Hz): ±10–15 dB seat-to-seat variation is common; it is not a target feature
  and is equalised by measurement, not designed into the target (Toole 2018, ch. 8 and 13, **UNVERIFIED** range).
- **Near-field (≈ 1 m) vs far-field (≈ 3 m)**, from §1.1–1.5:
  - Near-field: r ≲ r_c in the mids/treble, so the curve ≈ LW (+0–3 dB room energy, more at LF where DI → 0 and RT
    is longer). Expected tilt ≈ **0 to −0.4 dB/oct** above ~300 Hz; LF lift from room energy of ~**+2–4 dB** below
    ~200 Hz relative to mids, plus desk/console reflections (comb filter, first notch near 1–2 kHz for a 15–30 cm
    path difference, **not** part of the target).
  - Far-field: reverberant energy dominates above ~300 Hz, curve ≈ PIR/SP: tilt ≈ **−0.5 to −1.0 dB/oct**, plus
    **+3–6 dB** LF rise below ~100–200 Hz from DI → 0, longer LF RT, and boundary gain.
  These two numbers are derived, not measured: **UNVERIFIED** against a measurement survey.

## 3. The ear: eardrum response, resonances, head model

### 3.1 Ear canal

- Length **≈ 22.5–25 mm** (adult mean ≈ 25 mm along the centre line from the concha floor), diameter **≈ 7–8 mm**
  (cross-section ≈ 0.4–0.5 cm²), volume ≈ 1 cm³ (plus eardrum). Shaw (1974), "The external ear", in *Handbook of
  Sensory Physiology* V/1, Springer, pp. 455–490, doi:10.1007/978-3-642-65829-7_14; IEC 60318-4 (2010) occluded-ear
  simulator geometry is built on similar numbers.
- **Open canal (quarter-wave, eardrum ≈ closed end, entrance open):** `f ≈ c / (4·L_eff)`. With L = 25 mm and an open-end
  correction of ≈ 0.6·a ≈ 2.3 mm, f ≈ 3.1 kHz; the yielding, oblique eardrum makes the effective length longer
  (≈ 28–32 mm), giving the observed **≈ 2.6–3.0 kHz** (typically quoted 2.7 kHz). Pressure gain from canal entrance to
  eardrum at resonance ≈ **+10–12 dB**; Q ≈ 2–3 (eardrum damping). Wiener & Ross (1946), "The pressure distribution in
  the auditory canal in a progressive sound field", *JASA* 18(2):401–408, doi:10.1121/1.1916378; Shaw (1974).
  **UNVERIFIED** exact gain and Q (paper texts not read).
- Hammershøi & Møller (1996), "Sound transmission to and within the human ear canal", *JASA* 100(1):408–427,
  doi:10.1121/1.415856: from the blocked or open entrance to the eardrum, transmission is **largely independent of
  direction** (12 subjects, 3 directions) but varies strongly between subjects (abstract). This is why the canal can be
  modelled as one fixed filter downstream of any direction- or field-dependent part. Møller (1992), "Fundamentals of
  binaural technology", *Applied Acoustics* 36:171–218, doi:10.1016/0003-682X(92)90046-U, sets the framework (blocked
  entrance reference, pressure division ratio).

### 3.2 Concha and pinna

- Concha depth ≈ 10–15 mm, volume ≈ 4 cm³; **concha "depth" mode ≈ 4.2–5.5 kHz** (Shaw's mode 1, ≈ 4.3 kHz in his
  replica, ≈ 5 kHz typical), gain ≈ **+8–10 dB** at the concha floor, broad and nearly direction-independent; higher
  pinna modes at ≈ 7, 9, 11–13 kHz are direction-dependent (elevation cues). Shaw & Teranishi (1968), "Sound pressure
  generated in an external-ear replica and real human ears by a nearby point source", *JASA* 44(1):240–249,
  doi:10.1121/1.1911059; Shaw (1974, Handbook). **UNVERIFIED** exact modal gains.

### 3.3 Free field and diffuse field to the eardrum

- Shaw (1974), "Transformation of sound pressure level from the free field to the eardrum in the horizontal plane",
  *JASA* 56(6):1848–1861, doi:10.1121/1.1903522: self-consistent curves from 12 studies, ≈ 100 subjects, at 15°
  azimuth steps (abstract/indexing). Shaw & Vaillancourt (1985), *JASA* 78(3):1120–1123, doi:10.1121/1.393035, give it
  in numerical form. ISO 11904-2:2004 tabulates FF and DF to eardrum (copyright ISO: do not copy).
- Key features (rounded, **read from published plots and used only as model checks; UNVERIFIED as tabulated values**):

| Frequency | Free field, 0° frontal → eardrum | Diffuse field → eardrum |
|---|---|---|
| < 200 Hz | ≈ 0 dB | ≈ 0 dB |
| 1 kHz | ≈ +2 to +3 dB | ≈ +2 to +3 dB |
| Main peak | **≈ +16 to +18 dB at ≈ 2.6–3.2 kHz** | **≈ +14 to +15 dB at ≈ 2.5–3.0 kHz** |
| 2.5 kHz | ≈ +14 to +16 dB | ≈ +13 to +15 dB |
| 3 kHz | ≈ +16 to +17 dB | ≈ +13 to +15 dB |
| 5 kHz | ≈ +12 to +15 dB (concha shoulder) | ≈ +10 to +12 dB |
| 8–10 kHz | ≈ 0 to +5 dB, ±5 dB between subjects | ≈ +3 to +8 dB, ±5 dB between subjects |

  DF is smoother than FF above 5 kHz because the angular average fills direction-specific pinna notches; the DF
  peak is slightly lower and broader. Interpretation: FF − DF difference is small below 2 kHz and within a few dB up to
  ~8 kHz.

### 3.4 Rigid-sphere head model

- Far-field (plane-wave) pressure on the surface of a rigid sphere, radius `a`, normalised to the free-field pressure at
  the centre, at angle θ between the surface point and the direction *to* the source (Rayleigh; Rabinowitz et al. 1993;
  Duda & Martens 1998 eq. for ρ → ∞):

```
H(μ, θ) = (1/μ²) · Σ_{m=0}^{∞} (2m+1) · (−i)^{m−1} · P_m(cos θ) / h'_m(μ)          μ = k·a = 2πf·a/c
```

  `P_m` Legendre polynomials (recurrence `(m+1)P_{m+1} = (2m+1)x P_m − m P_{m−1}`), `h_m` spherical Hankel functions
  (`h_0 = −i e^{iμ}/μ`, `h_1 = −e^{iμ}(μ+i)/μ²`, upward recurrence `h_{m+1} = (2m+1)/μ·h_m − h_{m−1}` is stable),
  `h'_m = h_{m−1} − (m+1)/μ·h_m` (`h'_0 = −h_1`). Sign of `i^m` depends on time convention; check
  `|H(θ=0)| → 2 (+6 dB)` at high μ. Terms needed ≈ μ + 30.
- Finite range (Duda & Martens 1998): `H(ρ, μ, θ) = −(ρ/μ)·e^{−iμρ}·Σ (2m+1)·P_m(cos θ)·h_m(μρ)/h'_m(μ)`, ρ = r/a;
  range matters only for ρ < ~5 (source within ~45 cm), irrelevant for targets. Duda & Martens (1998), "Range
  dependence of the response of a spherical head model", *JASA* 104(5):3048–3058, doi:10.1121/1.423886,
  https://escholarship.org/uc/item/48m5k072. They also show that, apart from a pure delay, the sphere HRTF is
  minimum-phase.
- **Diffuse-field average (closed form, from Legendre orthogonality — derived here):**

```
|H|²_DF(μ) = ½∫|H|² d(cos θ) = (1/μ⁴) · Σ_m (2m+1) / |h'_m(μ)|²
```

  Checked against a numerical angular average (agrees to 1e-6 dB).
- **Computed values** (a = 8.75 cm, c = 343 m/s; our computation):

| f (Hz) | ka | DF average | θ = 0° (facing source) | θ = 90° (ear on side, source in front) | θ = 180° (shadow pole) |
|---|---|---|---|---|---|
| 100 | 0.16 | −0.03 | +0.02 | −0.05 | +0.02 |
| 500 | 0.80 | +0.29 | +2.21 | −0.40 | +0.41 |
| 1000 | 1.60 | +1.27 | +3.74 | +0.99 | +0.89 |
| 2000 | 3.21 | +2.04 | +5.14 | +1.56 | +1.24 |
| 3000 | 4.81 | +2.34 | +5.39 | +1.89 | +1.19 |
| 4000 | 6.41 | +2.50 | +5.70 | +2.17 | +1.00 |
| 6000 | 9.62 | +2.66 | +5.85 | +2.44 | +0.46 |
| 10000 | 16.0 | +2.80 | +5.95 | +2.55 | −0.78 |
| 20000 | 32.1 | +2.90 | +6.00 | +2.69 | −3.65 |

  So the sphere's DF response is **0 dB at LF rising to ≈ +2 dB at 2 kHz and → +3 dB (10·log10 2) at high ka**
  (half the directions see pressure doubling, the other half ≈ shadow). The θ = 90° "frontal source" response is within
  ≈ 0.5 dB of the DF average above 1 kHz, which is one physical reason FF-frontal and DF eardrum targets differ little
  below ~5 kHz. The shadow-pole "bright spot" ripples around 0 dB then falls. Head radius: **8.75 cm** is the classic
  value (Woodworth/Kuhn); Algazi et al. (2001, "Estimation of a spherical-head model from anthropometry", *JAES*
  49(6):472–479) give an optimum ≈ 8.7 cm from head width/height/depth (**UNVERIFIED** exact). Ears are often placed at
  ±100° rather than ±90° (Brown & Duda 1998).
- Cheap minimum-phase approximation (one pole/one zero): Brown & Duda (1998), "A structural model for binaural sound
  synthesis", *IEEE Trans. Speech Audio Process.* 6(5):476–488, doi:10.1109/89.709673:
  `H(ω, θ) = (1 + i·α(θ)·ω/(2ω0)) / (1 + i·ω/(2ω0))`, `ω0 = c/a`,
  `α(θ) = (1 + α_min/2) + (1 − α_min/2)·cos(θ/θ_min·180°)`, α_min = 0.1, θ_min = 150°.
- A first-principles eardrum DF target therefore = sphere DF (§3.4) + torso/shoulder (≈ +1–3 dB broad bump 0.5–2 kHz,
  **UNVERIFIED**) + concha resonator (§3.2) + canal quarter-wave (§3.1), then checked against the §3.3 table (peak
  frequency and level), not fitted to it.

## 4. Headphone targets and preference

### 4.1 Why diffuse field (and why not free field)

- Theile (1986), "On the standardization of the frequency response of high-quality studio headphones", *JAES*
  34(12):956–969, https://www.aes.org/e-lib/browse.cfm?elib=5233: free-field equalisation is unsuitable because
  headphone images are not localised in front; using an association/Gestalt model of spatial hearing, he argues the
  timbral reference should be the **diffuse-field** eardrum response; loudness-comparison methods give wrong results, so
  measurement should be physical (probe microphone in the canal) (abstract). Basis of ITU-R BS.708 (1990, DF tolerance
  mask for studio headphones; https://www.itu.int/dms_pubrec/itu-r/rec/bs/R-REC-BS.708-0-199006-I!!PDF-E.pdf) and
  IEC 60268-7 DF guidance.
- Listener-preference work (below) repeatedly finds plain DF too bright and bass-light for most listeners.

### 4.2 Harman research in numbers

- **Origin of the Harman target:** the eardrum response of a well-designed loudspeaker in a good room (Olive, Welti &
  McMullin 2013, AES 134th paper 8867, "Listener preferences for different headphone target response curves",
  https://www.aes.org/e-lib/browse.cfm?elib=16768 and AES 135th paper 8994). Not DF, not FF.
- Olive (2022), "The perception and measurement of headphone sound quality: what do listeners prefer?", *Acoustics
  Today* 18(1):59–67 (pp. 63–66 read via
  https://acousticstoday.org/issues/2022AT/Spring2022/files/basic-html/page65.html):
  - DF and FF targets are **flat below 200 Hz**; the average around-ear headphone and the Harman target have
    **5–6 dB more bass** than DF/FF (normalised at 500 Hz).
  - Preference model fit: around-ear r = 0.86 (error 6.7 points on 100), in-ear r = 0.91; 158 headphones.
  - Listener segments: **64 %** prefer the Harman target as is; **15 %** want **+4–6 dB more bass**; **21 %** want
    **≈ 2 dB less bass** (skewed to female and age 50+; no trained listeners). By age: 50+ only 30 % in class 1.
- **Shelf parameters** commonly quoted for the over-ear 2018 target: low shelf **≈ +4.8 to +6.6 dB, fc ≈ 105 Hz,
  Q ≈ 0.7**; treble above ~10 kHz slightly below DF. In-ear 2017/2019: bass shelf larger (**≈ +9 to +10 dB** at ≈
  105 Hz) and a lower 3 kHz ear-gain peak than over-ear. **UNVERIFIED** (papers paywalled; numbers widely repeated by
  secondary sources and AutoEq).
- Olive, Welti & Khonsaripour (2017), "A statistical model that predicts listeners' preference ratings of in-ear
  headphones", AES 143rd, papers 9840/9878 (Part 1, Part 2): r = 0.91 from size, SD and slope of deviation from the IE
  target; most of 15 commercial IEMs had excess bass 125–500 Hz and deviations ≥ 3 kHz (abstracts).
  Method-of-adjustment in-ear study: 36 mostly trained listeners adjusted bass shelf, a 3 kHz peak/dip and treble shelf
  (abstract). Olive, "The preferred in-ear headphone target curve based on method of adjustments", AES Int. Conf. on
  Headphone Technology (Aug 2025), paper 2 (**UNVERIFIED** results).
- Olive (2024), "A comparison of in-ear headphone target curves for the Brüel & Kjær Head & Torso Simulator Type 5128",
  AES 157th, paper 10193: on 5128 data the unaltered DF target scored lowest; Harman-derived and SoundGuys curves were
  preferred (secondary coverage; **UNVERIFIED** scores).

### 4.3 Why in-ear targets differ from over-ear

1. **Pinna and concha are bypassed** (and partly for on/over-ear, the pinna is loaded by the cup): an IEM must put the
   concha and pinna gain (§3.2) into the signal/target; the target is defined at the eardrum either way.
2. **Occluded canal**: the remaining canal (≈ 10–15 mm, closed at both ends) has a **half-wave** resonance ≈ c/(2L) ≈
   **6–9 kHz** (depth-dependent), instead of the open-canal quarter-wave at ≈ 2.7 kHz. The open-ear 2.7 kHz gain is
   absent physically and must be synthesised; insertion depth moves the HF peak by kHz.
3. **No leak**: a sealed IEM has no LF leakage, so its bass is repeatable, and preferred bass is larger (≈ +3–4 dB more
   than over-ear in Harman's targets, **UNVERIFIED**); over-ear leakage varies with fit and glasses.
4. **Coupler**: IEMs are measured on an IEC 60318-4 ("711") occluded-ear simulator, specified to ≈ 8–10 kHz; above that
   its impedance is not human-representative (HBK: the 711 coupler "is only qualified for frequencies up to 8 kHz",
   https://www.hbkworld.com/en/knowledge/resource-center/articles/high-frequency-hats). Over-ear is measured on a HATS
   with pinna (GRAS 45CA/KEMAR with 711-type simulator, or B&K 5128). A target is valid only for the fixture it is
   defined on.

### 4.4 The "missing 6 dB"

- Historic finding: at LF (< ~300 Hz) listeners needed ≈ 6 dB more SPL at the eardrum from headphones than from
  loudspeakers for equal loudness (Munson & Wiener 1952, *JASA* 24:498–501, doi:10.1121/1.1906927, **UNVERIFIED** exact
  figures). Rudmose (1982), "The case of the missing 6 dB", *JASA* 71(3):650–659, doi:10.1121/1.387540, PDF:
  https://www.etymotic.com/wp-content/uploads/2021/05/erl-0137-1982.pdf: with corrected methods (calibration at the
  eardrum, physiological noise under the earphone, procedure) the **average difference was < 0.2 dB**, no subject over
  1.8 dB; "the problem should be considered closed" (abstract).
- Implication for us: the extra bass people prefer on headphones is **preference/context** (no tactile/body bass, room
  LF gain in the loudspeaker reference, programme mixed on speakers), not a loudness defect of headphones. So the bass
  shelf is an adjustable preference parameter, not physics. Fastl & Zwicker, *Psychoacoustics*, 3rd ed. (Springer,
  2007), ch. 8, for equal-loudness under FF/DF conditions.

### 4.5 B&K 5128 vs GRAS 45CA / 711

- 5128: ear canal geometry averaged from > 40 people, pinna from anthropometric data, ¼" mic; aims at a human-like
  eardrum impedance to 20 kHz; ITU-T P.57 Type 4.3 (HBK: https://www.bksv.com/news/hats-5128-standardisation).
- 45CA / KEMAR + 711-type simulator: valid to ≈ 8–10 kHz; above that its canal resonance and impedance differ.
- Practical consequence: the same headphone measures **several dB differently above ≈ 5–8 kHz** (and modestly around
  the 3 kHz ear-gain region) on the two rigs; their DF responses differ too, so **a target must be expressed as
  "DF of fixture X + preference deltas"**. Quantified differences: **UNVERIFIED** (no primary comparison found).
- Lund & Hammershøi: no primary paper on this topic was located in this session.

### 4.6 "Perceptually flat" headphone options (what the literature supports)

| Option | Definition | Evidence |
|---|---|---|
| DF (Theile) | eardrum = DF HRTF | Standard basis (BS.708, IEC 60268-7); rated bright/thin by most listeners |
| DF + tilt | DF with ≈ −1 dB/oct | Rtings' 5128 target ("DF with a −1 dB/oct tilt", https://www.rtings.com/headphones/learn/research/frequency-response-1-8) |
| In-room-equivalent | eardrum response of a flat-LW speaker in a typical room (§1 PIR + DF/FF HRTF + LF room gain) | Harman's original rationale (2013); our models can build it from §1 + §3 |
| Preference | DF or in-room-equivalent + bass shelf ≈ +5 dB (over-ear), ≈ +9 dB (IEM), small treble cut | Olive 2022 classes: ±2–6 dB bass spread |

## 5. Preflight: openly licensed target curves?

| Curve | Origin | Licence status | Ship it? |
|---|---|---|---|
| Harman over-ear / in-ear / in-room | Harman (Olive et al., AES papers) | Published in copyrighted papers; **no grant** of the numeric data. Harman is a trademark | No; "Harman-style" description only (docs/research.md §2) |
| ISO 11904-2 DF / FF to eardrum | ISO | Copyrighted standard tables (paid) | No |
| ITU-R BS.708 DF mask | ITU | Free to download, ITU copyright; a tolerance mask, not a target | Reference only |
| Rtings targets (incl. 5128 DF −1 dB/oct) | Rtings | Site terms, all rights reserved (**UNVERIFIED** no open licence stated) | No |
| Crinacle targets (IEF Neutral etc.) | Crinacle | Personal work, no licence stated (**UNVERIFIED**) | No |
| Listener / headphones.com 5128 DF | headphones.com community | No licence found (**UNVERIFIED**) | No |
| SoundGuys HPC v2 / Studio | SoundGuys | Shared with Rtings by bilateral agreement only (https://www.soundguys.com/rtings-com-adds-soundguys-curves-to-headphone-comparisons-136929/); no public licence | No |
| AutoEq `targets/*.csv` | Digitised from the above | Repo code **MIT** (GitHub API, checked 2026-12-19); the curve files are third-party data the MIT grant cannot relicense | No |

**Verdict:** no well-known headphone or room target is openly licensed *by its originator*. US law may treat a frequency
curve as unprotectable fact, but EU database rights and the papers' copyright make that unsafe to rely on. Building
our own from §1–3 physics plus a few published *scalar* preference findings (shelf sizes, slopes) is the clean path.
Scalar findings ("listeners prefer ≈ +5 dB bass") are ideas, not expression.

## Numbers we can use

| Quantity | Value | Range | Source |
|---|---|---|---|
| Sabine constant | 0.161 s/m | — | Kuttruff 2016 |
| Critical distance | r_c = 0.057·√(Q·V/T60) m | — | Hopkins & Stryker 1948; Kuttruff 2016 (derived) |
| Schroeder frequency | 2000·√(T60/V) Hz | 120–250 Hz in homes | Schroeder & Kuttruff 1962; Schroeder 1996 |
| Domestic room volume | 50 m³ | 30–80 m³ | BS.1116-3 (20–60 m² floor); our assumption |
| Domestic RT60, 500 Hz–4 kHz | 0.4 s | 0.3–0.5 s | Díaz & Pedrero 2005; ISO dwelling T0 = 0.5 s |
| RT60 ratio 125 Hz / mid | 1.4 | 1.2–1.6 | trend from Díaz & Pedrero 2005; ratio UNVERIFIED |
| BS.1116 nominal RT | 0.25·(V/100)^(1/3) s | 0.2–0.4 s | ITU-R BS.1116-3 via EBU TR 274 |
| PIR weights | 0.12 LW + 0.44 ER + 0.44 SP | — | Devantier 2002; CTA-2034-A |
| SPDI, 2-way monitor | 0 dB @100 Hz → 5 @2 kHz → 8 @16 kHz | ±2 dB; 1–3 dB crossover dip | piston theory; Toole 2018 (UNVERIFIED) |
| Piston DI | 10·log10[(ka)²/(1 − J1(2ka)/ka)] | 3 dB at ka→0 | Kinsler et al. 2000 |
| In-room tilt, far-field (≈3 m) | −0.7 dB/oct | −0.5 to −1.0 | derived from PIR + SPDI; Toole 2015 |
| In-room tilt, near-field (≈1 m) | −0.2 dB/oct | 0 to −0.4 | derived (r ≲ r_c) |
| LF rise, far-field, < 100–200 Hz | +4 dB | +3 to +6 | derived (DI→0, RT, boundaries) |
| LF rise, near-field | +3 dB | +2 to +4 | derived |
| Pressure-zone gain below f_1 = c/2L | +6 dB/oct | 0 (leaky) to +12 (sealed) | Kuttruff 2016; home values UNVERIFIED |
| Boundary notch | f = c/(4d) | d = 0.5 m → 170 Hz | Allison 1974 |
| Preferred speaker vs headphone | +2 dB bass and treble on speakers | individual spread large | Olive, Welti & McMullin 2013 |
| Head radius | 8.75 cm | 8.5–9.0 cm | Duda & Martens 1998; Algazi et al. 2001 |
| Sphere DF average | 0 dB LF → +2.0 @2 kHz → +2.8 @10 kHz → +3 dB | computed | Rayleigh series; this doc §3.4 |
| Sphere, facing source | → +6 dB | computed | §3.4 |
| Ear canal length | 25 mm | 22.5–27 mm | Shaw 1974 |
| Ear canal diameter | 7.5 mm | 7–8 mm | Shaw 1974 |
| Open-canal resonance | 2.7 kHz | 2.6–3.2 kHz | Wiener & Ross 1946; Shaw 1974 |
| Canal gain entrance → eardrum | +11 dB | +10 to +12; Q 2–3 | Wiener & Ross 1946 (UNVERIFIED) |
| Concha resonance | 5 kHz | 4.2–5.5 kHz, +8–10 dB | Shaw & Teranishi 1968; Shaw 1974 |
| FF 0° → eardrum peak | +17 dB @ 2.8 kHz | +16–18 dB @ 2.6–3.2 kHz | Shaw 1974 (check only) |
| DF → eardrum peak | +14.5 dB @ 2.7 kHz | +14–15 dB @ 2.5–3.0 kHz | Shaw 1974; ISO 11904-2 (check only) |
| DF → eardrum @ 1 kHz | +2.5 dB | +2 to +3 | as above (check only) |
| DF → eardrum @ 10 kHz | +5 dB | +3 to +8, ±5 dB inter-subject | as above (check only) |
| Occluded-canal (IEM) resonance | 7.5 kHz | 6–9 kHz (depth) | c/2L, L = 10–15 mm (derived) |
| Over-ear preferred bass | +5 dB vs DF below ≈ 105 Hz | +4.8 to +6.6; Q ≈ 0.7 | Olive 2022 (5–6 dB); shelf params UNVERIFIED |
| In-ear preferred bass | +9.5 dB vs DF | +9 to +10 | Harman IE targets (UNVERIFIED) |
| Listener bass-preference spread | 64 % target / 15 % +4–6 dB / 21 % −2 dB | — | Olive 2022 |
| DF + tilt option | −1 dB/oct | −0.5 to −1.0 | Rtings 5128 target (concept only) |
| "Missing 6 dB" residual | < 0.2 dB mean | < 1.8 dB any subject | Rudmose 1982 |
| 711 coupler valid to | 8 kHz | 8–10 kHz | HBK; IEC 60318-4 |

## Sources

- Hopkins & Stryker 1948: doi:10.1109/JRPROC.1948.233741 · Kuttruff, *Room Acoustics* 6e (2016) · Beranek, *Acoustics*
  (1954) · Kinsler et al., *Fundamentals of Acoustics* 4e (2000) · Beranek & Mellow (2012)
- Schroeder & Kuttruff 1962: doi:10.1121/1.1909022 · Schroeder 1996: doi:10.1121/1.414868
- ITU-R BS.1116-3: https://www.itu.int/dms_pubrec/itu-r/rec/bs/R-REC-BS.1116-3-201502-I!!PDF-E.pdf · EBU TR 274:
  https://tech.ebu.ch/files/live/sites/tech/files/shared/techreview/trev_274-hoeg.pdf
- Díaz & Pedrero 2005: doi:10.1016/j.apacoust.2004.11.008
- Devantier 2002: https://www.aes.org/e-lib/browse.cfm?elib=11234 · CTA-2034-A preview:
  https://webstore.ansi.org/preview-pages/CEA/preview_ANSI+CEA+2034-A-2015.pdf
- Olive patent US 8,311,232: https://patents.google.com/patent/US8311232
- Toole 2015: doi:10.17743/jaes.2015.0064 (https://www.aes.org/e-lib/browse.cfm?elib=17839) · Toole, *Sound
  Reproduction* 3e (2018)
- Allison 1974: https://www.aes.org/e-lib/browse.cfm?elib=2645
- Olive, Welti & McMullin 2013: https://www.aes.org/e-lib/browse.cfm?elib=17042 and
  https://www.aes.org/e-lib/browse.cfm?elib=16768
- Olive 2022, *Acoustics Today*: https://acousticstoday.org/issues/2022AT/Spring2022/files/basic-html/page63.html (to page66)
- Shaw 1974 JASA: doi:10.1121/1.1903522 · Shaw 1974 Handbook: doi:10.1007/978-3-642-65829-7_14 · Shaw & Teranishi
  1968: doi:10.1121/1.1911059 · Shaw & Vaillancourt 1985: doi:10.1121/1.393035
- Wiener & Ross 1946: doi:10.1121/1.1916378 · Hammershøi & Møller 1996: doi:10.1121/1.415856 · Møller 1992:
  doi:10.1016/0003-682X(92)90046-U
- Duda & Martens 1998: doi:10.1121/1.423886, https://escholarship.org/uc/item/48m5k072 · Brown & Duda 1998:
  doi:10.1109/89.709673 · Algazi et al. 2001, JAES 49(6)
- Theile 1986: https://www.aes.org/e-lib/browse.cfm?elib=5233 · ITU-R BS.708:
  https://www.itu.int/dms_pubrec/itu-r/rec/bs/R-REC-BS.708-0-199006-I!!PDF-E.pdf
- Rudmose 1982: doi:10.1121/1.387540, https://www.etymotic.com/wp-content/uploads/2021/05/erl-0137-1982.pdf · Munson &
  Wiener 1952: doi:10.1121/1.1906927
- HBK 5128: https://www.hbkworld.com/en/knowledge/resource-center/articles/high-frequency-hats,
  https://www.bksv.com/news/hats-5128-standardisation
- Rtings target: https://www.rtings.com/headphones/learn/research/frequency-response-1-8 · SoundGuys/Rtings agreement:
  https://www.soundguys.com/rtings-com-adds-soundguys-curves-to-headphone-comparisons-136929/
- AutoEq licence: GitHub API `repos/jaakkopasanen/AutoEq` → MIT (2026-12-19); see also docs/research.md §2

Unverified (needs a library copy): CTA-2034-A formula text and averaging domain; Olive patent slope units (and the
PIR-steeper-than-SP oddity); exact Harman shelf parameters; Shaw 1974 tabulated values; Wiener & Ross canal gain;
Allison tables; 5128 vs 45CA quantified differences; home pressure-zone gain; Toole's small-room distance decay.
