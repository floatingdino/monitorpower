import Foundation
import MPCore

/// The file flavour a response table was recognised as.
public enum ResponseFileFormat: String, Codable, Sendable {
    /// Plain 2/3-column numeric table (CSV, TSV, whitespace), optional header.
    case generic
    /// REW text export (`*` comment header, freq / SPL / phase columns).
    case rew
    /// AutoEq CSV (`frequency,raw[,…]` header).
    case autoEq
    /// miniDSP UMIK-1 / UMIK-2 calibration file (`"Sens Factor =…dB, SERNO: …"` first line).
    case miniDSP
    /// Dayton Audio EMM-6 / UMM-6 style calibration file (`*1000Hz -37.5` sensitivity line).
    case dayton
}

/// A parse failure with a 1-based line number where applicable.
public struct ResponseFileParseError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    /// Machine-checkable failure category.
    public enum Code: String, Equatable, Sendable {
        /// The file has no data rows.
        case empty
        /// A data row had a field that is not a number.
        case invalidNumber
        /// A data row has fewer columns than needed.
        case missingColumn
        /// A frequency was ≤ 0.
        case nonPositiveFrequency
        /// A value was NaN or infinite.
        case nonFinite
        /// The same frequency appeared twice.
        case duplicateFrequency
        /// Non-numeric, non-comment text after data rows started.
        case unexpectedText
        /// Fewer than two data points.
        case tooFewPoints
        /// The file could not be read or decoded.
        case unreadable
    }

    /// Failure category.
    public var code: Code
    /// 1-based line number, or nil for whole-file problems.
    public var line: Int?
    /// Human-readable explanation.
    public var message: String

    /// Creates an error.
    public init(code: Code, line: Int?, message: String) {
        self.code = code
        self.line = line
        self.message = message
    }

    /// `"line N: message"` or just the message.
    public var description: String {
        if let line { return "line \(line): \(message)" }
        return message
    }

    /// Same as ``description``.
    public var errorDescription: String? { description }
}

/// Why a parsed file cannot be used as a measurement.
public enum MeasurementImportError: Error, Equatable, Sendable, LocalizedError {
    /// The file is a microphone calibration file (load it with `MicCalibration` instead).
    case calibrationFile(ResponseFileFormat)

    public var errorDescription: String? {
        switch self {
        case .calibrationFile(let f):
            "this is a \(f.rawValue) microphone calibration file, not a measurement; use it as mic calibration"
        }
    }
}

/// Result of parsing a response table file.
public struct ParsedResponseTable: Equatable, Sendable {
    /// Parsed data, sorted by ascending frequency. Phase is present only if every row had it.
    public var response: FrequencyResponse
    /// Detected file flavour.
    public var format: ResponseFileFormat
    /// Comment and pre-data header lines (raw text, comment markers kept), with line numbers.
    public var headerLines: [(line: Int, text: String)]
    /// Column names from a recognised header row, if any.
    public var columnNames: [String]?

    public static func == (a: ParsedResponseTable, b: ParsedResponseTable) -> Bool {
        a.response == b.response && a.format == b.format && a.columnNames == b.columnNames
            && a.headerLines.map(\.line) == b.headerLines.map(\.line)
            && a.headerLines.map(\.text) == b.headerLines.map(\.text)
    }
}

