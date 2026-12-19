# MPCurves bundled data — attribution

MPCurves bundles no third-party curve data. Every built-in target is computed in code.

## MonitorPower targets

The `room.mp-*` and `headphone.mp-*` targets are MonitorPower originals, computed at run time from physical models
(`AcousticModels.swift`, `ModelledTargets.swift`; derivation in `docs/targets.md`). They contain no third-party
curve data.

## Parametric approximations

The Harman-style in-room, Brüel & Kjær 1974 and SMPTE ST 202 X-curve targets are generated from parameters in code
(`BuiltInTargets.swift`) and are **approximations** of the published curves, not digitised data.

## Removed

Earlier builds bundled AutoEq's digitisations of the Harman over-ear 2018 and in-ear 2019 headphone targets
(`headphone.harman-oe-2018`, `headphone.harman-ie-2019`). The Harman curves carry no licence of their own, so they
were removed (T79). Profiles fitted to them keep their filters; to use them again, import the CSV yourself
(Options → Targets → Import).
