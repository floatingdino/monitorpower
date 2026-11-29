import Foundation
import MPCore

/// The one fit every calibration path runs (T28): a single measurement, separate left/right
/// measurements, or a linked correction from the left/right average. The wizard, `mpcal fit` and
/// a profile's retarget (refit of the stored measurement to another target) all call ``run(_:left:right:target:)``
/// with the same ``Settings``, so a retarget is the same computation as a fresh fit.
public enum CalibrationFit {
    /// How the measurements become a correction.
    public enum Mode: String, Codable, CaseIterable, Sendable {
        /// One measurement (possibly a multi-position average), one linked correction.
        case single
        /// Left and right measured separately, fitted separately (``StereoFit/Mode/separate``).
        case separate
        /// Left and right measured separately, one correction from their average (``StereoFit/Mode/linked``).
        case linked
    }

    /// Everything besides the measurements and the target that decides the result.
    public struct Settings: Codable, Equatable, Sendable {
        public var mode: Mode
        /// The final configuration (preset, overrides and usable-range clamp already applied).
        public var config: FitConfig
        /// Left/right modes: level-match the channels.
        public var levelMatch: Bool
        /// Left/right modes: band whose mean level is matched, Hz.
        public var levelMatchBandMin: Double
        public var levelMatchBandMax: Double

        public init(mode: Mode, config: FitConfig, levelMatch: Bool = true,
                    levelMatchBand: ClosedRange<Double> = 300...3000) {
            self.mode = mode; self.config = config; self.levelMatch = levelMatch
            levelMatchBandMin = levelMatchBand.lowerBound; levelMatchBandMax = levelMatchBand.upperBound
        }

        public var levelMatchBand: ClosedRange<Double> { levelMatchBandMin...max(levelMatchBandMin, levelMatchBandMax) }

        /// The equivalent stereo options (left/right modes).
        public var stereoOptions: StereoFit.Options {
            StereoFit.Options(mode: mode == .linked ? .linked : .separate, levelMatch: levelMatch, levelMatchBand: levelMatchBand)
        }
    }

    /// Result of ``run(_:left:right:target:)``.
    public struct Outcome: Sendable {
        public var mode: Mode
        /// The fit (`.single`), nil otherwise.
        public var single: FitResult?
        /// The left/right fit (`.separate`, `.linked`), nil otherwise.
        public var stereo: StereoFit.Result?

        /// Left channel's fit (the only one for `.single`).
        public var left: FitResult { single ?? stereo!.left }
        /// Right channel's fit (same as `left` for `.single`).
        public var right: FitResult { single ?? stereo!.right }
        /// Final left preamp, dB.
        public var leftPreampDB: Double { stereo?.leftPreampDB ?? single!.preampDB }
        /// Final right preamp, dB.
        public var rightPreampDB: Double { stereo?.rightPreampDB ?? single!.preampDB }
        /// Warnings of the fit(s).
        public var warnings: [String] { stereo?.warnings ?? single!.warnings }
    }

    /// Why ``run(_:left:right:target:)`` refused.
    public enum RunError: Error, Equatable, CustomStringConvertible {
        case missingRightMeasurement
        public var description: String { "A left/right fit needs both measurements" }
    }

    /// Fits `left` (and `right` in the left/right modes) to `target`, a function of frequency so every
    /// measurement grid is served. Deterministic.
    public static func run(_ settings: Settings, left: FrequencyResponse, right: FrequencyResponse?,
                           target: ([Double]) -> FrequencyResponse) throws -> Outcome {
        switch settings.mode {
        case .single:
            let r = PEQFitter.fit(measurement: left, target: target(left.frequencies), config: settings.config)
            return Outcome(mode: .single, single: r, stereo: nil)
        case .separate, .linked:
            guard let right else { throw RunError.missingRightMeasurement }
            let r = StereoFit.fit(left: left, right: right, target: target, config: settings.config,
                                  options: settings.stereoOptions)
            return Outcome(mode: settings.mode, single: nil, stereo: r)
        }
    }
}

extension CalibrationFit.Settings {
    /// Settings from a preset's defaults, for profiles that did not store their fit configuration (AutoEq
    /// imports, profiles saved before T28): `preset` at `sampleRate` (fmax kept below 0.95 × Nyquist), band
    /// restricted to `usableRange` when it leaves a usable band. nil for an unknown preset.
    public static func defaults(mode: CalibrationFit.Mode, preset: String, sampleRate: Double,
                                usableRange: ClosedRange<Double>? = nil, levelMatch: Bool = true,
                                levelMatchBand: ClosedRange<Double> = 300...3000) -> Self? {
        guard var c = FitConfig.preset(named: preset) else { return nil }
        c.sampleRate = sampleRate
        if c.fmax > sampleRate / 2 * 0.95 { c.fmax = sampleRate / 2 * 0.95 }
        if let u = usableRange {
            let lo = max(c.fmin, u.lowerBound), hi = min(c.fmax, u.upperBound)
            if hi > lo * 1.1 { c.fmin = lo; c.fmax = hi }
        }
        return Self(mode: mode, config: c, levelMatch: levelMatch, levelMatchBand: levelMatchBand)
    }
}

extension FitConfig {
    /// Named presets as stored in profiles and accepted by `mpcal fit --preset`: `room`, `headphone`,
    /// `generic` (the plain initialiser). nil for an unknown name.
    public static func preset(named name: String) -> FitConfig? {
        switch name.lowercased() {
        case "room": return .room
        case "headphone", "headphones": return .headphone
        case "generic": return FitConfig()
        default: return nil
        }
    }
}
