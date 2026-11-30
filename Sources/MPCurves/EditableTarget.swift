import Foundation
import MPCore

// T48: a target curve defined by a short list of nodes that the user edits in the target editor.
//
// Interpolation (the curve between nodes): monotone piecewise-cubic Hermite interpolation (Fritsch–Carlson /
// PCHIP) of level in dB over x = log2(frequency).
// - Interior node slopes: 0 where the curve changes direction (a local peak or dip, or a flat neighbour), else the
//   weighted harmonic mean of the two neighbouring secant slopes (weights 2h₂ + h₁ and h₂ + 2h₁, h = interval width in
//   octaves). End slopes: the one-sided three-point PCHIP formula, zeroed when it points the wrong way. Every slope is
//   then limited to 3× the secant of each interval it touches (the Fritsch–Carlson condition).
// - Consequences: the curve passes exactly through every node, is smooth (continuous slope), and between two nodes it
//   never goes above the higher or below the lower of them — no overshoot, no ringing; a run of equal nodes is flat.
// - Outside the first/last node the level is held at the end value (as tabulated targets are).
// The fitter sees the curve as an ordinary tabulated ``TargetCurve`` sampled at 1/48 octave plus every node, refined
// further on steep stretches, which it interpolates linearly in log-frequency; the table stays within about 0.01 dB of
// the smooth curve.

/// One node of an ``EditableTarget``.
public struct TargetNode: Codable, Equatable, Hashable, Sendable {
    /// Frequency in Hz.
    public var frequency: Double
    /// Level in dB.
    public var levelDB: Double

    public init(frequency: Double, levelDB: Double) {
        self.frequency = frequency
        self.levelDB = levelDB
    }
}

/// "Limit correction to" range of a target: fits only correct between `lowHz` and `highHz` (the fit band is
/// intersected with it; the measurement is left alone outside).
public struct TargetCorrectionLimit: Codable, Equatable, Hashable, Sendable {
    public var lowHz: Double
    public var highHz: Double
    /// The band left after intersecting must span at least this ratio (high / low), as elsewhere in the fitter glue.
    public static let minimumRatio = 1.1

    public init(lowHz: Double, highHz: Double) {
        self.lowHz = lowHz
        self.highHz = highHz
    }

    /// `lowHz...highHz` (empty-safe).
    public var range: ClosedRange<Double> { lowHz...max(lowHz, highHz) }

    /// Inside 20 Hz–20 kHz, finite, and at least ``minimumRatio`` wide.
    public var isValid: Bool {
        lowHz.isFinite && highHz.isFinite && lowHz >= EditableTarget.frequencyRange.lowerBound
            && highHz <= EditableTarget.frequencyRange.upperBound && highHz >= lowHz * Self.minimumRatio
    }

    /// A fit band (`fmin...fmax`) intersected with this limit; nil when nothing usable is left.
    public func clamp(_ band: ClosedRange<Double>) -> ClosedRange<Double>? {
        let lo = max(band.lowerBound, lowHz), hi = min(band.upperBound, highHz)
        return hi >= lo * Self.minimumRatio ? lo...hi : nil
    }
}

/// The editor's own description of a custom target, stored with the curve (``TargetCurve/editorData``).
public struct TargetEditorData: Codable, Equatable, Sendable {
    /// The nodes the curve was sampled from.
    public var nodes: [TargetNode]
    /// The target the user started from (id and name at the time), for "Reset to source"; nil = flat.
    public var sourceID: String?
    public var sourceName: String?

    public init(nodes: [TargetNode], sourceID: String? = nil, sourceName: String? = nil) {
        self.nodes = nodes
        self.sourceID = sourceID
        self.sourceName = sourceName
    }
}

/// Why an ``EditableTarget`` is not valid. Node numbers in messages are 1-based.
public enum EditableTargetError: Error, Equatable, Sendable, LocalizedError {
    case tooFewNodes(count: Int)
    case nonFinite(node: Int)
    case frequencyOutOfRange(node: Int, hz: Double)
    case levelOutOfRange(node: Int, db: Double)
    case notSorted(node: Int)
    case duplicateFrequency(node: Int, hz: Double)
    case invalidLimit(lowHz: Double, highHz: Double)

