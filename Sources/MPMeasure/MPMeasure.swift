import MPCore

// MPMeasure: pure-DSP acoustic measurement (no audio I/O).
//
// Pipeline:
//   LogSweep (excitation + inverse filter)
//     -> capture (elsewhere: MPAudio)
//     -> MeasurementAnalyzer.analyze(recording:sweep:config:)
//          sync-average repeats -> Deconvolver (regularised spectral division)
//          -> peak / latency -> linear IR + harmonic IRs
//          -> IRWindowing (fixed gate or frequency-dependent) -> FrequencyResponse
//          -> QualityReport (clipping, level, in-band noise floor from lead+trail silence,
//             raw + effective (post-deconvolution) SNR per octave, usable range, DC/drift,
//             mains hum / tonal noise, sweep-length advice, per-band-aware verdict)
//   OfflineAnalysis re-analyses saved recording WAVs (no audio I/O).
//   ResponseAverager for multi-position power / vector averages.
