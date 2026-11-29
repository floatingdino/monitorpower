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
//          -> QualityReport (clipping, level, noise floor, SNR per octave, verdict)
//   ResponseAverager for multi-position power / vector averages.
