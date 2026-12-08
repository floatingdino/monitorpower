import Foundation
import MPCore

/// Errors from profile import codecs. `line` is 1-based.
public enum ProfileCodecError: Error, Equatable, LocalizedError {
    /// A line that should hold EQ data could not be parsed.
    case malformedLine(line: Int, text: String, reason: String)
    /// A value parsed but is out of range (e.g. Fc ≤ 0, Q ≤ 0).
    case invalidValue(line: Int, field: String, value: String, reason: String)
    /// The input contained no preamp or filter data at all.
    case noEQData
    /// Structural problem in a structured format (YAML/JSON), with line when known.
    case invalidDocument(line: Int?, reason: String)

    public var errorDescription: String? {
        switch self {
        case .malformedLine(let l, let t, let r): return "Line \(l): \(r): \"\(t)\""
        case .invalidValue(let l, let f, let v, let r): return "Line \(l): invalid \(f) \"\(v)\": \(r)"
        case .noEQData: return "No preamp or filter lines found"
        case .invalidDocument(let l, let r): return l.map { "Line \($0): \(r)" } ?? r
        }
    }

    /// The 1-based line number the error refers to, if any.
    public var line: Int? {
        switch self {
        case .malformedLine(let l, _, _), .invalidValue(let l, _, _, _): return l
        case .invalidDocument(let l, _): return l
        case .noEQData: return nil
        }
    }
}

/// A non-fatal note produced while importing (ignored commands, unsupported filter types…).
public struct ImportWarning: Equatable, Sendable, CustomStringConvertible {
    /// 1-based line, or nil for whole-document notes.
    public var line: Int?
    public var message: String
    public init(line: Int?, message: String) { self.line = line; self.message = message }
    public var description: String { line.map { "Line \($0): \(message)" } ?? message }
}

/// Result of importing EQ text: the stereo EQ plus warnings and format metadata.
public struct ImportedEQ: Equatable, Sendable {
    public var eq: StereoEQ
    public var warnings: [ImportWarning]
    /// Format-specific metadata, e.g. REW `equaliser`/`notes`, CamillaDSP `title`/`description`.
    public var metadata: [String: String]
    /// Per-channel delay and polarity read from the file (T43: Equalizer APO `Delay:` / `Copy: L=-1*L`, CamillaDSP
    /// `Delay` / inverted `Gain`). Levels stay in the EQ's preamps, exactly as the file plays them.
    public var alignment: ChannelAlignment

    public init(eq: StereoEQ, warnings: [ImportWarning] = [], metadata: [String: String] = [:],
                alignment: ChannelAlignment = .none) {
        self.eq = eq; self.warnings = warnings; self.metadata = metadata; self.alignment = alignment
    }

    /// Wraps the imported EQ (and alignment) in a new `Profile`.
    public func makeProfile(name: String, kind: Profile.Kind = .headphones, source: Profile.Source = .importedFile,
                            notes: String = "") -> Profile {
        var p = Profile(name: name, kind: kind, notes: notes, source: source)
        p.stereoEQ = eq
        p.alignment = alignment
        return p
    }
}

/// Options shared by the text importers.
public struct ImportOptions: Sendable, Equatable {
    /// Sample rate used for the (sample-rate dependent) bandwidth-in-octaves → Q conversion, so
    /// the imported filter reproduces the source's digital filter exactly at this rate.
    public var sampleRate: Double
    public init(sampleRate: Double = 48_000) { self.sampleRate = sampleRate }
}

/// Shelf steepness conversions between the RBJ cookbook "slope" (S) form, the Q form, and the
/// corner-frequency convention of plain `LS`/`HS` filters. MonitorPower's `PEQFilter` stores
/// shelves in Q form at the centre (mid-gain) frequency, as `Biquad` computes them.
public enum ShelfConversion {
    /// Q equivalent to cookbook slope `s` (S = 1 is the steepest monotonic shelf, 12 dB/oct) at
    /// `gainDB`: `1/Q = sqrt((A + 1/A)(1/S − 1) + 2)`, `A = 10^(gain/40)`. Returns nil when the
    /// slope is too steep for the gain (no real Q).
    public static func q(fromSlope s: Double, gainDB: Double) -> Double? {
        guard s > 0 else { return nil }
        let a = pow(10, gainDB / 40)
        let v = (a + 1 / a) * (1 / s - 1) + 2
        guard v > 0 else { return nil }
        return 1 / v.squareRoot()
    }

