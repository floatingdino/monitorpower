# Hearing support — design (2026-12-19)

This doc drives backlog Wave 7 (HL1–HL6). It covers support for listeners with hearing loss or tinnitus without
adding UI bloat. Exposure protection (dose, break reminders, the loudness ceiling) is a separate wave, Wave 6 (H1–H14),
described in [`hearing-exposure-research.md`](hearing-exposure-research.md). This wave doesn't depend on it.

## Principle: hearing belongs to the listener, not the device

Device profiles describe a transducer in a room. Hearing describes the person listening. So hearing support is one
**"My hearing" layer**, set up once and applied on top of whichever profile is playing. It is never stored in a
profile and never exported.

Signal order (per channel):

```
fitted EQ ──► tone trims (T35) ──► hearing layer (per ear) ──► preamp recomputed ──► limiter
```

The layer goes in through the same seam as tone trims: `ProfileResolver.renderTransform`. That gives glitch-free
live updates, the loudness-matched bypass (T31) and the safety limiter for free. Bypass removes the layer too,
because bypass means "hear the uncorrected device".

## What it does

1. **Hearing compensation from an audiogram.** Per-ear hearing thresholds (dB HL) at the standard audiometric
   frequencies 250, 500, 1k, 2k, 3k, 4k, 6k and 8k Hz. Missing points are allowed, and a single entry can apply to
   both ears.
   - **Gain rule (half-gain, conservative):** gain(f) = clamp(0.5 × (HL(f) − 20), 0, 10) dB. There is no gain for
     thresholds of 20 dB HL or better, never a cut, and at most +10 dB at any frequency. The audiogram is
     interpolated on log frequency. Gain tapers to 0 dB from 250 Hz down to 125 Hz (bass boost wastes headroom and
     isn't what the half-gain rule is for), holds the 8 kHz value up to 10 kHz, and tapers to 0 dB at 16 kHz (keeps
     hiss and sibilance down).
   - **Filters:** a fixed bank of peaking filters at the audiogram frequencies (Q 1.3), with gains solved by a
     reweighted least-squares (towards minimax) iteration so the bank's response matches the gain curve within
     1 dB from 250 Hz to 8 kHz. Very steep audiograms (gain slope over ~15 dB/octave) can't be followed that
     closely: up to ~3.7 dB at the corner. This is deterministic and dependency-free (RTProfile only), and it doesn't need RTFit.
     Bands with ~0 dB gain are dropped.
   - **Per ear:** on headphones the left ear's layer goes on the left channel and the right ear's on the right.
     On speakers (opt-in) both ears hear both speakers, so the layer is the power average of the two ears' gain
     curves and is applied to both channels.
   - **Headroom:** the preamp is lowered by the headroom the extra filters need, using the same rule as tone trims
     (`ToneTrimComposer.effective`). With different ears, both channels take the larger of the two drops, so
     the layer never shifts the left/right balance. The layer never raises the peak level, so it can't add clipping or raise
     the maximum output. (It does change the tonal balance, and the listener may turn the volume up. The docs say
     so, and the Wave 6 exposure work is where that gets measured.)
2. **Tinnitus notch (experimental, off by default).** One notch, one octave wide, centred on a frequency the user
   types in (1–12 kHz), on both channels. It is based on tailor-made notched music therapy (Okamoto et al.
   2010). A larger randomised controlled trial (Stein et al. 2016) found no significant benefit over placebo, so
   the copy says "experimental, evidence is mixed" and makes no promise.
3. **Not built here, macOS already does it:** Background Sounds (masking noise), Mono Audio and left/right
   balance (System Settings → Accessibility → Audio). The setup sheet links there. HL6 checks that the process
   tap path doesn't break them.

## Scope rules (decided by the coordinator, the user may override)

| Question | Default |
|---|---|
| Which outputs | Profiles with `kind == .headphones`. The "Also apply on speakers" toggle extends it to every profile (ears averaged). |
| Output with no resolved profile | Layer not applied (no engine program to attach it to). Known gap, listed in HL6. |
| Exports (EQ APO, REW, CamillaDSP…) | Never include the layer: it is personal, not a property of the device. |
| Off by default | Yes. Nothing applies until the user sets up an audiogram and switches the layer on. |
| Pitch-matching tone for the notch | Not built in this wave: it needs audible output with the user present. The user types a frequency (e.g. from an audiologist). Follow-up HL6. |
| Apple Health audiogram import | Spike first (HL4): macOS HealthKit availability is unverified. |
| Medical claims | None. "Adjusts the sound to an audiogram you enter". Not "corrects", "treats" or "hearing aid". |

## UI budget (the anti-bloat rules)

