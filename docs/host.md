# MPHost — Audio Unit host, passthrough and sidetone (S01–S03)

Code: `Sources/MPHost/`. Tests: `Tests/MPHostTests/` (42 tests). Background: [research §5](research.md#5-plugin-hosting),
[engine.md](engine.md) (the correction path and its lock-free hand-off), [driver.md](driver.md) (the virtual mic).

## What is here

| Type | File | Role |
|---|---|---|
| `PluginCatalogue`, `PluginDescriptor`, `PluginIdentifier` | `PluginCatalogue.swift` | Effect AU scan (`aufx` + `aumf`, v2 + v3) from component metadata only — never instantiates. Cached in memory (+ optional JSON file), invalidated on registry changes. |
| `PluginSlot` | `PluginSlot.swift` | One `AUAudioUnit` (or an "unavailable" placeholder): loading policy, bypass, wet/dry, parameters (list/get/set/observe), factory/user presets, `fullState` blob, latency/tail. |
| `PluginChain` | `PluginChain.swift` | Ordered slots, realtime render path, lock-free reconfiguration, format negotiation. Is an `AudioInsert`. |
| `PluginChainState` | `PluginChainState.swift` | Persistence schema in `Profile.pluginChain`; restore with missing-plugin tolerance. |
| `requestUserInterface` / `GenericParameterViewModel` / `GenericParameterViewController` | `PluginUI.swift` | Plugin editor for the app (custom view or generic fallback). Nothing is displayed by MPHost. |
| `AudioInsert`, `InsertRenderCallback`, `EQInsertComposer` | `AudioInsert.swift` | The insert seam; reference composition of MPEngine's `EQRenderer` with pre/post inserts. |
| `EQRendererInsert`, `LevelMeters` | `EQRendererInsert.swift` | `EQRenderer` as an insert; lock-free meters. |
| `PassthroughEngine` | `PassthroughEngine.swift` | Input device/channels → inserts → gain/mute → output device/channels (S02). |
| `Sidetone` | `Sidetone.swift` | Mic → headphones monitor (S03). |
| `PhysicalOutputGuard`, `LoudspeakerPolicy`, `OutputDeviceTraits`, `MonitorPowerDeviceUID` | `OutputSafety.swift` | Testable safety rules. |
| `HostHAL`, `HostAggregate`, `DeviceEventSource` | `HostHAL.swift` | Small Core Audio helpers (MPAudio's are internal) and the injectable device-event seam. |
| `BlockABI` | `BlockABI.swift` | Calling AU render blocks from the audio thread without Swift bridging. |

```
                       ┌─────────────────────────── PluginChain (AudioInsert) ──────────────────────────┐
 caller channels ──►   │ gather → slot1.render(pull ← bufA) → bufB → slot2.render(pull ← bufB) → … ──►  │ ──► scatter back
 (EQChannelPointer,    │          bypass ramp / wet-dry with latency-compensated dry, per slot           │     (in place)
  any stride)          └──────────────────────────────────────────────────────────────────────────────────┘

 Output path (MPEngine hook, proposed):  tap ──► [pre insert] ──► EQRenderer ──► [post insert] ──► output device
 PassthroughEngine:  input dev/ch ──► inserts… ──► gain/mute ramp ──► output dev/ch (k ← processed min(k, n−1))
 Sidetone:           mic ch ──► [input PluginChain] ──► EQRenderer(HPF, gain, limiter) ──► mute/duck ──► L+R
```

## Plugin hosting

**Scanning.** `AVAudioUnitComponentManager.components(matching:)` for `aufx` and `aumf` with wildcard subtype/manufacturer.
Instruments (`aumu`), generators (`augn`), mixers, panners, converters and output units are excluded by type. Each
`PluginDescriptor` has name, manufacturer, packed version, raw flags, `isV3`, `isSandboxSafe`, `canLoadInProcess`
(v2: always; v3: `kAudioComponentFlag_CanLoadInProcess`), `canLoadOutOfProcess` (always true on macOS 11+; per-plugin
behaviour unverified), `hasCustomView`, tags. This machine: 36 effect units, 23 Apple, 13 third-party, 0 v3 — third-party
units were listed, never instantiated.

**Identity for persistence.** `PluginIdentifier` = (type, subtype, manufacturer) four-char codes, string form
`"aufx.nbeq.appl"` (non-printable codes as `0x…`). These are what `AudioComponentFindNext` matches and do not change
across plugin versions, reinstalls or machines.

**Loading policy** (`PluginLoadingPolicy`): `.automatic(fallbackToInProcess:)` (default; Apple units in process,
third-party out of process, no silent fallback), `.outOfProcess(fallbackToInProcess:)`, `.inProcess`. Out-of-process
units run in Apple's AU hosting service: a crash or hang there cannot take down MonitorPower (and with it the user's
corrected audio). Measured: out-of-process AUNBandEQ renders bit-identically to in-process (+6.000 dB) at
~0.3 ms/block of IPC in a debug offline loop (94 blocks of 512 in 26–62 ms).

**Formats.** The chain runs every slot at one format: planar (non-interleaved) Float32, 1…`maxChannels` channels at the
chain's sample rate. `prepare(format:maxFrames:)` sets both bus formats, enables the busses (v2-bridged units start with
the input bus **disabled** and fail with `-10876 kAudioUnitErr_NoConnection` otherwise), sets `maximumFramesToRender`,
calls `allocateRenderResources()` and fetches the render block. A unit that rejects the format stays in the chain,
passes audio through, and reports `PluginSlot.lastFormatError`. A sample-rate or channel change = `prepare` again with the
stream stopped (tested at 44.1/48/96 kHz and mono↔stereo; the gain of an AUNBandEQ band stays 6.000 dB).

