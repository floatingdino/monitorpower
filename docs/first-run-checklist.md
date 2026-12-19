# First-run checklist

These are the steps only you can take: they need you at the speakers, a permission click, an admin password or a
decision. Work through them in order, because later steps assume the earlier ones passed. Each step gives the commands
or clicks, what you should see, how to tell it worked, and how to back out.

Some ground rules first:

- Keep the monitors **low** whenever you try something new, and have a way to cut sound immediately (the monitor
  volume knob, the Scarlett's monitor knob, or the menu-bar switch).
- Everything here can be undone. MonitorPower never changes default devices, volumes or sample rates. The one
  exception is "Use for all apps" in step 6, which sets the default input when you click it.
- Note what you find. Results belong in `BACKLOG.md` and in the relevant design doc (`docs/engine.md` coverage matrix,
  `docs/driver.md` post-install checklist), or tell the coordinator agent so it can record them.

If something goes wrong at any point, see [If something goes wrong](#if-something-goes-wrong) at the end.

---

## 1. Allow System Audio Recording and run the live engine tests

**Why:** the correction engine has never processed real audio on this Mac, because the permission has never been
granted. These tests are the first proof that the tap works.

**Which app gets the permission:** whichever terminal app you run `swift test` from (Terminal, iTerm, or the Claude
app). This grant is separate from the one `MonitorPower.app` will ask for in step 2.

1. Check that the virtual simulators are present (the test needs them):
   ```sh
   cd /Users/sam/code/monitorpower
   swift build --product mpcal && .build/debug/mpcal devices
   ```
   Expect `Wing Simulator` and `X32 Simulator` with transport `virtual`.
2. Run the silent live test. It taps only the test process's own output to the X32 Simulator and renders through the
   EQ into the Wing Simulator, so nothing reaches your speakers:
   ```sh
   swift test --filter LiveEngineTests
   ```
   The first time, macOS shows a System Audio Recording prompt for your terminal app. Click **Allow**. If no prompt
   appears, or you missed it, go to **System Settings → Privacy & Security → Screen & System Audio Recording**, find
   the "System Audio Recording Only" list, and switch your terminal app on. The test also needs the **Microphone**
   permission for the same terminal app, to record the Wing Simulator input.
3. Run it again after allowing.

**Worked if:** `testLiveTapEQIntoWingSimulator` **passes** rather than being skipped. It checks the applied EQ within
±0.5 dB from 100 Hz to 16 kHz. `testProductPathGlobalMutedTapToDefaultOutput` still reports *skipped*, which is
expected.

**If no prompt ever appears for the terminal** (TCC can only prompt for an app that declares a System Audio
Recording usage string, and terminals / the Claude app may not), run the same silent check inside MonitorPower
instead. It writes a JSON result and quits; no menu-bar icon, no correction engine, your profiles are untouched:
```sh
scripts/bundle.sh                       # only if dist/MonitorPower.app predates the --live-selftest option
open -W -n dist/MonitorPower.app --args --live-selftest "$PWD/selftest.json"
cat selftest.json
```
macOS asks MonitorPower for **Microphone** and then **System Audio Recording**; click **Allow** on both (it waits up to
60 s; add `--env MP_LIVE_SELFTEST_WAIT=120` before the app path for longer). **Worked if:** `"outcome" : "pass"`, both
`channels` with `maxErrorDB` below 0.5. `permissionMissing` means a prompt was denied or timed out: allow MonitorPower
in System Settings and run it again. These grants belong to MonitorPower.app, so they also count for step 2 (until the
next rebuild with ad-hoc signing, see step 9).

**Optional, audible: the real product path.** This routes **all Mac audio** through the engine to the default output
for 10 seconds (set `MP_LIVE_ENGINE_SECONDS` to change that), using whatever profile assignments are in
`~/Library/Application Support/MonitorPower`. With no assignments it applies no EQ, so it should sound unchanged.
Start some music at low volume first:
```sh
MP_LIVE_ENGINE_TEST=1 swift test --filter testProductPathGlobalMutedTapToDefaultOutput
```
It prints a status line every second (`running`, cycles, load, added latency). **Listen for** music that keeps playing
without doubling, phasiness or a comb-filter sound (that would mean the original wasn't muted) and keeps playing after
the test ends.

**Back out:** switch the terminal app off in the same System Settings list. Do not edit TCC with `tccutil` or the TCC
database (docs/process-tap.md).

---

## 2. First launch of `dist/MonitorPower.app`

**Why:** nobody has seen the app's windows or heard it correct audio.

1. Build a fresh bundle and check it:
   ```sh
   scripts/bundle.sh
   scripts/verify-bundle.sh            # expect "Bundle OK"
   open dist/MonitorPower.app
   ```
   Expect a menu-bar icon and no Dock icon. The menu shows correction **off** and your current output (Scarlett 2i4
   USB).
   - Setup assistant (T33): on the very first launch its window should open by itself (once; afterwards only from the
     menu: **Setup assistant…**). Check that it opened without clicking anything, that it played nothing and showed no
     permission prompt, that **Skip setup** closes it, and that the checklist matches reality (System Audio Recording
     reads "Can't be checked" in release builds, the Scarlett at the same rate for output and mic input, the EMM-6 cal
     file loaded for the Scarlett input). If it did **not** open by itself, note it: it is triggered from the menu-bar
     icon's label and, as a fallback, the first time the menu is opened. Your existing settings file has no "seen"
     flag yet, so it also appears once on this machine.
2. Flip the on/off switch. An explanation card appears. Click **Continue**, and macOS asks for System Audio Recording
   for *MonitorPower*. Click **Allow**.
   - Worked if the status reads "Correcting <output name>" (running).
   - If you denied it or nothing happened: the card "Allow System Audio Recording" appears with "Open Privacy
     Settings" and "Try Again", and audio keeps playing uncorrected. Allow MonitorPower in the list and click
     Try Again.
3. Play music at low volume. It must sound **unchanged** while no profile is assigned. Doubled or comb-filtered
   sound means the original isn't muted: switch correction off and note it.
4. Bypass A/B: once a profile is assigned (step 4 or 5, or import any EQ file in Options → Profiles and assign it in
   Options → Devices), switching the menu's header switch off (bypass) should change the tone audibly and without clicks. With no profile
   assigned, bypass has no audible effect, which is expected.
5. Quit from the menu while music plays. Music must **continue uncorrected**, with no more than about 0.5 s of
   silence. Relaunch: the engine starts again automatically, because it remembers that you enabled it.
6. Optional robustness check: `kill -9 $(pgrep -x MonitorPower)` while music plays. Music must continue.
7. Look at every window (menu, Options…, and from Options: New calibration…, Headphone library…, Setup assistant…) in light and dark mode. Check for clipped text, unreadable
   plot colours and broken layouts. Compare with the offscreen renders in `dist/previews/*.png` (built locally, not in
   git).

**Back out:** switch correction off, or Quit. Nothing persistent is changed (the tap and aggregate are private to the
process).

---

## 3. Tap coverage matrix

**Why:** the "universal" requirement (every sound on the Mac goes through the correction) depends on this, and most
rows are still unknown. It comes from docs/engine.md and is task T16's matrix.

**Setup:** correction on, and a profile assigned to the current output that you can clearly hear. A temporary
exaggerated one makes A/B obvious. Make it in Options → Profiles with a −10 dB peak at 1 kHz, Q 1, assigned to the
Scarlett. Delete it afterwards. Then for each row, play the source and toggle **Bypass (compare)**:

- **Covered** = bypass changes the sound, and there is no doubled (dry + wet) comb filtering.
- **Not covered** = bypass makes no difference.
- **Broken** = silence, or doubled sound.

Also watch the menu's status line and output meter.

| # | Case | Expected | How to check | Your result |
|---|---|---|---|---|
| 1 | Normal apps: Music, Safari, Chrome, Spotify, a game, Zoom output | covered, dry muted | play in each | |
| 2 | System sounds / alerts | **unknown** | System Settings → Sound → play an alert. Repeat with "Play sound effects through" set to the default output, then to a different device | |
| 3 | App pinned to a non-default device | the global tap captures it, mutes it there and **redirects** it to your corrected output | pin an app (e.g. a DAW) to "DELL U2720Q" (display audio) | |
| 4 | Hog-mode / exclusive apps (Audirvana, Roon exclusive, some DAWs) | not covered; status shows the device is hogged | start exclusive playback before, then after, enabling correction | |
| 5 | DRM playback (Safari FairPlay, TV app, Netflix) | **unknown** (may be silent in the tap) | play protected content; listen, and check the meter moves | |
| 6 | AirPlay output | **unknown**; may refuse to join an aggregate; about 2 s latency | choose an AirPlay device as output | |
| 7 | Bluetooth output (e.g. AirPods) | expected to work; a profile switch (mic on/off) triggers a rebuild | play, then join a call to force the headset profile | |
| 8 | Multi-Output Device or your own aggregate as default | refused (unsupported output device) | select one in Audio MIDI Setup / Control Centre | |
| 9 | Call apps (voice-processing ducking) | ducking lowers the tapped mix | FaceTime call while music plays | |
| 10 | Default-output switch / unplug / sleep | rebuild within about 0.5 s plus start time | switch in Control Centre; unplug the Scarlett; sleep 1 min | |
| 11 | Dry signal falls back | when MonitorPower dies, audio continues dry, never silence | `kill -9` the app while playing | |

**Worked if:** you have a filled-in table. Any "not covered" or "broken" row is a finding, not a failure on your part.
Rows 2, 4, 5 and 6 decide whether the driver's fallback output (docs/engine.md, "What forces the virtual-device
fallback") is needed.

**Back out:** delete the exaggerated test profile (Options → Profiles → Move to Trash).

---

## 4. A proper calibration run on this rig

**The rig** (from BACKLOG, "Hardware rig"):

| Scarlett 2i4 | Connected to | App (1-based) | CLI (0-based) |
|---|---|---|---|
| Output 1 | loopback cable → input 1 | Output 1 | `--out-channel 0` |
| Output 2 | **right** monitor | Output 2 | `--out-channel 1` |
| Input 1 | loopback cable from output 1 | Input 1 | `--loopback-channel 0` |
| Input 2 | Dayton EMM-6 (phantom power), cal file `/Users/sam/Downloads/29652.txt` | Input 2 | `--in-channel 1` |

The app numbers channels from 1, `mpcal` from 0.

**Before you start**

- **Quiet the 27 Hz machinery noise if you can.** Every recording so far contains a harmonic series of 27.06 Hz
  (about 1623 rpm: a fan, pump, compressor or HVAC unit), plus broad rumble below about 60 Hz. It is about 95% of the
  in-band noise and also degrades the 250 Hz–1 kHz bands. Switch off whatever it is during the run. If you can't,
  accept that the bottom octave stays unreliable.
- The monitors are 5". They produce little below about 100 Hz, and the fitter will never boost their roll-off. Don't
  chase 31 Hz: it is out of reach on this rig regardless.
- Turn the monitor volume to a fixed position and **leave it there** for the whole run and afterwards (the correction
  assumes the same gain).

**Level guidance (from the recorded probes)**

- Earlier probes: with +14.5 dB more gain on input 2, a **−12 dBFS** sweep produced a mic peak of about **−22 dBFS**.
  That is a good working level with headroom, and above 100 Hz the mic response repeated within 0.1 dB at −30, −20 and
  −12 dBFS (linear, not overdriven).
- The previous agreed limit was −12 dBFS. Going louder is your call. Both the app and the CLI refuse anything above
  −6 dBFS.
- If the level check says *Low*, raise the **input gain** first. The probes showed the preamp gain, not the speaker
  level, was the bottleneck.

**Sweep length and repeats**

- The current analysis of the saved recording (3 s at −12 dBFS) says: trustworthy from about **70 Hz to 22 kHz**. To
  bring the 62.5 Hz band to 20 dB effective SNR it needs **about 7× the sweep energy: a 23 s sweep, 8 repeats of
  about 3 s, or +8.6 dB level**. If you silence the 27 Hz source, less will do.
- The wizard now offers **3, 6, 12, 20 or 30 s** sweeps and **1–8 repeats** (synchronously averaged), and shows the
  estimated total playback time before you click. Reasonable first choice on this rig: **20 s × 1** or **12 s × 2**
  per speaker. If the result is still marginal, the Result step offers **Use suggested settings**, which applies the
  analyser's own recommendation (it never changes the level).

**The left monitor and the loopback.** BACKLOG records only the right monitor (output 2); output 1 carries the
loopback cable. Since T23 both the app and `mpcal` can drive several outputs at once, so the loopback reference works
with the right monitor on its own (outputs 1 + 2 together). For separate left/right calibration the left monitor needs
an output of its own. The Scarlett 2i4 has four outputs (1–4; 3–4 are the rear line outputs, if your unit exposes
them in Audio MIDI Setup), so one option is: left monitor on output 3, keep the cable on output 1. Otherwise re-patch
for the left speaker's run (e.g. left monitor on output 1 without a loopback) and measure it at the **same mic
positions**. Check `mpcal devices` for the output count before deciding; this wiring is your call.

### 4a. In the app (recommended for the first run)

1. Menu → **Measure…**
2. *Setup*: Output **Scarlett 2i4 USB**. Tick the "sound will play through…" checkbox.
   - **Right monitor only:** *Calibrate* = "All ticked channels together", tick output channels **1 and 2** (output 1
     feeds only the loopback cable, output 2 the right monitor).
   - **Left and right separately:** *Calibrate* = "Left and right speakers separately", **Left speaker** = the left
     monitor's output, **Right speaker** = Output 2, **Loopback output** = Output 1. Each speaker is swept on its own,
     with the loopback output alongside.

   Input **Scarlett 2i4 USB**, Mic channel **Input 2**, Loopback reference **Input 1**. Mic calibration → **Import…** →
   `/Users/sam/Downloads/29652.txt` (remembered for this input). Leave **Invert** off: the file has the usual
   response shape (−1.8 dB at 20 Hz, +2.7 dB near 8 kHz), so it is most plausibly a response file (a judgement from the
   curve; see [user guide](user-guide.md#mic-calibration-files) for how to check). Target: e.g. *Harman-style in-room
   (approx.)* or *Flat*. Length **20 s** (or 12 s × 2 repeats). Microphone positions: **5** (see below). Read the
   estimated playback time: with 5 positions, left + right and 20 s it is about 4 minutes of sweeps.
3. *Level*: starts at −40 dBFS with the ceiling at −40. Click **Play test signal**. Raise the ceiling with **Allow 6 dB
   louder** and the level with **+** until the verdict says **Good**. Set the step to **1 dB** to land on exactly
   −12 dBFS. In left/right mode the test signal plays both speakers at once, so it reads a little hotter than each
   speaker's own sweep. Optional: **Show live input level** shows the mic meter without playing anything. Clap to check
   you're on the right channel.
4. *Measure*: for each position, place the mic and click (left/right: one click sweeps left, then right). Use positions
   within about 30–60 cm of the listening spot: centre, left, right, forward, back, all at ear height, pointing as your
   cal file assumes (EMM-6 cal files are usually 0°, aimed at the speaker). Positions are power-averaged per speaker.
5. *Result*: read the verdict lines ([user guide: what the messages mean](user-guide.md#reading-the-result)). The
   delay line ("Microphone is … ms (≈ … m) from the speaker") confirms the loopback reference worked. Earlier
   recordings showed about 0.43 m. If it offers **Use suggested settings**, consider taking it.
6. *Fit*: leave "Only correct the trustworthy range" **on**. Defaults: up to 10 filters, boost up to +3 dB. In
   left/right mode choose *Separate correction per speaker* or *Average both, one linked correction*, and read the
   level line ("Left − right level … measured; the … channel is turned down … to match"). Check the predicted curves
   and the RMS error before → after.
7. *Save*: name it (e.g. "Desk L/R" or "Desk R"), tick **Use for Scarlett 2i4 USB**. If correction is on, it applies
   immediately. A left/right profile stores separate left and right EQ.
8. *Verify* (optional): plays the same sweep(s) with the filters applied offline. Pass means every assessed octave in
   the fit band is within ±3 dB of the target; octaves the verification sweep can't resolve show "not assessed".
9. Listen with Bypass A/B on familiar music.

### 4b. With the CLI (longer sweeps, repeats, left and right)

`mpcal measure` drives every listed output channel with the same sweep, so the loopback (output 1 = `0`) and a
monitor can play together and `--loopback-channel 0` works. Plan first, then play:

```sh
M=.build/debug/mpcal; CAL=/Users/sam/Downloads/29652.txt
$M measure --output "Scarlett 2i4 USB" --out-channel 0,1 --input "Scarlett 2i4 USB" --in-channel 1 \
  --loopback-channel 0 --level -12 --duration 20 --mic-cal "$CAL" --allow-physical-output --dry-run   # plan only
# AUDIBLE — same command without --dry-run, once per mic position (right monitor = output 2 = channel 1):
$M measure --output "Scarlett 2i4 USB" --out-channel 0,1 --input "Scarlett 2i4 USB" --in-channel 1 \
  --loopback-channel 0 --level -12 --duration 20 --mic-cal "$CAL" --allow-physical-output --save R1.json --save-wav R1.wav
# … R2 … R5, then the left monitor on its own output (e.g. channel 2 = output 3) at the same positions:
$M measure --output "Scarlett 2i4 USB" --out-channel 0,2 --input "Scarlett 2i4 USB" --in-channel 1 \
  --loopback-channel 0 --level -12 --duration 20 --mic-cal "$CAL" --allow-physical-output --save L1.json --save-wav L1.wav
# … L2 … L5, then:
$M average R1.json R2.json R3.json R4.json R5.json --save R.json
$M average L1.json L2.json L3.json L4.json L5.json --save L.json
$M fit --measurement-left L.json --measurement-right R.json --target room.harman-style --name "Desk L/R" --save-profile
#   (add --link for one linked correction from the average of both)
$M profile assign "Desk L/R" --device "Scarlett 2i4 USB"
```

Right monitor only: skip the L runs and use `fit --measurement R.json`. Alternatively use `--duration 3 --repeats 8`
instead of one 20 s sweep. Add `--mic-cal-invert` only for a calibration file that stores the correction. Profiles made
by the CLI appear in the app, because both use the same store.

### Verify step

- Offline prediction: `mpcal verify --measurement R.json --target room.harman-style --profile "Desk L/R" --channel right`
  (and `--measurement L.json --channel left`). `verify` now clamps to the measurement's usable range by default and marks
  octaves outside it "not assessed". The room preset deliberately makes only gentle cuts above 300 Hz, so add
  `--band 70:300` to check what the fit was meant to achieve.
- With the correction live (audible): re-measure with the engine running and the profile assigned, adding
  `--compensate-preamp "Desk L/R"` to `mpcal measure` (it plays the sweep louder by the preamp and adds it back), then run
  `mpcal verify --measurement remeasured.json --target room.harman-style --compensate-preamp "Desk L/R" --channel right --band 70:300`.
  This is the manual form of T16, which is not built.

**Worked if:** the result verdict is *pass* or *warn*, the trustworthy range starts at or below about 70 Hz, the fit
shows a clear RMS improvement, verification passes in the band you chose, and it sounds better with correction on than
in bypass.

**Back out:** Options → Devices → trash icon on the Scarlett rule (or `mpcal profile unassign --device "Scarlett 2i4 USB"`),
or switch correction off. Profiles go to the Trash when deleted.

---

## 5. Headphone profile import and per-device auto-switch

1. Menu → **Headphones…** → search your model (e.g. "HD 600"). The first search downloads AutoEq's index (needs
   network, then cached). Pick a measurer, check the preview plot, click import, and assign it to the output the
   headphones use.
   CLI equivalent: `mpcal profile autoeq search "HD 600"`, then
   `mpcal profile autoeq import "Sennheiser HD 600" --assign-device "MacBook Pro Speakers" --data-source "Headphones"`.
   Use the exact model name that the search lists. The data-source name must be what macOS reports when the
   headphones are plugged in: check it with `mpcal devices` while they are plugged in.
2. With correction on, switch outputs (Control Centre) or plug the headphones in. The menu should show the new
   output and its profile within about 0.5 s, and the sound should change accordingly.

**Important for this rig:** the Scarlett's headphone jack carries the same outputs 1–2 as the monitors, and macOS
sees one device with no separate data source. MonitorPower **cannot tell Scarlett headphones from Scarlett
monitors**, so there is no automatic switch there. Pick the profile manually in the menu. Auto-switch works where the
headphones show up as their own device or data source: the Mac's built-in jack, USB headsets, Bluetooth headphones.

**Worked if:** plugging or unplugging (or switching output) swaps the profile shown in the menu without you touching
it.

**Back out:** remove the rule in Options → Devices, or `mpcal profile unassign --device … --data-source …`.

---

## 6. Optional: install the virtual driver

Only needed for the processed microphone (other apps recording your EQ'd mic) and as a possible tap fallback. It needs
your admin password and restarts Core Audio, which **interrupts all audio for a few seconds**. Close audio apps first.

```sh
Driver/build.sh          # already built once (Driver/build/MonitorPowerDevice.driver); rebuild + run its tests
Driver/install.sh        # shows the exact commands, asks [y/N], then uses sudo
```

**Worked if** (post-install checks you can do; the full list is docs/driver.md, "Post-install checklist"):

```sh
pgrep -fl "Core Audio Driver (MonitorPowerDevice.driver)"      # a process is listed
system_profiler SPAudioDataType | grep -A8 MonitorPower       # "MonitorPower Mic" (2 in) and "MonitorPower Output" (2 out)
```

- System Settings → Sound: **MonitorPower Mic** under Input and **MonitorPower Output** under Output. Neither hidden
  helper device ("Mic Feed", "Output Return") appears.
- Your default input and output are unchanged.
- If nothing appears: `log show --last 5m --predicate 'process == "coreaudiod"' | grep -i -e monitorpower -e plugin`,
  then a reboot as a fallback.
- The remaining checks (Swift enumeration, bit-exact loopback, sample-rate switching) are developer tests. Ask the
  coordinator agent to run them once the driver is installed.

**Do not select "MonitorPower Output" as your output.** Nothing in MonitorPower processes the audio sent to it yet
(the fallback path is not built), so you would hear silence. If it is selected, the menu shows a warning and correction
refuses to start ("Pick your real output"); that refusal has only been tested with fakes, since the driver isn't
installed.

Processed mic (app): Options → **Microphones** shows "Processed microphone" once the driver is detected. Choose the EMM-6
input, click **Send to MonitorPower Mic**, optionally add an effect, then record "MonitorPower Mic" in QuickTime → New
Audio Recording. "Use for all apps" makes MonitorPower Mic the default input. Turning it off or quitting restores your
previous input, and so does the next launch after a crash. Apps pinned to the physical mic still get the raw signal.
While MonitorPower isn't feeding it, MonitorPower Mic is **silent**.

**Uninstall:**
```sh
Driver/uninstall.sh      # asks, moves the bundle to your Trash, restarts Core Audio
```

---

## 7. Sidetone (hear yourself) with headphones

> **Warning: on the Scarlett 2i4, the monitors and the headphone jack share outputs 1–2.** Sidetone sent to the
> Scarlett plays through the **monitors** too, and with the mic in the room that means feedback. **Turn the monitors
> down or off first** (power them off, or turn their own volume knobs down; the Scarlett's monitor knob may also lower
> the phones). Keep the mic away from the headphones, and start at the default level (−20 dB).

The safest first test is the **Mac's built-in headphone jack**: the policy recognises it and auto-mutes when you unplug.

1. Built-in jack: plug headphones into the Mac and make it the output. Menu → **Hear yourself (sidetone)** → confirm
   "Are you listening on headphones on …?" You hear yourself. The latency label should read under about 10 ms.
   **Unplug the headphones:** it must show "Muted: …" in red immediately, with no sound from the Mac speakers.
   Unmuting stays refused until the headphones are back.
2. Scarlett (monitors **off**): the app asks for confirmation, because it can't know headphones are in use. Confirm
   only with the monitors muted. Then select "MacBook Pro Speakers" as output: sidetone must refuse to unmute there.
3. Bluetooth (AirPods): allowed, but expect a warning about 100–250 ms of latency. It is unusable as sidetone, which is
   expected.

**Back out:** toggle sidetone off in the menu (or the mute in Options → Microphones). Confirmations are remembered per
device and data source in the app settings.

---

## 8. Audio Unit effects

1. Options → **Effects** → choose the profile that is playing → **Add effect** → *AUNBandEQ*, "after the correction
   EQ" → **Edit…** → pull a band down 12 dB (audible) → close the panel → toggle it off/on (no click) → move it before
   the EQ → quit and relaunch: the chain is restored.
2. **Third-party plug-ins have never been loaded by MonitorPower.** The scan listed 13 on this Mac and none was
   instantiated. They load out of process ("runs isolated"), so Activity Monitor shows `AUHostingService`, and a crash
   there should not take MonitorPower or your audio down. Expect licence or activation dialogs from commercial plug-ins
   on first load. Add one, try Edit…, and note anything odd. No AUv3 effect is installed, so AUv3 is untested.
3. Uninstall a plug-in that's in a chain (or test on a copy of a profile): the row shows "Missing plug-in — settings
   kept".

**Back out:** remove the effect row (trash), or delete the test profile.

---

## 8a. Hearing adjustment (headphones)

Use comfortable levels: this is about tone, not loudness.

1. Options → Settings → **Hearing** → **Set up…** → enter a test audiogram with a clear high-frequency slope (e.g. 20
   dB HL up to 1 kHz, then 50, 60, 60, 60 at 2, 4, 6, 8 kHz) for both ears → **Save**. With the headphone profile
   playing, the menu plot shows **+ hearing** and the corrected curve lifts above 1 kHz; music sounds brighter and a
   little quieter overall (the preamp drop). Toggle the switch: no click or dropout.
2. Make the right ear's audiogram much worse than the left: the right channel gets brighter but neither side gets
   louder overall (the balance stays centred).
3. Bypass: the adjustment goes away with the correction. Export the profile (EQ APO): no extra filters from the layer.
4. Switch to the speakers' profile: no **+ hearing** tag unless **Also apply on speakers** is on.
5. Tinnitus notch on at 6 kHz: a soft dip around 4–8 kHz is audible on hi-hats/cymbals.
6. macOS System Settings → Accessibility → Audio: turn on **Play stereo audio as mono**, move the balance slider, start
   **Background Sounds** — check each still works with the correction running (does the process tap path keep them?).
   Also check that the sheet's link opens that pane (the `?Audio` anchor is unverified).
7. An output with no profile assigned: no adjustment (expected, a known gap).
8. Hotkey **Hearing adjustment on/off** and the Shortcuts action *Toggle Hearing Adjustment*.

Not built yet, needs you present: a pitch-matching tone to find the notch frequency (audible output).

**Back out:** switch the hearing adjustment off, or Set up… → clear the values.

---

## 9. Decide on Developer ID signing

Today the app and driver are **ad-hoc signed**. That works locally, but:

- each rebuild of the app can lose its Microphone and System Audio Recording grants, so you re-allow them;
- the app can't be given to another Mac without Gatekeeper trouble.

Options:

| Option | Effort | Effect |
|---|---|---|
| Stay ad hoc | none | Fine for one Mac. Re-allow permissions after rebuilds when prompted. |
| Sign the app with your Developer ID | `scripts/bundle.sh --release --sign "Developer ID Application: <you> (<TEAMID>)"` | Stable identity, so grants should survive rebuilds (expected, not yet tested). Find the exact identity name with `security find-identity -v -p codesigning`. |
| Also sign, package and notarise the driver | see docs/driver.md "Signing and distribution" | Only needed to install on other Macs. |

Nothing ever picks an identity from the keychain by itself: `--sign` is the only way. Record your decision in
BACKLOG ("Host requirements": "Sign with the Developer ID identity in the keychain, or ad-hoc only?").

---

## If something goes wrong

**No sound, or wrong sound.**
1. Menu-bar switch **off**, or **Quit** MonitorPower. Normal playback resumes: the tap and aggregate are private to
   the app and disappear with it.
2. App unresponsive: `killall MonitorPower`, or Force Quit in Activity Monitor (`kill -9 $(pgrep -x MonitorPower)`
   also works). Same effect.
3. Still silent: check System Settings → Sound → Output. Make sure "MonitorPower Output" isn't selected (if the driver
   is installed) and that the right device is. Check the Scarlett's monitor knob.
4. Last resort: reboot, or restart Core Audio yourself (`sudo killall coreaudiod`; interrupts all audio for a few
   seconds).

**Mic missing in other apps after using the processed mic:** relaunch MonitorPower (it restores the previous default
input at launch), or pick your mic in System Settings → Sound → Input.

**Remove assignments / stop a profile being applied:**
- App: Options → **Devices** → trash icon on the rule; "Default profile" → No correction; or **Bypass all outputs**.
- CLI: `mpcal profile unassign --device "Scarlett 2i4 USB"`, `mpcal profile default none`, `mpcal profile bypass on`.

**Where data lives** (the app and `mpcal` share it):

| Path | Contents |
|---|---|
| `~/Library/Application Support/MonitorPower/Profiles/*.json` | profiles |
| `~/Library/Application Support/MonitorPower/assignments.json` | per-device rules, default profile, bypass |
| `~/Library/Application Support/MonitorPower/Targets/` | imported targets |
| `~/Library/Application Support/MonitorPower/MicCalibrations/` | copies of imported cal files (app) |
| `~/Library/Application Support/MonitorPower/app-settings.json` | app settings (engine on/off, sweep length, sidetone confirmations, …) |
| `~/Library/Caches/MonitorPower/AutoEq/` | AutoEq downloads (safe to delete) |

**Reset everything:** quit the app, then move `~/Library/Application Support/MonitorPower` and
`~/Library/Caches/MonitorPower` to the Trash (Finder, so it's recoverable). To reset permissions, switch MonitorPower
off (or remove it with −) under Privacy & Security → Microphone and → Screen & System Audio Recording. To remove the
driver, run `Driver/uninstall.sh`.
