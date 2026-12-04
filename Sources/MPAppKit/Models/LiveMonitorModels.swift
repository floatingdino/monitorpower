import Foundation
import MPEngine

// Display-side state of the live spectrum and the output meter (T56): ballistics, peak hold, limiter activity and the
// meter's dB scale. Pure and clock-driven (the views pass the timeline's date), so they are unit-tested.

/// Fast-attack / slow-release ballistics with peak hold for a live spectrum, per band, in dB.
///
/// - Attack: rises to a new level with a 25 ms time constant (immediate at UI frame rates).
/// - Release: falls at most `releaseDBPerSecond` (default 24 dB/s), so the curve settles instead of flickering.
/// - Peak hold: each band's maximum is held for `holdSeconds`, then falls at `peakFallDBPerSecond`.
/// Snapshots with a different band layout reset the state. `nil` input (engine stopped) lets everything fall to the
/// floor.
public final class SpectrumBallistics {
    public var releaseDBPerSecond = 24.0
    public var attackSeconds = 0.025
    public var holdSeconds = 1.6
    public var peakFallDBPerSecond = 10.0
    public var floorDB = -100.0

    public private(set) var frequencies: [Double] = []
    public private(set) var levels: [Double] = []
    public private(set) var peaks: [Double] = []
    private var peakSince: [Date] = []
    private var last: Date?

    public init() {}

    /// Advances to `date` with `snapshot` (nil: no new data, decay). With `animated == false` (Reduce Motion) the
    /// levels jump straight to the snapshot and the peak hold follows the current level.
    @discardableResult
    public func update(_ snapshot: SpectrumSnapshot?, at date: Date, animated: Bool = true) -> SpectrumBallistics {
        let dt = min(0.25, max(0, last.map { date.timeIntervalSince($0) } ?? 0))
        last = date
        if let s = snapshot, s.frequencies != frequencies {
            frequencies = s.frequencies
            levels = s.levelsDB.map { max($0, floorDB) }
            peaks = levels
            peakSince = Array(repeating: date, count: levels.count)
            return self
        }
        let target = snapshot?.levelsDB ?? Array(repeating: floorDB, count: levels.count)
        guard target.count == levels.count else { return self }
        let a = attackSeconds > 0 ? 1 - exp(-dt / attackSeconds) : 1
        for i in levels.indices {
            let t = max(target[i], floorDB)
            if !animated {
                levels[i] = t
                peaks[i] = t
                peakSince[i] = date
                continue
            }
            if t >= levels[i] {
                levels[i] += (t - levels[i]) * (dt == 0 ? 1 : a)
            } else {
                levels[i] = max(t, levels[i] - releaseDBPerSecond * dt)
            }
            if levels[i] >= peaks[i] {
                peaks[i] = levels[i]; peakSince[i] = date
            } else if date.timeIntervalSince(peakSince[i]) > holdSeconds {
                peaks[i] = max(levels[i], peaks[i] - peakFallDBPerSecond * dt)
            }
        }
        return self
    }

    /// Clears everything (next snapshot starts fresh).
    public func reset() { frequencies = []; levels = []; peaks = []; peakSince = []; last = nil }
}

/// Peak-hold tick and limiter activity for the output meter.
public final class OutputMeterTracker {
    public var holdSeconds = 1.5
    public var fallDBPerSecond = 20.0
    /// The limiter counts as "limiting" this long after its frame counter last moved.
    public var limiterLingerSeconds = 1.5

    public private(set) var peakHoldDB: Double?
    public private(set) var limiting = false
    /// When the limiter last caught a peak (nil: not since this view appeared).
    public private(set) var lastLimited: Date?
    /// The limiter has caught peaks at some point since the engine started.
    public private(set) var limitedSinceStart = false
    private var heldSince: Date?
    private var lastFrames: Int?
    private var last: Date?

    public init() {}

    /// Advances to `date` with the engine's current peak (dBFS, nil when silent/stopped) and limiter counter.
    @discardableResult
    public func update(peakDBFS: Double?, limitedFrames: Int, running: Bool, at date: Date) -> OutputMeterTracker {
        let dt = min(0.5, max(0, last.map { date.timeIntervalSince($0) } ?? 0))
        last = date
        guard running else {
            peakHoldDB = nil; heldSince = nil; limiting = false; lastFrames = nil; limitedSinceStart = false
            return self
        }
        if let lf = lastFrames, limitedFrames > lf { lastLimited = date }
        limitedSinceStart = limitedFrames > 0
        lastFrames = limitedFrames
        limiting = lastLimited.map { date.timeIntervalSince($0) <= limiterLingerSeconds } ?? false
        let p = peakDBFS ?? -.infinity
        if let h = peakHoldDB, let since = heldSince {
            if p >= h {
                peakHoldDB = p; heldSince = date
            } else if date.timeIntervalSince(since) > holdSeconds {
                let fallen = h - fallDBPerSecond * dt
                peakHoldDB = fallen > p ? fallen : (p.isFinite ? p : nil)
                if peakHoldDB == nil { heldSince = nil }
            }
        } else if p.isFinite {
            peakHoldDB = p; heldSince = date
        }
        return self
    }
}

/// The output meter's scale: IEC 60268-18 style deflection (more room for the top 20 dB), −70…0 dBFS.
public enum MeterScale {
    public static let floorDB = -70.0

