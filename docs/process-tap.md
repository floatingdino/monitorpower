# Process taps (system-wide capture) — T05 spike notes

Code: `Sources/MPAudio/SystemAudioTap.swift` (tap + aggregate + IOProc), `AggregateDevice.swift`,
`AudioPermissions.swift`. Tests: `Tests/MPAudioTests/SystemAudioTapTests.swift`.
Verified on macOS 26.6 (Darwin 25.6), Apple Silicon, Xcode 26 toolchain, deployment target 14.4.

## API flow

1. **Find processes to exclude.** `kAudioHardwarePropertyTranslatePIDToProcessObject` (qualifier: `pid_t`)
   gives the HAL "process object" for a PID. Our own process only has one once it has touched the HAL
   (any property read is enough). `kAudioHardwarePropertyProcessObjectList` +
   `kAudioProcessPropertyPID/BundleID/IsRunningOutput` enumerates audio clients.
2. **Describe the tap.** `CATapDescription(stereoGlobalTapButExcludeProcesses: [AudioObjectID])`
   (or `monoGlobalTap…`, or `stereoMixdownOfProcesses:` for an include-list). Set
   `isPrivate = true` (visible only to our process), `muteBehavior` (`.unmuted` / `.mutedWhenTapped` /
   `.muted`), `name`. Swift takes `[AudioObjectID]` directly (not `[NSNumber]`).
3. **Create it.** `AudioHardwareCreateProcessTap(desc, &tapID)`. Read `kAudioTapPropertyUID` (CFString)
   and `kAudioTapPropertyFormat` (ASBD). Observed: 2 ch, Float32 interleaved, flags = 9
   (`IsFloat | IsPacked`), 48 kHz = the default output device's rate. Mono tap → 1 ch.
4. **Wrap it in a private aggregate.** `AudioHardwareCreateAggregateDevice` with
   `kAudioAggregateDeviceIsPrivateKey: 1`, a fresh UID, `kAudioAggregateDeviceTapListKey:
   [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: 1]]`,
   `kAudioAggregateDeviceTapAutoStartKey: 0` (see T29 below — **not** 1), and optionally the real output device as
   `kAudioAggregateDeviceSubDeviceListKey` + `kAudioAggregateDeviceMainSubDeviceKey` (clock main).
   The aggregate publishes its streams asynchronously — poll the stream configuration (≤2 s) before
   creating the IOProc.
5. **One IOProc on the aggregate.** `AudioDeviceCreateIOProcIDWithBlock` + `AudioDeviceStart`.
   Input buffer list = *sub-device input channels first, then the tap's channels* (verified: Wing
   Simulator as sub-device → aggregate has 48 + 2 inputs, 48 outputs). The output list drives the
   sub-device. This is the slot for EQ: read tap channels → biquad cascade → write output channels
   (`RenderContext.passthrough` is the no-EQ placeholder). Tap-only aggregate (no sub-device) →
   2 inputs, 0 outputs ("null sink").
6. **Teardown.** `AudioDeviceStop` → `AudioDeviceDestroyIOProcID` → `AudioHardwareDestroyAggregateDevice`
   → `AudioHardwareDestroyProcessTap`. Private aggregates/taps also die with the process.

## Permissions (TCC)

| Need | TCC service | Info.plist key | Notes |
|---|---|---|---|
| Tap delivers audio | `kTCCServiceAudioCapture` ("System Audio Recording Only" in Privacy & Security → Screen & System Audio Recording) | `NSAudioCaptureUsageDescription` | No public status/request API. `AVCaptureDevice` does **not** cover it. |
| Any input device delivers non-silent audio (incl. virtual devices) | `kTCCServiceMicrophone` | `NSMicrophoneUsageDescription` | `AVCaptureDevice.authorizationStatus(for: .audio)` / `requestAccess`. |

Which process gets asked:

