import Foundation

/// A magnitude (and optionally phase) response sampled at arbitrary ascending frequencies.
/// This is the shared currency between measurement, curves, fitting and profiles.
public struct FrequencyResponse: Codable, Equatable, Sendable {
    /// Hz, strictly ascending, > 0.
    public var frequencies: [Double]
    /// dB, same count as `frequencies`.
    public var magnitudeDB: [Double]
    /// Degrees, same count as `frequencies`, or nil when unknown.
    public var phaseDeg: [Double]?

    public init(frequencies: [Double], magnitudeDB: [Double], phaseDeg: [Double]? = nil) {
        precondition(frequencies.count == magnitudeDB.count, "frequency/magnitude count mismatch")
        precondition(phaseDeg == nil || phaseDeg!.count == frequencies.count, "phase count mismatch")
        self.frequencies = frequencies
        self.magnitudeDB = magnitudeDB
        self.phaseDeg = phaseDeg
    }

    public var count: Int { frequencies.count }
}