- **Popover:** no new control. When the layer is active on the current output, the plot legend shows a small
  "+ hearing" tag, and the corrected curve includes it.
- **Options → Settings:** one "Hearing" section with one row: a switch, a summary ("Left/right audiogram · notch
  6 kHz"), and a "Set up…" button. No new tab.
- **Setup sheet:** both ears' audiogram grid (steppers per frequency; "same for both ears" checkbox), a preview
  plot of the resulting gain per ear, "Also apply on speakers", the tinnitus notch (switch + frequency, marked
  experimental), and a link to macOS Accessibility → Audio. The sheet is closed again once setup is done.
- **Hotkey + App Intent:** "Toggle hearing adjustment" (no extra popover switch).

## Settings model

`AppSettings.hearing: HearingSettings?` (absent = never set up). `HearingSettings` lives in RTProfile so the
composer and tests don't depend on RTAppKit:

```
HearingSettings { enabled: Bool, left: Audiogram, right: Audiogram, sameForBothEars: Bool,
                  applyToSpeakers: Bool, notch: TinnitusNotch? }
Audiogram { thresholds: [Double: Double] }       // Hz → dB HL, lenient Codable, out-of-range values clamped −10…120
TinnitusNotch { enabled: Bool, frequencyHz: Double }   // clamped 1 000…12 000
```

## References

- Okamoto H. et al. (2010) *Listening to tailor-made notched music reduces tinnitus loudness and tinnitus-related
  auditory cortex activity.* PNAS 107(3).
- Stein A. et al. (2016) *Clinical trial on tonal tinnitus with tailor-made notched music training.* BMC Neurology 16:38.
- Half-gain rule: Lybarger (1944), the classic starting point for linear amplification prescriptions. NAL-R and
  later rules refine it. This is deliberately the simplest rule, capped low.

## Apple Health import (HL4 spike)

**Answer: no.** A macOS app can compile and link HealthKit code, but it can't read any Health data on the Mac.

- **The framework is on macOS 13+, but the store is not.** The local SDK (MacOSX 26.5) marks `HKHealthStore`,
  `HKAudiogramSample` and `HKAudiogramSensitivityPoint` `API_AVAILABLE(… macos(13.0))`. Apple's
  [About the HealthKit framework](https://developer.apple.com/documentation/healthkit/about-the-healthkit-framework)
  says macOS 13 and later has no copy of the HealthKit store, so apps there can't read or write data. HealthKit
  syncs only between iPhone, Apple Watch, Vision Pro and iPad (iPadOS 17+).
- **`HKHealthStore.isHealthDataAvailable()` returns `false` on macOS**
  ([docs](https://developer.apple.com/documentation/healthkit/hkhealthstore/ishealthdataavailable())). Other calls
  fail with `errorHealthDataUnavailable`
  ([Setting up HealthKit](https://developer.apple.com/documentation/healthkit/setting-up-healthkit)).
- **No Mac entitlement.** [`com.apple.developer.healthkit`](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.healthkit)
  lists only iOS, iPadOS and visionOS. Whether a Developer ID, non-sandboxed app could get it doesn't matter:
  the Mac has no store to authorise against. Whether Apple would grant it to a Developer ID app is *unverified*.
- **The data model would have fit.** On iPhone, a third-party app that has read permission can read per-ear,
  per-frequency points. These are `sensitivityPoints` (max 30, frequency-ascending). Each point has `tests`
  (macOS 15.1+/iOS 18.1+ in the SDK) carrying `side` left/right, `sensitivity` in dB, `masked`, conduction type
  `air` and an optional clamping range. `leftEarSensitivity`/`rightEarSensitivity` are deprecated as of iOS
  18.1. That AirPods Pro Hearing Test results show up as `HKAudiogramSample` with both ears filled in is
  *unverified* (Apple docs say only that the Hearing Test saves to Health).
- **Routes that would work** (all out of scope): (a) an iOS companion app that reads the audiogram and hands it
  to the Mac, via iCloud/CloudKit or a file. This needs App Store or TestFlight provisioning with the HealthKit
  capability, plus a second product to maintain. (b) Parsing the Health app's "Export All Health Data" zip,
  which the user exports from iPhone and opens on the Mac. Whether that export includes audiogram per-ear
  points, and in what schema, is *unverified*.

**Recommendation: don't build HL4 now.** Manual entry in the setup sheet stays the plan. It takes about 8
frequencies × 2 ears read off the Health app's audiogram screen, and the sheet should link to that screen as a
hint. Look at this again only if (1) a future macOS SDK documents a HealthKit store on Mac
(`isHealthDataAvailable()` true), or (2) users ask for it. If (2), spike the Health-export-file parser first,
because it needs no entitlement and no iOS app.