* **CLI / `swift test` / `xctest`:** TCC attributes to the *responsible process*, not the binary. Observed
  in `tccd` logs: `requesting=com.apple.xctest`, `responsible=com.anthropic.claude-code`
  (the `claude` binary inside `claude.app`), and the request itself is sent **by `coreaudiod`** on our
  behalf when the tap's I/O starts. From Terminal/iTerm/VS Code the prompt and grant belong to that app.
  The prompt text comes from the responsible app's `NSAudioCaptureUsageDescription` (or a generic one).
* **App bundle:** the bundle itself (by code-signing identity) — the `.app` must carry
  `NSAudioCaptureUsageDescription` (and `NSMicrophoneUsageDescription` for measurement). Ad-hoc signing
  changes identity on each rebuild → grants get lost; sign consistently.
* Do not use `tccutil`/TCC.db edits; grant in System Settings.

Observed timeline (this host, permission **not determined** for the Claude app):

* `AudioHardwareCreateProcessTap`, reading the format, creating the aggregate: **no TCC request, no prompt**.
* `AudioDeviceStart` on the tap aggregate: returns `noErr`, coreaudiod logs `AUTHREQ_PROMPTING
  service=kTCCServiceAudioCapture subject=com.anthropic.claude-code`, result `authValue=0` (denied for now),
  and the **IOProc is never called** (0 cycles in 0.5–1.5 s, also when a working virtual device is clock
  main). It does *not* deliver silent buffers, and it doesn't block the caller.
  → `SystemAudioTap.waitForFirstCycle(timeout:)` is the practical detector; `AudioPermissions.systemAudioCapture()`
  (private `TCCAccessPreflight`, read-only) explains it. Status stayed `notDetermined` afterwards (nobody answered).
* Microphone: already `authorized` for the Claude app, so play/record on the virtual devices captured real data.

## Virtual devices on this host (empirical)

* **Wing Simulator** (`WingSimulator_Device_UID`, 48 in/48 out) and **X32 Simulator**
  (`X32Simulator_Device_UID`, 32/32): libASPL HAL plug-ins, 44.1/48 kHz, at 48 kHz.
* Each **loops output channel N back to input channel N of the same device**, bit-exact, with a fixed
  **128-frame** delay that equals the reported input stream latency (`kAudioStreamPropertyLatency` = 128,
  everything else 0, buffer 512). No cross-talk between channels, no path between Wing and X32.
  (The driver binary mentions an optional shared-memory link to a simulator app — "shm unavailable; loopback only".)
* `PlayRecordSession` therefore aligns sample-accurately on them: recorded click lands at
  `signal index + 128`, exactly `reportedRoundTripFrames`.

## Gotchas / design notes for T12 (engine)

* **Sample-rate mismatch.** Tap format rate = the tapped device's rate; aggregate rate = main sub-device's rate.
  `kAudioSubTapDriftCompensationKey: 1` makes the HAL resample the tap to the aggregate clock. Never set the
  aggregate's nominal rate — that changes the real device's rate for everyone.
* **Drift.** Use the real output device as clock main and drift-compensate the tap (as implemented);
  for two real devices (`PlayRecordSession`) the input device is drift-compensated against the output's clock.
* **Feedback loop.** A global tap that includes our own process would re-capture our corrected output: keep
  `excludeCurrentProcess = true` (default) and render from the same process.
* **Mute behaviour.** `.mutedWhenTapped` silences the originals only while our IOProc runs — the right choice for
  "EQ in the path" (if we crash/stop, audio falls back to unprocessed instead of silence). `.muted` silences as long
  as the tap object exists. With permission missing the IOProc never runs, so originals are not muted either
  (expected, not verified — we never muted anything on this unattended host).
* **Which device is tapped.** Assumption (unverified): a global tap's format follows the system default output; when the user switches the
  default output (headphones) the tap's format may change → listen for `kAudioTapPropertyFormat` / default-output
  changes (`AudioDeviceMonitor`) and rebuild tap + aggregate. Not yet verified live.
* **Output = tapped device.** If the EQ output device is the same device the originals play on, use
  `.mutedWhenTapped`, otherwise you hear dry + wet.