**Latency and tails.** `PluginChain.latencyFrames` = Σ `AUAudioUnit.latency` of available, prepared, non-bypassed slots
(e.g. AUPeakLimiter = 96 frames at 48 kHz). It changes when slots are bypassed (consumers that need constant latency
should not bypass, or should add the difference themselves). `tailSeconds` = Σ tails, for flushing offline renders; the
live engines don't flush tails on stop (monitoring use).

**Bypass and wet/dry.** Host-side, per slot, read by the audio thread every cycle (no program swap):
* bypass ramps over 10 ms to the slot's *undelayed* input; once fully bypassed the unit is not rendered at all, and the
  output is bit-identical to the input (tested). Bypassing a latent unit therefore shifts timing by its latency (with a
  ramp, no click).
* `mix` < 1 blends with a dry copy delayed by the unit's latency through a per-slot ring (capacity
  ≥ latency + maxFrames, power of two) — a 50 % blend around AUPeakLimiter's 96-frame look-ahead shows no comb filtering
  at 3 kHz (amplitude 0.1000 vs 0.1). Mix changes are interpolated linearly across one slice.

**Parameters and presets.** `parameters()` snapshots the tree (address, identifier, key path, range, unit, value
strings, flags); `setValue(_:for:)` clamps to range; `observeParameters` wraps `token(byAddingParameterObserver:)` and
unregisters on `cancel()`/deinit (sees changes made by the plugin's UI). Factory presets via `factoryPresets`/`select`,
user presets via `userPresets`/`saveUserPreset(named:)` (only when `supportsUserPresets`; stored by the system per
plugin, not in our profile).

## Realtime render path and reconfiguration

**Calling the plugin without Swift bridging.** `AUAudioUnit.renderBlock` imported into Swift is a Swift closure wrapping
the ObjC block; calling it with a Swift pull-input closure makes Swift build a heap block every call. Instead
(`BlockABI.swift`):
1. on the control thread, fetch the raw block object via KVC (`value(forKey: "renderBlock")`), keep a +1 reference, and
   read its `invoke` function pointer (Clang block ABI: `{isa, flags, reserved, invoke, descriptor, …}`, offset 16);
2. pass a hand-built **global** block as the pull-input block: `isa = _NSConcreteGlobalBlock`, `BLOCK_IS_GLOBAL`, a
   `@convention(c)` invoke, and our context pointer after the descriptor. `_Block_copy`/`objc_retain` are no-ops on
   global blocks, so the unit may retain it freely.

Each slot render is then one indirect C call. The pull block serves the previous slot's output (memcpy into the unit's
buffers, or hands our pointer over when the unit passes `mData == NULL`); the output buffer list points at the other
ping-pong buffer, and if the unit substitutes its own buffer the result is copied back.

