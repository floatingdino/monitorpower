# iPhone as measurement mic via Continuity: desk spike (T39)

Desk research only. No iPhone was tested and no audio was played or recorded. Sources checked 2026-11-30.

## Verdict: needs a hardware test, leaning no-go for the wizard's default path

- **Not a no-go yet.** MonitorPower can already record from a second input device. `DuplexIOSession` builds a private
  aggregate with the output as clock main and the input drift-compensated. `AudioDevice` already knows the
  `continuityCaptureWired/Wireless` transports. The sweep and T26 substitution tools can measure an iPhone input as
  they are. Nothing in Apple's documentation says the stream is unusable.
- **Not a go either.** Apple documents nothing about what the iPhone does to the audio before it reaches the Mac: the
  codec, sample rate, gain control, noise suppression or high-pass filtering. The Mac-side mic-mode controls are the
  user's choice only, and they apply to apps that use voice processing. The iOS path that HouseCurve and the
  published per-model curves rely on (`AVAudioSession.Mode.measurement`) can only be set from an app running on the
  iPhone. It can't be set from macOS. A generic per-model curve therefore has no proven link to the Continuity stream.
- **What settles it:** the 15-minute test below, using the EMM-6 rig and the existing `mpcal measure` and
  `mpcal miccal derive` commands. If the stream turns out to be linear, unprocessed and repeatable, T39 becomes an
  "advanced input with an accuracy notice" feature, calibrated per phone through T26. It does not become the default
  "no measurement mic" path.

## Findings

### 1. How the Continuity mic appears on the Mac