* **Stream config is async.** New aggregates expose channels after a short delay; poll before starting.
* **IOProc block runs on the HAL IO thread:** no allocation, locks, Swift `print`, ObjC.
* `AudioDeviceStart` success ≠ running. Use a first-cycle watchdog.
* **Tap auto-start (T29, verified with permission granted, macOS 26.6).** With `kAudioAggregateDeviceTapAutoStartKey: 1`
  coreaudiod registers the aggregate's IO context as an *autostart* context (`HALS_MultiTap::register_autostart_context`)
  that only runs while a tapped process is producing output: `AudioDeviceStart` returns `noErr`,
  `kAudioDevicePropertyDeviceIsRunning` stays 0 and the IOProc is never called — indistinguishable from a missing
  permission. It hit every tap kind (global, include-list, device-stream) whenever nothing tapped was playing at start.
  `PrivateAggregateDevice` now defaults to 0; the IOProc then runs immediately and the tap delivers silence until
  something plays.
* **Device-stream taps bind at start (T29).** A `CATapDescription(processes:deviceUID:stream:)` tap only captures a
  process's IO on that stream if the process is already running output on the device when the tap aggregate starts;
  output started later yields silence (an IOProc started later *is* captured once one was running at start). Stereo/mono
  mixdown taps (with or without `deviceUID`) pick up later-starting output. The live self-test keeps a silent IOProc on
  X32 running before it starts the engine. Note: a stereo mixdown of the 32-ch X32 scales ch 1/2 by about −20.7 dB.

## Tap gain: mixdown vs device stream (T49, measured live)

Measured on the user's Scarlett 2i4 USB (one output stream, 4 channels, 48 kHz), correction on, no profile: a
**−40.00 dBFS** 1 kHz probe tone played by another process arrives in the tap at

| Tap | `CATapDescription` | Level in the tap |
|---|---|---|
| global stereo mixdown (product default until T49, `.global`) | `stereoGlobalTapButExcludeProcesses:` | **−46.17 dBFS** (−6.2 dB) |
| stereo mixdown restricted to the device (`.outputDeviceOnly`) | same + `deviceUID` | −46.18 dBFS |
| global mono mixdown | `monoGlobalTapButExcludeProcesses:` | −46.16 dBFS |
| **device stream, excluding** (`.outputDeviceStream`, T49) | `excludingProcesses:deviceUID:stream: 0` | **−40.00 dBFS** on tap channels 0/1, silence on 2/3 |

* The device-stream tap is **unity gain** and has the stream's own format (4 channels here): tap channel k = device
  output channel (stream's first channel + k).
* Mixdown gain depends on the device's channel count in a way we don't know (−6.2 dB on this 4-channel stream, about
  −20.7 dB on the 32-channel X32 Simulator, see T29 above). Do not compensate it with a formula; use the stream tap.
* The **excluding** device-stream tap also captured a process that started playing 4 s *after* the tap started — the
  "binds at start" problem (T29) was seen with the include-list variant `processes:deviceUID:stream:`, not with this one
  (one test; keep an eye on it).
* The product engine therefore taps the output stream that carries the main output channels (docs/engine.md → "Device-
  stream tap"). Channels on other streams of the same device are not tapped, so they are not muted and play normally.
  Assumption (unverified on a multi-stream device): the `stream` index is the position in `kAudioDevicePropertyStreams`
  (output scope), and device channels are numbered across streams in that order (`AudioDevice.outputStreams()`).

## Unverified

* Real captured system audio content (needs System Audio Recording permission + something playing).
* `.muted` / `.mutedWhenTapped` effects on originals (would alter what the user hears).
* Rendering to a physical output device; latency of tap → output.
* Behaviour across default-output changes, sleep/wake, device unplug while tapping.
* Prompt wording/flow inside a bundled `.app` (T14).
* Two *physical* devices in `PlayRecordSession` (aggregate path is exercised only with two virtual devices that share
  the host clock, so real drift compensation is untested).
