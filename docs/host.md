# RTHost — Audio Unit and VST3 host, passthrough and sidetone (S01–S04)

Code: `Sources/RTHost/`, `Sources/RTVST3Shim/` (VST3, S04), `Sources/rtvst3scan/`. Tests: `Tests/RTHostTests/`. Background: [research §5](research.md#5-plugin-hosting),
[engine.md](engine.md) (the correction path and its lock-free hand-off), [driver.md](driver.md) (the virtual mic).

## What is here

| Type | File | Role |
|---|---|---|
| `PluginCatalogue`, `PluginDescriptor`, `PluginIdentifier` | `PluginCatalogue.swift` | Effect AU scan (`aufx` + `aumf`, v2 + v3) from component metadata only — never instantiates. Cached in memory (+ optional JSON file), invalidated on registry changes. |
| `PluginSlot` | `PluginSlot.swift` | One `AUAudioUnit` (or an "unavailable" placeholder): loading policy, bypass, wet/dry, parameters (list/get/set/observe), factory/user presets, `fullState` blob, latency/tail. |
| `PluginChain` | `PluginChain.swift` | Ordered slots, realtime render path, lock-free reconfiguration, format negotiation. Is an `AudioInsert`. |
| `PluginChainState` | `PluginChainState.swift` | Persistence schema in `Profile.pluginChain`; restore with missing-plugin tolerance. |
| `requestUserInterface` / `GenericParameterViewModel` / `GenericParameterViewController` | `PluginUI.swift` | Plugin editor for the app (custom view or generic fallback). Nothing is displayed by RTHost. |
| `GenericPluginEditorModel`, `GenericControlKind`, `GenericEditorParameter` | `GenericPluginEditor.swift` | T59: generated editor model for units without a view (e.g. Airwindows), see "Generic plug-in editor". |
| `AudioInsert`, `InsertRenderCallback`, `EQInsertComposer` | `AudioInsert.swift` | The insert seam; reference composition of RTEngine's `EQRenderer` with pre/post inserts. |
| `EQRendererInsert`, `LevelMeters` | `EQRendererInsert.swift` | `EQRenderer` as an insert; lock-free meters. |
| `PassthroughEngine` | `PassthroughEngine.swift` | Input device/channels → inserts → gain/mute → output device/channels (S02). |
| `Sidetone` | `Sidetone.swift` | Mic → headphones monitor (S03). |
| `InputStrip`, `InputDeviceStrips`, `InputStripsDocument`, `InputStripGrouping`, `InputStripStore` | `InputStrips.swift` | Per-input effects (T27): the persisted strip model, grouping validation/presets, `input-strips.json`. |
| `InputStripProcessor`, `InputFXRenderer` | `InputFXRenderer.swift` | T27 realtime core: one chain instance per strip, all strips of a device in one IO cycle, mixed to destination buses. |
| `InputFXEngine`, `InputFXSession` | `InputFXEngine.swift` | T27 Core Audio side (one engine per destination device) and the per-input-device coordinator (diffing, safety). |
| `PhysicalOutputGuard`, `LoudspeakerPolicy`, `OutputDeviceTraits` | `OutputSafety.swift` | Testable safety rules. Driver UIDs come from RTAudio's `RoomtoneVirtualDevice` (`RoomtoneDeviceUID` remains as a deprecated alias). |
| `makeRenderInsert()`, `OutputEffects` | `EngineInserts.swift` | Any `AudioInsert` as RTEngine's `RenderInsert`; the per-profile pre/post-EQ chains, persisted in `Profile.pluginChain`, installed with `CorrectionEngine.setInserts`. |
| `DeviceEventSource` | `DeviceEvents.swift` | The injectable device-event seam. (`HostHAL.swift` was deleted in T22: the passthrough's device/aggregate/IOProc handling is RTAudio's public `DuplexIOSession`.) |
| `BlockABI` | `BlockABI.swift` | Calling AU render blocks from the audio thread without Swift bridging. |
| `VST3Catalogue`, `VST3ScanIssue`, `VST3QuarantineEntry` | `VST3Catalogue.swift` | S04: VST3 scan and probe through the `rtvst3scan` helper process, disk cache, quarantine. See "VST3". |
| `VST3Instance`, `VST3EditorViewController` | `VST3Instance.swift` | S04: one loaded VST3 effect behind a `PluginSlot`; its render entry point; its editor. |
| `RTVST3Module`, `RTVST3Plugin`, `RTVST3Process` | `Sources/RTVST3Shim/` | S04: Objective-C++ shim over the vendored Steinberg SDK. |

```
                       ┌─────────────────────────── PluginChain (AudioInsert) ──────────────────────────┐
 caller channels ──►   │ gather → slot1.render(pull ← bufA) → bufB → slot2.render(pull ← bufB) → … ──►  │ ──► scatter back
 (EQChannelPointer,    │          bypass ramp / wet-dry with latency-compensated dry, per slot           │     (in place)
  any stride)          └──────────────────────────────────────────────────────────────────────────────────┘

 Output path (RTEngine hook):  tap ──► [pre PluginChain] ──► EQRenderer ──► [post PluginChain] ──► output device
 PassthroughEngine:  input dev/ch ──► inserts… ──► gain/mute ramp ──► output dev/ch (k ← processed min(k, n−1))
 Sidetone:           mic ch ──► [input PluginChain] ──► EQRenderer(HPF, gain, limiter) ──► mute/duck ──► L+R
 Input strips (T27): in ch(s) ──► trim ──► strip's own PluginChain ──► meter ──► mute ──► sends ──► buses ──► out dev
                     (one InputFXRenderer per destination device; every strip of the input device in one IO cycle)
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
units run in Apple's AU hosting service: a crash or hang there cannot take down Roomtone (and with it the user's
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

**Verified** (`InsertAndRealtimeTests`, same Swift-runtime hook technique as RTEngine's `RealtimeSafetyTests`):
* `PluginChain.process` ×3000 with AUNBandEQ + AUPeakLimiter (mix 0.7) while another thread inserts/removes a third unit
  and toggles bypass every 0.4 ms: **0 Swift allocations, 0 retains, 0 releases (release build)**, 0 render errors.
* The full passthrough IO body (buffer-list walk, chain, `EQRendererInsert`, gain ramp, meters) ×2000:
  **0 / 0 / 0 (release)**. Debug builds: 0 allocations, balanced retain/release pairs on guaranteed references (as in
  RTEngine; release is the shipping configuration).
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
* VST3 slots (S04) use the same slot shape: `"plugin": "vst3.<32 hex digits of the class ID>"`,
  `"stateEncoding": "vst3-base64"`, and `state` = base64 of `"RTV3"`, u32 LE version (1), u32 LE length + the
  component's `getState` stream, u32 LE length + the edit controller's `getState` stream. Schema version stays 1: a
  build without VST3 support shows such a slot as a missing plug-in and writes the blob back unchanged. Nothing in
  `Sources/RTProfile` changed.
* API: `chain.state(role:)`, `PluginChain.restore(_:policy:format:)` (async) / `restoreSync`, and on `Profile`:
  `pluginChainState(role:)`, `setPluginChainState(_:)`, `removePluginChainState(role:)`.

## Output-path insert (RTEngine hook — implemented in T22)

RTEngine cannot import RTHost, so the hook is a dependency-free C callback, `RTEngine.RenderInsert`, onto which
`InsertRenderCallback` maps 1:1 (spec and realtime hand-off in [engine.md, "Inserts"](engine.md)):

```swift
let fx = OutputEffects(pre: preChain, post: postChain)   // or: await OutputEffects.restore(from: profile)
fx.install(into: correctionEngine)                       // = engine.setInserts(pre: pre.makeRenderInsert(), post: …)
try fx.save(into: &profile)                              // roles output.preEQ / output.postEQ; empty chain = no entry
```

* `AudioInsert.makeRenderInsert()` wraps any insert: C function + context from `makeRenderCallback()`, an owner that
  keeps both alive, `prepare` → `prepare(format:maxFrames:)`, and a live `latencyProvider` (the chain's latency changes
  when slots are bypassed or added).
* `OutputEffects.engineInserts()` returns nil for an empty chain (no scratch copy, no call on the IO thread);
  `needsReinstall` says when a chain went empty ↔ non-empty, which needs `install(into:)` again. Edits inside a chain
  (add, remove, move, bypass, mix) are lock-free and need no engine call. `move(slotID:to:)` moves a slot between pre and
  post keeping its unit and state.
* The engine prepares the chains with the stream stopped on every rebuild (rate/device change) and swaps new inserts in
  without a restart while running (engine.md).
* Verified (`EngineInsertTests`): AUPeakLimiter (pre) + EQ (+6 dB peak, −3 dB preamp) + AUNBandEQ (post, −6 dB) through
  the engine's real IOProc body = **−3.00 dB** at 1 kHz; engine insert latency 96 frames; persistence round trip of both
  roles incl. bypass/mix and a move pre↔post; stored-while-stopped install.

`EQInsertComposer` remains the offline reference of the same composition.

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
* Device handling is RTAudio's `DuplexIOSession` (same device → IOProc on it; two devices → private aggregate, output
  device = clock main, input drift-compensated, input channels at `inputChannelOffset`; Float32 check; buffer request).
* Destination "Roomtone Mic Feed": `outputDeviceUID: RoomtoneVirtualDevice.micFeedUID` (hidden device, looked up by UID;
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
  passthrough gain after the limiter). The correction engine now has an output meter (`Status.outputLevel`, T22) that
  a ducking source could read; not wired.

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
| Virtual devices (simulators, Roomtone Mic Feed) | allowed (no acoustic path) | — |
| Roomtone Output (played on the speakers by the engine) | refused | refused |

Confirmations are keyed by device UID **and** data source and are `Codable` for the app's preferences. Separately,
`PhysicalOutputGuard` (passthrough and sidetone) refuses every non-virtual output and aggregates unless
`allowPhysicalOutput`, and refuses Roomtone Output/Mic always. Name heuristics err towards refusing: a Bluetooth
headphone whose name contains a speaker word (e.g. Bose "SoundLink" headphones) is refused and cannot be confirmed — a
known false negative, preferred over a false positive.

## Per-input effects (T27)

A separate realtime effects path per input, independent of the output-correction path. The user groups an input
device's channels into **input strips** — one mono channel or a stereo pair each (an 8-in interface as 8 monos, 4
pairs, or a mix) — and every strip has its own ordered AU chain (`PluginChain`/`PluginSlot`, incl. `fullState`
save/restore), input trim, mute, pan (mono) or balance (stereo), whole-chain bypass and routes.

```
input device ── InputFXSession (one per input device; diffs InputDeviceStrips) ─┬─ InputFXEngine → headphones dev
                                                                                 ├─ InputFXEngine → other monitor dev
                                                                                 └─ InputFXEngine → Mic Feed (driver)
   each engine: DuplexIOSession(input, output) ── IOProc ── InputFXRenderer
      per strip: gather ch(s) → trim ramp → own chain (bypass crossfade) → meter → mute ramp → sends (level × pan)
      per bus (distinct output channel set): Σ sends → master-mute ramp → added to the output channels → meter
```

**Model and persistence** (`InputStrips.swift`). `InputStrip` = id, name, `layout` (`.mono(channel:)` /
`.stereo(left:right:)`), `chain: PluginChainState?` (role `input.strip.<id>`), `gainDB` (−60…+24), `muted`, `pan`
(−1…+1), `fxBypassed`, `routes: [InputStripRoute]` (destination, `levelDB` −60…+12, `enabled`). Destinations:
`.monitor(deviceUID:channels:)` (1 channel or a pair; follows pan/balance), `.sidetone(deviceUID:channels:)`
(no pan: mono → both ears at unity), `.processedMic` (= hidden Mic Feed `[0, 1]`, no pan; needs the T18 driver).
`InputDeviceStrips` = device UID + last name/channel count + strips + `ioBufferFrames` (default 64; schema-1 files at the old default 128 are migrated, see the input-FX benchmark below) + `enabled`.
Everything for all input devices is one `InputStripsDocument` (schema 1) in **`input-strips.json`** in the support
directory (`InputStripStore`, atomic JSON) — next to but separate from the profile store; no profile entry is
written. Decoding is tolerant (missing fields → defaults, unknown keys ignored).

**Grouping rules** (`InputStripGrouping`): `validate(_:channelCount:)` reports channels out of range, a channel used
by two strips, a stereo strip with the same channel twice, duplicate strip ids, and routes with 0, >2 or repeated
output channels. Presets: `.allMono` (one strip per input) and `.stereoPairs` (1–2, 3–4, …; an odd last input is
mono); `apply(_:to:channelCount:)` keeps existing strips whose layout survives (chain, levels, routes) and gives new
strips copies of the first routed strip's routes. `nextFreeLayout(stereo:)` picks the lowest free input / adjacent pair.

**Chain width rule — mono vs dual mono** (`InputStripProcessor.prepare`): a stereo strip runs its chain at 2
channels. A mono strip runs it at **1 channel** (true mono AUs) when every available unit accepts a 1-in/1-out format;
if any unit rejects it, the whole chain is re-prepared at **2 channels as dual mono**: the mono input feeds both chain
inputs (PluginChain duplicates the last channel) and the left output is taken (`chainMode == .dualMono`). Verified
with AUMatrixReverb, which refuses mono→mono: the mono strip falls back to dual mono and renders its tail. A
mono-only unit in a stereo strip cannot be adapted and passes audio through (`PluginSlot.lastFormatError`). A chain
edit that adds a mono-refusing unit to a mono strip gets a new processor (re-prepared as dual mono).

**Renderer** (`InputFXRenderer`, one per destination device and IO session). Per strip and slice (≤ 1024 frames):
gather (missing channel → silence) → trim (one-pole ramp, 99 % in 10 ms) → own chain in place; bypass = 10 ms linear
crossfade to a dry copy, after which the chain is not rendered → strip meter (`LevelMeters`, **post-chain, pre-mute**)
→ mute (one-pole ramp to exact zero; a fully muted strip sends nothing) → each send summed into its bus, gain linearly
interpolated across the slice from the previous to the new (level × pan) coefficients. Pan law: mono → stereo monitor
bus constant power `L = cos θ, R = sin θ, θ = (pan + 1)·π/4` (−3 dB each side in the centre); stereo → stereo monitor
bus linear balance `L·min(1, 1 − pan), R·min(1, 1 + pan)`; any strip → a 1-channel bus: mono as is, stereo `(L+R)/2`;
sidetone/processed-mic sends ignore pan. Buses (one per distinct output channel set) are **added** to the output
channels through a master-mute ramp (overlapping sets sum); every other output channel of the device is silence.

**Realtime hand-off.** Live controls (trim, mute, pan, FX bypass, send level/enable; per-slot bypass/mix) are word
stores read every cycle. Structural changes (strips added/removed/regrouped, sends added/removed) build an immutable
`InputFXProgram` on the control thread and post it through a try-locked mailbox exactly like `PluginChain` (the audio
thread never blocks; retired programs are freed by the control thread once the audio thread has adopted a newer one).
Processors outlive programs, so their ramps and control values carry over. Chain edits inside a strip are the
chain's own lock-free `replaceAll` keeping unchanged units (their DSP state continues); new slots are loaded, a
changed state blob is restored into the live unit.

**Engine** (`InputFXEngine`): input device → output device via RTAudio's `DuplexIOSession` (same device = one IOProc,
two devices = private aggregate, output = clock main), the renderer as IOProc body, device events like
`PassthroughEngine` (device gone → `.waitingForDevice`, rate change → rebuild with processors re-prepared, output
data-source change → policy re-check → **auto-mute**, never auto-unmute). `status`: rate, buffer, cycles, load, late
cycles, `ioDeltaFrames`, HAL device latencies.

**Session** (`InputFXSession`, one per input device): `apply(_ InputDeviceStrips) -> [Issue]` groups enabled routes by
destination device, runs one engine per device and **one chain instance per (strip, device)** — each device is its own
IO cycle/clock domain, so a strip routed to the headphones and to the processed mic runs two instances restored from
the same state and receives the same edits. It diffs against what runs: controls → words; chain layout → in-place
`replaceAll`; layout change → new processor; send set → new program; new device → safety check then start; unused
device → stop. Readouts: `meters(stripID:)`, `latency(stripID:)` per destination (`insertFrames` = Σ AU latency of
the strip's non-bypassed slots, 0 while FX-bypassed; `pathFrames` = ioDelta + input + output device latency),
`liveSlot(stripID:slotID:)` for the editor.

**Safety** (anything that could route a mic to speakers): before an engine opens a destination, the session applies
`PhysicalOutputGuard` (physical outputs need `Options.allowPhysicalOutput`; Roomtone Output/Mic never) and the
`LoudspeakerPolicy` (loudspeakers refused; interfaces without a headphone data source need a confirmation in
`Options.policy`); refusals come back as `Issue`s (`needsConfirmation(traits)`, `refused`, `missingDevice`, `failed`)
and other destinations keep running. The engine re-checks the policy on data-source changes and auto-mutes. The app
is stricter still (physical outputs only after an explicit confirmation, docs/app.md).

**Benchmark** (`Tests/RTHostTests/InputFXBenchmarkTests.swift`, opt-in; numbers from an M4 Max,
release build, 48 kHz). Renderer DSP (`RT_BENCH=1`): one mono strip with headphones + processed-mic sends costs
0.3 µs per 64-frame cycle without plug-ins, 0.75 µs with AUNBandEQ + AUPeakLimiter (≤ 0.07 % of the cycle budget at
any buffer); eight mono strips 0.6 µs (was 0.6 / 1.0 / 1.1 µs before clearing only used frames and vDSP meters). The renderer adds 0 frames; a chain adds its reported AU latency (AUPeakLimiter
96 frames = 2 ms). Live HAL path (`RT_BENCH_LIVE=<device>`, silent) on a Scarlett 2i4, mic → own headphone out:
`ioDelta` = 2 × buffer + 88 frames, plus 74 + 14 frames device latency:

| buffer | 32 | 64 | 128 | 256 |
|---|---|---|---|---|
| Scarlett → own outputs | 5.00 ms | **6.33 ms** | 9.00 ms | 14.33 ms |
| Scarlett → Roomtone Mic (aggregate) | 5.00 ms | 6.33 ms | 9.00 ms | 14.33 ms |

The buffer, not the DSP, sets listen-back latency, so the default is 64 frames (was 128). Through a private aggregate
the input device's latency is already inside the aggregate's safety offset (so inside `ioDelta`):
`DuplexIOSession.deviceLatencies` reads the aggregate's own latency, not the sub-devices' (the readout used to add the
Scarlett's 74 frames twice, 1.5 ms too high). The aggregate's clock main and drift-compensation quality made no
difference to the path (tried output/input as main, quality min/low/default).

**T55 additions.** Each strip also has an **input meter** (`InputStripProcessor.inputMeters`, raw input before trim and
plug-ins; `InputFXSession.inputMeters(stripID:)`) next to the post-chain meter, so the app can show "signal arrives" vs
"signal leaves". When the destination is the driver's **Mic Feed** and the input device runs at another rate the driver
supports (44.1/48/88.2/96 kHz), the engine moves the Mic Feed (and with it "Roomtone Mic") to the input's rate
before building (`InputFXEngine.followInputRateIfMicFeed`); physical devices' rates are still never changed. A rate
notification for a rate the running engine already has is ignored (no rebuild loop). Session issues carry plain
sentences with device names (`InputFXSession.plainMessage`) instead of raw `PassthroughError` dumps;
`engineStates` lets the app show each destination's state (running / waiting for device / failed / auto-muted).

**Verified** (`InputFXTests`, 10 tests; `T55InputLiveTests`, 4 live tests):
* Live, the whole session path as the app drives it: Wing in 0 → strip (trim −6) → Wing out 1: **−6.000 dB**, input
  meter sees the signal; Wing in 0 → `.processedMic` → hidden Mic Feed (private aggregate with a hidden device works)
  → recorded from "Roomtone Mic": **−26.00 dB L/R** for a −20 dBFS sine and −6 dB trim (expected −26.02); X32 in 0 →
  Wing out 1 (two devices): −20.00 dB (unity). Mic Feed parked at 44.1 kHz with the Wing at 48 kHz: the session starts
  and the feed + Mic follow to 48 kHz (failed with `sampleRateMismatch` before the fix).
* Grouping validation (every error kind), presets for 1/2/5/8 inputs use every input exactly once, preset regroup
  keeps matching strips and copies routes, next-free layout.
* Persistence: document with a real AUNBandEQ `fullState`, every route kind, two devices → `input-strips.json` →
  equal document; the restored chain renders bit-identically; minimal hand-written JSON decodes with defaults.
* Offline render through the real IO body (`renderOffline`): 4 inputs, three strips — mono A (AUNBandEQ global
  −12 dB, hard left + a second no-pan bus), stereo B (AUNBandEQ +6 dB), mono C muted — monitor L = A + B.L =
  0.2246 (expected 0.2246), R 2 kHz = B.R only 0.1995 (0.1995), A absent on R, C absent, second bus = A only at
  0.0251 on both; then centre pan (−3 dB), unmute, FX bypass (dry) and −6 dB send level; live regroup removes a strip;
  master mute → exact zero; stereo → mono bus and balance.
* Realtime probe: the renderer body ×2000 with two strips with AU chains while another thread changes pan, mute, FX
  bypass, trim, send levels, slot bypass and swaps programs every 0.4 ms: **0 Swift allocations, 0 retains,
  0 releases (release build)**; debug: 0 allocations, balanced retain/release (same convention as the passthrough probe).
* Session with fake engines: grouping per device (two chain instances for a strip on two devices, separate units),
  live controls keep processors, a chain edit keeps the unchanged unit object, regroup → new processor, removed
  route → engine stopped, interface → `needsConfirmation` (nothing opened) then runs after confirmation, built-in
  speakers refused, physical outputs refused without `allowPhysicalOutput`, missing device reported.
* Live on the Wing simulator: in 0 → mono strip (AUNBandEQ −6 dB) → out 1: **−6.000 dB**, ioDelta 256, 0 late cycles;
  a physical output is refused before anything opens.

Unverified: real interfaces/headphones, Mic-rate changes made by another app while running (the hidden Mic Feed is not
in the device list, so its rate notification may not arrive),
third-party plug-ins in strips, device unplug/rate change during input FX, CPU with many strips.

## How the app presents this (RTAppKit, T22 — see docs/app.md)

* **Effects** (Options → Effects): per profile; rows from the persisted `PluginChainState` (no unit needed to list, reorder,
  bypass, set mix or move pre/post EQ); catalogue grouped by manufacturer (Apple first, others "runs isolated"); "Edit…"
  opens the plug-in's own editor in an `NSPanel` (or a generic SwiftUI parameter list) only on a click, using the live
  unit when that profile is playing, else a unit loaded for editing; its `fullState` is saved back when the panel closes.
  Missing plug-ins show "Missing plug-in — settings kept". When the edited profile is the active one, the app hands the
  change to the engine (bypass/mix on live units; layout changes re-load the chains off the main thread).
* **Inputs** (Options → Microphones; T27, merged with the processed microphone in T55): one section. Pick the input device →
  its inputs as mono channels or stereo pairs → per input: in/out meters, mute, "Goes to: Other apps (Roomtone Mic)
  / My headphones" (= `.processedMic` / `.monitor` routes), headphone device + channels + level, pan/balance, level
  (trim), effects (add, edit — own view or generic controls —, bypass, mix, order). One On/Off for the device with a
  status line per destination and a "no signal" hint after 3 s of silence. The microphone permission is checked (or
  asked) before anything opens. `InputFXModel` edits `input-strips.json`; `LiveInputFXHost` runs one `InputFXSession`
  per input device. The old standalone processed-microphone route (`PassthroughEngine` → Mic Feed, `AppSettings.
  processedMic`) is gone from the UI: its settings are migrated once into an input sending to Other apps (plug-ins and
  their state included; the old settings stay as a backup). "Make Roomtone Mic the default input" stays an
  explicit click (`ProcessedMicModel`), restored when no input feeds the Mic any more, on quit and at the next launch.
* **Input levels** (T66): while the Microphones tab is visible, `InputFXModel.beginLevelMetering()` meters every channel
  (≤ 16) of the selected input device with the `InputMetering` seam (`InputLevelMeter`: input-only IOProc, output
  streams disabled — nothing is played); it stops on `endLevelMetering()` and follows the device picker. Without the
  microphone permission nothing is opened: the tab shows the state and asks only on a click; no device / safe mode
  say so. Strips' "In" meters fall back to these levels while their device is off.
* **Hear yourself** (T68, menu switch): `SidetoneModel` is now a facade over `InputFXModel.setHearYourself(_:)` —
  the inputs' "My headphones" (`.monitor`) sends, post-FX. On: re-enable the sends it turned off, else add one to the
  first input (creating a mono "Microphone" input when the device has none) with the old `AppSettings.sidetone`
  output/channels/gain as defaults, then start through the permission check and the headphone confirmation (Cancel
  reverts). Off: disable the headphone sends; Other apps keep running; a device with nothing left stops. The
  standalone RTHost `Sidetone` engine is no longer used by the app (the library, its tests and the `SidetoneProviding`
  seam remain); its high-pass and limiter are not carried over.

## Generic plug-in editor (T59)

Units without their own editor (Airwindows, many free units) get a generated one: `GenericPluginEditorModel(slot:)`
builds groups from `AUAudioUnit.parameterTree` (as the unit groups them; a lone wrapper group such as "global" is
skipped; nested groups as "A › B"), and per parameter a `GenericControlKind`: **slider** (min/max; logarithmic for Hz/rate
or the display-logarithmic flag when min > 0 and max/min ≥ 10), **toggle** (unit boolean), **picker** (value strings,
or indexed ranges < 64), **readOnly** (not writable). Values are formatted with the unit's own `string(fromValue:)`
when it has value strings, else value + unit (kHz above 1 kHz). Factory presets picker and the slot's host bypass.
Two-way live sync: the tree's observer token → main queue → model; UI → `AUParameter.setValue(_:originator:)` with
our token (no echo). Nothing runs on the audio thread. Edits live in the unit, so they persist through `fullState` when
the editor closes, exactly like a custom view. The app draws it (`GenericPluginEditorView`) for output and input chains.

When is it used? `requestUserInterface(preferGeneric:timeout:)` returns `.generic` when the user asked for "Generic
controls", when `providesUserInterface` is false **before** a view is requested, when the view request returns nil or
an empty out-of-process container, or when no view arrives within 5 s. Measured: Airwindows BassDrive out of process
reports `providesUserInterface == false`, but `requestViewController` still returns a `RemoteAUv2ContainerViewController`
with a 1×1 preferred size (an empty window — the user's report); in process it returns nil. AUNBandEQ out of process:
550×453 container. Inside the xctest runner out-of-process units have no parameter tree at all (a plain executable sees
BassDrive's 5), so the model is tested in process; it also rebuilds when a unit publishes its tree later (KVO).
Verified (`T59GenericEditorTests`): mapping rules; AUNBandEQ (log Hz slider, type picker, band-bypass switch, dB
display); AUDelay sync both ways, clamping, and `stateData` → fresh unit round trip; Airwindows BassDrive generic
path and state round trip. Preview PNGs: `T59GenericEditorPreviewTests` (`RT_T59_PREVIEW_DIR`).

## VST3 (S04)

**Status: built, tested offline. Not verified with real audio: nobody has listened to a VST3 effect through Roomtone,
and the UI has not been exercised in the running app.** VST3 effects sit in the same `PluginChain` as Audio Units,
with the same bypass, wet/dry, latency compensation, persistence and missing-plug-in handling.

### Parts

| Part | Where | What |
|---|---|---|
| Steinberg VST 3 SDK 3.8.1 (MIT) | `Sources/RTVST3Shim/vst3sdk/` | Vendored subset: `pluginterfaces/` and the hosting sources of `public.sdk`. Provenance: `Sources/RTVST3Shim/VENDORED.md`. No CMake, no JUCE, no GPL code. |
| `RTVST3Shim` | `Sources/RTVST3Shim/RTVST3Shim.mm`, `include/RTVST3Shim.h` | Objective-C++ target. `RTVST3Module` (load a bundle, list classes), `RTVST3Plugin` (component + edit controller, prepare, state, parameters, editor `NSView`), and the C function `RTVST3Process` for the audio thread. |
| `rtvst3scan` | `Sources/rtvst3scan/main.swift` | Helper executable. `scan <bundle>` lists a bundle's classes; `probe <bundle> <classID>` instantiates one, prepares it at 48 kHz stereo, renders 8 blocks and round-trips its state. Prints one line `RTVST3-RESULT:<json>`; exit 0 ok, 1 failed, 64 usage. Shipped in `Roomtone.app/Contents/MacOS/`. |
| `VST3Catalogue` | `Sources/RTHost/VST3Catalogue.swift` | Runs the helper with a timeout (30 s each for scan and probe, the helper is killed after that), caches results, keeps the quarantine list. |
| `VST3Instance` | `Sources/RTHost/VST3Instance.swift` | The Swift side of one loaded plug-in; `PluginSlot` holds either an `AUAudioUnit` or a `VST3Instance`. |

### Scanning

`VST3Catalogue.scan()` walks `~/Library/Audio/Plug-Ins/VST3`, `/Library/Audio/Plug-Ins/VST3` and any directories in
`RT_VST3_PATH` (colon-separated). **No plug-in code runs in Roomtone during a scan**: each bundle is opened by a
separate `rtvst3scan` process, so a bundle that crashes, hangs or fails to load only costs that process. Such a bundle
is listed in `issues()` with the reason ("crashed while being scanned", "timed out", the loader's error) and the scan
carries on. Only classes with category `Audio Module Class` whose sub-categories do not say `Instrument` are listed.

Results are cached per bundle, keyed by the bundle's modification time, in `~/Library/Caches/Roomtone/VST3Catalogue.json`.
`plugins()` reads the cache only; a scan happens only when asked for (in the app: the **Scan VST3** button). The helper
is found at `RT_VST3_HELPER`, else next to the running executable, else next to the test bundle. Without a helper the
scan reports that and lists nothing; nothing is loaded.

### Loading and fail-safe rules

VST3 has no system-provided out-of-process hosting, so **a loaded VST3 effect runs inside the Roomtone process**. The
guards around that, in order:

1. **Probe first.** Before a class is loaded in process for the first time (per bundle modification time), the helper
   instantiates and runs it. A crash, hang or failure there means the slot becomes an unavailable placeholder with
   the reason; a crash also quarantines the plug-in.
2. **In-flight marker.** While Roomtone itself loads, prepares or opens the editor of a VST3 plug-in, a marker naming
   the plug-in is written to `~/Library/Application Support/Roomtone/vst3-quarantine.json` and removed afterwards. If
   Roomtone dies in between, the next launch finds the stale marker (its process no longer exists) and quarantines the
   plug-in. A quarantined plug-in is never loaded; its slot shows the reason and passes audio through, with its saved
   state kept. `clearQuarantine` ("Allow again" in the app) lifts it.
3. **Every plug-in call is checked.** Failed results from `initialize`, `setupProcessing`, `setActive`, bus
   arrangement, state calls and so on become errors with a readable reason. C++ exceptions are caught.
4. **The audio thread never trusts the output.** `RTVST3Process` returns a status: plug-in error, non-finite output
   (NaN/Inf anywhere in the block), exception, or not prepared. On any non-zero status the chain copies the dry signal
   for that slot and counts a render error, the same path as a failing Audio Unit.
5. **A slot that cannot load is skipped**, like a missing Audio Unit: placeholder, state blob preserved, audio passes.

What this does **not** cover: a plug-in that crashes (segfault, abort) *after* it loaded — on the audio thread, on a
timer, in its editor while open — takes Roomtone down with it, and audio stops until relaunch. Only a crash during
load, prepare or editor opening leads to quarantine at the next launch. A plug-in that is merely slow on the audio
thread causes dropouts; nothing measures or limits its CPU time. Out-of-process rendering (an XPC helper with a
shared-memory ring) would close this gap and is not built.

### Realtime path

`PluginSlot.renderTarget` returns, for a VST3 slot, a C function with the same signature as an `AURenderBlock`
invoke, so `ChainProgram` treats both formats alike. The function reads the chain's pull context for the input and
calls `RTVST3Process`. Inside, everything is preallocated in `prepare`: `ProcessData`, bus buffers, a fixed-capacity
`IParameterChanges` (128 parameters per block), an empty event list, scratch buffers. Parameter changes from the UI
reach the audio thread through a lock-free single-producer ring and are applied at the start of the block; output
parameter changes go back the same way and are forwarded to the controller on the main thread (only while the editor
is open). No locks, no allocation, no Objective-C or Swift runtime calls on the audio thread (tested with the
allocation probe, see below). Processing is 32-bit float, realtime mode.

Bus layout: the main input and output bus are asked for mono or stereo to match the chain. A stereo-only plug-in on a
mono chain is fed the mono signal on both channels and its left output is used; a mono-only plug-in on a stereo
chain gets the left channel only and its output goes to both (so the right input is dropped; untested, the fixture
has no mono-only class). Chains wider than two channels refuse VST3 slots with a reason and pass audio. Auxiliary
(side-chain) buses are deactivated. `getLatencySamples` and `getTailSamples`, read when the slot is prepared, feed
the chain's latency compensation and tail.

### Threading

VST3 expects controller, state and setup calls on the UI thread. `VST3Main.run` hops to the main thread; if the main
thread does not answer within the given patience (it may be blocked waiting on this very load) the call runs on the
calling thread instead of deadlocking. `restartComponent` requests from the plug-in are handled on the main thread
by dropping the cached parameter infos. A latency change announced that way (`kLatencyChanged`) is **not** acted on:
the chain keeps the latency it read at prepare until the chain is next rebuilt, so wet/dry alignment can be off for a
plug-in that changes its latency while running.

### Editor and parameters

`requestUserInterface` returns the plug-in's own `IPlugView` (`NSView`) wrapped in `VST3EditorViewController` when it
has one, else the generic parameter editor over `IEditController` parameters (hidden parameters are left out,
read-only ones are shown as not writable; values use the plug-in's own display strings). The editor follows resize requests from the plug-in
(`IPlugFrame::resizeView`); the user cannot resize the window by dragging.

### Signing

Under the hardened runtime, library validation stops a process from loading code signed by another team, which is
every third-party plug-in. The app and the helper therefore carry `com.apple.security.cs.disable-library-validation`
(`scripts/bundle.sh`; checked by `scripts/verify-bundle.sh`). Confirmed here: the bundled helper scans an installed
commercial plug-in; the same helper re-signed without the entitlement fails with "The bundle … couldn't be loaded".
This is a real weakening: with it, Roomtone will load any dylib it is pointed at, whoever signed it. Audio Units did
not need it, because third-party units load out of process.

### Verified, and how

All offline, no sound:

* `VST3HostTests` (16 tests). They compile a small fixture plug-in (`Tests/RTHostTests/Fixtures/RTTestPlugin.mm`,
  built against the vendored SDK with `clang++` into a real `.vst3` bundle in a temp directory; the tests skip if
  there is no `clang++`), so nothing third-party needs to be installed. Covered: identifier round trip; scan lists
  only effects and is cached; crashing, hanging and broken bundles are reported and do not stop the scan; missing
  helper; gain in a chain with parameters, bypass and mix; a plug-in with a separate controller class; a chain mixing
  an Audio Unit and a VST3 effect; stereo-only plug-in on a mono chain with latency; more than two channels refused;
  state saved in a `Profile`, restored, bit-identical render; missing plug-in keeps its state; plug-ins that emit
  NaN, throw, or return an error from `process` never reach the output; failed `initialize` reports why; a plug-in
  that crashes in the probe is quarantined, not loaded; a stale in-flight marker quarantines on the next launch;
  editor opens, resizes, closes; the render path does not allocate or touch Swift ARC.
* `S04VST3EffectsTests` (3 tests, `Tests/RTAppKitTests`): catalogue grouping and notes, row and state encoding, inert
  default host.
* `VST3InstalledPluginTests`, opt-in with `RT_VST3_REAL_TESTS=1` (and `RT_VST3_REAL_EDITORS=1` to open editors):
  loads every installed VST3 effect in process, renders 1 s of noise offline, round-trips state. Run once on this
  machine, 2026-12-19, arm64: TONEX 1.13.1, THE SMOOTHER 1.0.1, LX480 Essentials 2.2.3, TONE3000 0.0.12 — all
  loaded, 0 render errors, finite output, state round trip accepted, own editor opened off screen.
* `scripts/bundle.sh` + `scripts/verify-bundle.sh` on an ad-hoc signed bundle: helper present, runs, entitlement on
  both binaries.

### Unverified or left out

* **No listening test and no run in the live app.** Whether any VST3 effect sounds right through the tap engine,
  input strips or sidetone, and how the Effects tab behaves with real scans, is unverified.
* Only four third-party plug-ins were tried, all arm64. Intel-only or universal-with-Rosetta plug-ins, plug-ins with
  licence dialogs or copy protection, and editors shown in a real window (dragging, keyboard focus, HiDPI) are
  untested. Whether those plug-ins' restored state *sounds* the same was not checked, only that they accepted it.
* In-process hosting, as above. No CPU-overrun guard.
* Mono and stereo only. No side-chain input, no MIDI/note events, no parameter automation ramps (one value per
  block), no VST3 presets or program lists (`.vstpreset`), no context menus, no `IMidiMapping`.
* No `moduleinfo.json` fast path: every new or changed bundle is opened by the helper.
* The scan is manual (the button). New plug-ins do not appear until it is pressed; the input-strip picker only lists
  what the last scan found.
* Output parameters (meters and the like) are forwarded to the controller only while the editor is open.
* 64-bit processing and sample-accurate parameter changes are not used. Latency changes while running are not
  followed (see Threading).

## Manual test script (user, with headphones)

Feedback precautions: **headphones only**; turn the monitor speakers' volume down or off first (the Scarlett feeds the
monitors and the headphone jack from the same outputs 1–2); keep the measurement mic away from the headphones; start
with gain −20 dB; know where the mute is (menu toggle, or `sidetone.isMuted = true`).

1. `swift test --filter RTHostTests` — all live tests run on the Wing/X32 simulators only.
1b. Effects through the correction engine (System Audio Recording allowed, monitors low): in the app, Options → Effects,
   add AUNBandEQ to the playing profile "after EQ", Edit…, pull a band down 12 dB → audible; bypass toggle → no click;
   move it "before EQ"; quit and relaunch → the chain is restored; uninstall a third-party plug-in → "Missing plug-in".
2. Plugin UI: in the app (or a scratch AppKit host) add AUNBandEQ and a third-party effect to a chain → "Edit…" opens its
   editor; third-party loads out of process (Activity Monitor shows `AUHostingService`); expect possible licence dialogs
   from commercial plugins on first load.
3. Sidetone on the built-in jack: plug headphones into the Mac, pick "MacBook Pro Speakers" device with the
   "External Headphones" source → toggle on: you hear yourself; latency readout < 10 ms at 64 frames. Unplug the
   headphones → the source switches to speakers → it must **auto-mute** instantly (no sound from the speakers).
4. Sidetone on the Scarlett: expect "needs confirmation"; confirm only with monitors muted; verify the readout; check that
   unmuting is impossible after selecting "MacBook Pro Speakers" as the default output.
5. Bluetooth (AirPods): allowed; guidance warns about echo; confirm it is unusable as a sidetone (expected).
6. After the driver is installed: Options → Microphones → Inputs, device Scarlett, "All mono", In 2 "Other apps" ticked,
   add AUNBandEQ, Edit… a band −12 dB, switch On; the In and Out meters move when you speak; record "Roomtone Mic" in
   QuickTime: the EQ must be audible in the recording. Set the Scarlett to 44.1 kHz in Audio MIDI Setup: it keeps
   working (the Mic follows). Then tick "My headphones" (monitors muted first; confirm headphones once).
7. Generic editor: add an Airwindows unit (e.g. BassDrive) to an input or the output chain → Edit… shows sliders
   (not an empty window); move one while audio plays → audible; close and reopen → value kept; quit/relaunch → kept.
   On a unit with its own editor, the arrow next to Edit… → "Generic controls".

## Known risks

* **Third-party AU crashes/hangs**: default loading is out of process for non-Apple units. In-process fallback is opt-in
  (`.automatic(fallbackToInProcess: true)`). An out-of-process unit that hangs blocks our render call until the OS times
  it out (render errors are counted and the slot passes audio through).
* **VST3 effects run in process** (S04): a crash after load takes Roomtone and its audio down; see "VST3" for the
  guards and their limits. The app and helper carry `disable-library-validation` for this.
* **Licence dialogs / phone-home** on first instantiation of commercial plugins: only ever on a user action, never in
  scans or tests.
* **AUv2 vs v3 differences**: verified only with Apple's v2-bridged units in and out of process; no v3 effect is installed
  here (v3 rendering and `requestViewController` on v3 are unverified). Cocoa-view AUv2 editors: AUNBandEQ returned a
  custom `AUViewController` (Apple's bridge), third-party v2 views unverified.
* **Mono-only or stereo-only units** in a chain of another width are passed through, not adapted. Exception: input
  strips (T27) run a mono strip's chain as dual mono when a unit refuses mono.
* **Block ABI trick**: relies on the stable, documented Clang block layout and `_NSConcreteGlobalBlock`; covered by every
  rendering test.
* **Bypass shifts latency** for latent units (see above).
* Sidetone policy is heuristic (names/data sources); it errs towards refusal and confirmation. The Scarlett case
  (monitors + phones on the same outputs) can only be made safe by the user.

## Requested changes outside RTHost

None open. Done in T22: RTEngine `RenderInsert` + `setInserts`; RTAudio `DuplexIOSession` (replaces `HostHAL.swift`),
public `AudioDevice` memberwise init, `RoomtoneVirtualDevice` (replaces `RoomtoneDeviceUID`); app chain editor,
plug-in editor panel, sidetone toggle and processed-mic section.