- Apple presents it as part of Continuity Camera (macOS 13 / iOS 16 or later, same Apple Account, Wi-Fi and Bluetooth
  on, within about 10 m; USB also works and is Apple's first troubleshooting step). Users pick the iPhone under
  System Settings > Sound > Input or in an app's own settings. Apple's page frames it for Macs without a mic. On such a
  Mac the phone must be in landscape, stationary, with its screen off
  ([Mac User Guide: use iPhone as a webcam/microphone](https://support.apple.com/guide/mac-help/mchl77879b8a);
  [WWDC22 "Bring Continuity Camera to your macOS app"](https://developer.apple.com/videos/play/wwdc2022/10018/)).
- Core Audio has dedicated transport types, `kAudioDeviceTransportTypeContinuityCaptureWired` and
  `…ContinuityCaptureWireless`. Apple's pages for them carry no description
  ([wired](https://developer.apple.com/documentation/coreaudio/kaudiodevicetransporttypecontinuitycapturewired),
  [wireless](https://developer.apple.com/documentation/coreaudio/kaudiodevicetransporttypecontinuitycapturewireless)).
  `mpcal devices` already prints this transport.
- No primary source states the sample rate, channel count or codec, or says whether the mic needs the camera session
  running. One third-party macOS project says the input is 48 kHz, but that is unverified
  ([iHearYou README](https://github.com/fumakill4/iHearYou)). WWDC23's tvOS session describes the phone mic as a
  separate audio-session port type (Continuity Microphone) but gives no format details
  ([WWDC23 10256](https://developer.apple.com/videos/play/wwdc2023/10256/)).
- Our own constraint: MonitorPower never changes sample rates, and both devices must already run at the same rate
  (user guide). If the iPhone input is fixed at 48 kHz, the Scarlett has to be set to 48 kHz in Audio MIDI Setup.

### 2. Processing: voice DSP, AGC, noise suppression, codec

- On macOS, `AVCaptureDevice.MicrophoneMode` has Standard ("standard voice DSP"), Wide Spectrum ("minimizes"
  processing, which is not the same as none) and Voice Isolation
  ([enum](https://developer.apple.com/documentation/avfoundation/avcapturedevice/microphonemode),
  [wideSpectrum](https://developer.apple.com/documentation/avfoundation/avcapturedevice/microphonemode/widespectrum)).
  `preferredMicrophoneMode` is documented as the mode *the user selects in Control Center*. An app can read it, and
  observe `activeMicrophoneMode`, but there is no documented way for an app to set it
  ([preferredMicrophoneMode](https://developer.apple.com/documentation/avfoundation/avcapturedevice/preferredmicrophonemode),
  [activeMicrophoneMode](https://developer.apple.com/documentation/avfoundation/avcapturedevice/activemicrophonemode)).
  Apple's help says the Mic Mode menu only appears in apps that support it
  ([Mac User Guide: mic modes](https://support.apple.com/guide/mac-help/mchle82b42f0)). In practice these are
  voice-processing (VPIO) apps such as FaceTime. MonitorPower uses a plain HAL IOProc, so Mac-side voice processing
  should not be involved.
- **The unknown is the phone side.** Apple says nothing about whether the iPhone runs AGC, noise suppression, a
  high-pass filter or a lossy codec on the stream it sends. A developer asked on Apple's forums how to read a Core
  Audio input's mic-mode status and got no Apple answer
  ([forum 757948](https://developer.apple.com/forums/thread/757948)). No published measurement of the Continuity
  path turned up, from REW users, HouseCurve or Faber. Blog coverage is qualitative.
- On iOS itself, the default modes do process the input. `AVAudioSession.Mode.measurement` exists to "minimize"
  system processing, uses the primary mic and disables some dynamics processing
  ([Apple: Mode.measurement](https://developer.apple.com/documentation/avfaudio/avaudiosession/mode-swift.struct/measurement)).
  Developers report that other modes add processing that measurement mode removes
  ([forum 695892](https://developer.apple.com/forums/thread/695892)). Only an app running on the phone can request
  this mode.

### 3. Latency and clock

- Apple staff say the delay before the first I/O cycle varies by transport and can't be predicted. Continuity Camera is
  their example of a long one ([forum 829743](https://developer.apple.com/forums/thread/829743)). `mpcal measure`
  records lead silence and finds the sweep by deconvolution, so a long but constant start delay costs nothing. A very
  long start delay could still clip the lead window, which the test checks.
- Clock: the phone runs its own clock. Our two-device path drift-compensates the input to the output clock, the same
  way as for any USB mic, so steady drift is handled. Risks that remain are dropouts or rate jumps on the wireless
  link, and whether the HAL lets a Continuity device join a private aggregate at all. Neither is documented.
- No loopback reference: `--loopback-channel` must be on the input device, and the iPhone has only its mic. Absolute
  delay and per-channel timing (T13) would be unavailable with an iPhone, but magnitude response is unaffected.
- **Swept sine vs RTA (T38):** a constant delay and compensated drift are harmless to a swept-sine deconvolution.
  Time-varying gain (AGC) or adaptive noise suppression is not: it bends the measured response, and the damage tracks
  the sweep rate. A magnitude-only pink-noise RTA average is immune to delay and drift, but it is the *worst* case for
  stationary-noise suppression: steady pink noise is exactly what such suppressors attenuate. If the phone
  suppresses noise, T38's moving-mic mode is ruled out for the iPhone, and Apple's "stationary" condition for
  mic-less Macs also sits badly with a walking mic. Sweeps stay possible if the test passes.

### 4. How good are raw iPhone mics (native path)?

- HouseCurve calls the built-in mics surprisingly flat and acceptable for tuning. Against a calibrated mic they roll
  off below about 60 Hz and above about 16 kHz. HouseCurve applies a moderate boost ("Internal Mic Compensation"),
  uses the bottom mic on iPhones, and says new devices should measure about the same. A case can spoil it
  ([HouseCurve: microphones](https://housecurve.com/docs/usage/microphones),
  [measure setup](https://housecurve.com/docs/manual/measure_setup)).
- Faber Acoustical measured the 15 Pro / 16 Pro / 17 Pro in an anechoic chamber against a PCB lab mic, through
  SignalScope in measurement mode. The 15 Pro and 16 Pro agreed closely. The 17 Pro's mic moved and its
  high-frequency response varies much more, so a "per-model curve" has to be per model and can't be assumed across
  generations. Faber tested one unit per model, so unit-to-unit spread is unknown
  ([Faber: iPhone 17 Pro](https://www.faberacoustical.com/blog/2025/ios/iphone/measured-iphone-17-pro-microphone-frequency-response-and-directivity/),
  [iPhone 15 Pro Max](https://www.faberacoustical.com/blog/2024/ios/iphone/measured-iphone-15-pro-max-microphone-frequency-response-and-directivity/)).
- Studio Six Digital ships a generic "typical iPhone" calibration and suggests correcting it against a calibrated
  meter. It publishes no accuracy figure ([Studio Six: calibration](https://www.studiosixdigital.com/tools-and-utilities/calibration)).
- **All of this describes the native measurement-mode path.** Whether the Continuity stream matches it is the core
  unknown, so borrowed curves can't be trusted. Only a T26 substitution cal made through the Continuity path itself
  counts.

### 5. Alternatives that reach the same goal ("I don't own a measurement mic")

| Option | Effort | Notes |
|---|---|---|
| **Recommend a cheap calibrated USB mic** (miniDSP UMIK-1/-2, Dayton UMM-6; individually calibrated, roughly US$100) | S (docs + first-run assistant text) | Already fully supported: cal files load (research §3), and the two-device drift-compensated path works. This is the most reliable answer. |
| **Import a HouseCurve measurement** | S–M | HouseCurve exports saved measurements as a mono 32-bit float WAV impulse response (48 kHz, peak at 250 ms, 1 s long). Export needs its paid Tuning Bundle ([file formats](https://housecurve.com/docs/manual/file_formats), [measurements tool](https://housecurve.com/docs/manual/measurements_tool)). We would need a small IR → response importer (FFT plus windowing, which MPMeasure already has). `fit` already accepts REW/CSV response tables, so a REW-style export from any phone app works today. The measurement uses HouseCurve's own stimulus and timing. |
| **Companion iOS capture app** (records in `Mode.measurement`, sends the WAV to the Mac) | L | The only way to reach the native, documented low-processing path from our side. It needs a new iOS target, signing, a transfer channel and clock handling (the phone records independently, so it would need a sync chirp in the stimulus). Not worth it before the USB-mic and import options. |
| **Continuity mic directly** | M if the test passes | See the verdict. Per-phone T26 cal required. Accuracy notice. Sweeps only. |

## Unknowns that only hardware can settle

1. Whether the iPhone input can join MonitorPower's private aggregate, and its nominal rate and channel count.
2. Whether the level is linear (no AGC or limiter) across about 20 dB of sweep level.
3. Whether stationary noise and slow sweeps are suppressed (noise suppression), and whether there is a high-pass
   filter or strong low-frequency roll-off.
4. Whether the response is repeatable run to run and wired vs wireless (dropouts, codec artefacts).
5. Whether a T26 substitution cal from the Continuity path transfers to a second position within about ±1.5 dB of the
   EMM-6.
6. Whether Control Center offers a Mic Mode while `mpcal` records, and whether the phone moving during capture breaks
   the connection (relevant to T38).

## Hands-on test plan (about 15 minutes, existing commands only)

The rig is as in `docs/first-run-checklist.md` §4: Scarlett out 1 = right monitor (`--out-channel 1`), EMM-6 on input
2 (`--in-channel 1`) with its cal file. The monitor volume stays fixed throughout. Every command with
`--allow-physical-output` is **audible**. Do a `--dry-run` first. Take the iPhone out of its case. Leave the 27 Hz
machinery running for once: it serves as a probe for noise suppression.

1. **Expose the device (2 min).** Connect the iPhone by USB, select it once under System Settings > Sound > Input,
   then set the input back to what it was. Run `mpcal devices --inputs`. Note the iPhone's name, transport (should be
   `continuityCaptureWired`), channels and sample rate. If the rate differs from the Scarlett's, set the Scarlett to
   the iPhone's rate in Audio MIDI Setup.
2. **Reference (2 min).** EMM-6 on its stand at the listening position:
   `mpcal measure --output Scarlett --out-channel 1 --input Scarlett --in-channel 1 --mic-cal ~/Downloads/29652.txt --level -20 --repeats 4 --allow-physical-output --save ref.json --label emm6-pos1`
3. **Swap (1 min).** Put the iPhone's bottom-edge mic exactly where the EMM-6 capsule was, bottom edge pointing at
   the speaker, phone in landscape, screen off. Run `mpcal measure ... --input iPhone --in-channel 0 --dry-run` to
   confirm the plan, including the private aggregate.
4. **Linearity / AGC (3 min).** Run the same command at `--level -40`, `-30` and `-20`, each with `--repeats 2`
   and `--save iphone-m40.json`, `iphone-m30.json`, `iphone-m20.json`. *Pass:* the 1/3-octave summary moves 10 ± 0.5 dB per step above 100 Hz with the same
   shape, and `inconsistentRepeats` is not reported. While the −20 run plays, open Control Center and note whether a
   Mic Mode menu appears.
5. **Noise suppression (2 min).** Run `--level -20 --duration 12 --save iphone-slow.json`. *Pass:* same shape as the
   3 s sweep within 1 dB, 100 Hz–10 kHz. Also check that the quality report's tonal-noise section still shows the
   27.06 Hz series that the EMM-6 run found, and that the lead-silence noise floor is not near digital silence. A
   missing hum series or a gated floor means noise suppression is on.
6. **Wireless (2 min).** Unplug the cable, leaving the phone in place, and repeat the `-20` run with
   `--save iphone-wifi.json`. *Pass:* same as step 4 within 1 dB, and no dropouts or ragged high frequencies.
7. **Calibrate and check transfer (3 min).**
   `mpcal miccal derive --method substitution --dut iphone-m20.json --reference ref.json --save iphone-cal.txt`.
   Note the trusted range, `reflectionRipple` and the warnings. Then move to a second spot about 50 cm away and run
   the EMM-6 measurement again, then the iPhone with `--mic-cal iphone-cal.txt`. *Pass:* the two 1/3-octave summaries
   agree within ±1.5 dB from 60 Hz to 10 kHz.

**Outcome:** steps 4–7 all pass gives a go (sweep-only, per-phone cal). A failure in step 4 or 5 gives a no-go: the
phone processes the stream and nothing on the Mac can switch that off. Steps 1 and 3 failing (no aggregate, rate
mismatch you can't fix) is a no-go for the current architecture. A failure in step 6 alone means USB only.

## Recommended backlog outcome

- **T39:** keep it as `spike`, re-scoped to "run the hardware test above". Don't schedule wizard work until it
  passes. If it passes: add an iPhone input option in the Measure wizard, behind a per-phone T26 cal requirement (no
  generic per-model curves), with an accuracy notice. Sweeps only. If T38 lands, exclude the iPhone from the
  moving-mic mode until a separate test shows the RTA isn't suppressed.
- **New small row (proposed):** first-run assistant (#3) and user-guide text for "no measurement mic", recommending a
  calibrated USB mic. This is the dependable answer for "universal".
- **New optional row (proposed, S–M):** import an impulse-response WAV (HouseCurve export) as a measurement, so phone
  users with HouseCurve can feed `fit`.
- **Reject for now:** companion iOS capture app (L, a new platform, and it duplicates what HouseCurve already does).
