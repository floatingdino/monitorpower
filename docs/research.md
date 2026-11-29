# MonitorPower research (T06)

Prior art, licences, formats and platform APIs, written to support decisions. **All sources were checked on 2026-11-29**
unless a row gives another date. **UNVERIFIED** marks a claim not confirmed from a primary source (it comes from memory, a
secondary site or a forum). Repo licence, activity and release data come from the GitHub REST API on that date.

---

## 1. Existing solutions preflight

| Tool | Measure | Auto-fit PEQ | System-wide apply (macOS) | Per-device | Licence / cost | Maintained? | Gap vs MonitorPower |
|---|---|---|---|---|---|---|---|
| **REW** ([site](https://www.roomeqwizard.com/)) | Yes (sweeps, RTA, mic cal) | Yes ("Match response to target") | No | n/a | Freeware with donation, plus a paid Pro upgrade (EULA not read: **UNVERIFIED** which features are Pro-only) | V5.31.3 (2024-07-25) stable; site lists macOS 10.15–14 | Measurement and fitting only, closed source, Java UI. You still need a separate system-wide EQ to apply the result |
| **AutoEq** ([repo](https://github.com/jaakkopasanen/AutoEq)) | No (imports 3rd-party headphone data) | Yes (headphones) | No | n/a | Code is MIT. Data has no stated licence (see §2) | Last commit 2025-07-20 | Headphones only. A data and fitting source, not a runtime |
| **CamillaDSP** + CamillaGUI ([repo](https://github.com/HEnquist/camilladsp), [gui](https://github.com/HEnquist/camillagui-backend)) | No | No | Yes, but only through a loopback device: its CoreAudio doc says "It is recommended to use BlackHole" ([backend_coreaudio.md](https://github.com/HEnquist/camilladsp/blob/master/backend_coreaudio.md)) | Manual configs | Engine GPL-3.0 or MPL-2.0 (ASIO builds GPL-3 only). GUI GPL-3.0 | Active, v4.1.3 (2026-04-09) | Needs BlackHole. No measurement or fit. Stops when the capture sample rate changes |
| **eqMac** ([repo](https://github.com/bitgapp/eqMac)) | No | AutoEq integration (headphones) | Yes, through its own HAL loopback driver | Not documented | Apache-2.0 for the public code (v1.3.2). Newer releases (v1.9.2, 2026-09-19) come from a private fork. Pro tier is paid (Expert/parametric EQ, AU hosting) | Active | Driver-based. Parametric EQ is Pro-only. No room measurement |
| **SoundSource 6** ([site](https://rogueamoeba.com/soundsource/), [6.0 post](https://weblog.rogueamoeba.com/2025/12/04/soundsource-6-is-here/)) | No | AutoEq-powered "Headphone EQ" | Yes (per-app and system). Hosts AU (no VST) | Per-app; per-device **UNVERIFIED** | $49, or $25 upgrade (per press coverage). macOS 15–27 | v6.2.0 (2026-11-11) | Closed and paid. No room measurement or fit |
| **HouseCurve** ([site](https://housecurve.com/)) | Yes | Yes (PEQ or convolution filters) | No (iOS app) | n/a | Free tier; paid price not listed | Active | iOS only. Exports filters for some other EQ to apply |
| **Sonarworks SoundID Reference** | Yes (with their mic) | Yes (proprietary) | Yes ("Systemwide" app plus plugins) | Yes | About $249 for speakers + headphones (retailer listings, **UNVERIFIED** at vendor) | Active | Paid and closed. Studio-oriented |
| **Equalizer APO / FxSound** ([EAPO](https://sourceforge.net/projects/equalizerapo/)) | No | No | **Windows only** (EAPO GPL-2; FxSound AGPL-3, JUCE) | EAPO `Device:` | Free | EAPO is stable | Not macOS. Matters only as the de facto **text format** (§3) |
| **BlackHole / Loopback setups** ([BlackHole](https://github.com/ExistentialAudio/BlackHole)) | No | No | Routing only; you run an EQ host on BlackHole | Manual | BlackHole GPL-3.0 (commercial licence on request). Loopback paid | Active | Admin install, and the user must switch the default device. This is the plumbing the BACKLOG decided to avoid |
| **Process-tap EQ apps** (new since 2024) | No | No (import only) | **Yes, muted global process tap → biquads → real device, no driver** | **Yes** | See below | Active | **No measurement or room fit.** Otherwise they cover the playback half of MonitorPower |
| ↳ [OnlyEQ](https://github.com/zollans/OnlyEQ) | | | SwiftPM, no Xcode project. About 10 ms latency at 256 frames | Per-device profiles; imports AutoEq/EAPO/REW/peqdb | **Unlicense (public domain)** | pushed 2026-11-10, 51★ | Closest prior art. Code can be reused without attribution |
| ↳ [MacEQ](https://github.com/jatinindia/MacEQ) | | | Watchdog, BT renegotiation, sample-rate follow, exclusion of call apps | Per-device; convolution | MIT | pushed 2026-11-01 | Good reference for robustness |
| ↳ [FineTune](https://github.com/ronitsingh10/FineTune) | | | Per-app taps, hog-mode banner | | GPL-3.0 (do not copy code) | 10k★ | Per-app volume and EQ |
| ↳ [ParaEQ](https://github.com/wabsto1/ParaEQ), [EasyEQ](https://github.com/gzldc/EasyEQ), [SonarForge](https://github.com/ethancooke/SonarForge) | | | | | MIT, MIT, Apache-2.0 | small | More references |
| **AU / plugin hosts**: Hosting AU ([KVR](https://www.kvraudio.com/product/hosting-au-by-juno-ju-x)), Element ([repo](https://github.com/kushview/element)), Carla ([repo](https://github.com/falkTX/Carla)), Insert Basic ([thread](https://gearspace.com/threads/insert-basic-a-free-systemwide-host-for-macos.1462516/)) | – | – | Insert Basic is described as a free system-wide AU host for macOS 14.2+ (**UNVERIFIED**, forum) | – | Hosting AU freeware (2014, stale). Element GPL-3.0-or-later (JUCE; AU/VST/VST3/LV2/CLAP), v1.2.0 2026-08. Carla GPL-2.0+, v2.5.10 2025-07 | Element and Carla active | None is a calibration tool. Element and Carla are GPL and heavy |

**Verdict: build a custom integrated app, and reuse pieces.** Nothing free on macOS does measure → room fit → system-wide
apply → per-device in one tool. The closest free *pipeline* is REW (measure and fit) plus OnlyEQ or MacEQ (apply; they import
REW and EAPO text). That pipeline needs two tools and manual steps, and has no verify loop. The integrated, verified flow is
the real differentiator.

- **Reuse:**
  - Study OnlyEQ (Unlicense) and MacEQ (MIT) for the process-tap engine design and its failure handling. Code may be lifted
    with no licence burden (MIT needs the notice kept).
  - RBJ cookbook biquads.
  - AutoEq's optimiser *approach* (MIT, so porting the ideas or code is fine).
  - AutoEq/EAPO text formats as the interchange.
- **Don't reuse:** FineTune, CamillaDSP, BlackHole, Background Music, Element or Carla code. They are GPL, which conflicts with
  any non-GPL distribution.
- **Don't bundle:** third-party headphone measurement data (§2).

---

## 2. AutoEq

### Licences
| Item | Finding | Source |
|---|---|---|
| Code | **MIT**, © 2018–2022 Jaakko Pasanen. Standard text with no data clause | [LICENSE](https://github.com/jaakkopasanen/AutoEq/blob/master/LICENSE) |
| Measurement data (`measurements/`) | **No licence stated** anywhere in the repo README. The data is third-party work (oratory1990, crinacle, Rtings, Innerfidelity, Headphone.com, etc.) | [README](https://github.com/jaakkopasanen/AutoEq) |
| oratory1990 data | oratory1990 has objected publicly to a commercial product built on AutoEq using his measurements, and suggested they license the data. Treat it as **non-commercial / ask permission** (**UNVERIFIED**: Reddit comment via a mirror) | [thread mirror](https://lr.sudovanilla.org/r/oratory1990/comments/psnjr4/oratory1990s_list_of_eq_presets_update_21092021/hdw6whl/?context=3) |
| crinacle data | No explicit terms found. Crinacle sells and controls his database. **UNVERIFIED**: treat as all rights reserved | – |
| Harman targets (`targets/Harman *.csv`) | The curves come from Harman International research (Olive et al., AES papers). AutoEq holds digitised numeric versions with no licence. A frequency curve is arguably factual data, but there is **no explicit grant (UNVERIFIED)**. Lowest risk: name them "Harman-style", digitise them ourselves from published papers, or fetch them at runtime | – |

**Implication:** shipping AutoEq-derived *code* is fine. Shipping a **bundle** of measurements or results is a licensing
risk, especially for a paid product. Fetching on demand is the norm: eqMac, SoundSource and OnlyEQ all fetch or integrate
AutoEq. OnlyEQ's README states the data "belongs to those projects and people".

### Repo layout (verified via the GitHub API)
```
results/
  README.md            # "recommended" list: one best result per model (6033 models)
  INDEX.md             # full index, ~8.85k lines, ~850 kB: "- [Name](./<source>/<rig>/<Name>) by <source> on <rig>"
  RANKING.md, hesuvi.zip
  <source>/            # oratory1990, crinacle, Rtings, Innerfidelity, HypetheSonics, … (25 dirs)
    README.md          # per-source list
    <rig-or-type>/     # e.g. over-ear, in-ear, "711 in-ear", "GRAS 43AG-7 over-ear", "EARS + 711 over-ear"
      <Model>/
        <Model> ParametricEQ.txt
        <Model> FixedBandEQ.txt
        <Model> GraphicEQ.txt
        <Model>.csv
        <Model> minimum phase 44100Hz.wav / 48000Hz.wav
        <Model>.png, README.md
measurements/<source>/data/<over-ear|in-ear|earbud>/<Model>.csv   # columns: frequency,raw
measurements/<source>/name_index.tsv
targets/*.csv          # columns: frequency,raw  (e.g. "Harman over-ear 2018.csv", "Harman in-ear 2019.csv",
                       #  "... without bass.csv", "Diffuse field ISO 11904-1.csv", "zero.csv", "Harman loudspeaker in-room flat 2013.csv")
```
Result CSV columns: `frequency,raw,smoothed,error,error_smoothed,equalization,parametric_eq,fixed_band_eq,equalized_raw,equalized_smoothed,target`.

### Exact formats (from `results/oratory1990/over-ear/Sennheiser HD 800/`)
ParametricEQ.txt is EAPO syntax:
```
Preamp: -6.1 dB
Filter 1: ON LSC Fc 105 Hz Gain 6.4 dB Q 0.70
Filter 2: ON PK Fc 1928 Hz Gain 3.5 dB Q 1.28
...
Filter 6: ON HSC Fc 10000 Hz Gain -4.2 dB Q 0.70
```
FixedBandEQ.txt has the same syntax: 10 `PK` bands at 31, 62, 125 … 16000 Hz, all `Q 1.41`, plus `Preamp:`.
GraphicEQ.txt is a single line, `GraphicEQ: 20 -0.2; 21 -0.2; 22 -0.2; …` (127 points, ratio 1.0563 per
`autoeq/constants.py`).

### Fetch vs bundle
- Recommended: download `results/INDEX.md` once and cache it (raw responses carry `cache-control: max-age=300`). Parse it into
  the searchable list (name, source, rig, path). On selection, fetch
  `https://raw.githubusercontent.com/jaakkopasanen/AutoEq/master/results/<path>/<Model> ParametricEQ.txt` (URL-encoded).
  Better still, fetch the measurement CSV and fit it ourselves with MPFit against our own target.
- Pin a commit SHA in URLs for reproducibility, and set a descriptive User-Agent. GitHub publishes no ToS limit for
  raw.githubusercontent.com. The unauthenticated REST API allows 60 requests/hour, so **avoid the API for browsing** and use
  INDEX.md.
- Also consider [peqdb.com](https://peqdb.com) (OnlyEQ uses it; terms not checked, **UNVERIFIED**).

---

## 3. Interchange formats

### Equalizer APO config ([Configuration reference](https://sourceforge.net/p/equalizerapo/wiki/Configuration%20reference/))
```
Device: Scarlett 2i4; Headphones          # all words of a pattern must match; ';' separates alternatives
Channel: L R                              # or 1 2, or all
Preamp: -6.5 dB
Filter 1: ON PK Fc 50.0 Hz Gain -10.0 dB Q 2.50
Filter 2: ON PEQ Fc 100 Hz Gain 1.0 dB BW Oct 0.167
Filter 3: ON LSC Fc 105 Hz Gain 5.0 dB Q 0.70     # LSC/HSC: Q optional (since 1.2.1); "LSC 10.8 dB" form = slope
Filter 4: ON HS 12dB Fc 500 Hz Gain 5.0 dB        # LS/HS 6dB|12dB: fixed-order shelves, no Q
Filter 5: ON HPQ Fc 20.0 Hz Q 0.500               # LP/HP (no Q), LPQ/HPQ, BP, NO, AP (Q required)
Filter 6: ON IIR Order 2 Coefficients b0 b1 b2 a0 a1 a2
GraphicEQ: 20 0.0; 25 -1.75; 30 -3.2              # linear interpolation on log-f, flat outside
```
- The number after `Filter` is ignored.
- `Modal` is a peaking variant with `T60 target`.

### REW
- **Filter export** ([EQ window help](https://www.roomeqwizard.com/help/help_en-GB/html/eqwindow.html)): "Export filter
  settings as text" is a convenience format **REW cannot reload**. Use `.req` to round-trip in REW. The EAPO page says EAPO's
  `Q` form equals REW's *Generic* equaliser export. Typical file (header and spacing are **UNVERIFIED**; parse tolerantly):
  ```
  Filter Settings file
  Room EQ V5.31.3
  Equaliser: Generic
  Filter  1: ON  PK       Fc   48.50 Hz  Gain  -7.20 dB  Q  6.000
  Filter  2: OFF None
  ```
  Other EQ types emit `PA`, `BW/60`, etc. Example from the help: `Filter 1: ON  PA   Fc   129.1Hz (  125 +2 )   Gain -18.5dB  BW/60  4.0`.
  Import only Generic/EAPO-style lines; reject the others with a message.
- **Measurement text export** ([File menu help](https://www.roomeqwizard.com/help/help_en-GB/html/file.html)):
  - .FRD-compatible. Comment lines start with `*`.
  - Data lines are `freq SPL_dB phase_deg` (phase 0.0 if none).
  - The delimiter is configurable (space, tab or comma), with a decimal dot by default.
  ```
  * Measurement data measured by REW V5.31.3        (header text UNVERIFIED)
  * Freq(Hz) SPL(dB) Phase(degrees)
  20.000 72.31 -35.2
  20.299 72.40 -36.0
  ```

### CamillaDSP YAML (engine v4.1.3; [README](https://github.com/HEnquist/camilladsp))
```yaml
title: "Living room"            # optional
description: "MonitorPower export"
devices:
  samplerate: 48000
  chunksize: 1024
  capture:  { type: CoreAudio, channels: 2, device: "BlackHole 2ch" }
  playback: { type: CoreAudio, channels: 2, device: "Scarlett 2i4 USB" }
filters:
  preamp: { type: Gain, parameters: { gain: -6.1, scale: dB } }
  peq1:   { type: Biquad, parameters: { type: Peaking,  freq: 1928, gain: 3.5, q: 1.28 } }   # or bandwidth: (oct)
  ls1:    { type: Biquad, parameters: { type: Lowshelf, freq: 105,  gain: 6.4, q: 0.7 } }    # or slope: dB/oct
  fir:    { type: Conv,   parameters: { type: Wav, filename: /path/fir.wav, channel: 0 } }
pipeline:
  - type: Filter
    channels: [0, 1]            # null/omitted = all channels; [] = none
    names: [preamp, ls1, peq1]
```
For export, emit only `filters` + `pipeline` (plus optional `devices`). Leave out `mixers` and `processors`.

### Mic calibration files ([REW cal-file rules](https://www.roomeqwizard.com/help/help_en-GB/html/calfiles.html))
- Only lines that **begin with a number** are data: `freq_Hz gain_dB [phase_deg]`, frequencies strictly increasing, at least two points.
- Separators: space, tab or `, ` (a comma needs a following space).
- **Sign: the cal values are *subtracted* from the measurement.**
- Gain is normally 0 dB at 1 kHz.
- Sensitivity headers:
  - USB mics use `Sens Factor =1.2345dB, SERNO: XXXXXXX`. REW honours it only for UMIK-1/-2/-X, EARS, UMM-6, Omnimic and similar.
  - Analog mics use `Sensitivity -12.34 dBFS` (dBFS at 94 dB SPL).
- **miniDSP UMIK-1/2** (per the REW rules above): the first line is quoted, e.g. `"Sens Factor =-1.378dB, SERNO: 7001234"`, followed by
  `20.0<TAB>-1.92`. miniDSP supplies separate 0° and 90° files ([miniDSP FAQ](https://support.minidsp.com/support/solutions/articles/47000681633-which-direction-should-i-point-the-umik-1)).
- **Dayton (EMM-6 / iMM-6 / UMM-6)**: downloaded by serial number. Headers vary (`*1000Hz …`, legacy CALSOD blocks, `Sens…`).
  Forum reports conflict on the add/subtract sign. **UNVERIFIED**: no Dayton spec found. Parser rule: ignore non-numeric lines,
  extract `Sens`/`Sensitivity` if present, apply REW's subtract convention, and offer an "invert" toggle.

---

## 4. Core Audio process taps

### API flow (Apple: [AudioHardwareCreateProcessTap](https://developer.apple.com/documentation/coreaudio/audiohardwarecreateprocesstap(_:_:)) macOS **14.2**; [sample article](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps); [AudioCap](https://github.com/insidegui/AudioCap) BSD-2)
1. Optionally translate PIDs with `kAudioHardwarePropertyTranslatePIDToProcessObject`. Exclude **our own process**.
2. Create the tap description: `CATapDescription(stereoGlobalTapButExcludeProcesses: [ownObjectID])`.
   - Other initialisers: `stereoMixdownOfProcesses:`, `mono…`, `processes:deviceUID:stream:`, `excludingProcesses:deviceUID:stream:`.
   - Properties: `isPrivate`, `isExclusive`, `isMixdown`, `isMono`, `muteBehavior`, `uuid`, `name`.
   - macOS 26 adds `bundleIDs` and `isProcessRestoreEnabled`.
3. Set `muteBehavior` ([CATapMuteBehavior](https://developer.apple.com/documentation/coreaudio/catapmutebehavior)):
   - `.unmuted` (default) passes the dry signal through as well.
   - **`.muted`** silences the tapped processes' output (required for EQ, otherwise you hear dry plus wet).
   - `.mutedWhenTapped` mutes only while a client reads the tap.
4. Call `AudioHardwareCreateProcessTap(desc, &tapID)` and read `kAudioTapPropertyUID` / `kAudioTapPropertyFormat`.
5. Create a **private** aggregate device (`AudioHardwareCreateAggregateDevice`):
   - Main sub-device = the real output device UID.
   - `kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: true]]`.
   - `kAudioAggregateDeviceTapAutoStartKey`.
   - A private tap is needed when the aggregate is private ([sudara gist](https://gist.github.com/sudara/34f00efad69a7e8ceafa078ea0f76f6f)).
6. Process audio: `AudioDeviceCreateIOProcIDWithBlock` on the aggregate, then tap input → biquads → output buffers, then `AudioDeviceStart`.
7. Tear down in reverse: stop, destroy the IOProc, destroy the aggregate, destroy the tap.

### Permission
- Info.plist key: **`NSAudioCaptureUsageDescription`**. Xcode doesn't list it, so add it manually.
- TCC service: "System Audio Recording". The prompt appears **the first time an aggregate device containing a tap starts**.
- There is **no public API** to check or request it. AudioCap uses private TCC SPI behind a flag. Do not ship SPI.
- A revoked permission shows up as **silent buffers**, not an error ([Apple forum](https://developer.apple.com/forums/thread/825780)).
- **CLI vs app bundle (UNVERIFIED)**:
  - A bare CLI has no Info.plist, so TCC attributes the request to the *responsible* process (Terminal, iTerm, the Claude app).
  - For predictable behaviour, run tap code from the bundled `.app` (Info.plist embedded), or embed an Info.plist into the CLI
    with the linker flag `-sectcreate __TEXT __info_plist`.
- The purple recording indicator stays on whenever EQ is active (OnlyEQ and MacEQ READMEs).

### Minimum OS
- Apple documents 14.2.
- Every process-tap EQ found (OnlyEQ, MacEQ, EasyEQ, ParaEQ) **requires 14.4**. The reason is not stated in a primary source.
- The 14.2 global-tap volume-halving bug on devices with more than 2 channels is reported in the sudara gist and
  [Apple forum 806799](https://developer.apple.com/forums/thread/806799).
- BACKLOG's 14.4 floor is correct.

### Does a muted global tap cover "every output signal"? (the user's definition of "universal")
| Case | Status |
|---|---|
| All normal apps (players, browsers, games, Zoom output) | **Yes.** This is the design of every process-tap EQ above |
| Our own output | Must be excluded, or it feeds back |
| System alert sounds | **UNVERIFIED.** Alerts may go to the separately chosen "system output device" (`kAudioHardwarePropertyDefaultSystemOutputDevice`). Test in T05 |
| Apps pinned to a non-default device | A global tap captures process output; whether it is muted and captured regardless of destination device is **UNVERIFIED**. OnlyEQ says taps fix "apps escaping the EQ because they pin their output device" |
| Hog-mode / exclusive apps (Audirvana, Roon exclusive, some DAWs) | **Likely not covered.** If another process hogs the real device, our aggregate cannot write to it. FineTune shows a hog-mode banner, and CamillaDSP warns hog mode breaks loopback. Detect `kAudioDevicePropertyHogMode` and warn |
| DRM / protected playback (FairPlay in Safari, TV app) | **UNVERIFIED.** No primary source found. Must be tested on hardware (T16). The fallback is a warning |
| Bluetooth | Works. MacEQ handles BT renegotiation with a retry and watchdog |
| AirPlay | **UNVERIFIED.** AirPlay devices often cannot join aggregates, and they add about 2 s of latency. Treat as unsupported until tested |
| Call apps (VPIO ducking) | MacEQ routes active-call apps around the EQ because macOS call ducking attenuates the tapped stream. Plan an exclusion list |
| Latency added | About 10 ms at a 256-frame buffer, configurable 128–1024 (OnlyEQ). The tap path adds one IO cycle on top of normal output latency |

**Pitfalls to handle in T12/T13:**
- Rebuild the tap and aggregate on default-output, sample-rate or device-list change.
- Read the tap format on every rebuild; never assume 48 kHz.
- Enable drift compensation on the tap.
- Add a watchdog for silent or no-callback periods (sleep, BT).
- Handle duplicate aggregate UIDs (`'nope'`/1852797029 if one already exists): use unique UIDs and clean up stale devices at launch.
- Add a limiter or preamp guard.

---

## 4b. Intercepting input before other apps

**Verdict: NO.** On macOS 14.4–26 there is **no public way** to process a physical input device so that *other* apps
selecting that same device receive the processed signal. A **virtual input device (AudioServerPlugIn) is unavoidable** for
"process the mic for Zoom, browsers and DAWs".

| Question | Finding |
|---|---|
| (a) Can process taps touch input? | **No.** Apple's [CATapDescription](https://developer.apple.com/documentation/coreaudio/catapdescription) says the tap's stream "is a mix of all of the specified processes' output audio". Taps capture or mute process *output* only. Nothing replaces or modifies a device's input stream |
| (b) Any HAL interposition? | **No.** Aggregate devices are new devices that a client must select; they don't alter the source device for others. Hog mode only grants exclusive access, which *blocks* other clients. Apple provides no hook into another device's IO for third parties. The only way to present a new signal to other apps is to publish a device: an **AudioServerPlugIn** ([Apple article](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in), installs to `/Library/Audio/Plug-Ins/HAL`, the article says reboot) or an **AudioDriverKit** dext ([AudioDriverKit](https://developer.apple.com/documentation/audiodriverkit)). AudioDriverKit needs the Apple-granted `com.apple.developer.driverkit.family.audio` entitlement and user approval of the system extension, and it targets hardware (heavier) |
| (c) How others do it | **Krisp** installs HAL drivers ("Krisp Microphone"/"Krisp Speaker", bundle `ai.2Hz.KrispSpeakerDriver`) and the user selects them per app (**UNVERIFIED**: secondary listings). **Loopback** uses ACE on macOS ≤14.4.1 (an enhanced audio plug-in needing Reduced Security and admin) and its new "ARK" backend on 14.5+: an admin password, no startup-security change, no reboot ([RA blog](https://weblog.rogueamoeba.com/2024/06/07/now-you-can-install-loopback-in-under-one-minute/)). Whether ARK installs a HAL plug-in is not stated. **SoundSource** does output processing (taps or ARK) and doesn't publish a processed mic. **NVIDIA Broadcast** is Windows-only (**UNVERIFIED**). **BlackHole** is a HAL plug-in: the pkg prompts a restart; manual install is `sudo killall -9 coreaudiod` ([README](https://github.com/ExistentialAudio/BlackHole)) |
| (d) Auto-default | Yes. `kAudioHardwarePropertyDefaultInputDevice` (and `…DefaultOutputDevice`) is settable with `AudioObjectSetPropertyData`; Background Music does this for output (**UNVERIFIED** settability, from headers/memory). Apps on "System default" (e.g. Zoom "Same as System") follow automatically. **Apps pinned to the physical mic keep the raw mic.** They must be switched manually, and the UI should list them where detectable. Restore the user's default on quit or crash: persist the previous default and restore it at the next launch |
| (e) Lightest option | Write a **minimal AudioServerPlugIn** that publishes an input+output device acting as a loopback. Our app writes the processed mic into its hidden output side, and its input side is the virtual mic, so no custom IPC is needed. BlackHole's "mirror device" (`kDevice2_*`, `kDevice_IsHidden`) demonstrates the hidden-output plus visible-input pattern. Licence options: **[libASPL](https://github.com/gavv/libASPL) MIT** (C++17 helper, "production-ready", derived from Apple sample code under MIT-style terms); Apple's sample from the Creating-an-Audio-Server-Driver article (licence not stated on the page, **UNVERIFIED**, Apple sample-code licence is usually permissive); [roc-vad](https://github.com/roc-streaming/roc-vad) MPL-2.0 as a libASPL example. Avoid copying BlackHole (GPL-3 or paid licence) and Background Music (GPL-2) unless the project is GPL. **The same plug-in can also serve as the fallback virtual OUTPUT device.** One driver exposing two devices (virtual mic, virtual speaker) covers the input feature and any output case the tap misses (hog, DRM). Cost: admin install, a coreaudiod restart (or reboot), a notarised `.driver` bundle, and maintenance across macOS releases |

---

## 5. Plugin hosting

### AU (native; recommended)
- Scan with `AVAudioUnitComponentManager` (predicate or AudioComponentDescription; tags, no instantiation) ([doc](https://developer.apple.com/documentation/avfaudio/avaudiounitcomponentmanager)).
- Instantiate with `AVAudioUnit.instantiate(with:options:completionHandler:)` or `AUAudioUnit.instantiate`. The handler
  fires on an arbitrary thread ([doc](https://developer.apple.com/documentation/avfaudio/avaudiounit/instantiate(with:options:completionhandler:))).
- Option `.loadOutOfProcess`: AUv3 app extensions run out of process on macOS; AUv2 can be loaded out of process with this
  option for crash isolation, at some extra latency and CPU (**UNVERIFIED** details; the doc page has no text). Default to
  out-of-process, with an in-process toggle.
- UI: `AUAudioUnit.requestViewController` returns an `AUViewController`/NSViewController, or nil
  ([doc](https://developer.apple.com/documentation/audiotoolbox/auaudiounit/requestviewcontroller(completionhandler:))).
  Fall back to CoreAudioKit `AUGenericView` for plugins without a UI. AUv2 Cocoa views via `kAudioUnitProperty_CocoaUI`:
  whether `requestViewController` bridges them is **UNVERIFIED**.
- State: `fullState` (a preset-level dictionary, bridged to v2 `ClassInfo`) and `fullStateForDocument` ([doc](https://developer.apple.com/documentation/audiotoolbox/auaudiounit/fullstate)).
  Store it as a plist blob in the profile.
- Validation: `auval -a` lists components and `auval -v <type> <subtype> <manu>` validates one. Run it in CI only on
  user-installed plugins (not hardware-free, so gate it).
- Without AVAudioEngine: drive `AUAudioUnit.internalRenderBlock`/`renderBlock` from the tap IOProc. Allocate `maximumFramesToRender`
  and call `allocateRenderResources()` off the RT thread.

### VST3
- **Licence: MIT since VST 3.8.0 (2025-10-20)**, which drops the GPLv3/proprietary dual licence
  ([Steinberg licensing page](https://steinbergmedia.github.io/vst3_dev_portal/pages/VST+3+Licensing/VST3+License),
  [3.8.0 notes](https://steinbergmedia.github.io/vst3_dev_portal/pages/Versions/Version+3.8.0.html),
  [press release 2025-10-29](https://ocl-steinberg-live.steinberg.net/_storage/asset/819253/storage/master/Press%20Release%20-%202025-10-29%20-%20VST%203.8%20-%20EN.pdf)).
  - The current SDK is 3.8.1 (commit 2026-08-11). Repo `LICENSE.txt` is MIT, "© 2026 Steinberg".
  - The "VST" trademark and logo stay under separate usage guidelines (optional under MIT).
  - The separate **[vst3_c_api](https://github.com/steinbergmedia/vst3_c_api)** header carries a BSD-3-style licence text
    (its Readme still says "dual license", which is stale).
- **Minimal native path without JUCE:**
  - SDK hosting helpers live in `public.sdk/source/vst/hosting/`: `module.h`/`module_mac.mm` (bundle load, factory),
    `plugprovider`, `hostclasses` (HostApplication, HostAttributeList), `connectionproxy`, `processdata`, `eventlist`,
    `parameterchanges`. The SDK samples `EditorHost` and `validator` show the full flow.
  - Steps:
    1. Scan `~/Library/Audio/Plug-Ins/VST3` and `/Library/...`.
    2. Load the module and get the factory.
    3. Create `IComponent` + `IEditController` and connect them.
    4. Call `setupProcessing` and `setActive`, then `process(ProcessData)` from the RT thread.
    5. Implement `IComponentHandler` for parameter edits from the UI.
    6. Editor: `IPlugView::isPlatformTypeSupported(kPlatformTypeNSView)`, then `attached(nsView)`, plus an `IPlugFrame` for resize.
    7. State: `IComponent::getState` + `IEditController::getState` into `IBStream` blobs.
- **Swift interop:**
  - The C++ API is COM-style (FUnknown refcounting, IIDs, multiple inheritance), which Swift C++ interop handles poorly.
  - Option A: a small **Objective-C++ shim target** (C++ SDK inside, an ObjC/C API exposed to Swift). The SDK's CMake build
    has to be replaced with SwiftPM C++ target settings.
  - Option B: import the C API header via a module map and implement host interfaces as hand-built vtables in Swift. Fiddly
    and unsafe.
- **Effort (UNVERIFIED estimate):**
  - Basic effect hosting (stereo, no sidechain or MIDI) with editor and state: about 2–4 dev-weeks via the ObjC++ shim.
  - Robust scanning (crash-isolated out-of-process scan), bus arrangements, latency reporting and edge-case plugins add
    another 2–4 weeks.
  - AU gets out-of-process loading for free; VST3 would need our own helper process.
- **Recommendation:** **defer VST3 (S04)**. Most macOS effect plugins ship an AU alongside VST3, so AU covers the
  "lightweight" goal. Revisit only if users need VST3-only plugins. Then use the ObjC++ shim over the MIT SDK. Do not try
  wrapping VST3 as AU: the SDK's AU wrappers are for plugin *developers* building their own plugins, not for hosts.

---

## 6. PEQ auto-fit algorithms

**REW** ([EQ help](https://www.roomeqwizard.com/help/help_en-GB/html/eqwindow.html)):
- The target is built from: type (full-range, bass-limited, sub, driver), level (manual or auto from the response), LF
  cutoff and slope, bass-management slope, house curve file, and LF Rise / HF Fall.
- "Match Response to Target" places filters greedily, starting where the response deviates most, within the **Match Range**
  ("usually kept below about 200 Hz").
- It stops when the **Flatness Target** is met or filters run out.
- Constraints:
  - **Individual Max Boost** and **Overall Max Boost** (0 means cut-only).
  - Max Q is 5 unless "Allow narrow filters below 200 Hz" is on. With "Vary max Q above 200 Hz", max Q runs from 10 at 200 Hz to 3 at ≥10 kHz.
  - Shelves are allowed only at range ends, and only if the response stays off target for at least ½ octave.
- Refinement: "Optimise gains", "…and Qs", "…and frequencies" (fc within ±10%).
- REW recommends **variable smoothing** before matching.

**AutoEq** ([peq.py](https://github.com/jaakkopasanen/AutoEq/blob/master/autoeq/peq.py), [constants.py](https://github.com/jaakkopasanen/AutoEq/blob/master/autoeq/constants.py), [peq.yaml](https://github.com/jaakkopasanen/AutoEq/blob/master/peq.yaml)):
- Pre-processing:
  - The error is computed as target minus smoothed measurement (1/12-oct smoothing, plus heavy 2-oct treble smoothing above 6–8 kHz).
  - Equalization is limited to **max +6 dB** boost (treble max gain 6 dB) and a **max slope of 18 dB/oct**.
- Init: each peaking filter starts on the largest peak or dip of the remaining error (by width × height). Q comes from the
  peak width and gain from its height. Shelves start at fixed or ranged fc.
- Joint optimisation: `scipy fmin_slsqp` over [log10 fc, Q, gain] for all filters with bounds.
- **Loss = RMSE over [min_f, max_f]**, plus a **sharpness penalty** for high-gain, high-Q peaks (the gain limit scales with 1/Q).
- Default bounds:
  - Peaking: fc 20 Hz–10 kHz, Q 0.18–6 (the 0.18248 floor is AUNBandEQ's 5-octave limit), gain ±20 dB.
  - Shelves: Q 0.4–0.7 ("overshoot" outside that range).
  - Default 10-band config: 8 PK + LS fixed at 105 Hz/Q 0.7 + HS at 10 kHz (5–12 kHz).
- Stops on min std of recent loss (0.002) or a time limit.
- Preamp = −max gain with 0.2 dB headroom.

**Defaults worth encoding in MPFit (room):**
| Default | Value | Basis |
|---|---|---|
| Correction band (room) | 20 Hz to Schroeder (`f_s ≈ 2000·√(RT60/V)`, typically 150–300 Hz). Above that: only broad tilt or shelves, or nothing | REW "Match Range below ~200 Hz"; consensus (**UNVERIFIED** formula source not checked) |
| Boost | Cut-only above Schroeder. Below: individual max +3 dB, overall max +6 dB | REW boost controls; AutoEq 6 dB cap |
| Nulls | Detect deep, narrow dips (e.g. > 6 dB below the smoothed trend, or high position variance across mic positions) and **exclude them** from the loss | Forum consensus (**UNVERIFIED**) |
| Smoothing | Variable (1/48 oct LF → 1/3 HF; REW "var") for room; 1/12 + treble 2-oct for headphones | REW, AutoEq |
| Q limits | ≤ 5 default (≤ 10 for LF modes if enabled), shelves 0.4–0.7 | REW, AutoEq |
| Loss | RMSE in dB on a log-f grid over the band, plus a sharpness penalty; optional per-position weighting | AutoEq |
| Spatial averaging | Average ≥ 5 positions (power average of magnitude), or a moving-mic RTA pass (pink noise, "forever" averaging, ~10 cm/s through the listening area) | [AES paper on spatial averaging](https://www.aes.org/e-lib/download.cfm/22302.pdf?ID=22302); forum consensus (**UNVERIFIED**) |
| Headroom | Preamp = −(max of the summed EQ response) − 0.2 dB, plus a runtime limiter | AutoEq |

---

## 7. Risks and recommended plan changes

1. **Study OnlyEQ (Unlicense) and MacEQ (MIT) before T12/T13.** They already solve the tap engine, device-follow, watchdog,
   per-device swap and limiter. Code can be lifted with no licence burden. Note it as prior art in BACKLOG.
2. **Add an explicit coverage test matrix to T05/T16:** system sounds, a pinned-device app, hog-mode app, FairPlay playback,
   AirPlay, BT, calls. These are the unverified rows in §4, and the "universal" decision depends on them.
3. **Add task T18 "virtual device (AudioServerPlugIn)"** using libASPL (MIT). It exposes a virtual mic for input processing
   (the only route, §4b) and a fallback virtual output for hog or DRM gaps.
   - It changes the "no kernel/HAL driver" decision to "optional HAL plug-in, opt-in, admin install".
   - S02/S03 (passthrough/sidetone to *other apps*) depend on it. Sidetone to headphones alone does not.
4. **TCC:** run all tap code from the bundled `.app`. Have `mpcal` either embed an Info.plist (`-sectcreate`) or hand off to
   the app, otherwise permission is attributed to Terminal. Treat silent buffers as "permission revoked".
5. **T15 (headphone library):**
   - Fetch `results/INDEX.md`, cache it, and pull files on demand by pinned SHA. **Never bundle** measurements or results.
   - Prefer measurement CSV + our own fit.
   - Show source attribution (oratory1990, crinacle, …).
   - Add a "non-commercial data" note if the app is ever sold.
6. **T03 targets:** call them "Harman-style" (don't claim the trademark or data). Build them from our own parametric description, not copied CSVs.
7. **T07 defaults** as in §6: band to Schroeder, cut-only above it, boost caps, null exclusion, sharpness penalty, RMSE loss.
   Mirror AutoEq's shelf Q bounds (0.4–0.7).
8. **T09 import:** treat REW text as import-only (REW can't reload it). Accept only Generic/EAPO-syntax lines. Export
   CamillaDSP as `filters` + `pipeline` only.
9. **S04 VST3: defer.** Licence is no longer a blocker (MIT), but effort and crash isolation don't fit "lightweight". Use AU
   out-of-process first.
10. **Mic cal sign:** default to REW's subtract convention, with an invert toggle for Dayton files.

---

## Sources (all checked 2026-11-29)
- Apple docs (JSON endpoints of developer.apple.com):
  - [AudioHardwareCreateProcessTap](https://developer.apple.com/documentation/coreaudio/audiohardwarecreateprocesstap(_:_:)),
    [CATapDescription](https://developer.apple.com/documentation/coreaudio/catapdescription),
    [CATapMuteBehavior](https://developer.apple.com/documentation/coreaudio/catapmutebehavior),
    [Capturing system audio with Core Audio taps](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps)
  - [Creating an Audio Server Driver Plug-in](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in),
    [AudioDriverKit](https://developer.apple.com/documentation/audiodriverkit)
  - AVAudioUnit / AUAudioUnit pages linked in §5
- AutoEq repo files: LICENSE, README, results/README.md, results/INDEX.md, sample results, peq.yaml, autoeq/peq.py, autoeq/constants.py
- Steinberg VST3 portal, 3.8.0 notes, press release, vst3sdk and vst3_public_sdk repos, vst3_c_api LICENSE
- EAPO configuration reference; REW help (EQ window, File menu, Cal files); CamillaDSP README and backend_coreaudio.md
- Repos and READMEs: OnlyEQ, MacEQ, FineTune, AudioCap, BlackHole, libASPL, eqMac, Element, Carla; Rogue Amoeba blog and product pages