/// Tolerant parser for frequency/magnitude[/phase] text tables.
///
/// Accepts: comma, semicolon, tab or whitespace delimiters; decimal commas when the delimiter is
/// not a comma (e.g. `20,5\t-3,2` or `20,5 -3,2`); comment lines starting with `*`, `#`, `;` or
/// `//`; any number of non-numeric header lines before the data; quoted fields; CRLF; a UTF-8 BOM.
/// A header row naming columns (e.g. `frequency,raw`, `Freq(Hz) SPL(dB) Phase(degrees)`) selects
/// the frequency, magnitude and phase columns; otherwise columns are freq, dB, phase.
/// Unsorted rows are sorted; duplicate frequencies are an error.
public enum ResponseFileParser {
    /// Parses table text.
    public static func parse(_ text: String) throws -> ParsedResponseTable {
        var headerLines: [(line: Int, text: String)] = []
        var preamble: [[String]] = []
        var lastCommentTokens: [String]? = nil
        var columns: (freq: Int, mag: Int, phase: Int?)? = nil
        var columnNames: [String]? = nil

        struct Row { var line: Int; var f: Double; var m: Double; var p: Double? }
        var rows: [Row] = []
        var allHavePhase = true

        var body = text
        if body.hasPrefix("\u{FEFF}") { body.removeFirst() }
        let lines = body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)

        for (idx, rawLine) in lines.enumerated() {
            let lineNo = idx + 1
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if let stripped = commentBody(trimmed) {
                headerLines.append((lineNo, trimmed))
                if rows.isEmpty { lastCommentTokens = fields(stripped) }
                continue
            }
            let toks = fields(Substring(trimmed))
            guard let first = toks.first, number(first) != nil else {
                if rows.isEmpty {
                    headerLines.append((lineNo, trimmed))
                    preamble.append(toks)
                    continue
                }
                throw ResponseFileParseError(
                    code: .unexpectedText, line: lineNo,
                    message: "expected numeric data but found \"\(clip(trimmed))\"")
            }
            if columns == nil {
                // Resolve column layout once, from the last header row (or REW-style comment row).
                if let names = preamble.last, let map = columnMap(names) {
                    columns = map; columnNames = names
                } else if let names = lastCommentTokens, let map = columnMap(names) {
                    columns = map; columnNames = names
                } else {
                    columns = (0, 1, 2)
                }
            }
            let c = columns!
            guard toks.count > max(c.freq, c.mag) else {
                throw ResponseFileParseError(
                    code: .missingColumn, line: lineNo,
                    message: "expected at least \(max(c.freq, c.mag) + 1) columns (frequency and level) but found \(toks.count) in \"\(clip(trimmed))\"")
            }
            let f = try parseNumber(toks[c.freq], line: lineNo, what: "frequency")
            let m = try parseNumber(toks[c.mag], line: lineNo, what: "level")
            guard f > 0 else {
                throw ResponseFileParseError(
                    code: .nonPositiveFrequency, line: lineNo,
                    message: "frequency must be > 0 Hz, got \(toks[c.freq])")
            }
            var p: Double? = nil
            if let pi = c.phase, pi < toks.count, let v = number(toks[pi]), v.isFinite { p = v }
            if p == nil { allHavePhase = false }
            rows.append(Row(line: lineNo, f: f, m: m, p: p))
        }

        guard !rows.isEmpty else {
            throw ResponseFileParseError(code: .empty, line: nil, message: "no numeric data rows found")
        }
        guard rows.count >= 2 else {
            throw ResponseFileParseError(
                code: .tooFewPoints, line: rows[0].line,
                message: "need at least 2 data points, found 1")
        }
        let isSorted = zip(rows, rows.dropFirst()).allSatisfy { $0.f < $1.f }
        if !isSorted {
            rows.sort { $0.f != $1.f ? $0.f < $1.f : $0.line < $1.line }
            for (a, b) in zip(rows, rows.dropFirst()) where a.f == b.f {
                throw ResponseFileParseError(
                    code: .duplicateFrequency, line: max(a.line, b.line),
                    message: "duplicate frequency \(b.f) Hz (also on line \(min(a.line, b.line)))")
            }
        }

