Vendored subset of the Steinberg VST 3 SDK

- Upstream: https://github.com/steinbergmedia/vst3sdk (a superproject of sub-repositories)
- Release tag: v3.8.1_build_84 (SDK 3.8.1; sub-repository commits dated 2026-08-11)
- Commits:
  - vst3sdk            3cdf9ca5d1f5b1b21e0a86832aa4abe55607bd96
  - vst3_pluginterfaces 4f547e8e102b47de4a8b8aaf343c73b700786372  -> vst3sdk/pluginterfaces/
  - vst3_public_sdk    586dc5e6c8012c3e4b01c79389375cbe96bdb1da  -> vst3sdk/public.sdk/
- Licence: MIT, "Copyright (c) 2026, Steinberg Media Technologies GmbH" (vst3sdk/LICENSE.txt, and identical copies in
  vst3sdk/pluginterfaces/LICENSE.txt and vst3sdk/public.sdk/LICENSE.txt). The SDK is MIT from 3.8.0; earlier
  versions were dual GPLv3 / proprietary and must not be used here.
- Fetched and licence checked: 2026-12-19 (git clone of the tag and its submodules).

Copied unmodified:
- pluginterfaces/base, pluginterfaces/gui, pluginterfaces/vst (whole directories; the VST 3 interface headers and
  the few .cpp files that define their interface IDs).
- public.sdk/source/vst/hosting/: hostclasses.{h,cpp}, module.{h,cpp}, module_mac.mm, pluginterfacesupport.{h,cpp}
- public.sdk/source/vst/utility/: stringconvert.{h,cpp}, optional.h, uid.h
- public.sdk/source/vst/vstinitiids.cpp
- public.sdk/source/common/: memorystream.{h,cpp}, commoniids.cpp, commonstringconvert.{h,cpp}
- the three LICENSE.txt files.

Not copied: everything else. In particular base/ (vst3_base), vstgui4, the plug-in side helpers (vstaudioeffect,
vsteditcontroller, …), the AU/AAX/VST2 wrappers, samples, the validator, CMake files, docs, and the other platforms'
module loaders (module_win32.cpp, module_linux.cpp). No CMake is used: SwiftPM compiles the sources directly
(target `RTVST3Shim` in Package.swift, header search path `vst3sdk`, `RELEASE=1`, C++17).

Also compiled from here by the tests: Tests/RTHostTests/VST3TestSupport.swift builds the fixture plug-in
(Tests/RTHostTests/Fixtures/RTTestPlugin.mm) against these headers and a few of these .cpp files with clang++.

To update: clone the new tag with submodules, replace the files listed above (same paths), check the licence
files are still MIT, update this file and LICENSES.md, then run `swift build` and `scripts/test.sh`.
