# MPEngine — live slot-in correction (T12)

Code: `Sources/MPEngine/` (`EQRenderer.swift`, `CorrectionEngine.swift`, `TapBackend.swift`, `ProfileResolver.swift`,
`SleepWake.swift`). Tests: `Tests/MPEngineTests/`. Background: `docs/process-tap.md`, `docs/research.md` §4.

## Architecture

```
 apps ──► coreaudiod mix ──► process tap (muted-when-tapped) ─┐
                                                              │  private aggregate device
                       real output device (clock main) ◄──────┤  (tap drift-compensated to the device clock)
                                                              │
                     one IOProc on the aggregate:  tap channels → EQRenderer → device output channels
```

| Type | Role |
|---|---|
| `EQRenderer` | Core Audio–independent DSP: per-channel biquad cascades (stereo-linked or per channel), preamp, crossfaded program swaps, bit-transparent bypass ramp, linked safety limiter + NaN/Inf guard. Zero added latency. |
| `CorrectionEngine` | Owns the tap backend + aggregate + IOProc; output selection (`.followDefault` / `.device(uid:)`); rebuilds on device events; status/observability; permission watchdog; safety guards. |
| `TapBackend` (internal) | `SystemTapBackend` wraps MPAudio's `SystemAudioTap` (global stereo tap, product path). `DescribedTapBackend` builds a tap from any `CATapDescription` (process include-lists, device-scoped taps) — needed for the live test and the experimental `.outputDeviceOnly` source until MPAudio grows that API. |
| `ProfileResolver` | `ProfileStore` + `AssignmentTable` → profile + bypass for an output (uid / name / data source); installs itself as the engine's profile provider and re-resolves on store changes. |

Tap sources (`CorrectionEngine.TapSource`):

* `.global(mute:excludedPIDs:)` — stereo mixdown of every process except ours. Product default with `.mutedWhenTapped`.
* `.outputDeviceOnly(mute:)` — experimental: same but restricted (`CATapDescription.deviceUID`) to what is sent to the
  output device, so apps pinned to *other* devices are not captured/muted/redirected. Unverified live.
* `.processes(pids:deviceUID:stream:)` — unmuted tap of specific processes (optionally one device stream). Tests/diagnostics.

Product wiring (T13/T14 is a few lines):

```swift
let engine = CorrectionEngine(configuration: .init(output: .followDefault,
                                                   source: .global(mute: .mutedWhenTapped),
                                                   allowPhysicalOutput: true, ioBufferFrames: 256))
let resolver = ProfileResolver(store: ProfileStore())
resolver.attach(to: engine)      // per-device profile on every output change + on store edits
try engine.start()               // throws .systemAudioPermissionMissing if TCC isn't granted
for await s in engine.statusUpdates() { /* menu-bar UI */ }
engine.bypass = true             // ramped, bit-transparent
```

Safety guards (defaults): rendering to a non-`.virtual` device and any muting source both require
`allowPhysicalOutput = true`. The engine never changes the default device, volume, sample rate or (beyond the
optional per-client `ioBufferFrames`) buffer size.

## Threading model

| Thread | Does | Never does |
|---|---|---|
| HAL IO thread (IOProc) | `RenderState.renderCycle`: walk buffer lists, `EQRenderer.process`, timing counters | allocate, block, ObjC, Swift ARC (release build), log |
| Engine queue (serial) | start/stop, rebuilds, device events, watchdog timer, profile provider calls | DSP |
| Notification queue (serial) | status handlers / `AsyncStream` yields | — |
| Any caller | `apply(profile:)`, `bypass`, `status` (thread-safe) | — |

**Program hand-off (control → audio).** A program (all coefficients, preamps, limiter constants for one sample rate) is
compiled on the caller's thread and written into one of **4 preallocated slots** that the audio thread does not
reference (at most 3 are referenced: current, previous-while-crossfading, pending). The slot index is published in a
tiny mailbox. The audio thread only calls `os_unfair_lock_trylock` on it at the start of each slice — it can never
block; if the control side holds the lock (a few dozen ns), the audio thread keeps its program and retries next
slice. On acceptance it warm-starts the new program with the old program's filter state and crossfades old→new over
`transitionSeconds` (20 ms). Posts that arrive during a crossfade wait for it to finish (the newest one wins). Slot
memory is never freed while the renderer lives, so nothing is deallocated on the audio thread. Audio-thread counters
are plain word stores read racily by `statistics()`/`status` (may be one slice stale, never torn).

(Swift `Synchronization.Atomic` needs macOS 15 and swift-atomics is not a dependency, hence the try-lock mailbox.)

**Realtime safety — how it was verified.**