**Hand-off (control → audio)**, same spirit as `EQRenderer` (engine.md): every edit (`insert`, `remove`, `move`,
`replaceAll`, `addPlugin`) builds an immutable `ChainProgram` (a raw array of slot records: invoke pointer, block,
control/RT-state pointers, ring) on the calling thread and posts its pointer to a mailbox. The audio thread
`os_unfair_lock_trylock`s the mailbox at the start of each callback — it never blocks; on contention it keeps the current
program for one more cycle — and adopts the pending program. The audio thread never touches the old program again after
adopting, so the control thread releases retired programs (and with them removed slots, their units and render
resources) on the next edit or `collectRetiredPrograms()`, keeping only `mailbox.current` and `mailbox.pending`. Nothing
is allocated, freed, retained or released on the audio thread; bypass/mix are plain per-slot words.

**`AudioInsert` and `InsertRenderCallback`.** The protocol has `prepare(format:maxFrames:)`, `process(_:channelCount:frameCount:)`,
`latencyFrames`, `reset()` and `makeRenderCallback()`. Audio threads should store the callback (C function pointer +
context + an owner reference kept off the audio thread) rather than the existential: calling a protocol method on a
stored existential costs a retain/release pair per call even in release builds (the probe found exactly that in the
passthrough body, now fixed).

