# RTEngine — live slot-in correction (T12)

Code: `Sources/RTEngine/` (`EQRenderer.swift`, `CorrectionEngine.swift`, `RenderInsert.swift`, `TapBackend.swift`,
`ProfileResolver.swift`, `SleepWake.swift`). Tests: `Tests/RTEngineTests/`. Background: `docs/process-tap.md`, `docs/research.md` §4.

## Architecture

```
 apps ──► coreaudiod mix ──► process tap (muted-when-tapped) ─┐
                                                              │  private aggregate device
                       real output device (clock main) ◄──────┤  (tap drift-compensated to the device clock)
                                                              │
     one IOProc on the aggregate:  tap channels → [pre insert] → EQRenderer → [post insert] → meter → device output channels
```

| Type | Role |
|---|---|
| `EQRenderer` | Core Audio–independent DSP: per-channel biquad cascades (stereo-linked or per channel), preamp, crossfaded program swaps, ramped bypass (level-matched by default, bit-transparent on request — T31), linked safety limiter + NaN/Inf guard. Zero added latency. |
| `CorrectionEngine` | Owns the tap backend + aggregate + IOProc; output selection (`.followDefault` / `.device(uid:)`); rebuilds on device events; status/observability; permission watchdog; safety guards. |
| `RenderInsert` | Dependency-free C-callback hook for a pre-EQ and a post-EQ insert (RTHost's plug-in chains). See "Inserts" below. |
| `TapBackend` (internal) | `SystemTapBackend` wraps RTAudio's `SystemAudioTap` for every source: `SystemAudioTap.Options` with `includedPIDs` / `deviceUID` / `stream` (T20) describes global, device-scoped and include-list taps, and `start(bufferFrameSize:)` sets the IO buffer before `AudioDeviceStart`. (`DescribedTapBackend` and the duplicated HAL helpers were deleted in T22; preferred stereo channels and the hog-mode owner come from `AudioDevice.preferredStereoChannels` / `hogModeOwnerPID`.) |
| `ProfileResolver` | `ProfileStore` + `AssignmentTable` → profile + bypass for an output (uid / name / data source) and, per additional stereo pair, `PairDecision`s (T25); installs itself as the engine's profile and pair provider and re-resolves on store changes. |

Tap sources (`CorrectionEngine.TapSource`):

* `.outputDeviceStream(mute:excludedPIDs:)` — **product default since T49** (with `.mutedWhenTapped`): every process
  except ours on the output device's stream that carries the main channels. Unity gain, the stream's channel layout.
  Falls back to `.global` when it can't be used. See "Device-stream tap (T49)" below.
* `.global(mute:excludedPIDs:)` — stereo mixdown of every process except ours. **Not unity gain** (−6.2 dB measured on a
  4-channel Scarlett, ≈ −20.7 dB on a 32-channel device; docs/process-tap.md). Product default until T49; now the fallback.
* `.outputDeviceOnly(mute:)` — experimental: same mixdown but restricted (`CATapDescription.deviceUID`) to what is sent
  to the output device, so apps pinned to *other* devices are not captured/muted/redirected. Same unknown gain.
* `.processes(pids:deviceUID:stream:)` — unmuted tap of specific processes (optionally one device stream). Tests/diagnostics
  (`LiveSelfTest`); never channel-mapped (its device is not the output device).

Product wiring (T13/T14 is a few lines):

```swift
let engine = CorrectionEngine(configuration: .init(output: .followDefault,
                                                   source: .outputDeviceStream(mute: .mutedWhenTapped),
                                                   allowPhysicalOutput: true, ioBufferFrames: 256))
let resolver = ProfileResolver(store: ProfileStore())
resolver.attach(to: engine)      // per-device profile on every output change + on store edits
try engine.start()               // throws .systemAudioPermissionMissing if TCC isn't granted
for await s in engine.statusUpdates() { /* menu-bar UI */ }
engine.bypass = true             // ramped, level-matched (engine.bypassMode = .bitTransparent for bit-exact)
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

Permission: the first-cycle watchdog (`firstCycleTimeout`, 2 s) is the only permission signal — `AudioDeviceStart`
succeeds but the IOProc never runs when System Audio Recording is not granted → `.systemAudioPermissionMissing(status:)`,
and the engine disarms. `status` is diagnostic only: RTAudio's private TCC preflight is enabled in debug builds and
returns `unknown` in release builds (`AudioPermissions.PrivateTCCDiagnostics.isEnabled`); `.noAudioCycles` is reported
only when that diagnostic positively reads "authorized". A *revoked* permission is reported by others as silent buffers instead — not detected
(we can't tell silence from "nothing playing").

## Inserts (pre/post EQ) and the output meter (T22)

```swift
public struct RenderInsert {            // RTEngine/RenderInsert.swift — RTHost's InsertRenderCallback maps 1:1
    var context: UnsafeMutableRawPointer; var function: @convention(c) (ctx, channels, nChannels, nFrames) -> Void
    var latencyFrames: Int; var owner: AnyObject
    var prepare: (sampleRate, channels, maxFrames) throws -> Void; var latencyProvider: (() -> Int)?
}
engine.setInserts(pre: RenderInsert?, post: RenderInsert?)
```

* **pre** runs in place on a preallocated planar scratch copy of the tap channels (`tapChannels × maxFrames`,
  `maxFrames = max(4096, 2 × ioBufferFrames)`), which then feeds the EQ; the tap buffer itself is untouched.
  **post** runs in place on the device's output channel pointers after the EQ (any stride). Cycles longer than
  `maxFrames` are sliced (inserts never see more than `maxFrames`).
* `prepare` is called on the engine queue with the stream stopped during every rebuild (rate/device change:
  `pre` with the tap channel count, `post` with the output channel count). An insert whose `prepare` throws is left out
  and reported in `Status.insertError`.
* **Live swap without a restart**: while running, `setInserts` prepares the new pair on the engine queue and posts it to
  a per-stream mailbox; the IO thread `os_unfair_lock_trylock`s it at the start of each cycle (never blocks). If inserts
  are already running, the IO thread is first switched to "no inserts" and its adoption awaited (bounded: 4 buffers),
  so an insert is never re-prepared while it renders; the replaced owners are released on the engine queue only after
  the IO thread confirmed the switch (or with the render state, after the IOProc is destroyed). If the IO thread does
  not confirm (stalled device), the stream is rebuilt instead.
* `LatencyEstimate.insertFrames` = Σ `currentLatencyFrames` of the inserts in use (live, via `latencyProvider`, e.g. a
  plug-in chain whose latency changes with bypass); `addedFrames` includes it.
* **Output meter**: after the post insert, per written channel, lock-free word stores — peak with a 300 ms exponential
  decay and RMS averaged over ~300 ms → `Status.outputLevel` (`peakDBFS`, `rmsDBFS`, `maxPeakDBFS`, floor −120 dBFS).
* **Loudness (T75, `Loudness.swift`)**: ITU-R BS.1770-4 / EBU R 128 loudness of the same signal (main output channels
  after the post insert, i.e. corrected, limited, what the device gets) → `Status.outputLoudness` (`momentaryLUFS`
  400 ms, `shortTermLUFS` 3 s, `integratedLUFS`, `integrationSeconds`; nil while not running). IO thread: the
  two-stage K-weighting pre-filter (high shelf + RLB high-pass, coefficients from the analog prototypes by the bilinear
  transform, so any rate; equal to the BS.1770 48 kHz table to 1e-7), Double state, all channels summed with weight
  1.0 (the engine knows no surround roles), accumulated into 100 ms sub-blocks; each sub-block's mean square goes into a
  4096-slot single-producer ring as one 64-bit word (sub-block index | Float32 value), so the reader detects slots that
  are not visible yet without fences. Always on (≈ 2 biquads per sample per channel, two channels per pass). Off the IO thread
  (`LoudnessMeter`, drained by every `status` read, i.e. UI polls and each 1 s watchdog tick): 400 ms gating blocks
  every 100 ms (75 % overlap), short-term window, and a histogram of block loudness (`LoudnessHistogram`: 0.01 LU bins
  from −70 to +20 LUFS with exact per-bin energy) for the −70 LUFS absolute and −10 LU relative gates — constant memory
  for any programme length, within 0.005 LU of exact integration. **Integration window**: LUFS-I integrates since the
  last reset; it resets when the output was below the absolute gate for ≥ 3 s and audio resumes (the new programme
  starts at the first block above the gate, its lead-in included), when the output device, the active profile or the
  bypass state changes (`LoudnessMeter.ProgrammeKey`, compared on each `status` read), and on
  `CorrectionEngine.resetOutputLoudness()`. An engine restart on the same output keeps the integration (the 400 ms / 3 s
  windows restart). `integratedLUFS` is nil until a block has passed the gates. Verified (`T75LoudnessTests`): 1 kHz
  stereo −23 dBFS → −22.99 / −22.99 / −23.01 LUFS at 44.1 / 48 / 96 kHz (also through the IOProc body); EBU Tech
  3341-style cases 2–5 synthesized (−33 → −32.99; −36/−23/−36 → −23.01; −72/−36/−23/−36/−72 → −23.01;
  −26/−20/−26 → −22.98); silence gives no LUFS-I; reset rules; histogram vs exact; IOProc body ×3000 with a thread
  draining and resetting concurrently: 0 allocations (debug: the usual 2 balanced closure retain/releases per cycle).
* **True peak (T76, `TruePeak.swift`)**: ITU-R BS.1770-4 Annex 2 per main output channel — the Annex's 48-tap polyphase
  interpolator (4 × 12 taps) on a sliding window of 12 locals, maximum of the original and interpolated samples, same
  300 ms hold/decay as the sample peak → `OutputLevel.truePeakDBTP` / `maxTruePeakDBTP` (≥ the sample peak). 4× below
  88.2 kHz, 2× (half-sample phase only) up to 176.4 kHz, sample peak above, as the Annex allows. fs/4 sine sampled
  45° off its crests (samples −9.03 dBFS) reads −5.94 dBTP (waveform −6.02; Annex tolerance 0.5 dB). Drives the
  menu-bar needle.
* `Status`, `OutputInfo` and `LatencyEstimate` have public memberwise initialisers (fakes, app tests).

Verified (`InsertHookTests`): ordering pre → EQ → post on strided device channels with slicing (1000 frames in
256-frame slices), tap untouched, no-insert path bit-equal to the plain renderer, meter (0.5 sine: peak −6.02 dB, RMS
−9.03 dB), mailbox adoption on the next cycle, and the full IOProc body with pre + post inserts + meter ×3000 while
another thread posts new insert pairs every 0.2 ms: **0 allocations, 0 retains, 0 releases (release build)**;
debug: 0 allocations, 2 balanced retain/release pairs per cycle on closure contexts, as before. RTHost's
`EngineInsertTests` run real Apple AUs (AUPeakLimiter pre, AUNBandEQ post) through this IOProc body: −3.00 dB at
1 kHz as composed, insert latency 96 frames.

## Several stereo pairs on one device (T25)

A multi-output interface (e.g. Scarlett outs 1–2 = monitors, 3–4 = headphone amp) can get system audio on several
stereo pairs at once, each pair with its own profile.

```
 tap (stereo) ──► EQRenderer (main, configuration.outputChannels / preferred pair) ──► post insert ──► meter ──► outs 1–2
              ├─► lane EQRenderer (2 ch) ──► fade gain ──► lane meter ──► outs 3–4
              └─► lane EQRenderer (2 ch) ──► …                           ──► outs 5–6
```

* **Main pair** = the existing single-pair path (`renderer`, `outputChannels` or the device's preferred stereo
  channels, `ProfileProvider`, `apply(profile:)`, inserts, `Status.outputLevel`). Unchanged; with no lanes the IO
  cycle is bit-identical (`testMainPairUnchangedByAdditionalPairs`).
* **Additional pairs**: `CorrectionEngine.PairSetting { channels, enabled, profile, bypassed }`, set with
  `setPairs(_:)` or a `PairProvider` (`setPairProvider`, installed by `ProfileResolver.attach`). Each pair has its
  own 2-channel `EQRenderer` (preamp, limiter, NaN guard, crossfaded program swaps, ramped bypass); the user
  `bypass` applies to every pair. The pre insert's output (or the raw tap) feeds every pair; the post insert and
  `Status.outputLevel` cover the main pair only. `Status.pairs` (`PairStatus`: channels, enabled, profile, bypass,
  peak meter) and `Status.pairProblems` report them.
* **Lanes** are allocated at every (re)build on the engine queue: the valid requested pairs first, then the device's
  other aligned pairs (2–3, 4–5, …), up to `Configuration.maxAdditionalPairs` (default 8), never overlapping the main
  pair or each other. Lane renderers are cached per pair across rebuilds. So profile changes (crossfade), bypass
  (ramp) and **enable/disable** never restart the stream: enable is a per-lane target (plain word store) that the
  IO thread follows with a 20 ms linear fade; a fully disabled lane is skipped and its channels are not written.
  Only a newly requested pair without a lane (non-aligned, or beyond the cap at the last build) triggers one
  debounced rebuild ("channel pairs changed").
* **Validation**: `CorrectionEngine.pairProblem(_:deviceOutputChannels:primary:)` refuses non-pairs, channels beyond
  the device's output count (`OutputInfo.deviceOutputChannels`, new) and overlaps with the main pair; refused
  settings are listed in `Status.pairProblems` and never rendered.
* **Resolution**: `ProfileResolver.resolvePairs(_:)` returns a `PairDecision` per additional pair named by a rule
  (`AssignmentTable.additionalPairs`), enabled only for an enabled rule on a pair the device has (`isInvalidPair`
  + `problem` otherwise; a missing profile plays flat with a problem). `ProfileResolver.Output` carries
  `defaultPair` and `outputChannels` (from `OutputInfo` / `AudioDevice`). Rules: `docs/user-guide.md` and
  `RTProfile/DeviceAssignment.swift` (schema 2; schema-1 rules mean "the default pair").
* **Realtime**: lane state is raw preallocated memory (renderer refs as `Unmanaged`, channels, target, gain, meter);
  `testIOCycleWithPairsIsRealtimeSafe` runs the IOProc body with two lanes ×2000 while another thread swaps a
  lane's program, toggles a lane's bypass and its enable target: 0 allocations (and 0 retain/release in release).
* **Measured offline** (`testEachPairGetsItsOwnResponse`): impulse on the tap, main pair = speakers EQ, outs 3–4 =
  headphone EQ, outs 5–6 = per-channel EQ (10-band left, band-limit right): every channel equals its own analytic
  cascade within 0.01 dB (20 Hz–20 kHz). The enable fade is monotonic with no step larger than one fade increment,
  and the main pair is unaffected (`testPairEnableTogglesFadeWithoutTouchingTheMainPair`).
* **Unverified live**: rendering several pairs on a real multi-output interface (needs the System Audio Recording
  permission and someone at the outputs). Per-pair *measurement* in the wizard is not built; measure each pair with
  the wizard's output channel selection and assign the result to the pair.
* **Pair input (T49)**: `PairSetting.input` — `.mainMix` (the T25 behaviour above: the main input duplicated onto the
  pair) or `.ownChannels` (what apps sent to the pair's own channels; engine default for a bare `PairSetting`). See
  the next section for what changes with the device-stream tap.

## Device-stream tap (T49)

**Why.** The global stereo mixdown tap is not unity gain: on the user's Scarlett 2i4 (4 outputs, one stream) a
−40.00 dBFS tone arrived at −46.17 dBFS, so correction-on was ~6 dB quieter than correction-off; on a 32-channel device
the mixdown scaled by ≈ −20.7 dB. The device-stream tap (`CATapDescription(excludingProcesses:deviceUID:stream:)`)
delivered −40.00 dBFS on tap channels 0/1 (measurements: docs/process-tap.md). The app's product configuration
(`LiveCorrectionEngine.productConfiguration`) now uses `.outputDeviceStream(mute: .mutedWhenTapped)`.

**Which stream.** `AudioDevice.outputStreams()` (RTAudio, new: stream index + first device channel + channel count from
`kAudioDevicePropertyStreams` / `kAudioStreamPropertyVirtualFormat`) and `CorrectionEngine.streamTapPlan(mainChannels:
streams:)` pick the one stream that carries all main output channels. Channels on other streams are not tapped, so they
are not muted and play normally (uncorrected).

**Channel mapping rule** (tap channel k = device channel `stream.firstChannel + k`; `RenderState.TapMap`):

| Device channel | Gets |
|---|---|
| main output channel c | tap channel `c − first` through the main `EQRenderer` (1:1, unity; pre insert, post insert and `Status.outputLevel` as before — the pre insert now runs on the main channels only) |
| channel of a lane (additional pair) inside the stream, pair **on** | the pair's `EQRenderer` on `.ownChannels` → tap channels of the pair; `.mainMix` → the main input (after the pre insert), i.e. T25 |
| channel of a lane inside the stream, pair **off** | its own tap channel, copied bit-exact; the 20 ms enable fade crossfades between that and the rendered pair |
| any other tap channel (no main, no lane: odd last channel, lanes beyond `maxAdditionalPairs`, a pair straddling the stream edge) | copied bit-exact to its own device channel |
| channel on another stream | not tapped, not muted; written only by a lane that is on (see below) |

So with the stream tap, audio an app sends to e.g. outs 3–4 keeps playing (it would otherwise vanish: the tap is muted).
Lanes on another stream can't be served by this tap: `.mainMix` lanes behave as in T25 (main input duplicated, and
the apps' own, unmuted audio on those channels plays alongside), `.ownChannels` lanes fall back to the main mix; both
are listed in `Status.pairProblems` while running. With a mixdown tap (`.global` or the fallback) every lane behaves as in
T25 and `.ownChannels` lanes are noted as playing the main mix. A lane's input is a per-lane word the IO thread reads
each cycle (`setPairs` changes it without a restart; the switch itself is not faded).

**Pair decision (what a T25 user hears).** The app's Devices tab promises "switch a pair on and the corrected Mac audio
also plays there" (docs/user-guide.md), so `ProfileResolver.pairSettings` asks for `.mainMix`: an enabled pair sounds
exactly as before. What changes: (1) channels of pairs that are **off** (and any other untouched channel on the main
stream) now carry what apps send there instead of being muted/silent; (2) while a pair is **on** with `.mainMix`, audio
apps send to that pair's own channels is replaced by the main mix (as before, when the mixdown captured and muted it).
`.ownChannels` is available in the engine for a later UI choice ("process what apps send to this pair").

**Fallback.** If there is no readable stream layout, the main channels are not on one stream, the stream has more than
`RenderState.maxInputs` (64) channels, creating/starting the stream tap fails, or the tap's channel count differs from
the stream's, the engine builds `.global` with the same mute behaviour and excluded PIDs. `Status.tapKind`
(`.outputDeviceStream` / `.global` / …), `Status.tapGainUnknown` (true for every mixdown kind: the app should say that
corrected audio may be quieter), `Status.tapFallbackReason` and `Status.tapStream` report it; `EngineStatus` mirrors
`tapKind`, `tapGainUnknown`, `tapFallbackReason`. Every rebuild (device / rate change, watchdog) tries the stream tap
again. A first-cycle watchdog failure (permission) does not fall back.

**Realtime.** All mapping tables (main tap index, lane tap indices, passthrough list, per-cycle pointers) are
preallocated at build; per cycle the IO thread only walks the buffer lists. `testMappedIOCycleIsRealtimeSafe`: 8-channel
tap, main + one own-input lane + 4 passthrough channels ×2000 while another thread toggles the lane's enable and input:
0 allocations (debug: retain/release on closure contexts as for the other IO-body probes).

**Tests** (`T49StreamTapTests`, offline through the IO-cycle hooks): 4-channel tap with a flat main on outs 1–2 →
outs 1–4 bit-exact equal to tap 0–3; main on 3–4 with an EQ → outs 1–2 passed through, 3–4 = reference renderer; a
stream starting at device channel 2; an own-input lane on 3–4 = its EQ on tap 2/3, main unaffected; a `.mainMix` lane =
its EQ on tap 0/1; a disabled lane passes through bit-exact and fades in monotonically from dry to −6 dB; runtime input
switch; stereo (2-channel stream) bit-identical to the unmapped path; mono; `tapOptions(for:)` of the new source; stream
layout helpers; plan/fallback reasons; pair notes; the resolver asks for `.mainMix`; on the Wing Simulator (virtual,
unmuted) the engine ran with a 48-channel device-stream tap (`tapKind == .outputDeviceStream`).

**Unverified live**: the corrected level on the Scarlett with the stream tap (expected: −40 dBFS in → −40 dBFS out with
no profile), passthrough of an app playing to outs 3–4, the global fallback on a real device, devices with several
output streams (stream index ordering assumption, docs/process-tap.md), and whether the excluding stream tap keeps
capturing apps that start later on other hardware.

## Level-matched bypass (T31)

A correction usually needs a negative preamp (headroom for boosts), so a bit-transparent bypass is louder than the
corrected sound and every A/B favours "off". Bypass is therefore **level-matched by default**:

* `EQRenderer.BypassMode`: `.levelMatched` (default; `Configuration.bypassMode`, `setBypassMode(_:)`) or
  `.bitTransparent`. `CorrectionEngine.bypassMode` sets the main renderer and every pair lane; lanes created later
  inherit it. `Status.bypassMode` / `Status.bypassGainDB` report it (main output, channel 0).
* **Gain** = `EQRenderer.levelMatchDB(_:sampleRate:)` per program channel: mean magnitude (dB) of preamp + enabled
  filters over 200 Hz–2 kHz on a 1/12-octave grid, computed on the control side when the program is compiled (and
  stored in the program slot as a linear gain); falls back to the preamp alone when it can't be computed (non-finite,
  or the band above Nyquist); clamped to ≤ 0 dB, so bypass never boosts. Flat or boost-only programs → 0 dB → matched
  bypass is bit-transparent too. `bypassLevelDB` / `bypassGainDB(channel:)` expose it.
* **Realtime**: the audio thread multiplies the dry path by a per-channel gain that ramps linearly towards the target
  by `1/rampFrames` per frame (same 20 ms ramp as the bypass mix), so mode switches, program swaps and on/off while
  bypassed never click; at a 0 dB target the dry path is not touched (bit-exact). Mode is a mailbox field (try-lock),
  the per-channel gain is preallocated memory.
* **Tests** (`T31LevelMatchedBypassTests`): pink noise through a −7 dB-preamp correction with moderate filters
  (room-mode cut, mid dip/boost, presence dip, air shelf): on vs matched bypass 0.06 dB apart (bound 0.5 dB;
  transparent bypass is 7 dB louder). Limit: a correction that spends the preamp on a big sub-bass boost (+6 dB at
  55 Hz) leaves ~1.0 dB on full-band pink RMS, because the 200 Hz–2 kHz rule ignores bass by design (bounded at
  1.5 dB in `testLargeBassBoostResidualIsBounded`); bit-transparent mode still
  bit-exact (`testBypassIsBitTransparent` now sets the mode explicitly); the gain never steps by more than one ramp
  increment per frame; toggle / mode switch / program swap while bypassed click-free (2nd-difference ≤ 1.1× steady);
  per-pair lane through the IO cycle within 0.5 dB; mode propagation to lanes; 0 allocations while another thread
  flips mode, bypass and programs.

## Tone trims (T35)

No engine change in the render path: trims are composed above the engine. `ProfileResolver.renderTransform` (new,
optional) maps every profile handed to an engine — the profile provider, `apply(for:to:)` and the per-pair settings —
to what is rendered (the app sets it to fitted EQ + trim shelves with a recomputed preamp, `docs/app.md` → Tone trims);
`resolve(_:)`/`resolvePairs(_:)` still return the stored profile for display, and `renderProfile(_:)` exposes the
mapping. A trim change saves the profile, the store observer calls `refreshProfile()`, and the renderer crossfades to
the new program like any profile edit; the level-matched bypass gain is computed from that effective program
(`T35ToneTrimEngineTests`). Setting `renderTransform` re-applies the attached engine's profile.

## Per-channel alignment (T43)

A profile's `alignment` (`RTProfile.ChannelAlignment`: per channel `levelDB` ±6, `delayMS` 0–10, `inverted`) reaches
every renderer through `setProfile` (main output, `apply(profile:)`, the profile provider and per-pair lanes; T35's
`renderTransform` keeps it). `EQRenderer.setEQ(_:alignment:…)` / `setEQ(channels:alignment:…)` take it directly;
`CorrectionEngine.apply(eq:alignment:profileID:)` too (the app's audition passes the draft's alignment).

* **Where.** In the program: per channel a delay in whole samples, and the applied level and polarity folded into the
  preamp gain (`preamp × 10^(level/20) × ±1`). The delay is applied to the input before the cascade (LTI, so equal to
  after it) by reading a per-channel input history ring: preallocated at init for `Configuration.maxDelaySeconds`
  (10 ms) at `maxDelaySampleRate` (384 kHz) plus one slice (power-of-two length; 8192 floats per channel by default).
  Requests beyond it are clamped (`delayCapacitySamples`). Old and new program of a crossfade each read the ring at
  their own delay, so delay, polarity and level changes crossfade over the usual 20 ms (click metric 0.99–1.04×,
  bound 1.1×). A polarity change crossfades through zero.
* **Rounding.** `EQRenderer.delaySamples(ms:sampleRate:maxDelay:)` rounds to the nearest sample (no fractional
  delay): ≤ 10.4 µs (≈ 3.6 mm of path) at 48 kHz, recomputed on every rate change.
* **Headroom.** Levels are relative: every channel's preamp is lowered by the largest positive level trim
  (`ChannelAlignment.headroomOffsetDB`; applied gain `appliedLevelDB(c) = level(c) − offset ≤ 0`), so a positive trim
  never raises the loudest channel above the fitted correction and never adds limiting (+6 dB on one channel of a
  −0.45 dBFS sine: 0 limited frames). The same rule is used by the exports (`Profile.alignmentLevelsFolded`).
* **Bypass (decision).** Level-matched bypass (default) keeps the **delay and polarity** on the dry path and puts the
  level trim in its matched gain (`levelMatchDB` of preamp + applied level + filters; signed for an inverted channel):
  A/B compares tone, not an image shift or a level/polarity jump (on vs bypass 0.04 dB apart with trims of −4/+2 dB
  and a 2 ms delay). Bit-transparent bypass outputs the raw input exactly (no delay, no polarity). Switching the mode
  while bypassed ramps between aligned and raw dry over the bypass ramp.
* **Neutral = exact no-op.** With no alignment the arithmetic is the pre-T43 one; delay 0 reads the raw input, so
  neutral alignment is bit-identical to the old renderer (tested for flat, linked and per-channel EQs).
* **Latency.** `EQRenderer.latencyFrames` = the largest channel delay of the requested program, so
  `Status.latency.rendererFrames` / `addedFrames` include it (main output; lanes have their own delay but are not added).
* **Mono outputs** (one output channel fed by two inputs) use the left channel's alignment.
* **Realtime.** Ring, delayed-read scratch and the dry-alignment ramp are preallocated; per slice the audio thread
  writes the ring and reads at most two delayed copies per channel. `testAlignmentChangesAreRealtimeSafe`: 2000
  callbacks while another thread changes delays, polarity, levels, bypass and mode (≈1000 swaps): 0 allocations,
  0 retains, 0 releases.
* **Tests** (`T43ChannelAlignmentTests`): impulse and noise arrive exactly N samples later, bit-exact, over callbacks of
  37/512/1500/4096 frames (ring wraps); rounding at 48/44.1/384 kHz and clamping; polarity = exact sign flip (also
  through an EQ); level gains exact with the headroom offset; positive trim does not limit; click-free delay /
  polarity / level changes; bypass keeps delay+polarity (matched) or is raw (transparent); on/bypass matched with
  trims; mode switch while bypassed; engine and lanes get the profile's alignment; a lane renders it through the IO
  cycle (main pair untouched); allocation probe.

## Phase correction (T82, opt-in)

Design and limits: [phase-correction.md](phase-correction.md). A profile may carry a `phaseCorrection`
(`RTProfile.PhaseCorrection`: `latencyMS`, a `left` and optional `right` curve of frequency/phase points, `enabled`).
Profiles without one — every profile made before T82, and every new one unless the user asks — take the code path and
arithmetic described above, bit for bit.

* **Only the correction engine has the path.** `EQRenderer.Configuration.maxPhaseTaps` defaults to 0: such a renderer
  allocates nothing for the feature, ignores a profile's phase correction (`phaseCorrectionSkippedReason` = "this
  audio path does not run phase correction") and reports no latency for it. `CorrectionEngine.init` raises it to
  `enginePhaseTaps` (4096) for the main renderer and the pair lanes. Sidetone and passthrough (RTHost) build their own
  default-configured renderers, so they never run it (`testDefaultRendererNeverRunsPhaseCorrection`).
* **Program.** `compile` designs the taps on the control side for the running rate (`PhaseFIR.design`: frequency
  sampling, `2·latency + 1` taps centred on the latency, unity gain) and adds the latency to every channel's dry
  delay. A linked correction uses one tap set; different left/right curves make the program per-channel. The taps
  are copied (time-reversed) into the slot's preallocated buffer like the coefficients.
* **Audio thread.** With a phase program the cascade's input is the input history convolved with the channel's taps:
  the needed span of the T43 ring is copied to contiguous scratch (the ring wraps) and `vDSP_conv` writes the slice.
  Nothing is allocated; the ring is `maxDelay + maxPhaseTaps + maxFrames` long (unchanged when `maxPhaseTaps` is 0).
  Old and new program of a crossfade each convolve with their own taps, so turning the correction on, off or
  changing it is a normal 20 ms crossfade (click metric 1.00×).
* **Latency.** `EQRenderer.phaseLatencyFrames` is the correction's latency; `latencyFrames` includes it, and so do
  `Status.latency.rendererFrames` / `addedFrames`. `Status.latency.phaseFrames` is the phase part on its own.
* **Bypass.** Level-matched bypass keeps the latency on the dry path (no time jump on A/B; the dry samples are the
  input delayed, bit-exact). Bit-transparent bypass outputs the raw input.
* **Not applied** (with `Status.phaseCorrectionSkipped` saying why, and no added latency): above 96 kHz
  (`PhaseCorrection.maxSampleRate`; the direct convolution would cost too much), or when the filter would be longer
  than the renderer holds.
* **Cost** (release, 512-frame stereo callback at 48 kHz, 10 biquads + the longest filter, 20 ms = 1921 taps):
  **51.7 µs = 0.48 % of the 10.67 ms period** (5.3 µs without the correction); debug build 1.55 ms (14.5 %). No Swift allocation, retain or release in 3000 callbacks while another thread swaps
  corrections in and out (`testProcessWithPhaseIsRealtimeSafe`).
* **Tests** (`T82PhaseCorrectionEngineTests`): off path bit-identical between a renderer without the feature, one
  with capacity and no correction, and one whose profile carries a disabled correction (EQ + alignment, a crossfaded
  swap, a bypass toggle, odd block sizes); flat stays bit-exact; default renderer ignores a correction; the rendered
  impulse response equals the designed taps (1e-6) and follows the stored curve; phase precedes the unchanged
  cascade; both bypass modes; skipped above 96 kHz and when too long; engine and lanes report the latency;
  click-free toggling; allocation probe; cost.
* **Not verified with real audio**: nothing has been listened to or measured through hardware with the correction on.

## Latency budget (48 kHz)

| Stage | Frames | Notes |
|---|---|---|
| EQRenderer | 0 (+ largest channel delay, T43; + phase correction latency, T82) | IIR, no look-ahead limiter; a channel delay of up to 10 ms adds its frames; an opt-in phase correction adds its latency (≤ 20 ms) |
| Inserts | `insertFrames` | e.g. AUPeakLimiter 96 frames (2 ms); a bypassed latent plug-in drops its latency |
| Tap → our IOProc → output presentation | `ioDeltaFrames` = output − input sample time of the cycle (measured live, in `status.latency`) | ≈ one IO buffer + both safety offsets |
| Tap capture internal buffering | unknown (≤ 1 cycle expected) | unverified |
| Output device latency | `outputDeviceFrames` | paid by direct playback too, not "added" |

Estimate: ≈ 1–2 IO buffers added → 10.7–21 ms at 512 frames, 5.3–10.7 ms at `ioBufferFrames: 256`, 2.7–5.3 ms at 128
(OnlyEQ reports ~10 ms at 256). DSP cost (release, M4 Max): **5.3 µs per 512-frame stereo callback with 10 biquads = 0.05 %
of the 10.67 ms period** (0.18 % while crossfading); debug build 1.08 ms (10 %). A section waits on its own previous
sample, so `BiquadCascade` runs both channels and up to four sections per pass over the block; the output is bit for
bit that of the plain loop. The limiter skips its per-sample envelope for blocks below the threshold.
`IOCyclePerformanceTests` times the whole IO cycle and prints a hash of the output, to compare before and after a change.

## Measured (offline tests)

* Transfer function vs `FilterCascade` (65 536-sample impulse, 1/12-oct 20 Hz–20 kHz, 3 profiles incl. 10 random
  peaks, HP/LP, disabled filters, per-channel overrides): max error **< 1e-6 dB** (budget 0.05 dB); also at 44.1 and
  96 kHz after a rate change. White noise vs RTCore `BiquadProcessor`: bit-identical.
* Preamp exact (bit-equal to `x · 10^(dB/20)`), bypass bit-transparent in `.bitTransparent` mode (also for > 0 dBFS input), limiter output peak
  = threshold exactly (−0.3 dBFS) with +12 dB boost on full-scale input, bit-transparent below threshold.
* Swap click metric (max |second difference| during the swap ÷ steady-state max, two tones 1 kHz + 97 Hz, large EQ
  change): crossfade **1.00×**, instant warm switch 2.2×, naive cold restart 4.9×; bypass ramp 1.00× vs 9.5× hard.
  Bound asserted: ≤ 1.1× and no amplitude overshoot > 5 %.

## Tap coverage matrix (verify with the user present — T16)

| Case | Expectation | How to check |
|---|---|---|
| Normal apps (Music, Safari/Chrome, Spotify, games, Zoom output) | covered, dry muted | play pink noise in each; bypass toggle must change tone, no doubled (dry+wet) comb filtering |
| System sounds / alerts | **unknown**: alerts go to the "system output device" | Sound settings → play alert with system output = default and ≠ default |
| Apps pinned to a non-default device | `.global`: captured + muted there and *redirected* to our output (!); `.outputDeviceOnly` / `.outputDeviceStream` (product): untouched | pin an app (e.g. DAW) to the displays' speakers |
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

## Requested changes outside RTEngine

None open. Done in T20/T22: `SystemAudioTap` custom descriptions (`Options.includedPIDs/deviceUID/stream`,
`init(description:)`), `start(bufferFrameSize:)`, public `RenderContext` init, `AudioDevice.preferredStereoChannels`
and `hogModeOwnerPID`.

## Unverified (permission was `notDetermined`, nobody present)

* Live insert swaps and the output meter on a running tap (same reason; verified on the real IOProc body offline).
* Every live audio path: the tap delivering audio, the EQ'd result on Wing, muting behaviour, rendering to a physical
  device, measured `ioDeltaFrames`, rebuild on real default-output / rate / data-source changes, unplug, sleep/wake.
  What *was* exercised live: tap + aggregate creation with the Wing Simulator as clock main and a process-scoped
  X32 tap, `AudioDeviceStart`, and the first-cycle watchdog producing `.systemAudioPermissionMissing(notDetermined)`.
* `LiveEngineTests.testLiveTapEQIntoWingSimulator` will verify the applied response (±0.5 dB, 100 Hz–16 kHz) once the
  permission is granted to the Claude app; its analysis code is validated offline by `testLiveAnalysisOnSyntheticRecording`.
* A terminal / the Claude agent can't get that permission at all (the responsible process declares no
  `NSAudioCaptureUsageDescription`, so TCC stays `notDetermined` and never prompts). Use the app's headless
  **live self-test** instead (next section), which runs the same check under `Roomtone.app`'s identity.
* `RT_LIVE_ENGINE_TEST=1 swift test --filter testProductPathGlobalMutedTapToDefaultOutput` (optional
  `RT_LIVE_ENGINE_SECONDS`, default 10) runs the product path to the default physical output with the default
  ProfileStore's assignments — only with someone at the speakers.

## Live self-test in the app (T24)

`LiveSelfTest` (Sources/RTEngine/LiveSelfTest.swift) is the shared, non-test implementation of the
`testLiveTapEQIntoWingSimulator` check: process tap on **our own pid's output to the X32 Simulator** (unmuted) →
`CorrectionEngine` with `LiveSelfTest.referenceEQ` → **Wing Simulator** out 1/2; 3 s of −20 dBFS white noise on X32
out 1/2; Wing in 1/2 recorded, aligned (FFT cross-correlation), Welch transfer estimate vs the analytic cascade at
1/3 octave from 100 Hz (grid stops at 12.8 kHz, below 16 kHz). Pass = max error < 0.5 dB on both channels. Virtual
devices only: both must report a virtual transport and every session uses `allowPhysicalOutput: false`.
`LiveEngineTests` calls it with no permission wait and no prompts; `LiveSelfTestTests` covers the pure analysis on
synthetic recordings.

The app runs it headless, before any UI, engine, ProfileStore or login-item code:

```sh
scripts/bundle.sh   # if dist/Roomtone.app is older than this change
open -W -n dist/Roomtone.app --args --live-selftest /absolute/path/selftest.json
# or: open -W -n --env RT_LIVE_SELFTEST_OUT=/absolute/path/selftest.json dist/Roomtone.app
# optional: --env RT_LIVE_SELFTEST_WAIT=120 (seconds to wait for the prompts, default 60)
```

Use an absolute path (`open` starts the app with cwd `/`). `-W` waits for the exit; `open` does not return the
app's exit status or stdout (add `--stdout <file>` / `--stderr <file>` to capture the one-line summary and the
permission-wait progress), so read the JSON. Run the bundle's binary directly
(`dist/Roomtone.app/Contents/MacOS/Roomtone --live-selftest …`) only for its exit code: launched from a
terminal it is attributed to the terminal and will report `permissionMissing`. Exit codes: 0 pass, 1 otherwise,
2 JSON not writable, 64 usage error.

Permissions: the microphone prompt comes first (needed to record the Wing input; skipped when already decided), then
starting the tap triggers the System Audio Recording prompt; the engine start is retried (3 s first-cycle watchdog
per attempt) until the permission arrives or the wait runs out. Denied → `permissionMissing` immediately.

First passing run (T29, both permissions granted to the "Roomtone (Dev)"-signed bundle): ch0 0.022 dB, ch1 0.035 dB.
Two fixes were needed (details in `docs/process-tap.md` → Gotchas): the tap aggregate is created without
`kAudioAggregateDeviceTapAutoStartKey` (with it the IOProc never ran while nothing tapped was playing — the
"IOProc never ran … permission reads granted" failure), and the self-test keeps a silent IOProc running on X32 before
the engine starts, because a device-stream tap only captures output that was already running when it started.

JSON (`LiveSelfTest.Result`, pretty-printed, sorted keys, ISO-8601 date):

| Key | Meaning |
|---|---|
| `outcome` | `pass` · `fail` · `skippedNoSimulators` · `permissionMissing` · `error` |
| `message` | human explanation |
| `timestamp` | start time |
| `permissionsBefore` / `permissionsAfter` | `{systemAudioCapture, microphone}`: `authorized`/`denied`/`notDetermined`/`restricted`/`unknown` (System Audio via the read-only private preflight) |
| `sourceDeviceUID` / `outputDeviceUID` | X32 / Wing simulator UIDs |
| `sampleRate` | simulator rate (absent if not found) |
| `thresholdDB` | 0.5 |
| `channels[]` | `{channel, lagFrames, maxErrorDB, worstFrequencyHz, passed, note}` (nil values omitted) |
| `engine` | `{sampleRate, tapSampleRate, tapChannels, cycles, callbackLoad, peakCallbackLoad, lateCycles, overloads, limitedFrames, latencyIODeltaFrames, latencyBufferFrames, latencyRendererFrames, latencyOutputDeviceFrames, latencyAddedFrames}` (absent if the engine never ran) |
| `startAttempts`, `permissionWaitedSeconds` | engine start attempts and time until the engine started / gave up |
