import Foundation
import MPCore

/// A frequency region the fitter deliberately left alone (or only allowed to cut), with a
/// machine-readable reason and a one-line human explanation (T32).
///
/// `PEQFitter.fit` reports these in `FitResult.regions`; they are the same protections its
/// warnings describe, made structured. Scoring that should reflect what the fitter was *allowed*
/// to correct (`ErrorStats.compute(response:target:band:excluding:)`, the wizard's Verify step,
/// `mpcal fit/verify`) leaves them out; they are reported as "left alone by design", never as a
/// failure.
public struct FitRegion: Codable, Equatable, Sendable {
    /// Why a region was left alone.
    public enum Reason: String, Codable, CaseIterable, Sendable {
        /// Below the loudspeaker's measured low-frequency roll-off corner (+ margin): never boosted.
        case rolloffLow = "rolloff-low"
        /// Above the measured high-frequency roll-off corner: never boosted.
        case rolloffHigh = "rolloff-high"
        /// Bottom of the band, with no measurement further down to rule out a roll-off: never boosted.
        case edgeGuardLow = "edge-guard-low"
        /// Top of the band, with no measurement further up to rule out a roll-off: never boosted.
        case edgeGuardHigh = "edge-guard-high"
        /// A narrow, deep dip (typically a room null): never boosted.
        case null
        /// Below the correction band (outside the trusted range or the preset's band): not corrected.
        case outsideBandLow = "outside-band-low"
        /// Above the correction band: not corrected.
        case outsideBandHigh = "outside-band-high"
        /// Above a transition frequency where the preset allows no correction at all.
        case aboveTransition = "above-transition"
    }

    /// Why the region was left alone.
    public var reason: Reason
    /// Lower edge (Hz).
    public var lowHz: Double
    /// Upper edge (Hz).
    public var highHz: Double
    /// Characteristic frequency (Hz): the roll-off corner, the deepest point of a null, or the
    /// band/transition edge. nil when there is none.
    public var frequencyHz: Double?
    /// Depth of a null below its local median (dB, negative); nil for other reasons.
    public var depthDB: Double?
    /// One-line human explanation, e.g. "Dip at 120 Hz (−9 dB, narrow): a room null — EQ can't fill it; try moving the speaker or the listening position."
    public var explanation: String

    /// Creates a region; `explanation` defaults to the standard text for `reason`.
    public init(reason: Reason, lowHz: Double, highHz: Double, frequencyHz: Double? = nil, depthDB: Double? = nil,
                explanation: String? = nil) {
        self.reason = reason; self.lowHz = min(lowHz, highHz); self.highHz = max(lowHz, highHz)
        self.frequencyHz = frequencyHz; self.depthDB = depthDB
        self.explanation = ""
        self.explanation = explanation ?? standardExplanation
    }

    /// The region as a range.
    public var range: ClosedRange<Double> { lowHz...highHz }

    /// Width in octaves.
    public var widthOctaves: Double { lowHz > 0 ? log2(highHz / lowHz) : .infinity }

    /// Frequencies the plots and change summary consider the audible span.
    public static let audibleRange: ClosedRange<Double> = 20...20_000

    /// True for regions outside the correction band (as opposed to protections inside it).
    public var isOutsideBand: Bool { reason == .outsideBandLow || reason == .outsideBandHigh }

    /// Short noun phrase naming where the region is, e.g. "dip at 120 Hz", "bass below 41 Hz".
    public var label: String {
        switch reason {
        case .null: return "dip at \(FitRegion.hz(frequencyHz ?? (lowHz * highHz).squareRoot()))"
        case .rolloffLow, .edgeGuardLow: return "bass below \(FitRegion.hz(highHz))"
        case .rolloffHigh, .edgeGuardHigh: return "treble above \(FitRegion.hz(lowHz))"
        case .outsideBandLow: return "below \(FitRegion.hz(highHz))"
        case .outsideBandHigh: return "above \(FitRegion.hz(lowHz))"
        case .aboveTransition: return "above \(FitRegion.hz(lowHz))"
        }
    }

