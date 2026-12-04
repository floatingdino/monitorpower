# MonitorPower virtual audio device (T18)

An optional user-space Core Audio driver (AudioServerPlugIn), `MonitorPowerDevice.driver`, in `Driver/`.
It does two jobs:

1. **Processed microphone for other apps.** Process taps can't change what other apps *record*
   ([research §4b](research.md#4b-intercepting-input-before-other-apps)), so MonitorPower publishes its own input
   device, "MonitorPower Mic", and writes the processed mic signal (EQ / AU effects) into it.
2. **Fallback system output.** If process-tap coverage turns out to be insufficient (hog mode, DRM, system sounds),
   the user can select "MonitorPower Output" as the output device and MonitorPower EQs whatever is played into it.

**Status (2026-11-29): built and tested offline only. Not installed.** Installing needs the user's admin password
(`Driver/install.sh`). Everything about load-time behaviour inside `coreaudiod` is **unverified** until then. The
[post-install checklist](#post-install-checklist) covers it.

---

## Design

### Two loopback pairs, four devices

| Device (name) | UID (stable, see `Driver/src/DeviceConstants.hpp`) | Direction | Visible | Default-capable | Controls |
|---|---|---|---|---|---|
| **MonitorPower Mic** | `com.monitorpower.device.mic` | input, 2 ch | yes | default **input** | input volume + mute, **applied** |
| MonitorPower Mic Feed | `com.monitorpower.device.mic.feed` | output, 2 ch | hidden | no | none |
| **MonitorPower Output** | `com.monitorpower.device.output` | output, 2 ch | yes | default **output** and system-sound output | output volume + mute, **published only** (not applied) |
| MonitorPower Output Return | `com.monitorpower.device.output.return` | input, 2 ch | hidden | no | none |

- Pair 1: audio written to **Mic Feed** at output sample time T is what apps recording **MonitorPower Mic** get at
  input sample time T.
- Pair 2: audio apps play into **MonitorPower Output** at T is what MonitorPower reads from **Output Return** at T.
- The two pairs are fully isolated (separate ring and clock).
- Channel map: channel 1 = L, channel 2 = R on every device. A stream's channel N loops to channel N of its twin.
  The preferred stereo pair is [1, 2].
- Common properties:
  - Manufacturer "MonitorPower", model UID `com.monitorpower.device.loopback`, transport type Virtual.
  - Clock domain `0x4D504456` ('MPDV'), "clock is stable".
  - Plug-in bundle id `com.monitorpower.driver`, factory UUID `EA6BC58E-E1D6-493E-9F45-00E581C5A062`, factory
    function `MonitorPowerDeviceEntryPoint`.

**Why pairs instead of the proposed "one device with a hidden output side"?** Core Audio has no per-direction
"hidden" flag. `kAudioDevicePropertyIsHidden` hides a whole device. A single input+output "MonitorPower Mic" would
show up in every app's *speaker* list (Zoom, browsers, System Settings), and a single "MonitorPower Output" would
show up in every *microphone* list, where selecting it would be confusing and could feed back. Splitting each pair
into a visible single-direction device plus a hidden twin gives clean pickers. It's the same idea as BlackHole's
hidden "mirror" device, but this is our own code; no BlackHole code was read or used. The cost is that the twins need
a shared clock and must follow each other's sample rate, both handled in the driver (below). The kAudioDevicePropertyDeviceCanBeDefault(System)Device
properties answer 0 in the scope a device has no streams in, so the Mic never claims to be a possible default output.

### Timing and the ring

- **Shared clock per pair** (`SharedClock.hpp`). libASPL anchors each device's zero time stamps at its own StartIO.
  We replace that with one anchor per pair. The pair is anchored when its first device starts IO, and the second
  device joins that timeline. Zero time stamps are a pure function of anchor, rate, period and `mach_absolute_time()`,
  so "sample time T" means the same instant on both devices. The period is 16384 frames, as in Apple's NullAudio
  sample.
- **Epoch.** The timeline is re-anchored when a pair restarts from idle or changes sample rate. Each re-anchor bumps
  an epoch, which is reported as the zero-time-stamp *seed* (the HAL's discontinuity signal) and stamped into every
  ring frame.
- **Ring** (`LoopbackRing.hpp`). 65536 frames × 2 ch per pair, indexed by absolute sample time. Each slot has a
  64-bit stamp (epoch, sample time) that doubles as a per-frame seqlock.
  - A read of time T returns the frame written for exactly (epoch, T). Anything else is silence.
  - Underrun (MonitorPower not running, or late) gives zeros.
  - Audio from a previous run or another sample rate can never replay.
  - A racing reader gets silence instead of a torn frame.
- **Latency.** The driver reports latency 0 and safety offset 0 on the devices and streams, because nothing physical
  sits in the path. The wall-clock delay comes from the HAL's IO buffers: a frame for time T is written about one
  writer buffer before T and read about one reader buffer after T. Expected loopback offset in device time is
  **0 frames** (Wing Simulator, by comparison, reports and shows 128). This is unverified until installed.
- **Mixing.** If several apps play into a sink device, the HAL mixes them before `WriteMix`, so each pair has a
  single writer.

### Sample rates and format

- Format: Float32, packed, interleaved, 2 channels. One of 44.1, 48, 88.2 or 96 kHz; default 48 kHz.
- Changing the device rate (`kAudioDevicePropertyNominalSampleRate`) or a stream's physical or virtual format (what
  Audio MIDI Setup does) goes through the HAL's configuration-change handshake.
- When the rate changes, the stream formats follow. The twin is then asked to follow too, asynchronously on a serial
  queue so that no device lock is held. If two changes race, the pair's latest rate wins.
- Other formats are refused (`kAudioDeviceUnsupportedFormatError`).

### Realtime safety

The IO path uses only the preallocated ring, the lock-free clock snapshot and the libASPL atomic control getters. It
makes no allocations, takes no locks and makes no syscalls apart from `mach_absolute_time`.
`LoopbackHandler::OnProcessClientInput` applies the Mic's volume/mute without clipping, and it is an exact no-op at
0 dB unmuted, so the loopback stays bit-exact even above 0 dBFS. The Output device's volume/mute are deliberately not
applied (see below).

Caveat inherited from libASPL v3.1.2: its `Device::DoIOOperation`/`GetZeroTimeStamp` take a per-device
`std::recursive_mutex` (`ioMutex_`) that is otherwise held only during StartIO/StopIO. That's upstream's design and
is contended only at client start and stop.

The ring was also run under ThreadSanitizer and ASan/UBSan (clean). The rest of the IO path is safe by inspection
only.

### Source layout

| Path | What |
|---|---|
| `Driver/src/DeviceConstants.hpp` | UIDs, names, rates, sizes: the contract with the Swift side |
| `Driver/src/LoopbackRing.hpp`, `SharedClock.hpp`, `LoopbackPair.hpp` | Realtime core, pure C++17, unit tested |
| `Driver/src/LoopbackDevice.{hpp,cpp}` | libASPL `Device`/`Stream`/handler subclasses |
| `Driver/src/Driver.cpp` | Entry point and object tree (tracing off; `build.sh --trace` turns libASPL syslog tracing on) |
| `Driver/Info.plist.in` | CFPlugIn factory/type, `AudioServerPlugIn_MachServices` (empty, no IPC), `sandboxSafe` |
| `Driver/src/PresenceTracker.hpp`, `Presence.{hpp,cpp}` | On-demand devices (T64): announce/heartbeat/timeout logic, custom properties, presence queue |
| `Driver/tests/` | `LoopbackTests.cpp`, `PresenceTests.cpp`, `BundleTests.cpp`, `check_bundle.sh` (CTest) |
| `Driver/third_party/libASPL/` | libASPL **v3.1.2** (commit `47f688ed6bb637ab8b7f4b36864734b2b1f69b6b`, archive SHA-256 `428f1ed5…61e4`), MIT. See `VENDORED.md` |

### On-demand devices: only while MonitorPower is running (T64, driver 0.2.0)

Driver 0.1.x published the four devices permanently, so "MonitorPower Mic" and "MonitorPower Output" sat in every
app's device list and in System Settings even with MonitorPower closed, where they only gave silence. From 0.2.0 the
driver loads with **no devices** and publishes them only while the app has announced itself.

**Mechanism: a heartbeat property on the plug-in object.**

- The app finds the plug-in with `kAudioHardwarePropertyTranslateBundleIDToPlugIn("com.monitorpower.driver")` and
  sets the custom property `'MPpr'` (CFDictionary `{action: "announce", pid, ttl}`) with `AudioObjectSetPropertyData`.
  It repeats this every **1 s** (the heartbeat). `{action: "withdraw", pid}` withdraws.
- `'MPdi'` (read-only CFDictionary) reports `version`, `protocol` (1), `published`, `announcers` and the TTL limits.
  A driver without it is a 0.1.x driver (always-visible devices); the app shows "update the driver".
- First announce → the driver builds **fresh** device objects (new object IDs, new rings, idle, 48 kHz) and adds them
  with libASPL `Plugin::AddDevice`, which sends `kAudioPlugInPropertyDeviceList` to the HAL. Last announcer gone →
  `Plugin::RemoveDevice` on all four (visible ones first), same notification. Real removal, not `IsHidden`: nothing
  stale stays behind, and apps that remember a UID can't open a hidden-but-present device.
- Several announcers are tracked by PID; the devices stay while any is alive. The HAL's client PID is used when it
  supplies one, the dictionary's `pid` otherwise. Repeated announces are idempotent (no republish, no notification).
- All bookkeeping and Add/RemoveDevice calls run on one serial dispatch queue; the property setter only parses and
  queues. The IO path is unchanged (`LoopbackDevice.cpp` IO functions untouched); withdrawn objects are kept for
  10 s and then freed on a driver queue, so a HAL call still in flight never frees them on an IO thread.

Why not the alternatives: client tracking (`AddDeviceClient`/`RemoveDeviceClient` on a hidden control device) only
fires for processes doing IO on that device, so the app would have to keep IO running permanently just to signal
presence. Toggling `IsHidden`/`CanBeDefaultDevice` leaves the devices resolvable by UID and in the HAL's object
tree. A Mach service would need `AudioServerPlugIn_MachServices` and a launchd job; the property path needs neither.

**Crash safety.** No app help is needed for the devices to go:

- Each announce is valid for **5 s** (`ttl`, clamped to 1–60 s). The driver checks every 0.25 s while anyone is
  announced (no timer at all when nobody is), so after a crash, force quit or hang the devices vanish **within about
  5.25 s** of the last heartbeat.
- Faster path: the driver also probes the announcer's PID (`kill(pid, 0)`). If the process is gone the devices go at
  the next check (~0.25 s). Whether coreaudiod's sandboxed driver host allows the probe is **unverified**; if it is
  denied once, the driver stops probing and relies on the TTL.
- The timeout uses the uptime clock on both sides, so system sleep never withdraws the devices on wake.
- coreaudiod restart (e.g. reinstall) while the app runs: the new driver instance starts empty and the app's next
  heartbeat (≤ 1 s, it re-resolves the plug-in every beat) brings the devices back.
- The app's heartbeat runs on its own queue (not the main thread) and holds a `ProcessInfo` activity, so App Nap of
  the menu bar app can't stretch it past the TTL.

**Default devices and running clients on withdrawal.** When a device disappears, macOS moves the system default
input/output to another device and apps recording "MonitorPower Mic" (a call in progress) lose it; most apps fall
back to the default, some stop recording. On a **normal quit** the app first restores the remembered previous
default input/output (`ProcessedMicModel`), then withdraws, so nothing jumps unexpectedly. After a **crash** macOS
picks the fallback itself. macOS may switch the default back to "MonitorPower Mic" when it reappears on the next
launch; the existing launch rule ("default is MonitorPower Mic but the feed isn't running → restore the saved
default") covers that.

**Swift API** (`Sources/MPAudio/VirtualDevicePresence.swift`): `VirtualDevicePresence.shared` conforming to
`VirtualDevicePresenceControlling` — `driverInfo()` (`kind` `.notInstalled`/`.alwaysVisible`/`.onDemand`, `version`,
`supportsOnDemandDevices`, `needsUpdate`, `needsCoreAudioRestart`), `announce() async throws` (announce, start the
heartbeat, await all four UIDs via a device-list listener with a 3 s timeout), `withdraw() async`,
`withdrawImmediately()` (sync, for termination paths) and `waitForDevices(present:timeout:)`. `announce()` on an old
driver returns its info without writing anything (its devices already exist).

**Compatibility.** The app and the driver must be updated together: an app build without the announce call never
sees the 0.2.0 devices, and a 0.1.x driver keeps its devices visible whatever the app does (the app reports it as
needing an update).

**Reinstall.** Nothing changes in `install.sh`: `Driver/build.sh`, then `Driver/install.sh` replaces the 0.1.x bundle
(it differs, so it isn't skipped) and restarts coreaudiod. Quit MonitorPower first and restore your normal default
input/output if a MonitorPower device is selected, because the devices disappear until the app is launched.

**Offline verification (2026-12-04).** `presence_tests` (178 checks: TTL clamp, heartbeat, timeout, PID loss, two
announcers, quick cycles) and `bundle_tests` (778 checks) against the built binary: no devices at load and both custom
properties advertised (settable/read-only); announce → all four devices with the full property check in ~3 ms; repeated
announce idempotent (same IDs, no notification); bit-exact loopback while another thread hammers heartbeats; withdraw
during running IO → none left, UIDs no longer resolve, late StopIO on old IDs harmless; republish gives fresh objects;
heartbeat stop → gone after 1.02 s at ttl 1 s, kept alive by 0.3 s heartbeats; dead announcer PID → gone after 0.28 s;
HAL client PID wins over the payload; two quick announce/withdraw cycles and 100 concurrent cycles settle correctly.
Clean under ThreadSanitizer (5 runs); 12 consecutive full CTest runs pass. Breaking the withdraw hook makes 21 checks
fail. **Unverified until installed:** that the HAL forwards a client's `AudioObjectSetPropertyData` on the plug-in's
custom property, how fast apps and System Settings refresh their lists, and whether the PID probe is allowed.

**Post-install checklist for on-demand devices** (after `Driver/install.sh` with a MonitorPower build that has the
announce wiring):

1. **Absent with the app closed.** Quit MonitorPower. System Settings → Sound (Input and Output) and Audio MIDI Setup
   list no MonitorPower device; `system_profiler SPAudioDataType | grep -i monitorpower` prints nothing. The driver is
   still loaded: `pgrep -fl "Core Audio Driver (MonitorPowerDevice.driver)"`.
2. **Appear on launch.** Launch MonitorPower: "MonitorPower Mic" and "MonitorPower Output" appear in System Settings
   within about 1 s. The app shows driver 0.2.0 and no "update the driver" notice.
3. **Vanish on normal quit.** Select "MonitorPower Mic" as the input in System Settings while the app runs (or enable
   "Use processed mic for all apps"), then quit MonitorPower: the input goes back to your previous microphone first,
   then the MonitorPower devices disappear (within ~2 s).
4. **Vanish after force quit.** Launch again, then `kill -9 $(pgrep -x MonitorPower)` (or Activity Monitor → Force
   Quit): the devices disappear within **6 s** (often well under 1 s if the PID probe is allowed). macOS picks a
   fallback default input/output by itself.
5. **Default restored on next launch.** If step 4 left "MonitorPower Mic" as the default when the app is relaunched,
   the app restores the saved default input right away.
6. **Call in progress.** In QuickTime → New Audio Recording on "MonitorPower Mic", quit MonitorPower: QuickTime loses
   the device (stops or falls back) without hanging or crashing.
7. **Sleep.** With the app running, sleep the Mac for a minute and wake it: the devices are still there.

---

## Build

```sh
Driver/build.sh            # Release, universal arm64+x86_64, ad-hoc signed, runs CTest
Driver/build.sh --clean    # from scratch;  --debug;  --trace (libASPL syslog tracing)
```

This produces `Driver/build/MonitorPowerDevice.driver` (about 1 MB). It needs only the Xcode toolchain and cmake,
uses Unix Makefiles, and has no network or Python dependencies: libASPL's generated sources are vendored.
`Driver/build/` is git-ignored by `Driver/.gitignore`.

### Offline verification (done 2026-11-29, macOS 26.6.2, Xcode 26 / AppleClang 21)

- Clean build with zero warnings in our code (libASPL compiled with `-w`).
- `loopback_tests`: 14,828 checks.
  - Ring round trip is bit-exact, including denormals, −0.0 and values above 1.0.
  - Partial underrun gives zeros. Wrap-around, overwrite after one capacity, and negative sample times are handled.
  - Epoch isolation holds, and the epoch never takes an invalid value.
  - Zero time stamps are monotonic with exact period steps.
  - A simulated HAL timeline with 64 writer/reader buffer-size combinations (14 to 4096 frames) gives offset 0 and
    bit-exact output.
  - A two-thread stress test found no torn frames (about 10⁸ frames checked). Also clean under TSan and ASan/UBSan.
- `bundle_tests` (286 checks) `dlopen`s the **built, signed binary**, calls its factory and drives it through the
  `AudioServerPlugInDriverInterface` function table with a fake host, just as coreaudiod does:
  - The factory returns `nullptr` for the wrong type UUID, and `QueryInterface` works.
  - Plug-in device list (4), and every device's name, UID, model, hidden flag, CanBeDefault and CanBeDefaultSystem
    per scope, transport, latency, safety offset, clock domain, period, rates, stream formats (physical, virtual and
    available) and control list.
  - UID-to-device translation works for the hidden devices.
  - StartIO, GetZeroTimeStamp (the twins share seed and timeline), WillDo/Begin/Do/EndIOOperation (ProcessMix,
    WriteMix, ReadInput, ProcessInput).
  - Bit-exact loopback on both pairs with matched and mismatched buffer sizes, silence where nothing was written, no
    cross-talk between pairs, and no replay after an idle restart.
  - Mic volume −6 dB and mute are applied. Output volume and mute are readable and settable and leave the audio
    untouched.
  - Sample-rate switching through the configuration-change handshake: device rate, stream physical format, twin
    following in both directions, re-anchored seed, bit-exact loopback at 96 and 44.1 kHz, and refusal of 22.05 kHz
    and Int16.
  - Stable across 30 repeated runs.
  - A deliberate one-frame offset bug made 8 checks fail, confirming the tests catch it.
- `bundle_static_checks`:
  - Bundle layout, and `plutil -lint`.
  - Info.plist keys: CFPlugInFactories → `MonitorPowerDeviceEntryPoint`, CFPlugInTypes under
    `443ABAB8-E7B3-491A-B985-BEB9187030DB`, `AudioServerPlugIn_MachServices`.
  - Exactly one exported symbol (`_MonitorPowerDeviceEntryPoint`) in both slices; universal (x86_64 arm64), MH_BUNDLE.
  - Links only system libraries (CoreFoundation, libc++, libSystem).
  - `codesign --verify --strict` passes and the signature is ad-hoc.
- Static review against `AudioServerPlugIn.h`/`AudioHardwareBase.h`:
  - libASPL implements the object, plug-in, device, stream and level/boolean-control property sets.
  - HAL-side properties (buffer frame size, stream configuration, IsRunningSomewhere) are provided by the host.
  - Device structure and rate changes go only through RequestDeviceConfigurationChange.
  - No client HAL API is called from the plug-in, which the header forbids.
  - Not implemented: element name properties (an optional libASPL gap) and a device icon (optional).

**Unverified until installed:** that coreaudiod loads it on this OS, the devices appearing to apps, hidden-device
behaviour in the HAL (lookup by UID, use in aggregates), real IO timing and the loopback offset, HAL-driven rate
changes, persistence of volume/mute across restarts (handled by the HAL), and behaviour with real apps (Zoom, Safari,
DAWs).

---

## How the Swift app uses it

The UIDs above are constants. Please mirror them in Swift (suggested: `Sources/MPAudio/VirtualDevice.swift`, owned by
MPAudio):

```swift
public enum MonitorPowerVirtualDevice {
    public static let micUID          = "com.monitorpower.device.mic"            // visible input
    public static let micFeedUID      = "com.monitorpower.device.mic.feed"       // hidden output (we write)
    public static let outputUID       = "com.monitorpower.device.output"         // visible output
    public static let outputReturnUID = "com.monitorpower.device.output.return"  // hidden input (we read)
    public static let supportedRates: [Double] = [44100, 48000, 88200, 96000]
}
```

Look devices up with `AudioDevice.lookup(uid:)` (`kAudioHardwarePropertyTranslateUIDToDevice`). Hidden devices are
**not** in `kAudioHardwarePropertyDevices`, so they are missing from `AudioDevice.all()`. The driver side of UID
translation is tested; that the HAL forwards it for hidden devices is expected but unverified. "Driver installed" =
`lookup(uid: micUID) != nil`.

### Mic path (S05): physical mic → effects → Mic Feed

1. Build a **private aggregate** with the physical mic as clock main and **Mic Feed** as a second sub-device with
   drift compensation on. The two are in different clock domains, so they drift. Use one IOProc: physical-mic input
   channels → AU/EQ chain → aggregate output channels (= Mic Feed). This is the same aggregate mechanics as
   `PrivateAggregateDevice` / `PlayRecordSession`.
   - Alternative without an aggregate: two IOProcs (mic and feed) with an app-side ring. That means more latency and
     more code.
   - Whether a hidden device can be an aggregate sub-device is **unverified**. If it can't, use the two-IOProc
     variant.
2. Run the feed at the **Mic's current rate**. Other apps may change the visible Mic's rate (Zoom tends to ask for
   48 kHz). The driver moves Mic Feed with it, and the app must listen for `kAudioDevicePropertyNominalSampleRate`
   on the Mic and rebuild its chain or resample. Never change the physical mic's rate.
3. While MonitorPower isn't feeding, apps recording "MonitorPower Mic" get **silence**, not the raw mic. That makes
   the "auto default" rules below mandatory.
4. Permissions: MonitorPower needs Microphone access (TCC) for the physical mic. Apps recording "MonitorPower Mic"
   need their own Microphone permission, as for any input device.

### Output fallback path: MonitorPower Output → EQ → physical device

1. The user, or the app with opt-in, selects "MonitorPower Output" as the default (and system-sound) output.
2. The app builds a private aggregate with the **physical output device as clock main** and **Output Return**
   drift-compensated (same hidden-device caveat). The IOProc runs Output Return inputs → biquad cascade (the T12
   engine) → physical outputs.
3. In this mode the process-tap path must be off. Never choose MonitorPower Output (or anything that loops into it)
   as the engine's destination, or the signal feeds back.
4. **Volume keys:** they change MonitorPower Output's volume/mute controls. The driver publishes these but does not
   apply them, so the return signal stays full-scale and bit-exact for verification. The app mirrors them:
   - Read the volume with `kAudioDevicePropertyVolumeScalar` (scope output, element main) or the volume control's
     `kAudioLevelControlPropertyScalarValue`, and the mute with `kAudioDevicePropertyMute`. Listen for changes on
     both.
   - Apply them either as digital gain after the EQ (simple, works with every DAC) or by setting the physical
     device's hardware volume if it has one.
5. Run at the physical device's rate. Set Output Return's rate to match (MonitorPower Output follows). Apps playing
   into MonitorPower Output are resampled by the HAL as usual.

### "Become the default input automatically"

Opt-in setting ("Use processed mic for all apps"):

1. **On enable:** persist the current default input UID (and the default output UID if the output fallback is
   used), start the feed, wait for the first IO cycle, then set `kAudioHardwarePropertyDefaultInputDevice` to
   MonitorPower Mic. This works for apps on "System default" (Zoom "Same as System", browsers, FaceTime).
2. **On disable or quit:** restore the saved default, *then* stop the feed.
3. **On launch:** if the default input is MonitorPower Mic but the feed isn't running (a crash or force-quit left it
   that way), restore the saved default right away. If it was physically removed, restore the built-in mic.
4. **Caveat:** apps pinned to the physical mic (an explicit device choice in Zoom/Teams/DAWs) keep getting the
   **raw** signal. No public API can change that ([research §4b](research.md#4b-intercepting-input-before-other-apps)).
   The UI should say so. Where possible, list running input clients (`kAudioHardwarePropertyProcessObjectList` +
   `kAudioProcessPropertyIsRunningInput`) and flag those not on MonitorPower Mic.
5. The same logic applies to default output in fallback mode.
6. Changing system defaults is a user-visible setting change. Only do it after explicit opt-in, and never in
   unattended tests.

---

## Install / uninstall (user, needs admin password)

```sh
Driver/build.sh          # if not built yet
Driver/install.sh        # prints the exact commands, asks [y/N], then uses sudo
Driver/uninstall.sh      # same; moves the bundle to your Trash  (--dry-run: plan only, no sudo)
```

**Uninstalling (T62).** Three routes, all ending in the same state; the README's
[Uninstalling](../README.md#uninstalling) section is the user-facing version.

- **In the app:** Options → Settings → "Uninstall MonitorPower…" (`UninstallSection` / `UninstallModel`). It stops
  the engine, input effects and processed mic; if "MonitorPower Mic"/"MonitorPower Output" is the system default it
  switches back to the remembered previous input (`processedMic.previousDefaultInputUID`) or a built-in/physical
  device; then runs one fixed command as root through the standard administrator prompt
  (`/usr/bin/osascript -e 'do shell script "…" with administrator privileges'`, the constant
  `UninstallConstants.privilegedDriverRemovalScript`, no interpolated paths). That command refuses a symlink or a
  bundle whose `CFBundleIdentifier` is not `com.monitorpower.driver`, moves the bundle (and a leftover
  `.MonitorPowerDevice.driver.new`) to the console user's Trash, and runs `killall coreaudiod`. A cancelled prompt
  (AppleScript error -128) is reported as such and stops the remaining steps. Safe mode is a dry run.
- **`scripts/uninstall.sh`** (driver via `Driver/uninstall.sh`, plus app data/caches/prefs to the Trash;
  `--dry-run`, `--keep-data`, `--keep-driver`, `--reset-permissions`).
- **`Driver/uninstall.sh`** (driver only; same checks as above; works without the app).

The scripts never change default devices: if a MonitorPower device was the default when the driver
disappears, macOS picks another device itself.

`install.sh` does the following:

1. Verifies the built bundle and its signature.
2. Stages a copy at `/Library/Audio/Plug-Ins/HAL/.MonitorPowerDevice.driver.new` with owner `root:wheel` and mode
   `u=rwX,go=rX`.
3. Moves any older installed copy to the Trash, then moves the staged copy into place.
4. Runs `killall coreaudiod`.

Both scripts are idempotent. Install does nothing if the identical bundle is already installed, and uninstall does
nothing if the bundle isn't there. Both show their plan and ask before running anything, and are safe to run twice.
`--yes` skips the question; `uninstall.sh --dry-run` only prints the plan.

**Restart command.** From macOS 14.4 on, `launchctl kickstart -k` on coreaudiod fails with SIP enabled. Apple's
[macOS 14.4 release notes](https://developer.apple.com/documentation/macos-release-notes/macos-14_4-release-notes#Core-Audio)
(Core Audio) say "using launchctl kickstart -k is no longer permitted for critical system processes … it is
recommended to use kill instead". The failure is also reported in [Apple forum 748228](https://developer.apple.com/forums/thread/748228).

coreaudiod is a launchd MachServices daemon (`/System/Library/LaunchDaemons/com.apple.audio.coreaudiod.plist`), so it
relaunches on the next client request, which happens immediately. Apple's own HAL-driver article only says
["install … and reboot"](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in),
so a reboot is the fallback if the devices don't show up.

**Effect:** all audio on the Mac stops for a few seconds while coreaudiod restarts, and apps that were playing or
recording may need restarting. Default devices, volumes and rates are not changed.

---

## Signing and distribution

- **Local use: ad-hoc signing (`codesign -s -`, done by the build) is sufficient on this machine. The evidence is
  empirical; Apple doesn't document it.**
  - `WingSimulator.driver` and `X32Simulator.driver` in `/Library/Audio/Plug-Ins/HAL` on this host are libASPL
    plug-ins with `Signature=adhoc` and no Team ID.
  - Both are loaded by coreaudiod on macOS 26.6.2: processes `Core Audio Driver (WingSimulator.driver)` and
    `(X32Simulator.driver)` are running, and docs/process-tap.md shows them doing IO.
  - Apple's HAL plug-in documentation (the article and `AudioServerPlugIn.h`) states no signing requirement.
  - arm64 requires *some* valid signature, so leave the ad-hoc signature in place and don't modify the bundle after
    signing.
- **Distribution to other Macs (not done; needs the user's approval to use the Developer ID identity):**
  1. Sign with "Developer ID Application" plus hardened runtime and a timestamp:
     `codesign --force --options runtime --timestamp -s "Developer ID Application: …" MonitorPowerDevice.driver`.
  2. Ship it inside a flat installer package signed with "Developer ID Installer" (`productsign`). The package's
     postinstall copies the bundle and runs `killall coreaudiod`.
  3. Notarise the pkg with `xcrun notarytool submit … --wait` and staple it with `xcrun stapler staple`.

  Gatekeeper assesses quarantined downloads, so an un-notarised pkg/driver from the internet is blocked. That is
  standard Developer ID practice; that coreaudiod itself requires notarisation for HAL bundles is **unverified**.
- The app bundle and the driver are separate signed products. Re-signing the driver changes its identity but needs
  no TCC grants: the driver runs inside Apple's sandboxed driver host and never prompts.
- **Licences to ship:** libASPL MIT plus the two Apple sample-code notices. They are copied into the bundle at
  `Contents/Resources/Licenses/libASPL/`; also list them in the app's acknowledgements.

---

## Post-install checklist

Run this after the user has run `install.sh`. None of these steps is audible: all audio stays inside the virtual
devices.

1. **Loaded.** `pgrep -fl "Core Audio Driver (MonitorPowerDevice.driver)"` shows a process.
   `system_profiler SPAudioDataType` lists "MonitorPower Mic" (input 2 ch, Virtual, 48000) and "MonitorPower
   Output" (output 2 ch). Neither hidden device should be listed. If nothing appears, check
   `log show --last 5m --predicate 'process == "coreaudiod"' | grep -i -e monitorpower -e plugin`, rebuild with
   `--trace`, and reinstall.
2. **Enumeration (Swift).**
   - `AudioDevice.all()` contains `uid == micUID` (`inputChannels == 2`, `outputChannels == 0`, `isVirtual`,
     `manufacturer == "MonitorPower"`) and `outputUID` (2 out, 0 in). It does not contain `micFeedUID` or
     `outputReturnUID`.
   - `AudioDevice.lookup(uid:)` finds all four; the hidden ones have `isHidden == true`.
   - The default input and output are unchanged.
   - `availableSampleRates` covers 44.1/48/88.2/96 kHz.
   - Latency: device 0, safety offset 0, stream 0.
3. **Default capability.** `kAudioDevicePropertyDeviceCanBeDefaultDevice` reads:
   - Mic: input scope 1, output scope 0.
   - Output: output scope 1.
   - Mic Feed and Output Return: 0.

   The Mic appears in System Settings → Sound → Input, and the Output under Output. Neither hidden device appears
   anywhere.
4. **Loopback bit-exactness, Mic pair** (like the Wing Simulator tests, gated by `MP_HW_TESTS`, with a filter).
   - Play a click plus noise burst on **Mic Feed** and record **MonitorPower Mic** with `PlayRecordSession`.
     Two devices means the aggregate path; both are in clock domain 'MPDV'.
   - Expect the recording to equal the signal sample-for-sample, Float32 bit-exact, at a fixed offset.
   - Expected offset: 0 frames relative to `reportedRoundTripFrames` (all reported latencies are 0). Record the
     observed offset in this doc. Precondition: Mic input volume at 0 dB (scalar 1.0) and unmuted.
5. **Loopback, Output pair.** Same, playing on **MonitorPower Output** and recording **Output Return**. Also set
   MonitorPower Output's volume to 0.5 and mute it, and check that the recording is still bit-exact (the driver
   doesn't apply them) while the property values read back.
6. **Isolation and underrun.** Record MonitorPower Mic with nothing feeding it: digital silence (all zeros), not
   noise. Play into Mic Feed and record Output Return: silence.
7. **Sample-rate switching.**
   - Set MonitorPower Mic to 96 kHz (`AudioObjectSetPropertyData`, our virtual device only).
   - Within about 200 ms, Mic Feed's nominal rate and both stream formats read 96000. Repeat check 4 at 96 kHz.
   - Set Output Return to 44.1 kHz; MonitorPower Output follows.
   - Put both back to 48 kHz.
   - Then while recording, change the Mic's rate: the recording stays glitch-free apart from the switch, and the
     HAL resumes IO.
8. **Restart persistence.** Set the Output volume to 0.3 and run `install.sh` again: it reports "identical, nothing to
   do". Then run `uninstall.sh` followed by `install.sh`: the devices come back. Whether the HAL restores the volume
   is informational.
9. **Real apps (manual, user present).**
   - Select MonitorPower Mic in QuickTime → New Audio Recording while MonitorPower feeds a test tone: the meter moves.
   - Zoom/FaceTime "Same as System" picks up the default-input switch.

---

## Known risks

- **Load-time behaviour unverified.** Sandbox, signing and coreaudiod quirks only show up after install. Mitigation:
  `--trace` builds, and the checklist above.
- **Hidden devices in aggregates and lookup** are unverified. Fallbacks: two IOProcs with an app-side ring, or (last
  resort) make the twins visible with "Feed"/"Return" names.
- **Raw mic for pinned apps** (see the auto-default caveat). Silence if MonitorPower stops while the Mic is the
  default, so the restore logic is mandatory.
- **coreaudiod restart** interrupts all audio. Some apps don't recover until restarted, and a crash in our driver
  would only take down its own `Core Audio Driver (…)` host process, not coreaudiod.
- **Rate following is asynchronous.** For a few ms after one twin changes rate, the pair's timelines can disagree.
  The epoch makes that window read as silence rather than garbage.
- **libASPL `ioMutex_`** is held on the IO path (upstream design), contended only during StartIO/StopIO.
- **OS updates.** HAL plug-in rules have changed before (14.4 kickstart, the 14.4.1/14.5 Loopback "ACE"→"ARK"
  switch). Re-test after every major macOS update.
- **Distribution** needs Developer ID signing, a pkg and notarisation (not done), plus maintenance of a system-level
  component. The driver stays optional; the default path remains process taps (BACKLOG decision).
- **libASPL updates** are source-compatible only, so re-run `build.sh` (tests included) after bumping the vendored
  copy.
