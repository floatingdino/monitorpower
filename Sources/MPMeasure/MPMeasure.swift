import MPCore

// MPMeasure: pure-DSP acoustic measurement (no audio I/O).
//
// Pipeline:
//   LogSweep (excitation + inverse filter)
//     -> capture (elsewhere: MPAudio)
//     -> MeasurementAnalyzer.analyze(recording:sweep:config:)
//          sync-average repeats -> Deconvolver (regularised spectral division)
//          -> peak / latency -> linear IR + harmonic IRs (SNR-gated against the silence noise)
//          (optional loopback timing-reference channel -> acoustic delay, phase alignment)
//          -> IRWindowing (default: 125 ms half-Hann / 500 ms Tukey(0.5) gate) -> FrequencyResponse
//          -> QualityReport (clipping, level, in-band noise floor from lead+trail silence,
//             raw + effective (post-deconvolution) SNR per octave, usable range, DC/drift,
//             mains hum / tonal noise, sweep-length advice, per-band-aware verdict; Codable)
//   OfflineAnalysis re-analyses saved recording WAVs (no audio I/O).
//   ResponseAverager for multi-position power / vector averages.
//   PeriodicPinkNoise + MovingMicAverager (T38): moving-mic RTA average, magnitude only, with an SNR/quality report.