        let response = FrequencyResponse(
            frequencies: rows.map(\.f),
            magnitudeDB: rows.map(\.m),
            phaseDeg: allHavePhase ? rows.map { $0.p! } : nil)
        let format = detectFormat(headerLines: headerLines.map(\.text), columnNames: columnNames)
        return ParsedResponseTable(
            response: response, format: format, headerLines: headerLines, columnNames: columnNames)
    }

    /// Reads and parses a file (UTF-8, falling back to UTF-16 with BOM, then Latin-1).
    public static func parse(contentsOf url: URL) throws -> ParsedResponseTable {
        try parse(readText(url))
    }

    // MARK: - Measurements

    /// Parses a response file (REW text export, AutoEq CSV, generic table) straight into a
    /// `FrequencyResponse` to use as a *measurement* (e.g. for fitting or verification).
    ///
    /// AutoEq CSVs use their `raw` column; REW exports their SPL column and, when every row has
    /// one, the phase column. Mic calibration files (miniDSP / Dayton headers) are rejected with
    /// `MeasurementImportError.calibrationFile`: they describe a microphone, not a speaker.
    /// - Parameter includePhase: keep the phase column when present (default true).
    /// - Throws: ``ResponseFileParseError`` (with line numbers) for malformed input,
    ///   ``MeasurementImportError`` for calibration files.
    public static func measurement(_ text: String, includePhase: Bool = true) throws -> FrequencyResponse {
        try importedMeasurement(text, includePhase: includePhase).response
    }

    /// File variant of ``measurement(_:includePhase:)`` (UTF-8 / UTF-16 / Latin-1).
    public static func measurement(contentsOf url: URL, includePhase: Bool = true) throws -> FrequencyResponse {
        try measurement(readText(url), includePhase: includePhase)
    }

    /// Like ``measurement(_:includePhase:)`` but also returns the detected format and header.
    public static func importedMeasurement(_ text: String, includePhase: Bool = true) throws -> ParsedResponseTable {
        var table = try parse(text)
        if table.format == .miniDSP || table.format == .dayton {
            throw MeasurementImportError.calibrationFile(table.format)
        }
        if !includePhase, table.response.phaseDeg != nil {
            table.response = FrequencyResponse(frequencies: table.response.frequencies,
                                               magnitudeDB: table.response.magnitudeDB)
        }
        return table
    }

    // MARK: - Internals

    static func readText(_ url: URL) throws -> String {
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            throw ResponseFileParseError(
                code: .unreadable, line: nil,
                message: "cannot read \(url.lastPathComponent): \(error.localizedDescription)")
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]),
           let s = String(data: data, encoding: .utf16) { return s }
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .isoLatin1) { return s }
        throw ResponseFileParseError(
            code: .unreadable, line: nil, message: "\(url.lastPathComponent) is not a text file")
    }

    /// Returns the text after a comment marker, or nil if the line is not a comment.
    static func commentBody(_ line: String) -> Substring? {
        if line.hasPrefix("//") { return line.dropFirst(2) }
        if let c = line.first, c == "*" || c == "#" || c == ";" { return line.dropFirst() }
        return nil
    }

    /// Splits a line into trimmed fields, choosing the delimiter heuristically.
    static func fields(_ line: Substring) -> [String] {
        let s = String(line)
        func clean(_ x: Substring) -> String {
            x.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'")))
        }
        if s.contains("\t") || s.contains(";") {
            return s.split(whereSeparator: { $0 == "\t" || $0 == ";" }).map(clean).filter { !$0.isEmpty }
        }
        if s.contains(",") {
            let parts = s.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            // Reject comma as the delimiter only when a comma-field holds whitespace-separated
            // numbers (e.g. "20,5 -3,2", where commas are decimal marks).
            let looksLikeDecimalCommaData = parts.contains { part in
                let ws = part.split(whereSeparator: \.isWhitespace)
                guard ws.count >= 2, let f = ws.first, let l = ws.last else { return false }
                return number(String(f)) != nil && number(String(l)) != nil
            }
            if !looksLikeDecimalCommaData {
                return parts.map { clean(Substring($0)) }.filter { !$0.isEmpty }
            }
        }
        return s.split(whereSeparator: \.isWhitespace).map(clean).filter { !$0.isEmpty }
    }

    /// Parses a number, accepting a decimal comma when no decimal point is present.
    static func number(_ s: String) -> Double? {
        if let v = Double(s) { return v }
        if s.contains(","), !s.contains("."),
           s.filter({ $0 == "," }).count == 1,
           let v = Double(s.replacingOccurrences(of: ",", with: ".")) { return v }
        return nil
    }

    static func parseNumber(_ s: String, line: Int, what: String) throws -> Double {
        guard let v = number(s) else {
            throw ResponseFileParseError(
                code: .invalidNumber, line: line, message: "\(what) \"\(clip(s))\" is not a number")
        }
        guard v.isFinite else {
            throw ResponseFileParseError(
                code: .nonFinite, line: line, message: "\(what) \"\(s)\" is not finite")
        }
        return v
    }

    /// Maps header names to column indices, or nil if no frequency column is recognised.
    static func columnMap(_ names: [String]) -> (freq: Int, mag: Int, phase: Int?)? {
        let lower = names.map { $0.lowercased() }
        guard let fi = lower.firstIndex(where: {
            $0.hasPrefix("freq") || $0 == "hz" || $0 == "f" || $0 == "f(hz)" || $0 == "frequency(hz)"
        }) else { return nil }
        let pi = lower.indices.first { $0 != fi && lower[$0].contains("phase") }
        let magKeys = ["raw", "spl", "db", "mag", "gain", "level", "value", "response", "amplitude", "target"]
        let mi = lower.indices.first { i in
            i != fi && i != pi && magKeys.contains { lower[i].contains($0) }
        } ?? lower.indices.first { $0 != fi && $0 != pi }
        guard let mi else { return nil }
        return (fi, mi, pi)
    }

    static func detectFormat(headerLines: [String], columnNames: [String]?) -> ResponseFileFormat {
        let text = headerLines.joined(separator: "\n")
        if firstCapture(#"sens\s*factor\s*=\s*([-+]?[0-9]+(?:[.,][0-9]+)?)\s*db"#, in: text) != nil {
            return .miniDSP
        }
        if daytonSensitivity(in: headerLines) != nil { return .dayton }
        if let names = columnNames?.map({ $0.lowercased() }),
           names.first == "frequency", names.contains("raw") { return .autoEq }
        if headerLines.contains(where: { $0.hasPrefix("*") }),
           text.range(of: "REW", options: .caseInsensitive) != nil
            || text.range(of: "Freq(Hz)", options: .caseInsensitive) != nil
            || text.range(of: "Room EQ Wizard", options: .caseInsensitive) != nil {
            return .rew
        }
        return .generic
    }

    /// Finds a Dayton-style `*1000Hz -37.5` line: (reference Hz, sensitivity dB).
    static func daytonSensitivity(in headerLines: [String]) -> (hz: Double, db: Double)? {
        let pattern = #"^\s*"?\*?\s*([0-9]+(?:[.,][0-9]+)?)\s*hz[\s,;:=]+([-+]?[0-9]+(?:[.,][0-9]+)?)"#
        for line in headerLines {
            if let caps = captures(pattern, in: line), caps.count == 2,
               let hz = number(caps[0]), let db = number(caps[1]) {
                return (hz, db)
            }
        }
        return nil
    }

    static func clip(_ s: String) -> String {
        s.count > 60 ? String(s.prefix(57)) + "..." : s
    }
}

/// All capture groups of the first case-insensitive match, or nil.
func captures(_ pattern: String, in text: String) -> [String]? {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .anchorsMatchLines]),
          let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
    return (1..<m.numberOfRanges).map { i in
        Range(m.range(at: i), in: text).map { String(text[$0]) } ?? ""
    }
}

/// First capture group of the first case-insensitive match, or nil.
func firstCapture(_ pattern: String, in text: String) -> String? {
    captures(pattern, in: text)?.first
}