    public var errorDescription: String? {
        func hz(_ v: Double) -> String { String(format: "%g Hz", v) }
        switch self {
        case .tooFewNodes(let n): return "A target needs at least \(EditableTarget.minimumNodeCount) nodes (has \(n))."
        case .nonFinite(let i): return "Node \(i + 1) has an invalid value."
        case .frequencyOutOfRange(let i, let f): return "Node \(i + 1) is at \(hz(f)); nodes must be between 20 Hz and 20 kHz."
        case .levelOutOfRange(let i, let d): return String(format: "Node %d is at %+.1f dB; levels must be within ±20 dB.", i + 1, d)
        case .notSorted(let i): return "Node \(i + 1) is below the node before it; nodes must be in ascending frequency."
        case .duplicateFrequency(let i, let f): return "Node \(i + 1) repeats \(hz(f)); each node needs its own frequency."
        case .invalidLimit(let lo, let hi):
            return "The correction limit \(hz(lo))–\(hz(hi)) must lie within 20 Hz–20 kHz and be at least 10 % wide."
        }
    }
}

/// An editable target: nodes (Hz, dB) joined by a monotone cubic in log-frequency (see the file header), with an
/// optional correction limit. Convert with ``targetCurve(id:displayName:description:category:sourceID:sourceName:)``.
public struct EditableTarget: Codable, Equatable, Sendable {
    public static let frequencyRange: ClosedRange<Double> = 20...20_000
    public static let levelRange: ClosedRange<Double> = -20...20
    public static let minimumNodeCount = 2
    /// Density of the tabulated curve handed to the fitter.
    public static let curvePointsPerOctave = 48.0
    /// Default tolerance of ``simplified(_:tolerance:)`` and ``init(curve:tolerance:)``, dB.
    public static let defaultTolerance = 0.25
    /// Nodes closer than this (octaves) count as the same frequency.
    public static let minimumSpacingOctaves = 1.0 / 96

    /// Nodes in ascending frequency.
    public var nodes: [TargetNode]
    public var correctionLimit: TargetCorrectionLimit?

    public init(nodes: [TargetNode], correctionLimit: TargetCorrectionLimit? = nil) {
        self.nodes = nodes
        self.correctionLimit = correctionLimit
    }

    /// 0 dB with nodes at 20 Hz, 1 kHz and 20 kHz.
    public static let flat = EditableTarget(nodes: [
        TargetNode(frequency: 20, levelDB: 0), TargetNode(frequency: 1000, levelDB: 0), TargetNode(frequency: 20_000, levelDB: 0),
    ])

    // MARK: Validation

    /// Every problem, in node order (empty = valid): 20 Hz–20 kHz, ±20 dB, at least 2 nodes, strictly ascending
    /// frequencies (no two within ``minimumSpacingOctaves``), finite values, and a valid limit if set.
    public var problems: [EditableTargetError] {
        var out: [EditableTargetError] = []
        if nodes.count < Self.minimumNodeCount { out.append(.tooFewNodes(count: nodes.count)) }
        for (i, n) in nodes.enumerated() {
            guard n.frequency.isFinite, n.levelDB.isFinite else { out.append(.nonFinite(node: i)); continue }
            if !Self.frequencyRange.contains(n.frequency) { out.append(.frequencyOutOfRange(node: i, hz: n.frequency)) }
            if !Self.levelRange.contains(n.levelDB) { out.append(.levelOutOfRange(node: i, db: n.levelDB)) }
            if i > 0, nodes[i - 1].frequency.isFinite, nodes[i - 1].frequency > 0, n.frequency > 0 {
                let gap = log2(n.frequency / nodes[i - 1].frequency)
                if gap < 0 { out.append(.notSorted(node: i)) }
                else if gap < Self.minimumSpacingOctaves { out.append(.duplicateFrequency(node: i, hz: n.frequency)) }
            }
        }
        if let l = correctionLimit, !l.isValid { out.append(.invalidLimit(lowHz: l.lowHz, highHz: l.highHz)) }
        return out
    }

    public var isValid: Bool { problems.isEmpty }

    /// Throws the first of ``problems``.
    public func validate() throws {
        if let p = problems.first { throw p }
    }

    // MARK: Interpolation

    /// Level in dB at `frequency` (Hz, > 0): monotone cubic between nodes, held at the end values outside them.
    public func level(at frequency: Double) -> Double {
        MonotoneCubic(nodes).value(atLog2: log2(max(frequency, 1e-9)))
    }

    /// Levels on `frequencies` (Hz, > 0).
    public func levels(on frequencies: [Double]) -> [Double] {
        let c = MonotoneCubic(nodes)
        return frequencies.map { c.value(atLog2: log2(max($0, 1e-9))) }
    }