    /// Short reason for summaries and table cells, e.g. "room null — try moving the speaker".
    public var shortReason: String {
        switch reason {
        case .null: return "room null — try moving the speaker"
        case .rolloffLow, .rolloffHigh: return "the speaker's natural roll-off"
        case .edgeGuardLow, .edgeGuardHigh: return "not measured beyond it, so not boosted"
        case .outsideBandLow, .outsideBandHigh: return "outside the trusted range"
        case .aboveTransition: return "no correction above the room transition"
        }
    }

    private var standardExplanation: String {
        switch reason {
        case .rolloffLow:
            let corner = frequencyHz.map { " (−3 dB at \(FitRegion.hz($0)))" } ?? ""
            return "Below \(FitRegion.hz(highHz)): the speaker's natural bass roll-off\(corner). Boosting it only costs headroom, so it is left alone."
        case .rolloffHigh:
            let corner = frequencyHz.map { " (−3 dB at \(FitRegion.hz($0)))" } ?? ""
            return "Above \(FitRegion.hz(lowHz)): the speaker's natural treble roll-off\(corner). It is not boosted."
        case .edgeGuardLow:
            return "Below \(FitRegion.hz(highHz)): nothing was measured further down to rule out a roll-off, so it is not boosted."
        case .edgeGuardHigh:
            return "Above \(FitRegion.hz(lowHz)): nothing was measured further up to rule out a roll-off, so it is not boosted."
        case .null:
            let f = FitRegion.hz(frequencyHz ?? (lowHz * highHz).squareRoot())
            let depth = depthDB.map { String(format: " (%.0f dB, narrow)", $0).replacingOccurrences(of: "-", with: "−") } ?? ""
            return "Dip at \(f)\(depth): a room null. EQ can't fill it; try moving the speaker or the listening position."
        case .outsideBandLow:
            return "Below \(FitRegion.hz(highHz)): outside the correction band (not trustworthy or not measured), so not corrected."
        case .outsideBandHigh:
            return "Above \(FitRegion.hz(lowHz)): outside the correction band (not trustworthy or not measured), so not corrected."
        case .aboveTransition:
            return "Above \(FitRegion.hz(lowHz)): left to the speaker; this preset makes no correction above the room transition."
        }
    }

    /// "50 Hz", "120 Hz", "1.2 kHz", "16 kHz".
    public static func hz(_ f: Double) -> String {
        if f >= 1000 {
            let k = f / 1000
            let s = k >= 10 ? String(format: "%.0f", k) : String(format: "%.1f", k)
            return (s.hasSuffix(".0") ? String(s.dropLast(2)) : s) + " kHz"
        }
        return String(format: "%.0f Hz", f)
    }

    // MARK: Correctable band

    /// The parts of `band` not covered by any of `regions` (sorted, disjoint); pieces narrower than
    /// `minimumOctaves` are dropped.
    public static func correctableSegments(of band: ClosedRange<Double>, excluding regions: [FitRegion],
                                           minimumOctaves: Double = 1.0 / 96) -> [ClosedRange<Double>] {
        guard band.lowerBound > 0, band.upperBound > band.lowerBound else { return [] }
        let cuts = regions.map(\.range)
            .filter { $0.upperBound > band.lowerBound && $0.lowerBound < band.upperBound }
            .sorted { $0.lowerBound < $1.lowerBound }
        var out = [ClosedRange<Double>]()
        var cursor = band.lowerBound
        for c in cuts {
            if c.lowerBound > cursor { out.append(cursor...min(c.lowerBound, band.upperBound)) }
            cursor = max(cursor, c.upperBound)
            if cursor >= band.upperBound { break }
        }
        if cursor < band.upperBound { out.append(cursor...band.upperBound) }
        return out.filter { log2($0.upperBound / $0.lowerBound) >= minimumOctaves }
    }

