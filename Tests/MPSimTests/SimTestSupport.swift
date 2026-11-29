import MPCore
import MPMeasure
import XCTest
@testable import MPSim

/// Shared helpers for MPSim tests.
enum SimTest {
    static let fs = 48_000.0

    /// 2 s sweep, 20 Hz–20 kHz, −12 dBFS, 0.5 s lead, 1.2 s tail (covers latency + 0.6 s RT60).
    static let sweep = LogSweep(config: SweepConfig(duration: 2, amplitudeDBFS: -12,
                                                    leadingSilence: 0.5, trailingSilence: 1.2))

    /// No IR window, 1 s IR: keeps high-Q LF modes and a tail up to 1 s intact.
    static let ungated = AnalysisConfig(windowing: .none, maxIRLength: 1.0)

    static func measure(_ system: SimulatedSystem, sweep: LogSweep = sweep,
                        config: AnalysisConfig = AnalysisConfig(),
                        correction: [PEQFilter]? = nil, preampDB: Double = 0) throws -> MeasurementResult {
        let rec: [Float]
        if let correction {
            rec = system.process(sweep.playback, sampleRate: sweep.sampleRate, through: correction, preampDB: preampDB)
        } else {
            rec = system.process(sweep.playback, sampleRate: sweep.sampleRate)
        }
        return try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep, config: config)
    }

    /// Deviation of `measured` from `truth` over `band`, optionally after 1/N-octave smoothing of both.
    static func deviation(_ measured: FrequencyResponse, _ truth: FrequencyResponse,
                          band: ClosedRange<Double>, smoothing: Int? = nil) -> ResponseDeviation {
        var m = measured, t = truth
        if let n = smoothing { m = m.smoothed(octaveFraction: n); t = t.smoothed(octaveFraction: n) }
        return m.deviation(from: t, in: band)!
    }
}