    /// The curve on `frequencies` (no phase).
    public func response(on frequencies: [Double]) -> FrequencyResponse {
        FrequencyResponse(frequencies: frequencies, magnitudeDB: levels(on: frequencies))
    }

    /// The grid the tabulated curve is sampled on: 1/48 octave over 20 Hz–20 kHz plus every node frequency, refined on steep
    /// stretches (see the file header).
    public var curveGrid: [Double] {
        var grid = FrequencyGrid.logSpaced(fmin: Self.frequencyRange.lowerBound, fmax: Self.frequencyRange.upperBound,
                                           pointsPerOctave: Self.curvePointsPerOctave)
        for n in nodes where n.frequency > Self.frequencyRange.lowerBound && n.frequency < Self.frequencyRange.upperBound {
            if !grid.contains(where: { abs(log2($0 / n.frequency)) < 1e-9 }) { grid.append(n.frequency) }
        }
        grid.sort()
        // Steep stretches: halve any step whose midpoint is more than 0.005 dB off the straight line (up to 1/3072 octave),
        // so linear interpolation of the table stays within ~0.01 dB of the smooth curve.
        let c = MonotoneCubic(nodes)
        var out: [Double] = [grid[0]]
        func refine(_ a: Double, _ b: Double, _ depth: Int) {
            let la = log2(a), lb = log2(b), mid = (la + lb) / 2
            if depth < 6, abs(c.value(atLog2: mid) - (c.value(atLog2: la) + c.value(atLog2: lb)) / 2) > 0.005 {
                let fm = pow(2, mid)
                refine(a, fm, depth + 1)
                refine(fm, b, depth + 1)
            } else {
                out.append(b)
            }
        }
        for (a, b) in zip(grid, grid.dropFirst()) { refine(a, b, 0) }
        return out
    }

    /// The target the fitter uses: tabulated on ``curveGrid``, category `.custom` by default, carrying the nodes
    /// (``TargetCurve/editorData``) and the correction limit. Throws when the target is not valid.
    public func targetCurve(id: String, displayName: String, description: String? = nil,
                            category: TargetCategory = .custom, sourceID: String? = nil,
                            sourceName: String? = nil) throws -> TargetCurve {
        try validate()
        let summary = description ?? defaultDescription(sourceName: sourceName)
        return TargetCurve(id: id, displayName: displayName, category: category, description: summary,
                           attribution: "User-defined (target editor)", shape: .tabulated(response(on: curveGrid)),
                           correctionLimit: correctionLimit,
                           editorData: TargetEditorData(nodes: nodes, sourceID: sourceID, sourceName: sourceName))
    }

    private func defaultDescription(sourceName: String?) -> String {
        var s = "Custom target, \(nodes.count) nodes"
        if let sourceName { s += ", based on \(sourceName)" }
        if let l = correctionLimit { s += String(format: "; corrects only %g Hz–%g Hz", l.lowHz, l.highHz) }
        return s + "."
    }

    // MARK: From an existing target

    /// An editable copy of `curve`: its own nodes when it was made in the editor, otherwise the curve resampled at
    /// about 1/3 octave (31 nodes from 20 Hz to 20 kHz) and simplified to the fewest nodes that stay within
    /// `tolerance` dB (see ``simplified(_:tolerance:)``). Levels outside ±20 dB are shifted (so the 200 Hz–2 kHz mean
    /// is 0 dB) and, if still needed, clipped. The curve's correction limit is kept.
    public init(curve: TargetCurve, tolerance: Double = EditableTarget.defaultTolerance) {
        if let e = curve.editorData, e.nodes.count >= Self.minimumNodeCount {
            self.init(nodes: e.nodes, correctionLimit: curve.correctionLimit)
            return
        }
        self.init(nodes: Self.simplified(Self.resampled(curve), tolerance: tolerance), correctionLimit: curve.correctionLimit)
    }

    /// `curve` at 31 log-spaced frequencies from 20 Hz to 20 kHz (≈ 1/3 octave), fitted into ±20 dB.
    public static func resampled(_ curve: TargetCurve) -> [TargetNode] {
        let grid = FrequencyGrid.logSpaced(fmin: frequencyRange.lowerBound, fmax: frequencyRange.upperBound, count: 31)
        var levels = curve.response(on: grid).magnitudeDB.map { $0.isFinite ? $0 : 0 }
        if let lo = levels.min(), let hi = levels.max(), lo < levelRange.lowerBound || hi > levelRange.upperBound {
            let mid = zip(grid, levels).filter { (200.0...2000).contains($0.0) }.map(\.1)
            let shift = mid.isEmpty ? (lo + hi) / 2 : mid.reduce(0, +) / Double(mid.count)
            levels = levels.map { min(max($0 - shift, levelRange.lowerBound), levelRange.upperBound) }
        }
        return zip(grid, levels).map { TargetNode(frequency: $0, levelDB: $1) }
    }