    /// Cookbook slope equivalent to `q` at `gainDB` (inverse of `q(fromSlope:gainDB:)`).
    public static func slope(fromQ q: Double, gainDB: Double) -> Double {
        let a = pow(10, gainDB / 40)
        return 1 / ((1 / (q * q) - 2) / (a + 1 / a) + 1)
    }

    /// Equalizer APO's corner→centre adjustment for plain `LS`/`HS` filters given with a Q or a
    /// dB slope (DCX2496 convention): centre = Fc·10^(|g|/(80·S)) for a low shelf, Fc/… for a high
    /// shelf.
    public static func centreFrequency(corner fc: Double, gainDB: Double, slope s: Double, lowShelf: Bool) -> Double {
        let factor = pow(10, abs(gainDB) / 80 / s)
        return lowShelf ? fc * factor : fc / factor
    }
}

enum NumberFormat {
    /// Fixed-point with at most `maxDecimals`, trailing zeros trimmed, locale-independent.
    static func trimmed(_ v: Double, maxDecimals: Int) -> String {
        var s = String(format: "%.\(maxDecimals)f", v)
        if s.contains(".") {
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
        }
        if s == "-0" { s = "0" }
        return s
    }

    /// Fixed decimals, locale-independent, no "-0.00".
    static func fixed(_ v: Double, _ decimals: Int) -> String {
        let s = String(format: "%.\(decimals)f", v)
        return Double(s) == 0 ? String(format: "%.\(decimals)f", 0.0) : s
    }

    /// About four significant digits, never more than 2 decimals for frequencies (REW style:
    /// 48.50, 105.0, 1000, 12500).
    static func frequency4(_ f: Double) -> String {
        if f >= 1000 { return String(format: "%.0f", f) }
        if f >= 100 { return String(format: "%.1f", f) }
        return String(format: "%.2f", f)
    }

    /// About four significant digits for Q (0.7071 → 0.707, 1.41 → 1.410, 12.5 → 12.50).
    static func q4(_ q: Double) -> String {
        if q >= 100 { return String(format: "%.1f", q) }
        if q >= 10 { return String(format: "%.2f", q) }
        return String(format: "%.3f", q)
    }
}

/// Splits text into lines (LF, CRLF or CR), dropping a leading BOM.
func splitLines(_ text: String) -> [String] {
    var t = text
    if t.hasPrefix("\u{FEFF}") { t.removeFirst() }
    return t.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        .components(separatedBy: "\n")
}

extension PEQFilter.Kind {
    var hasGain: Bool { self == .peaking || self == .lowShelf || self == .highShelf || self == .tilt }
}

public extension EQSettings {
    /// T77: this EQ with every tilt replaced by its equivalent shelf and the tilts' broadband offsets added to the
    /// preamp (`PEQFilter.tiltAsShelf`): what the filter-text exports write, since Equalizer APO, REW and CamillaDSP
    /// have no tilt type. Same response; `self` when there is no tilt.
    var tiltsAsShelves: EQSettings {
        guard filters.contains(where: { $0.kind == .tilt }) else { return self }
        var out = EQSettings(preampDB: preampDB, filters: [])
        for f in filters {
            if let d = f.tiltAsShelf { out.filters.append(d.shelf); out.preampDB += d.gainOffsetDB }
            else { out.filters.append(f) }
        }
        return out
    }
}

public extension StereoEQ {
    /// T77: both channels with tilts as shelves (`EQSettings.tiltsAsShelves`).
    var tiltsAsShelves: StereoEQ { StereoEQ(left: left.tiltsAsShelves, right: right.tiltsAsShelves) }
}
