import Foundation
import MPCore

/// Text layouts ``MicCalibration/fileText(style:comments:asCorrection:)`` can write (T26). Both
/// round-trip through ``MicCalibration/parse(_:fileName:)``.
public enum MicCalibrationFileStyle: String, CaseIterable, Sendable, Codable {
    /// REW-readable text in the Dayton layout: an optional `*1000Hz <dB>` sensitivity header,
    /// `*` comment lines, a `* Freq(Hz)<TAB>dB` column header and `freq<TAB>dB` rows.
    /// Parses back as `.dayton` when a sensitivity is written, else `.rew`.
    case rew
    /// miniDSP UMIK layout: `"Sens Factor =<dB>dB, SERNO: <serial>"` first line, `*` comments, then
    /// `freq<TAB>dB` rows. Parses back as `.miniDSP`.
    case miniDSP
}

public extension MicCalibration {
    /// Writes this calibration as a text cal file.
    ///
    /// **Sign convention:** by default the file stores the mic's *response* (what MonitorPower and REW
    /// subtract), whatever ``inverted`` says: an inverted calibration is converted back. With
    /// `asCorrection` the file stores the correction (the negated response) instead; such a file must
    /// be loaded with ``inverted`` on (`--mic-cal-invert`), and says so in a comment.
    ///
    /// The sensitivity goes into the format's header: `*<f>Hz <dB>` (rew style, only when
    /// ``sensitivityFrequencyHz`` is known) or `Sens Factor =<dB>dB` (miniDSP style, 0 when unknown).
    /// Phase is not written. Comments are sanitised (one line each, never starting with a digit or quote)
    /// so they cannot be mistaken for data or headers.
    /// - Parameters:
    ///   - comments: free-form lines written as `* …` comments.
    ///   - decimals: decimals of the dB values (frequencies always get 3).
    func fileText(style: MicCalibrationFileStyle = .rew, comments: [String] = [], asCorrection: Bool = false,
                  decimals: Int = 3) -> String {
        let micResponse = response.magnitudeDB.map { inverted ? -$0 : $0 }
        let values = asCorrection ? micResponse.map { -$0 } : micResponse
        var lines: [String] = []
        switch style {
        case .rew:
            if let s = sensitivityDB, let f = sensitivityFrequencyHz {
                lines.append(String(format: "*%gHz\t%.3f", f, s))
            }
        case .miniDSP:
            var first = String(format: "\"Sens Factor =%.4fdB", sensitivityDB ?? 0)
            if let sn = serialNumber.map(Self.sanitizeToken), !sn.isEmpty { first += ", SERNO: \(sn)" }
            lines.append(first + "\"")
        }
        if style == .rew, let sn = serialNumber.map(Self.sanitizeToken), !sn.isEmpty { lines.append("* Serial: \(sn)") }
        if let o = orientation { lines.append("* Orientation: \(o.rawValue)deg") }
        lines.append(contentsOf: comments.map { "* " + Self.sanitizeComment($0) })
        lines.append(asCorrection
            ? "* Values are the CORRECTION to add (negated mic response): load with invert on (mpcal --mic-cal-invert)."
            : "* Values are the mic response (subtract to correct), the usual REW / miniDSP convention.")
        lines.append("* Freq(Hz)\tdB")
        for (f, v) in zip(response.frequencies, values) {
            let value = String(format: "%.\(max(0, min(decimals, 6)))f", v)
            lines.append(String(format: "%.3f\t", f) + (value.hasPrefix("-0") && Double(value) == 0 ? String(value.dropFirst()) : value))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Writes ``fileText(style:comments:asCorrection:decimals:)`` to `url` (UTF-8, atomic).
    func write(to url: URL, style: MicCalibrationFileStyle = .rew, comments: [String] = [], asCorrection: Bool = false) throws {
        try fileText(style: style, comments: comments, asCorrection: asCorrection)
            .write(to: url, atomically: true, encoding: .utf8)
    }

    /// One line, no leading digit/sign/quote/comment marker, and no text the header parsers react to
    /// (`Sens Factor =`, `<n>Hz <n>`, serial or orientation keywords are neutralised).
    internal static func sanitizeComment(_ s: String) -> String {
        var t = s.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        for (pattern, replacement) in [(#"(?i)sens\s*factor"#, "sens. factor"), (#"(?i)\bserno\b|\bserial\b|s/n"#, "sn"),
                                       (#"(?i)([0-9])\s*(deg|°)"#, "$1 dg"), (#"(?i)\bsensitivity\b"#, "sens.")] {
            t = t.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        if let c = t.first, c.isNumber || "+-.\"'*#;/".contains(c) { t = "- " + t }
        return t
    }

    internal static func sanitizeToken(_ s: String) -> String {
        String(s.filter { $0.isLetter || $0.isNumber || $0 == "-" })
    }
}