    /// The fewest of `nodes` (always keeping the first and last) whose curve stays within `tolerance` dB of the curve
    /// through all of them, checked at 1/12 octave over 20 Hz–20 kHz and at every node. Greedy refinement (add the
    /// unused node nearest the worst error until within tolerance), then a pruning pass (drop any interior node whose
    /// removal keeps it within tolerance). Always succeeds: with every node kept the error is 0.
    public static func simplified(_ nodes: [TargetNode], tolerance: Double = EditableTarget.defaultTolerance) -> [TargetNode] {
        let all = nodes.sorted { $0.frequency < $1.frequency }
        guard all.count > 2 else { return all }
        let check = (FrequencyGrid.logSpaced(fmin: frequencyRange.lowerBound, fmax: frequencyRange.upperBound, pointsPerOctave: 12)
            + all.map(\.frequency)).map { log2($0) }
        let reference = MonotoneCubic(all)
        let refValues = check.map(reference.value(atLog2:))
        func worst(_ idx: [Int]) -> (error: Double, at: Double) {
            let c = MonotoneCubic(idx.map { all[$0] })
            var best = (error: 0.0, at: check[0])
            for (x, r) in zip(check, refValues) {
                let e = abs(c.value(atLog2: x) - r)
                if e > best.error { best = (e, x) }
            }
            return best
        }
        var included: [Int] = [0, all.count - 1]
        while true {
            let w = worst(included)
            if w.error <= tolerance { break }
            let unused = all.indices.filter { !included.contains($0) }
            guard let pick = unused.min(by: { abs(log2(all[$0].frequency) - w.at) < abs(log2(all[$1].frequency) - w.at) }) else { break }
            included.append(pick)
            included.sort()
        }
        var i = 1
        while i < included.count - 1 {
            var trial = included
            trial.remove(at: i)
            if worst(trial).error <= tolerance { included = trial } else { i += 1 }
        }
        return included.map { all[$0] }
    }

    /// Largest difference (dB) between this curve and `curve`, checked at 1/12 octave over 20 Hz–20 kHz.
    public func maxDeviation(from curve: TargetCurve) -> Double {
        let grid = FrequencyGrid.logSpaced(fmin: Self.frequencyRange.lowerBound, fmax: Self.frequencyRange.upperBound, pointsPerOctave: 12)
        return zip(levels(on: grid), curve.response(on: grid).magnitudeDB).map { abs($0 - $1) }.max() ?? 0
    }

    // MARK: CSV / text

    /// Prefix of the comment lines that carry the exact nodes and limit (ignored by other importers).
    static let nodePrefix = "# mp-node:"
    static let limitPrefix = "# mp-limit:"

    /// A CSV the existing target import reads (`frequency,dB` rows of the smooth curve at 1/12 octave, so any importer
    /// reproduces the shape), with `#` comment lines holding the exact nodes and limit for the target editor.
    public func csv(name: String) -> String {
        var lines = ["# MonitorPower custom target: \(name.replacingOccurrences(of: "\n", with: " "))",
                     "# Smooth curve at 1/12 octave (frequency in Hz, level in dB). The mp-node / mp-limit lines are",
                     "# the editor's nodes; other programs ignore them."]
        for n in nodes { lines.append("\(Self.nodePrefix) \(n.frequency), \(n.levelDB)") }
        if let l = correctionLimit { lines.append("\(Self.limitPrefix) \(l.lowHz), \(l.highHz)") }
        lines.append("frequency,dB")
        let grid = FrequencyGrid.logSpaced(fmin: Self.frequencyRange.lowerBound, fmax: Self.frequencyRange.upperBound, pointsPerOctave: 12)
        for (f, v) in zip(grid, levels(on: grid)) { lines.append(String(format: "%.2f,%.3f", f, v)) }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Reads a target file for the editor: a file written by ``csv(name:)`` gives its exact nodes and limit back; any
    /// other file the target import accepts (CSV/TSV, REW text, AutoEq CSV) is parsed and converted like
    /// ``init(curve:tolerance:)``. Throws ``ResponseFileParseError`` for unreadable tables.
    public static func parse(_ text: String, tolerance: Double = defaultTolerance) throws -> EditableTarget {
        var nodes: [TargetNode] = []
        var limit: TargetCorrectionLimit?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            func pair(_ prefix: String) -> (Double, Double)? {
                guard line.hasPrefix(prefix) else { return nil }
                let parts = line.dropFirst(prefix.count).split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) }
                guard parts.count == 2, let a = parts[0], let b = parts[1] else { return nil }
                return (a, b)
            }
            if let (f, d) = pair(nodePrefix) { nodes.append(TargetNode(frequency: f, levelDB: d)) }
            if let (lo, hi) = pair(limitPrefix) { limit = TargetCorrectionLimit(lowHz: lo, highHz: hi) }
        }
        if nodes.count >= minimumNodeCount {
            return EditableTarget(nodes: nodes.sorted { $0.frequency < $1.frequency }, correctionLimit: limit)
        }
        let curve = try TargetCurve.parse(text, id: "import", displayName: "import")
        var t = EditableTarget(curve: curve, tolerance: tolerance)
        t.correctionLimit = limit
        return t
    }
}