    /// Position 0…1 of `db` on the meter.
    public static func fraction(_ db: Double?) -> Double {
        guard let db, db.isFinite else { return 0 }
        let pct: Double
        switch db {
        case ..<(-70): pct = 0
        case ..<(-60): pct = (db + 70) * 0.25
        case ..<(-50): pct = (db + 60) * 0.5 + 2.5
        case ..<(-40): pct = (db + 50) * 0.75 + 7.5
        case ..<(-30): pct = (db + 40) * 1.5 + 15
        case ..<(-20): pct = (db + 30) * 2 + 30
        case ..<0: pct = (db + 20) * 2.5 + 50
        default: pct = 100
        }
        return min(1, max(0, pct / 100))
    }

    /// Labelled marks (full size) and the subset shown when compact.
    public static let marks: [Double] = [-60, -40, -30, -20, -12, -6, -3, 0]
    public static let compactMarks: [Double] = [-40, -20, -12, -6, 0]

    /// Zone boundaries of the meter's colours: comfortable below −18, loud to −6, hot to −1, then clipping risk.
    public static let loudFromDB = -18.0
    public static let hotFromDB = -6.0
    public static let clipFromDB = -1.0
}

extension SpectrumSnapshot {
    /// A plausible music-like spectrum for previews and safe mode (marked synthetic): bass-heavy, gently falling
    /// treble, a little band-to-band texture that drifts with `time`.
    public static func synthetic(bandsPerOctave: Int = 6, time: Double = 0, levelDB: Double = -24) -> SpectrumSnapshot {
        let f = bandCentres(bandsPerOctave: bandsPerOctave)
        let levels = f.enumerated().map { i, x -> Double in
            let o = log2(x / 1000)
            func bump(_ f0: Double, _ db: Double, _ w: Double) -> Double { let d = log2(x / f0); return db * exp(-d * d / (2 * w * w)) }
            var l = levelDB + bump(55, 7, 0.9) + bump(2_800, 2.5, 0.8) - 2.6 * max(0, o) - 9 * max(0, log2(x / 12_000))
            l -= 14 * max(0, log2(32 / x))   // sub-bass roll-off
            let k = Double(i) * 6 / Double(max(1, bandsPerOctave))   // texture per octave, whatever the resolution
            l += 1.3 * sin(k * 0.91 + time * 2.1 + 0.4) + 0.9 * sin(k * 2.33 - time * 1.3 + 1.9)
                + 0.6 * sin(k * 3.71 + time * 3.7 + 2.6) + 0.4 * sin(k * 5.29 - time * 0.7 + 0.3)
            return max(SpectrumSnapshot.floorDB, l)
        }
        return SpectrumSnapshot(frequencies: f, levelsDB: levels, bandsPerOctave: bandsPerOctave, sampleRate: 0, isSynthetic: true)
    }
}

/// Level alignment of a live spectrum against a target curve (T56 overlay): the offset that puts the music's mean level
/// over `band` (200 Hz–2 kHz) onto the target's mean there, eased with a `timeConstant` (2.5 s) so the overlay doesn't
/// pump with the music. Used both ways round: the popover plot moves the spectrum onto the plot's dB scale, the
/// standalone RTA moves the target onto the spectrum's (`-offset`), so both show the music in the same place
/// relative to the target.
public final class SpectrumAlignment {
    public static let band: ClosedRange<Double> = 200...2000
    public var timeConstant = 2.5
    /// Current eased offset (dB to add to the spectrum); nil until the first audible frame.
    public private(set) var offset: Double?
    private var last: Date?

    public init() {}

    /// Mean of `reference` minus mean of the spectrum over `band`; nil when either has no points there or the
    /// spectrum is silent there (any band ≤ −95 dB).
    public static func levelOffset(frequencies: [Double], levels: [Double], reference: [PlotPoint],
                                   band: ClosedRange<Double> = SpectrumAlignment.band) -> Double? {
        let mid = zip(frequencies, levels).filter { band.contains($0.0) }.map(\.1)
        guard !mid.isEmpty, mid.allSatisfy({ $0 > -95 }) else { return nil }
        let ref = reference.filter { band.contains($0.frequency) && $0.db.isFinite }.map(\.db)
        guard !ref.isEmpty else { return nil }
        return ref.reduce(0, +) / Double(ref.count) - mid.reduce(0, +) / Double(mid.count)
    }

    /// Eases toward `target` (jumps on the first value, or after `reset`). nil input keeps the current offset.
    @discardableResult
    public func update(toward target: Double?, at date: Date) -> Double? {
        defer { last = date }
        guard let target else { return offset }
        guard let o = offset, let l = last else { offset = target; return offset }
        let dt = min(1, max(0, date.timeIntervalSince(l)))
        offset = o + (target - o) * (1 - exp(-dt / timeConstant))
        return offset
    }

    public func reset() { offset = nil; last = nil }

    /// The music relative to the target (difference view): spectrum minus the target at each band centre, smoothed
    /// over ±`halfWidth` bands (≈ 2/3 octave at 1/6-octave bands), so it reads as "how the music sits around the
    /// target". Bands outside the target's span are dropped. Not re-centred (add the eased offset for that).
    public static func relativeToTarget(frequencies: [Double], levels: [Double], reference: [PlotPoint],
                                        halfWidth: Int = 2) -> (frequencies: [Double], levels: [Double]) {
        let ref = PlotSummary.interpolator(reference)
        var f: [Double] = [], d: [Double] = []
        for (x, l) in zip(frequencies, levels) { if let t = ref(x) { f.append(x); d.append(l - t) } }
        let smoothed = d.indices.map { i -> Double in
            let lo = max(0, i - halfWidth), hi = min(d.count - 1, i + halfWidth)
            return d[lo...hi].reduce(0, +) / Double(hi - lo + 1)
        }
        return (f, smoothed)
    }
}
