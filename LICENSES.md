# Third-party notices

This file covers third-party code and data **only**.

**Roomtone's own code is MIT-licensed** (see [LICENSE](LICENSE), chosen 2026-12-19). That licence does not
extend to the third-party code and data below, which keep their own terms.

Each entry below was checked against files in this repository on 2026-11-30. Anything that could not be confirmed
from the repository is marked **unverified**.

---

## Code

### libASPL (vendored, driver only)

| | |
|---|---|
| Used by | `Driver/` (the optional Roomtone virtual audio device). Not linked into the app or the CLI. |
| Location | `Driver/third_party/libASPL/` |
| Upstream | https://github.com/gavv/libASPL |
| Version | release tag **v3.1.2** (published 2025-04-14), commit `47f688ed6bb637ab8b7f4b36864734b2b1f69b6b` |
| Source archive SHA-256 | `428f1ed5cecea725ac4e2db3ab65889a72d133cff8d23ac21b07bf6e2f0561e4` |
| Licence | **MIT**, "Copyright (c) Victor Gaydov and contributors" (`LICENSE`) |
| Also contains | code derived from Apple sample code under two Apple licences: `LICENSE.apple2012` (Apple's permissive sample-code licence, which requires keeping the notice) and `LICENSE.apple2020` (MIT-style, "Copyright © 2020 Apple Inc.") |
| Provenance record | `Driver/third_party/libASPL/VENDORED.md` (fetched and licence-checked 2026-11-29; copied unmodified) |

All three notices must accompany any binary distribution of the driver. The driver build already copies them into
`RoomtoneDevice.driver/Contents/Resources/Licenses/libASPL/` (confirmed in the local build output
`Driver/build/`). Full texts: `Driver/third_party/libASPL/LICENSE`, `LICENSE.apple2012`, `LICENSE.apple2020`.

### Steinberg VST 3 SDK (vendored subset, app and helper)

| | |
|---|---|
| Used by | `RTVST3Shim` → `RTHost`, so it is linked into the app, the `rtvst3scan` helper and every tool that links `RTHost`. The test suite also compiles a fixture plug-in against it. |
| Location | `Sources/RTVST3Shim/vst3sdk/` (`pluginterfaces/` and the hosting sources of `public.sdk/`; file list in `VENDORED.md`) |
| Upstream | https://github.com/steinbergmedia/vst3sdk |
| Version | **3.8.1**, tag `v3.8.1_build_84`: vst3sdk `3cdf9ca5d1f5b1b21e0a86832aa4abe55607bd96`, vst3_pluginterfaces `4f547e8e102b47de4a8b8aaf343c73b700786372`, vst3_public_sdk `586dc5e6c8012c3e4b01c79389375cbe96bdb1da` |
| Licence | **MIT**, "Copyright (c) 2026, Steinberg Media Technologies GmbH" (`vst3sdk/LICENSE.txt`; identical copies in `pluginterfaces/` and `public.sdk/`). Versions before 3.8.0 were GPLv3 / proprietary and are not used. |
| Provenance record | `Sources/RTVST3Shim/VENDORED.md` (fetched and licence-checked 2026-12-19; copied unmodified) |

The MIT notice must accompany binary distributions: `scripts/bundle.sh` copies it to
`Roomtone.app/Contents/Resources/Licenses/VST3SDK/LICENSE.txt` and `scripts/verify-bundle.sh` checks it is there.
Standalone command-line binaries that link `RTHost` would need it alongside too. "VST" is a trademark of Steinberg Media
Technologies GmbH; the MIT licence does not grant its use, and Steinberg's trademark and logo usage guidelines apply
to any use of the name or the "VST Compatible" logo in marketing (**unverified** whether describing the feature as
"VST3 effects" in the app and docs needs anything further). VSTGUI, the SDK's samples and its AU/AAX wrappers are not
included. No third-party plug-in is bundled or redistributed.

### swift-argument-parser (SwiftPM dependency, CLI only)

| | |
|---|---|
| Used by | `rtcal` only (the `ArgumentParser` product). Not linked into the app (`RoomtoneApp` → `RTAppKit` has no dependency on it, per `Package.swift`). |
| Upstream | https://github.com/apple/swift-argument-parser |
| Version | **1.8.2**, revision `6a52f3251125d74daf04fcbd5e6f08a75d074382` (`Package.resolved`; `Package.swift` requires `from: "1.5.0"`) |
| Licence | **Apache License 2.0** (checked in the SwiftPM checkout's `LICENSE.txt`) |
| Vendored? | No. SwiftPM fetches it at build time. |

If `rtcal` binaries are ever distributed, include the Apache-2.0 licence text. The local 1.8.2 checkout
(`.build*/checkouts/swift-argument-parser/`) has no NOTICE file.

### Not copied (references only)

- The biquad coefficients follow Robert Bristow-Johnson's "Audio EQ Cookbook" formulas (`Sources/RTCore/Biquad.swift`
  says so). These are published formulas, not copied code.
- docs/research.md lists OnlyEQ (Unlicense) and MacEQ (MIT) as design references for the tap engine. A search of
  `Sources/` found no attribution comments or copied files from either. That no code was lifted is based on that
  search and the docs, not on a line-by-line comparison (**unverified**).
- GPL projects (BlackHole, Background Music, CamillaDSP, FineTune, Element, Carla) were deliberately not used, per
  docs/research.md and docs/driver.md.

---

## Data

### AutoEq: headphone results and measurements (fetched on demand, not bundled)

| | |
|---|---|
| Used by | `RTProfile` AutoEq catalogue: the app's Headphones window and `rtcal profile autoeq …` |
| Upstream | https://github.com/jaakkopasanen/AutoEq, pinned commit `7ae0f56d53074872b028649617a22bbb4232feb7` (`Sources/RTProfile/AutoEq/AutoEqCatalog.swift`) |
| Code licence | **MIT**, © 2018–2022 Jaakko Pasanen (notice quoted in `Sources/RTCurves/Resources/ATTRIBUTION.md`). Roomtone doesn't include AutoEq code. It reads AutoEq's published files. |
| Data licence | **None stated.** The measurements and results are third-party work (oratory1990, crinacle, Rtings, and others). docs/research.md: treat them as not licensed for redistribution; at least one measurer has objected to commercial use. |
| How it's handled | Index and result files are downloaded only on user action, cached under `~/Library/Caches/Roomtone/AutoEq` (or `$RTCAL_AUTOEQ_CACHE`), and never committed or bundled. Imported profiles carry an attribution field naming the measurer. |

### Harman headphone target CSVs (bundled, with caveat)

| | |
|---|---|
| Files | `Sources/RTCurves/Resources/harman-over-ear-2018.csv`, `harman-in-ear-2019.csv` (copied into the app at `Contents/Resources/Roomtone_RTCurves.bundle`) |
| Origin | Byte-for-byte copies of AutoEq's `targets/Harman over-ear 2018.csv` and `targets/Harman in-ear 2019.csv`, fetched at commit `7ae0f56…` on 2026-11-29 (last upstream change: commit `8616bed4…`, 2023-10-29). SHA-256 values are in `ATTRIBUTION.md`. |
| Licence | The AutoEq repository is MIT. The curves themselves come from Harman International research (Olive, Welti et al., AES papers 2013–2019), and **Harman has not separately licensed them**. AutoEq's CSVs are its digitisation. |
| Caveat | Per `ATTRIBUTION.md` and BACKLOG (T06/T15 follow-ups): fine for personal use. They are a **redistribution risk**. Before any distribution, and especially a commercial one, replace them with fetch-on-demand through the AutoEq catalogue (a planned follow-up, not done) or with curves digitised from the published papers. |
| Attribution shipped | `ATTRIBUTION.md` is bundled next to the CSVs. The app's Info.plist copyright string also says AutoEq data belongs to its measurers. |

### Built-in parametric targets (no third-party data)

`room.harman-style`, `room.bk-1974` and `cinema.x-curve` are generated from parameters in
`Sources/RTCurves/BuiltInTargets.swift`. They are approximations named after the published curves (Harman, Brüel &
Kjær 1974, SMPTE ST 202), not copies of their data. The X-curve's attribution says it was "not checked against the
standard text". The app labels them "Harman-style" and "(approx.)" and makes no trademark claim.

---

## Platform

Apart from the items above, Roomtone links only Apple system frameworks (and the C++ standard library, for the VST3 shim): Foundation, CoreAudio, AudioToolbox,
CoreAudioKit, AVFoundation, Accelerate, SwiftUI, AppKit, Charts, Observation, UniformTypeIdentifiers,
ServiceManagement and os (from the `import` statements in `Sources/`). The driver links only CoreFoundation, libc++ and libSystem
(docs/driver.md, static checks). No other vendored code or bundled data was found. The search covered every
`LICENSE*`/`COPYING*`/`NOTICE*` file outside build directories, `Package.swift`/`Package.resolved`, and the
`Resources` directories.
