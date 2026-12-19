# MPCurves bundled data — attribution

## Harman headphone targets

| File | Upstream path |
|---|---|
| `harman-over-ear-2018.csv` | `targets/Harman over-ear 2018.csv` |
| `harman-in-ear-2019.csv` | `targets/Harman in-ear 2019.csv` |

- Source: AutoEq by Jaakko Pasanen, https://github.com/jaakkopasanen/AutoEq
- Fetched from `https://raw.githubusercontent.com/jaakkopasanen/AutoEq/7ae0f56d53074872b028649617a22bbb4232feb7/targets/…`
  (repository HEAD of `master` at fetch time, 2026-11-29). Last upstream change to both files:
  commit `8616bed4a616c4c0a2dbeb9ff67907cf2e521b39` (2023-10-29).
- Files are byte-for-byte copies (renamed only). SHA-256:
  - `harman-over-ear-2018.csv` `12797010a78a693adeaa3e91f961e88cca3d25abc7883d144369915fc7c18f7c`
  - `harman-in-ear-2019.csv` `9f7acab72e1f7507889a13d4278390089d495ccedcfd3aa48df939a6c7491139`
- Licence: the AutoEq repository is distributed under the MIT License,
  Copyright (c) 2018-2022 Jaakko Pasanen. The MIT notice:

  > Permission is hereby granted, free of charge, to any person obtaining a copy of this software
  > and associated documentation files (the "Software"), to deal in the Software without
  > restriction, including without limitation the rights to use, copy, modify, merge, publish,
  > distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the
  > Software is furnished to do so, subject to the following conditions:
  >
  > The above copyright notice and this permission notice shall be included in all copies or
  > substantial portions of the Software.
  >
  > THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING
  > BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
  > NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
  > DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
  > OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

- The underlying target curves were published by Harman International (Olive, Welti et al.,
  AES papers 2013–2019). AutoEq's CSVs are its digitisation of those published curves, normalised
  to 0 dB near 1 kHz. Harman has not separately licensed the curves; check before redistributing
  them outside this project in a commercial product.

## Parametric targets (no bundled data)

The Harman-style in-room, Brüel & Kjær 1974 and SMPTE ST 202 X-curve targets are generated from
parameters in code (`BuiltInTargets.swift`) and are **approximations** of the published curves,
not digitised data.

## MonitorPower targets (no bundled data)

The `room.mp-*` and `headphone.mp-*` targets are MonitorPower originals, computed at run time from physical models
(`AcousticModels.swift`, `ModelledTargets.swift`; derivation in `docs/targets.md`). They contain no third-party
curve data.