/// Fritsch–Carlson monotone cubic Hermite interpolation over x = log2(f) (see the file header).
struct MonotoneCubic {
    let x: [Double]
    let y: [Double]
    let m: [Double]

    init(_ nodes: [TargetNode]) {
        var pts: [(Double, Double)] = []
        for n in nodes.sorted(by: { $0.frequency < $1.frequency }) where n.frequency > 0 && n.frequency.isFinite && n.levelDB.isFinite {
            let lx = log2(n.frequency)
            if let last = pts.last, lx - last.0 < 1e-12 { continue }   // duplicate: keep the first
            pts.append((lx, n.levelDB))
        }
        let x = pts.map(\.0), y = pts.map(\.1)
        self.x = x
        self.y = y
        let n = x.count
        guard n >= 2 else { m = Array(repeating: 0, count: n); return }
        let h = (0..<(n - 1)).map { x[$0 + 1] - x[$0] }
        let d = (0..<(n - 1)).map { (y[$0 + 1] - y[$0]) / h[$0] }
        var s = Array(repeating: 0.0, count: n)
        if n == 2 {
            s = [d[0], d[0]]
        } else {
            for k in 1..<(n - 1) where d[k - 1] * d[k] > 0 {
                let w1 = 2 * h[k] + h[k - 1], w2 = h[k] + 2 * h[k - 1]
                s[k] = (w1 + w2) / (w1 / d[k - 1] + w2 / d[k])
            }
            func end(_ h0: Double, _ h1: Double, _ d0: Double, _ d1: Double) -> Double {
                var v = ((2 * h0 + h1) * d0 - h0 * d1) / (h0 + h1)
                if v * d0 <= 0 { v = 0 } else if d0 * d1 < 0, abs(v) > 3 * abs(d0) { v = 3 * d0 }
                return v
            }
            s[0] = end(h[0], h[1], d[0], d[1])
            s[n - 1] = end(h[n - 2], h[n - 3], d[n - 2], d[n - 3])
        }
        // Fritsch–Carlson limiter: 0 ≤ slope / secant ≤ 3 on every interval → monotone between nodes.
        for k in 0..<(n - 1) {
            if d[k] == 0 { s[k] = 0; s[k + 1] = 0; continue }
            if s[k] / d[k] < 0 { s[k] = 0 }
            if s[k + 1] / d[k] < 0 { s[k + 1] = 0 }
            if s[k] / d[k] > 3 { s[k] = 3 * d[k] }
            if s[k + 1] / d[k] > 3 { s[k + 1] = 3 * d[k] }
        }
        m = s
    }

    func value(atLog2 v: Double) -> Double {
        guard let first = x.first else { return 0 }
        if x.count == 1 || v <= first { return y[0] }
        if v >= x[x.count - 1] { return y[y.count - 1] }
        var lo = 0, hi = x.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if x[mid] <= v { lo = mid } else { hi = mid }
        }
        let h = x[hi] - x[lo], t = (v - x[lo]) / h
        let t2 = t * t, t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * y[lo] + (t3 - 2 * t2 + t) * h * m[lo] + (-2 * t3 + 3 * t2) * y[hi] + (t3 - t2) * h * m[hi]
    }
}