* `RealtimeSafetyTests.testProcessDoesNotAllocateOrTouchARC`: hooks the Swift runtime's instrumentation entry points
  (`_swift_allocObject`, `_swift_retain`, `_swift_release`) and counts calls *made by the audio thread* across 4000
  callbacks while another thread posts new programs and toggles bypass every 0.3 ms (≈2000 swaps): **0 allocations,
  0 retains, 0 releases** in debug and release.
* `IOCycleTests.testIOCycleBodyIsRealtimeSafe`: same probe on the full IOProc body (buffer-list walk +
  `mach_absolute_time` + renderer): **0/0/0 in release**; the unoptimised debug build makes 2 retain/release pairs
  per cycle on closure contexts (lock-free atomics, never freeing) — release is the shipping configuration.
* Plain `malloc` could not be hooked (macOS 26 xzone malloc bypasses `malloc_logger` and zone function pointers);
  the RT code has no direct `malloc` calls and only raw-pointer storage. Locks: by inspection the only lock primitive on
  the RT path is `os_unfair_lock_trylock`. The probe found and fixed a real retain (class property load of the
  renderer in the IOProc) — now accessed via `Unmanaged._withUnsafeGuaranteedRef`.

## Device changes

`AudioDeviceMonitor` events → engine queue → debounced (`restartDelay`, 0.3 s) full rebuild (new tap, new aggregate,
coefficients rebuilt for the new rate with cleared state):

| Event | Action |
|---|---|
| default output changed (follow-default mode) | rebuild onto the new device; the profile provider (resolver) runs *before* I/O starts, so the new device never plays with the old profile |
| sample rate of the current output changed | rebuild (aggregate rate follows the clock-main device; renderer recompiles) |
| data source of the current output changed (e.g. headphone jack) | rebuild + re-resolve profile (uid + data source rules) |
| current output disappeared (unplug) | tear down → `.waitingForDevice`; rebuild when it (fixed mode) or a new default (follow mode) appears |
| device list changed while `.waitingForDevice` / `.failed` | retry |
| IO stalled (no cycles for 2 watchdog ticks) | rebuild (covers sleep/wake and Bluetooth renegotiation in CLI processes) |
| `NSWorkspace.didWakeNotification` | rebuild (app processes with a main run loop) |

