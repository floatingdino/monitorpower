// RTHost — lightweight Audio Unit host for Roomtone (stretch tasks S01–S03).
//
// * `PluginCatalogue`   — scan effect Audio Units (aufx/aumf, v2 + v3) by metadata only; cached; stable ids.
// * `PluginSlot`        — one instantiated `AUAudioUnit`: parameters, presets, full state, latency, UI.
// * `VST3Catalogue` / `VST3Instance` — VST3 effects (S04) in the same slots and chains, over `RTVST3Shim`;
//                         scanned and probed in the `rtvst3scan` helper, loaded in process. See docs/host.md.
// * `PluginChain`       — ordered slots with per-slot bypass / wet-dry; realtime-safe render path with a
//                         lock-free (try-lock mailbox) program hand-off; conforms to `AudioInsert`.
// * `PluginChainState`  — persistence schema stored in `Profile.pluginChain` (`PluginChainEntry`).
// * `AudioInsert`       — the tiny protocol RTEngine (or anyone) calls to run an insert before/after the EQ.
// * `EQInsertComposer`  — offline/reference composition of `EQRenderer` + pre/post inserts.
// * `PassthroughEngine` — input device/channels → inserts → output device/channels (S02).
// * `Sidetone`          — mic → headphones monitor on top of `PassthroughEngine` (S03).
// * `OutputSafetyPolicy`/`LoudspeakerPolicy` — testable rules that keep live input away from loudspeakers.
//
// Nothing here changes system default devices, volumes or nominal sample rates. See docs/host.md.