**Verified** (`InsertAndRealtimeTests`, same Swift-runtime hook technique as MPEngine's `RealtimeSafetyTests`):
* `PluginChain.process` ×3000 with AUNBandEQ + AUPeakLimiter (mix 0.7) while another thread inserts/removes a third unit
  and toggles bypass every 0.4 ms: **0 Swift allocations, 0 retains, 0 releases (release build)**, 0 render errors.
* The full passthrough IO body (buffer-list walk, chain, `EQRendererInsert`, gain ramp, meters) ×2000:
  **0 / 0 / 0 (release)**. Debug builds: 0 allocations, balanced retain/release pairs on guaranteed references (as in
  MPEngine; release is the shipping configuration).
* Not covered by the probe: ObjC `objc_retain`/`objc_msgSend` and plain `malloc` inside Apple's units (their code, not
  ours; Apple's AUs are designed for this) — by inspection our path makes no ObjC calls.
* CPU: NBandEQ + DynamicsProcessor + PeakLimiter, stereo, 512 frames, in process: **6.4 µs per callback = 0.06 % of the
  10.67 ms period (release)**; 0.44 ms (4 %) in a debug build. Passthrough callback load on the Wing (128 frames, chain
  of one EQ): 0.000 EWMA / 0.003 peak (release), ~0.035 (debug).

## Persistence schema (`Profile.pluginChain`)

One `PluginChainEntry` per chain, key `"au.chain.<role>"`; roles `output.preEQ`, `output.postEQ`, `input`, `sidetone`.
Payload (schema 1):

```json
{ "schemaVersion": 1, "role": "output.postEQ", "channelCount": 2,
  "slots": [ { "id": "6E0C…", "plugin": "aufx.lmtr.appl", "name": "AUPeakLimiter", "manufacturer": "Apple",
               "version": 65536, "bypassed": false, "mix": 1,
               "stateEncoding": "plist-binary-base64", "state": "YnBsaXN0MDDU…" } ] }
```

* `state` = `AUAudioUnit.fullState` (all parameters + plugin-private data) as a binary plist, base64. Restoring sets
  `fullState`; a restored chain renders bit-identically to the original (tested: max |difference| 0.0).
* Missing plugin → `PluginSlot.unavailable` placeholder with the blob, name, manufacturer, bypass and mix intact; it is
  skipped in the audio path; re-saving writes the same blob back (tested). `PluginChainRestoreReport` lists unavailable
  slots and state blobs the unit rejected (unit then keeps defaults).
* `version` is informational (a newer plugin version is still given the old state; AUs are expected to migrate).
* API: `chain.state(role:)`, `PluginChain.restore(_:policy:format:)` (async) / `restoreSync`, and on `Profile`:
  `pluginChainState(role:)`, `setPluginChainState(_:)`, `removePluginChainState(role:)`.

## Output-path insert (MPEngine hook — not implemented in MPEngine; owner must add)

MPEngine cannot import MPHost, so the hook is a dependency-free C callback that `InsertRenderCallback` maps onto 1:1.
Minimal change, all in `Sources/MPEngine`:

```swift
// New file MPEngine/RenderInsert.swift
public struct RenderInsert {
    public typealias Function = @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer /* UnsafePointer<EQChannelPointer> */, Int /* channels */, Int /* frames */) -> Void
    public var context: UnsafeMutableRawPointer
    public var function: Function
    public var latencyFrames: Int
    public var owner: AnyObject                                   // keeps context alive; never touched on the IO thread
    public var prepare: (_ sampleRate: Double, _ channels: Int, _ maxFrames: Int) throws -> Void
}
// CorrectionEngine
public func setInserts(pre: RenderInsert?, post: RenderInsert?)    // stored; triggers rebuild() (stream restart)
```

* `rebuild()`: after the aggregate exists and before `start`, call `pre?.prepare(rate, tapChannels, maxFrames)` and
  `post?.prepare(rate, outCount, maxFrames)`; pass both into `RenderState`.
* `RenderState` preallocates a planar scratch `maxInputs × maxFrames` (+ `EQChannelPointer` array). In `renderCycle`:
  if `pre`: copy the tap channels into the scratch, `pre.function(pre.context, scratchPtrs, nIn, frames)`, then
  `renderer.process(inputs: scratchPtrs, …)`; otherwise as today. After `renderer.process`: if `post`,
  `post.function(post.context, outPtrs, nOut, frames)` (in place on the device's output channels, any stride).
* `LatencyEstimate` gains `insertFrames = pre.latencyFrames + post.latencyFrames`.
* MPHost side (one line once the type exists): `RenderInsert(context: cb.context, function: cb.function,
  latencyFrames: chain.latencyFrames, owner: cb.owner, prepare: { try chain.prepare(format: .init(sampleRate: $0,
  channelCount: $1), maxFrames: $2) })` with `let cb = chain.makeRenderCallback()`.

`EQInsertComposer` is exactly this composition, offline. Tests: EQ (+6 dB peak, −3 dB preamp) → AUNBandEQ (−6 dB) gives
−3.000 dB at 1 kHz; the composer equals "EQ then chain" by hand to < 1e-6; a pre insert (AUDelay 5 ms + AUPeakLimiter)
places an impulse at 240 + 96 frames and the composer reports 96 frames latency (AUDelay reports 0).

Live chain edits during correction are safe (lock-free swap); changing the *format* needs the restart that a device or
rate change already causes.

## PassthroughEngine (S02)

* Configuration: input UID + channels (1…8 = processing width), output UID + channels, `ioBufferFrames` (per-client
  request, clamped to the device range; default 128), `gainDB`, `allowPhysicalOutput` (default **false**),
  `outputPolicy` (extra veto), `refusalAction` (`.stop` / `.mute` when the policy refuses after a data-source change),
  `firstCycleTimeout`, `rampSeconds`, `restartDelay`.
* Same device → one IOProc; different devices → private aggregate (output device = clock main, input drift-compensated,
  aggregate channel order = output device first). Rates must already match (never changed) → `sampleRateMismatch`.
* Channel map: output k ← processed channel min(k, n−1); other output channels of the device are zeroed each cycle.
* Gain and mute: one-pole ramps (99 % in 10 ms) to exact values (mute reaches exact zero — tested on the loop).
* Meters: `inputMeters` / `outputMeters` (`LevelMeters`): peak-hold since last read + last-cycle RMS, word stores.
* Device events (`DeviceEventSource`, `AudioDeviceMonitor` by default): device removed → I/O torn down,
  `.waitingForDevice(uid:)`, rebuilt when it returns; nominal-rate change on either device → teardown, debounced rebuild
  (inserts re-prepared at the new rate); output data-source change → `outputPolicy` re-checked.
* `status`: state, rate, aggregate in use, cycles, callback load (EWMA/peak), late cycles, and `Latency`:
  `ioDeltaFrames` (output − input sample time of a cycle), HAL device+stream latencies in/out, insert latency →
  `totalFrames`/`totalMilliseconds` (mic-to-ear estimate).
* Destination "MonitorPower Mic Feed": `outputDeviceUID: MonitorPowerDeviceUID.micFeed` (hidden device, looked up by UID;
  absent → `deviceNotFound`, tested). It is virtual, so no `allowPhysicalOutput` is needed.

**Measured on the simulators** (48 kHz; each simulator loop = 128 frames):

| Path | Result |
|---|---|
| Wing in 0 → AUNBandEQ +6 dB → −6 dB → Wing out 1 (same device, 128-frame buffer) | 1 kHz gain **0.000 dB**; passthrough input→output = `ioDelta` **256 frames (5.33 ms)** = 2 buffers; measured direct-vs-through lag 384 = 256 + one loop; HAL total estimate 384 (8.0 ms); 0 late cycles |
| Sidetone on Wing, 64-frame buffer | in→out 128 frames (2.67 ms); readout 256 frames (5.33 ms) incl. the simulator's reported 128-frame input latency |
| X32 in 0 → −6 dB → Wing out 2 (aggregate, drift-compensated) | gain **−5.999 dB**; end-to-end 608 frames (12.7 ms) including both simulator loops and the measurement session's own aggregate; `ioDelta` 256 |

## Sidetone (S03)

```swift
let st = Sidetone(settings: .init(inputDeviceUID: micUID, inputChannel: 1, output: .systemDefault,
                                  gainDB: 0, highPassHz: 100, limiterCeilingDB: -6, ioBufferFrames: 64,
                                  allowPhysicalOutput: true),            // headphones are physical
                  policy: savedPolicy)                                    // persisted confirmations
do { try st.start() }                                                     // one toggle
catch Sidetone.SidetoneError.needsConfirmation(let why) { /* show `why`; "I'm on headphones" → */
    st.confirmHeadphonesForCurrentOutput(); try st.start() }
st.isMuted.toggle(); st.gainDB = -3; st.latencyReadout?.guidance          // UI bindings
```

* Signal: mic channel → optional input `PluginChain` → `EQRenderer` (HPF 2nd order, gain as preamp, linked limiter with
  zero latency at `limiterCeilingDB`) → both ears (`monoToBothEars`) → passthrough mute/duck gain. Measured on the Wing:
  1 kHz −5.99 dB L/R for −6 dB gain; 30 Hz −26.7 dB with HPF 100 Hz; +24 dB gain on a −0.9 dBFS sine never exceeds the
  −6 dBFS ceiling.
* Safety: `start()` evaluates `LoudspeakerPolicy` first (nothing is opened on refusal or "needs confirmation"); the
  passthrough runs with `refusalAction: .mute`. On an output data-source change, device disappearance, or (in
  `.systemDefault` mode) a default-output switch the new output is re-evaluated: refused → **auto-mute** immediately
  (`State.autoMuted(reason)`), and unmuting stays refused until the output is acceptable again; it never un-mutes by
  itself. A switch to another *allowed* output moves there **muted** (a device switch is a surprise).
* Latency readout and guidance: < 10 ms none; 10–20 ms "fine for most, slightly hollow"; 20–30 ms "noticeable"; > 30 ms
  "distracting echo" with fixes (64-frame buffer, remove latent plugins, same interface for mic and headphones);
  Bluetooth outputs always get "use wired headphones" (100–250 ms).
* Ducking when system audio is loud: seam only — `SidetoneDuckingSource` protocol + `applyDucking(db:)` (ramped
  passthrough gain after the limiter). Feeding it needs a level meter on the correction engine's output (not present).

### Loudspeaker policy (`LoudspeakerPolicy`, table-tested in `OutputSafetyTests`)

| Output | Default verdict | After user confirmation |
|---|---|---|
| Built-in, "Headphones"/"External Headphones" data source | allowed | — |
| Built-in speakers (any other built-in source, or none) | refused | refused (not overridable) |
| DisplayPort/HDMI display audio, AirPlay | needs confirmation | allowed |
| USB/TB/FireWire/PCI interface with a headphone data source; USB headset by name | allowed | — |
| Interface without one (Scarlett: monitors and phones share outputs 1–2!) | needs confirmation | allowed |
| Bluetooth headphone names (AirPods, Buds, WH-1000…, headset, Beats…) | allowed | — |
| Speaker names (speaker, HomePod, soundbar, Boom, SoundLink, Sonos, "TV") on any transport | refused | refused |
| Other Bluetooth, aggregates, unknown transports | needs confirmation | allowed |
| Virtual devices (simulators, MonitorPower Mic Feed) | allowed (no acoustic path) | — |
| MonitorPower Output (played on the speakers by the engine) | refused | refused |

Confirmations are keyed by device UID **and** data source and are `Codable` for the app's preferences. Separately,
`PhysicalOutputGuard` (passthrough and sidetone) refuses every non-virtual output and aggregates unless
`allowPhysicalOutput`, and refuses MonitorPower Output/Mic always. Name heuristics err towards refusing: a Bluetooth
headphone whose name contains a speaker word (e.g. Bose "SoundLink" headphones) is refused and cannot be confirmed — a
known false negative, preferred over a false positive.

## How the app should present this (MPAppKit / MonitorPowerApp)

* **Effects per profile**: a section listing `PluginCatalogue.shared.loadCachedOrScan()` grouped by manufacturer (Apple
  first; mark third-party "runs isolated"). Chain editor: rows with bypass toggle, mix slider, "Edit…", drag to reorder,
  remove; a pre/post-EQ picker (`InsertPosition`). On change: `profile.setPluginChainState(try chain.state(role:
  PluginChainState.Role.output(position)))` and save. On profile apply: `PluginChain.restore(...)` off the main thread,
  show `report.unavailable` as "missing plugin — settings kept".
* **Editor window**: `slot.requestViewController { vc in … }` (main queue) → present in an `NSPanel`/sheet sized to
  `vc.preferredContentSize`; generic fallback rows from `GenericParameterViewModel` fit a SwiftUI `List`. Close the
  panel before removing the slot.
* **Sidetone**: one toggle + gain slider + mute in the menu; show `latencyReadout` ("4.0 ms") and its guidance; on
  `needsConfirmation` show the reason with "I'm using headphones on this output"; persist `Sidetone.Settings` and the
  policy's confirmations; reflect `.autoMuted(reason)` prominently ("Muted: speakers selected").
* **Processed mic for other apps** (S05, needs the T18 driver installed): a `PassthroughEngine` from the physical mic to
  `MonitorPowerDeviceUID.micFeed` (channels `[0, 1]`) with the input `PluginChain`; apps select "MonitorPower Mic". Follow
  driver.md's "become the default input" rules (persist/restore the user's default; the mic's rate may be changed by
  other apps — the engine rebuilds on `sampleRateChanged`; never change the physical mic's rate). Whether a hidden device
  can be an aggregate sub-device is unverified (driver.md); if it can't, the passthrough needs a two-IOProc variant with
  a ring buffer.

## VST3 (deferred, S04)

The SDK is MIT since 3.8.0 (research §5). Smallest path, without implementing it now:

1. A C++/ObjC++ target `MPVST3Shim` (SwiftPM `cxxSettings`, the SDK's `pluginterfaces/` + `public.sdk/source/vst/hosting/`
   sources vendored at a pinned tag; no CMake) exposing a C API: `vst3_scan(dir)`, `vst3_load(path, classID)`,
   `vst3_setup(rate, maxFrames, channels)`, `vst3_process(ctx, float** channels, frames)`, `vst3_get_state/set_state`
   (component + controller `IBStream` blobs), `vst3_param_count/info/get/set`, `vst3_create_view(nsview)`.
2. A Swift `VST3Insert: AudioInsert` wrapping it; `makeRenderCallback()` points straight at `vst3_process` (already a C
   function) — the rest of MPHost (chain persistence role entries, engines, MPEngine hook) is unchanged. State goes in the
   same `PluginChainState` slot with `plugin: "vst3:<classID>"` and two blobs.
3. Crash isolation: AU gets it free from the OS; VST3 would need our own XPC helper process hosting the shim with a
   shared-memory ring (that is most of the effort).

Estimate (unverified): in-process stereo effects with editor + state ~2–3 dev-weeks; robust scanning in a helper
process, bus arrangements, latency/tail, edge-case plugins, out-of-process rendering +3–5 weeks.

## Manual test script (user, with headphones)

Feedback precautions: **headphones only**; turn the monitor speakers' volume down or off first (the Scarlett feeds the
monitors and the headphone jack from the same outputs 1–2); keep the measurement mic away from the headphones; start
with gain −20 dB; know where the mute is (menu toggle, or `sidetone.isMuted = true`).

1. `swift test --filter MPHostTests` — all live tests run on the Wing/X32 simulators only.
2. Plugin UI: in the app (or a scratch AppKit host) add AUNBandEQ and a third-party effect to a chain → "Edit…" opens its
   editor; third-party loads out of process (Activity Monitor shows `AUHostingService`); expect possible licence dialogs
   from commercial plugins on first load.
3. Sidetone on the built-in jack: plug headphones into the Mac, pick "MacBook Pro Speakers" device with the
   "External Headphones" source → toggle on: you hear yourself; latency readout < 10 ms at 64 frames. Unplug the
   headphones → the source switches to speakers → it must **auto-mute** instantly (no sound from the speakers).
4. Sidetone on the Scarlett: expect "needs confirmation"; confirm only with monitors muted; verify the readout; check that
   unmuting is impossible after selecting "MacBook Pro Speakers" as the default output.
5. Bluetooth (AirPods): allowed; guidance warns about echo; confirm it is unusable as a sidetone (expected).
6. After the driver is installed: passthrough Scarlett input 2 → Mic Feed with an AUNBandEQ, record "MonitorPower Mic" in
   QuickTime; the EQ must be audible in the recording; check the latency in `status`.

## Known risks

* **Third-party AU crashes/hangs**: default loading is out of process for non-Apple units. In-process fallback is opt-in
  (`.automatic(fallbackToInProcess: true)`). An out-of-process unit that hangs blocks our render call until the OS times
  it out (render errors are counted and the slot passes audio through).
* **Licence dialogs / phone-home** on first instantiation of commercial plugins: only ever on a user action, never in
  scans or tests.
* **AUv2 vs v3 differences**: verified only with Apple's v2-bridged units in and out of process; no v3 effect is installed
  here (v3 rendering and `requestViewController` on v3 are unverified). Cocoa-view AUv2 editors: AUNBandEQ returned a
  custom `AUViewController` (Apple's bridge), third-party v2 views unverified.
* **Mono-only or stereo-only units** in a chain of another width are passed through, not adapted (no mono→stereo
  splitting yet).
* **Block ABI trick**: relies on the stable, documented Clang block layout and `_NSConcreteGlobalBlock`; covered by every
  rendering test.
* **Bypass shifts latency** for latent units (see above).
* Sidetone policy is heuristic (names/data sources); it errs towards refusal and confirmation. The Scarlett case
  (monitors + phones on the same outputs) can only be made safe by the user.

## Requested changes outside MPHost

1. **MPEngine**: `RenderInsert` + `CorrectionEngine.setInserts(pre:post:)` + the `RenderState` changes above.
2. **MPAudio**: make `PrivateAggregateDevice` (and `HAL.bufferChannelCounts`/`isFloat32IO`/a buffer-size setter) public,
   or add a public "duplex IOProc session" helper — then `HostHAL.swift` can go. A public memberwise `AudioDevice` init
   (or a device protocol) would let the passthrough's device handling be tested with fakes too. When T20's
   `VirtualDevice.swift` lands, replace `MonitorPowerDeviceUID` with it.
3. **MPAppKit/App** (T14 follow-up): chain editor, plugin editor panel, sidetone toggle, processed-mic toggle as above.