Channel / rate mismatches: the tap is resampled to the output clock by the HAL (`kAudioSubTapDriftCompensationKey`);
the EQ runs at the aggregate's nominal rate. Output channels default to the device's
`kAudioDevicePropertyPreferredChannelsForStereo` pair (channel 0 on mono devices). Mono tap → both outputs; stereo tap
→ mono output = (L+R)/2; more outputs than programs → the last program (right) is reused. Hog mode (another pid) →
`.outputDeviceHogged`; aggregate/multi-output devices → `.unsupportedOutputDevice` (can't be nested).

Permission: the first-cycle watchdog (`firstCycleTimeout`, 2 s) — `AudioDeviceStart` succeeds but the IOProc never runs
when System Audio Recording is not granted → `.systemAudioPermissionMissing(status:)` with the read-only TCC preflight
status, and the engine disarms. A *revoked* permission is reported by others as silent buffers instead — not detected
(we can't tell silence from "nothing playing").

## Latency budget (48 kHz)

| Stage | Frames | Notes |
|---|---|---|
| EQRenderer | 0 | IIR, no look-ahead limiter |
| Tap → our IOProc → output presentation | `ioDeltaFrames` = output − input sample time of the cycle (measured live, in `status.latency`) | ≈ one IO buffer + both safety offsets |
| Tap capture internal buffering | unknown (≤ 1 cycle expected) | unverified |
| Output device latency | `outputDeviceFrames` | paid by direct playback too, not "added" |

Estimate: ≈ 1–2 IO buffers added → 10.7–21 ms at 512 frames, 5.3–10.7 ms at `ioBufferFrames: 256`, 2.7–5.3 ms at 128
(OnlyEQ reports ~10 ms at 256). DSP cost (release): **26.7 µs per 512-frame stereo callback with 10 biquads = 0.25 %
of the 10.67 ms period** (0.32 % while crossfading); debug build 1.25 ms (11.7 %).

## Measured (offline tests)

* Transfer function vs `FilterCascade` (65 536-sample impulse, 1/12-oct 20 Hz–20 kHz, 3 profiles incl. 10 random
  peaks, HP/LP, disabled filters, per-channel overrides): max error **< 1e-6 dB** (budget 0.05 dB); also at 44.1 and
  96 kHz after a rate change. White noise vs MPCore `BiquadProcessor`: bit-identical.
* Preamp exact (bit-equal to `x · 10^(dB/20)`), bypass bit-transparent (also for > 0 dBFS input), limiter output peak
  = threshold exactly (−0.3 dBFS) with +12 dB boost on full-scale input, bit-transparent below threshold.
* Swap click metric (max |second difference| during the swap ÷ steady-state max, two tones 1 kHz + 97 Hz, large EQ
  change): crossfade **1.00×**, instant warm switch 2.2×, naive cold restart 4.9×; bypass ramp 1.00× vs 9.5× hard.
  Bound asserted: ≤ 1.1× and no amplitude overshoot > 5 %.

## Tap coverage matrix (verify with the user present — T16)

| Case | Expectation | How to check |
|---|---|---|
| Normal apps (Music, Safari/Chrome, Spotify, games, Zoom output) | covered, dry muted | play pink noise in each; bypass toggle must change tone, no doubled (dry+wet) comb filtering |
| System sounds / alerts | **unknown**: alerts go to the "system output device" | Sound settings → play alert with system output = default and ≠ default |
| Apps pinned to a non-default device | `.global`: captured + muted there and *redirected* to our output (!); `.outputDeviceOnly`: untouched | pin an app (e.g. DAW) to the displays' speakers |
| Hog-mode / exclusive apps (Audirvana, Roon exclusive, some DAWs) | not covered; engine reports `.outputDeviceHogged` | start exclusive playback before/after the engine |
| DRM playback (Safari FairPlay, TV app, Netflix) | **unknown** (may be silent in the tap) | play protected content; listen + check status `cycles` |
| AirPlay outputs | **unknown**; may refuse to join an aggregate; ~2 s latency | select AirPlay as default |
| Bluetooth outputs | expected to work; renegotiation → stall watchdog rebuild | AirPods: switch profiles (mic on/off) |
| Multi-output devices / user aggregates as default | refused (`.unsupportedOutputDevice`) | select a Multi-Output Device |
| Call apps (VPIO ducking) | ducking attenuates the tapped mix | FaceTime call while music plays |
| Default output switch / unplug / sleep | rebuild ≤ 0.5 s + start time | switch in Control Centre; unplug Scarlett; sleep 1 min |
| Dry signal muted | `.mutedWhenTapped` silences originals only while our IOProc runs | kill the process: audio must fall back to dry, not silence |

## What forces the virtual-device fallback (T18 driver)

* DRM content that is excluded from (or silenced in) process taps.
* Hog-mode apps (they own the device; a virtual default output would sit in front of them).
* AirPlay devices that refuse aggregation, or unacceptable added latency on them.
* Alerts/system sounds that bypass the tap when the system output device is separate.
* Any OS update that changes tap muting semantics or adds a per-session consent that can't be kept granted.

## Requested changes outside MPEngine

1. **MPAudio `SystemAudioTap`: accept a custom tap description** — e.g. `Options.includeProcesses: [pid_t]?`,
   `Options.deviceUID: String?`, `Options.stream: Int?` (mapping to `CATapDescription(processes:deviceUID:stream:)`,
   `stereoMixdownOfProcesses:`, and `deviceUID` on the global description), or `init(description: CATapDescription)`.
   Then `DescribedTapBackend` (a near-copy of SystemAudioTap's aggregate/IOProc code) can be deleted.
2. **MPAudio `SystemAudioTap.start`: optional `bufferFrameSize`** applied before `AudioDeviceStart` (the engine now
   sets it right after start, which costs one reconfiguration).
3. **MPAudio `SystemAudioTap.RenderContext`**: a public memberwise init would let tests drive render blocks without
   Core Audio (MPEngine uses its own `TapIO` struct meanwhile).
4. `AudioDevice` could expose `preferredStereoChannels` and `hogModeOwner` (MPEngine reads them itself via `EHAL`).

## Unverified (permission was `notDetermined`, nobody present)

* Every live audio path: the tap delivering audio, the EQ'd result on Wing, muting behaviour, rendering to a physical
  device, measured `ioDeltaFrames`, rebuild on real default-output / rate / data-source changes, unplug, sleep/wake.
  What *was* exercised live: tap + aggregate creation with the Wing Simulator as clock main and a process-scoped
  X32 tap, `AudioDeviceStart`, and the first-cycle watchdog producing `.systemAudioPermissionMissing(notDetermined)`.
* `LiveEngineTests.testLiveTapEQIntoWingSimulator` will verify the applied response (±0.5 dB, 100 Hz–16 kHz) once the
  permission is granted to the Claude app; its analysis code is validated offline by `testLiveAnalysisOnSyntheticRecording`.
* `MP_LIVE_ENGINE_TEST=1 swift test --filter testProductPathGlobalMutedTapToDefaultOutput` (optional
  `MP_LIVE_ENGINE_SECONDS`, default 10) runs the product path to the default physical output with the default
  ProfileStore's assignments — only with someone at the speakers.