    /// Fraction (0…1, log-frequency) of `range` that is correctable (not covered by `regions`).
    public static func correctableFraction(of range: ClosedRange<Double>, excluding regions: [FitRegion]) -> Double {
        guard range.lowerBound > 0, range.upperBound > range.lowerBound else { return 0 }
        let total = log2(range.upperBound / range.lowerBound)
        let kept = correctableSegments(of: range, excluding: regions, minimumOctaves: 0)
            .reduce(0.0) { $0 + log2($1.upperBound / $1.lowerBound) }
        return min(max(kept / total, 0), 1)
    }

    /// The region overlapping `range` the most (log-frequency), nil when none overlaps.
    public static func dominant(in range: ClosedRange<Double>, among regions: [FitRegion]) -> FitRegion? {
        var best: FitRegion?, bestW = 0.0
        for r in regions {
            let lo = max(r.lowHz, range.lowerBound), hi = min(r.highHz, range.upperBound)
            guard hi > lo, lo > 0 else { continue }
            let w = log2(hi / lo)
            if w > bestW { best = r; bestW = w }
        }
        return best
    }
}

extension ErrorStats {
    /// Octaves whose correctable part is smaller than this fraction of their in-band width are not
    /// scored by `compute(response:target:band:excluding:)` ("left alone by design").
    public static let minimumCorrectableOctaveFraction = 1.0 / 3

    /// Statistics of `response` against `target` over the **correctable band**: `band` minus
    /// `regions` (log-frequency weighted over the remaining pieces). Octave entries cover the
    /// correctable part of each octave and are omitted for octaves less than
    /// `minimumCorrectableOctaveFraction` correctable. Equal to `compute(response:target:band:)` when
    /// no region overlaps `band`; zeros when nothing is correctable.
    public static func compute(response: FrequencyResponse, target: FrequencyResponse, band: ClosedRange<Double>,
                               excluding regions: [FitRegion]) -> ErrorStats {
        let segments = FitRegion.correctableSegments(of: band, excluding: regions)
        if segments == [band] { return compute(response: response, target: target, band: band) }
        func combined(_ segs: [ClosedRange<Double>]) -> (rms: Double, maxAbs: Double, maxF: Double, mean: Double)? {
            var w = 0.0, ms = 0.0, mean = 0.0, maxAbs = -1.0, maxF = segs.first?.lowerBound ?? 0
            for s in segs {
                guard let d = response.deviation(from: target, in: s) else { continue }
                let ws = max(log2(s.upperBound / s.lowerBound), 1e-9)
                w += ws; ms += ws * d.rms * d.rms; mean += ws * d.mean
                if d.maxAbs > maxAbs { maxAbs = d.maxAbs; maxF = d.maxAbsFrequency }
            }
            guard w > 0 else { return nil }
            return ((ms / w).squareRoot(), maxAbs, maxF, mean / w)
        }
        guard let all = combined(segments) else {
            return ErrorStats(rmsDB: 0, maxAbsDB: 0, maxAbsFrequency: band.lowerBound, meanDB: 0, octaveBands: [])
        }
        var octaves = [OctaveBandError]()
        for k in -6...4 {
            let c = 1000 * pow(2, Double(k))
            let lo = max(c / 2.0.squareRoot(), band.lowerBound), hi = min(c * 2.0.squareRoot(), band.upperBound)
            guard hi > lo * 1.0001 else { continue }
            guard FitRegion.correctableFraction(of: lo...hi, excluding: regions) >= minimumCorrectableOctaveFraction,
                  let od = combined(FitRegion.correctableSegments(of: lo...hi, excluding: regions)) else { continue }
            octaves.append(OctaveBandError(centerFrequency: c, rmsDB: od.rms, maxAbsDB: od.maxAbs, meanDB: od.mean))
        }
        return ErrorStats(rmsDB: all.rms, maxAbsDB: all.maxAbs, maxAbsFrequency: all.maxF, meanDB: all.mean,
                          octaveBands: octaves)
    }
}
