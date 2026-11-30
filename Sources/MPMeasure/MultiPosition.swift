import Foundation
import MPCore

// T34: guided multi-position measurement — the spot layout shown on the position map and the per-position
// consistency check. Pure functions, no I/O.

/// One numbered microphone spot on the top-down position map.
public struct MeasurementSpot: Equatable, Sendable, Identifiable {
    /// 1-based spot number (1 = the centre of the listening position).
    public var number: Int
    /// Offset from the centre in centimetres: `x` positive to the listener's right, `y` positive towards the speakers.
    public var x: Double
    public var y: Double
    /// "centre", "left", "front right", …
    public var name: String

    public var id: Int { number }

    public init(number: Int, x: Double, y: Double, name: String) {
        self.number = number; self.x = x; self.y = y; self.name = name
    }
}

/// Where the microphone goes for each position: the centre first, then around it.
///
/// Order: centre, left, right, front, behind, then the four diagonals. 3 positions are a line across the listening
/// position (centre, left, right), 5 a plus, 9 a 3 × 3 grid; neighbours are `spacing` apart (30–50 cm, the spacing
/// Dirac recommends: tighter over-corrects one spot, wider blurs the correction).
public enum MeasurementSpotLayout {
    /// Recommended neighbour spacing, centimetres.
    public static let defaultSpacingCM = 40.0
    public static let spacingRangeCM: ClosedRange<Double> = 30...50
    /// Position counts the wizard offers: 1 ("centre only"), 3, 5, 9.
    public static let offeredCounts = [1, 3, 5, 9]
    public static let maxCount = 9

    private static let pattern: [(x: Double, y: Double, name: String)] = [
        (0, 0, "centre"), (-1, 0, "left"), (1, 0, "right"), (0, 1, "front"), (0, -1, "behind"),
        (-1, 1, "front left"), (1, 1, "front right"), (-1, -1, "back left"), (1, -1, "back right"),
    ]

    /// The first `count` spots (clamped to 1…9), `spacing` cm apart (clamped to 30–50 cm).
    public static func spots(count: Int, spacingCM: Double = defaultSpacingCM) -> [MeasurementSpot] {
        let n = min(max(count, 1), maxCount)
        let s = min(max(spacingCM, spacingRangeCM.lowerBound), spacingRangeCM.upperBound)
        return pattern.prefix(n).enumerated().map { i, p in
            MeasurementSpot(number: i + 1, x: p.x * s, y: p.y * s, name: p.name)
        }
    }
}

/// How one position's response compares with the other positions' (T34).
///
/// Above `splitHz` positions 30–50 cm apart should look alike once smoothed: a large difference there usually
/// means the microphone was pointed differently (a 90° calibration used at 0°, or the mic tilted). Below it, room
/// modes legitimately change by many dB from spot to spot; that is reported as normal, never flagged.
public struct PositionConsistency: Equatable, Sendable {
    /// Index into the responses passed to ``check(_:band:)``.
    public var index: Int
    /// Largest difference from the other positions above `splitHz` (dB, signed: positive = this position louder).
    public var trebleDeviationDB: Double
    public var trebleFrequency: Double
    /// Largest difference below `splitHz` (dB, signed).
    public var bassDeviationDB: Double
    public var bassFrequency: Double
    /// |treble deviation| exceeds the threshold: check the mic is pointing the same way.
    public var trebleFlagged: Bool
    /// |bass deviation| is large (normal for bass; said so, not flagged).
    public var bassDiffers: Bool

    public init(index: Int, trebleDeviationDB: Double, trebleFrequency: Double, bassDeviationDB: Double,
                bassFrequency: Double, trebleFlagged: Bool, bassDiffers: Bool) {
        self.index = index; self.trebleDeviationDB = trebleDeviationDB; self.trebleFrequency = trebleFrequency
        self.bassDeviationDB = bassDeviationDB; self.bassFrequency = bassFrequency
        self.trebleFlagged = trebleFlagged; self.bassDiffers = bassDiffers
    }

    /// Boundary between "bass" (room modes, differences expected) and "treble" (should agree), Hz.
    public static let splitHz = 1000.0
    /// Treble spread above which a position is flagged, dB.
    public static let trebleThresholdDB = 6.0
    /// Bass spread above which the difference is mentioned (as normal), dB.
    public static let bassNoteThresholdDB = 6.0
    /// Highest frequency compared (mic calibrations and positions scatter more above it), Hz.
    public static let upperLimitHz = 16_000.0
    /// Band used to level-align the positions before comparing (a spot nearer the speakers is simply louder), Hz.
    public static let alignmentBand: ClosedRange<Double> = 200...1000
    /// Smoothing applied before comparing (1/3 octave: comb-filter ripple from a 40 cm move is not a fault).
    public static let smoothingFraction = 3

    /// Compares each response with the dB average of the others, after 1/3-octave smoothing and level alignment
    /// over ``alignmentBand``. `band` limits the comparison (e.g. the positions' common usable range); the treble part
    /// stops at ``upperLimitHz``. Returns one entry per response, or none for fewer than two responses.
    public static func check(_ responses: [FrequencyResponse], band: ClosedRange<Double>? = nil,
                             trebleThresholdDB: Double = trebleThresholdDB,
                             bassNoteThresholdDB: Double = bassNoteThresholdDB) -> [PositionConsistency] {
        guard responses.count >= 2, let grid = responses.first?.frequencies, grid.count > 2 else { return [] }
        let lo = max(band?.lowerBound ?? 20, 20), hi = min(band?.upperBound ?? upperLimitHz, upperLimitHz)
        guard hi > lo else { return [] }
        let smoothed: [FrequencyResponse] = responses.compactMap { r in
            let s = r.count > 2 ? r.smoothed(octaveFraction: smoothingFraction) : r
            return s.frequencies == grid ? s : s.resampled(to: grid)
        }
        guard smoothed.count == responses.count else { return [] }
        var align = alignmentBand
        if align.upperBound <= lo || align.lowerBound >= hi { align = lo...hi }
        else { align = max(align.lowerBound, lo)...min(align.upperBound, hi) }
        let aligned = smoothed.map { s in s.offset(by: -(s.meanLevel(in: align) ?? 0)) }

        return aligned.indices.map { i in
            var others = aligned
            others.remove(at: i)
            let ref = FrequencyResponse.dbAverage(others, grid: grid) ?? others[0]
            var treble = (dev: 0.0, f: splitHz), bass = (dev: 0.0, f: lo)
            for k in grid.indices {
                let f = grid[k]
                guard f >= lo, f <= hi else { continue }
                let d = aligned[i].magnitudeDB[k] - ref.magnitudeDB[k]
                if f >= splitHz {
                    if abs(d) > abs(treble.dev) { treble = (d, f) }
                } else if abs(d) > abs(bass.dev) {
                    bass = (d, f)
                }
            }
            return PositionConsistency(index: i, trebleDeviationDB: treble.dev, trebleFrequency: treble.f,
                                       bassDeviationDB: bass.dev, bassFrequency: bass.f,
                                       trebleFlagged: abs(treble.dev) > trebleThresholdDB,
                                       bassDiffers: abs(bass.dev) > bassNoteThresholdDB)
        }
    }
}
