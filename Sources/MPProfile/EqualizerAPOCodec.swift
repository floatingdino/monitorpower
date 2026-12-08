import Foundation
import MPCore

/// Equalizer APO config text, as written by AutoEq (`ParametricEQ.txt`), e.g.
///
///     Preamp: -6.2 dB
///     Filter 1: ON PK Fc 105 Hz Gain -3.1 dB Q 1.41
///     Filter 2: ON LSC Fc 105 Hz Gain 6.9 dB Q 0.70
///
/// Import follows Equalizer APO's own parser (`BiQuadFilterFactory.cpp`, `PreampFilterFactory.cpp`,
/// `BiQuadFilter.cpp`) so the imported `PEQFilter`s reproduce what Equalizer APO would play:
///
/// - Commas are decimal marks (`Gain -3,1 dB`). As in Equalizer APO, an Fc with ≥ 5 characters whose
///   4th-from-last character is `.` (e.g. `1.000`) is read as a thousands separator (= 1000 Hz).
///   `kHz` is also accepted.
/// - `Filter`, `Filter 1`, `Filter1` are all accepted (the number is ignored); keywords are
///   case-insensitive; `#` starts a comment; blank lines are ignored.
/// - `ON` → enabled, `OFF` → disabled (Equalizer APO ignores OFF lines; we keep them disabled).
///   `None` / `OFF None` rows are skipped.
/// - Types: `PK`/`PEQ`/`Modal` → peaking (`BW Oct` converted to Q exactly at `ImportOptions.sampleRate`);
///   `LP`/`LPQ`, `HP`/`HPQ` → low/high-pass (Q defaults to 1/√2);
///   `LSC`/`HSC` → shelf, Q form at the centre frequency (identical to `Biquad`);
///   `LSC x dB` / `HSC x dB` → slope S = x/12 converted to Q, centre frequency;
///   `LS`/`HS` with no Q → Equalizer APO's fixed slope S = 0.9, centre frequency;
///   `LS`/`HS` with `Q` or `x dB` (incl. `LS 6dB`/`LS 12dB`) → Fc is a *corner* frequency and is
///   moved to the centre frequency with Equalizer APO's DCX2496 factor (`ShelfConversion`).
///   `BP`, `NO`, `AP`, `IIR` and unknown types cannot be represented and are skipped with a warning.
/// - Multiple `Preamp` lines are summed (Equalizer APO ≥ 0.8).
/// - `Channel: L`, `R`, `1`, `2`, `all` select which channel following lines apply to, producing
///   per-channel EQ; other channels (C, LFE, …) are ignored with a warning. Other commands
///   (`GraphicEQ`, `Include`, `Device`, …) are ignored with a warning.
/// - T43: `Delay: <t> ms` / `Delay: <n> samples` (samples at `ImportOptions.sampleRate`) add to the selected channels'
///   delay (clamped to 0–10 ms with a warning); `Copy: L=-1*L` (also `L=-L`, `R=-1.0*R`, several per line) inverts
///   that channel's polarity. Any other `Copy:` is ignored with a warning. Both end up in `ImportedEQ.alignment`.
///   REW text has neither (a `Delay:`/`Copy:` line there is read the same way).
///
/// Export writes `LSC`/`HSC` with Q and `LPQ`/`HPQ` with Q so every filter is unambiguous, and
/// `OFF` for disabled filters. A tilt (T77) is written as its equivalent shelf with the broadband part in
/// `Preamp:` (`EQSettings.tiltsAsShelves`); it imports back as that shelf, with the same response. Precision: Fc and gain 2 decimals, Q 3 decimals (trailing zeros
/// trimmed). Per-channel profiles are written as `Channel: L` / `Channel: R` sections followed
/// by `Channel: all`. A profile's channel alignment (T43) is written as: level trims folded into the per-channel
/// `Preamp:` lines, then `Channel: L` / `Channel: R` sections with `Delay: x ms`, then `Channel: all` and one
/// `Copy: L=-1*L …` line for inverted channels.
public enum EqualizerAPOCodec {
    /// Parses Equalizer APO / AutoEq text. Throws `ProfileCodecError` with a line number for a
    /// malformed `Preamp`/`Filter` line, or `.noEQData` when nothing usable was found.
    public static func parse(_ text: String, options: ImportOptions = .init()) throws -> ImportedEQ {
        try EQTextParser(dialect: .equalizerAPO, options: options).parse(text)
    }

    /// Text for a stereo EQ. `header` lines are written as `#` comments (omit for strict
    /// AutoEq-style output).
    public static func export(_ eq: StereoEQ, header: String? = nil) -> String {
        let eq = eq.tiltsAsShelves   // T77: no tilt type in Equalizer APO
        var out: [String] = []
        if let header { out += header.components(separatedBy: "\n").map { "# \($0)" } }
        if eq.isLinked {
            out += section(eq.left)
        } else {
            out.append("Channel: L"); out += section(eq.left)
            out.append("Channel: R"); out += section(eq.right)
            out.append("Channel: all")
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// Text for a single (linked) EQ.
    public static func export(_ eq: EQSettings, header: String? = nil) -> String {
        export(StereoEQ(linked: eq), header: header)
    }

    /// Text for a profile (per-channel overrides become `Channel:` sections). With
    /// `includeHeader`, the profile name is written as a leading comment.
    /// Tone trims (T35) are written as extra shelves with the recomputed preamp (`Profile.trimsAppliedForExport`).
    /// Channel alignment (T43): levels in the per-channel preamps, delay and polarity as `Delay:` / `Copy:` commands.
    public static func export(_ profile: Profile, includeHeader: Bool = false) -> String {
        let p = profile.trimsAppliedForExport.alignmentLevelsFolded
        return export(p.stereoEQ, header: includeHeader ? profile.name : nil) + alignmentLines(p.alignment)
    }

    /// `Delay:` / `Copy:` lines for an alignment's delays and polarity ("" when it has neither).
    static func alignmentLines(_ a: ChannelAlignment) -> String {
        guard a.hasDelay || a.hasPolarity else { return "" }
        var out: [String] = []
        if a.hasDelay {
            for ch in AudioChannel.allCases where a[ch].delayMS != 0 {
                out.append("Channel: \(ch == .left ? "L" : "R")")
                out.append("Delay: \(NumberFormat.trimmed(a[ch].delayMS, maxDecimals: 4)) ms")
            }
            out.append("Channel: all")
        }
        if a.hasPolarity {
            let terms = AudioChannel.allCases.filter { a[$0].inverted }.map { ch -> String in
                let n = ch == .left ? "L" : "R"
                return "\(n)=-1*\(n)"
            }
            out.append("Copy: " + terms.joined(separator: " "))
        }
        return out.joined(separator: "\n") + "\n"
    }

    static func section(_ eq: EQSettings) -> [String] {
        var out = ["Preamp: \(NumberFormat.trimmed(eq.preampDB, maxDecimals: 2)) dB"]
        for (i, f) in eq.filters.enumerated() { out.append("Filter \(i + 1): " + filterBody(f)) }
        return out
    }

    static func filterBody(_ f: PEQFilter) -> String {
        let state = f.enabled ? "ON" : "OFF"
        let fc = NumberFormat.trimmed(f.frequency, maxDecimals: 2)
        let g = NumberFormat.trimmed(f.gainDB, maxDecimals: 2)
        let q = NumberFormat.trimmed(f.q, maxDecimals: 3)
        switch f.kind {
        case .peaking: return "\(state) PK Fc \(fc) Hz Gain \(g) dB Q \(q)"
        case .lowShelf: return "\(state) LSC Fc \(fc) Hz Gain \(g) dB Q \(q)"
        case .highShelf: return "\(state) HSC Fc \(fc) Hz Gain \(g) dB Q \(q)"
        case .tilt:   // only reached by a direct call: `export` decomposes tilts first
            let d = f.tiltAsShelf!
            return filterBody(d.shelf)
        case .lowPass: return "\(state) LPQ Fc \(fc) Hz Q \(q)"
        case .highPass: return "\(state) HPQ Fc \(fc) Hz Q \(q)"
        }
    }
}

/// REW "Export filter settings as text" for the Generic equaliser, e.g.
///
///     Filter Settings file
///
///     Room EQ V5.31.3
///     Dated: …
///
///     Notes:
///
///     Equaliser: Generic
///     Average 1
///     Filter  1: ON  PK       Fc   105.0 Hz  Gain  -3.10 dB  Q  1.410
///     Filter  2: None
///
/// The Generic filter lines are the same syntax Equalizer APO reads (per the Equalizer APO
/// configuration reference), so import shares `EqualizerAPOCodec`'s grammar and type mapping.
/// Header lines (`Filter Settings file`, `Room EQ …`, free-text measurement name) are ignored;
/// `Equaliser:`, `Dated:` and `Notes:` are returned as metadata. Lines in REW's other equaliser
/// formats (e.g. `BW/60`) are rejected with a line-numbered error asking for the Generic export.
/// REW itself cannot re-import this text (use `.req` for that); it is read by Equalizer APO and
/// many EQ apps.
///
/// Export uses REW's column layout and precision (Fc ~4 significant digits, gain 2 decimals,
/// Q ~4 significant digits). Shelves are written as `LSC`/`HSC` with Q, passes as `LPQ`/`HPQ`.
public enum REWFilterCodec {
    /// Parses REW filter text. Throws like `EqualizerAPOCodec.parse`.
    public static func parse(_ text: String, options: ImportOptions = .init()) throws -> ImportedEQ {
        try EQTextParser(dialect: .rew, options: options).parse(text)
    }

    /// REW-style text.
    /// - Parameters:
    ///   - title: written as the measurement-name line (REW writes the measurement name there).
    ///   - notes: written after `Notes:`.
    ///   - date: written as `Dated:` when given (omitted otherwise, for reproducible output).
    ///   - includePreamp: write a `Preamp: x dB` line (not part of REW's own output, but understood
    ///     by Equalizer APO and most importers); skipped when the preamp is 0.
    ///   - slotCount: pad with `Filter N: None` rows up to this many slots, as REW does for a
    ///     fixed-size equaliser.
    public static func export(_ eq: EQSettings, title: String = "MonitorPower", notes: String = "",
                              date: Date? = nil, includePreamp: Bool = true, slotCount: Int? = nil) -> String {
        let eq = eq.tiltsAsShelves   // T77: no tilt type in REW's Generic equaliser
        var out = ["Filter Settings file", "", "MonitorPower export"]
        if let date {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "MMM d, yyyy h:mm:ss a"
            out.append("Dated: \(f.string(from: date))")
        }
        out += ["", "Notes:\(notes.replacingOccurrences(of: "\n", with: " "))", "", "Equaliser: Generic",
                title.replacingOccurrences(of: "\n", with: " ")]
        if includePreamp && eq.preampDB != 0 {
            out.append("Preamp: \(NumberFormat.fixed(eq.preampDB, 2)) dB")
        }
        for (i, f) in eq.filters.enumerated() { out.append(line(i + 1, f)) }
        if let slotCount, slotCount > eq.filters.count {
            for n in (eq.filters.count + 1)...slotCount { out.append(String(format: "Filter %2d: None", n)) }
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// REW-style text for a profile. REW's format has no channel concept: per-channel profiles
    /// export the requested channel (default left); use ``exportPerChannel(_:date:slotCount:)`` or
    /// ``writePerChannel(_:to:date:slotCount:)`` to get every channel.
    /// Channel level trims (T43) are folded into the preamp; delay and polarity cannot be written (see
    /// ``alignmentWarning(for:)``).
    public static func export(_ profile: Profile, channel: AudioChannel = .left, date: Date? = nil,
                              slotCount: Int? = nil) -> String {
        export(profile.trimsAppliedForExport.alignmentLevelsFolded.eq(for: channel), title: profile.name, notes: profile.notes,
               date: date, slotCount: slotCount)
    }

    /// What an export of `profile` loses (T43): REW filter text has no delay or polarity. nil when nothing is lost.
    public static func alignmentWarning(for profile: Profile) -> String? {
        profile.alignmentExportWarning(formatName: "REW filter text", carriesDelay: false, carriesPolarity: false)
    }

    /// One channel's REW text, as produced by ``exportPerChannel(_:date:slotCount:)``.
    public struct ChannelText: Equatable, Sendable {
        /// The channel this text applies to; nil when the profile is stereo-linked (one text for both).
        public var channel: AudioChannel?
        /// REW-style filter text.
        public var text: String
        /// File-name suffix to tell the files apart: `""` (linked), `"-L"` or `"-R"`.
        public var fileSuffix: String {
            switch channel { case nil: ""; case .left?: "-L"; case .right?: "-R" }
        }
    }

    /// REW-style text per channel. REW's format has no channel concept, so a per-channel profile
    /// becomes one block per channel (left, right), each titled `<name> — Left/Right`; a
    /// stereo-linked profile gives a single block with `channel == nil`.
    public static func exportPerChannel(_ profile: Profile, date: Date? = nil, slotCount: Int? = nil) -> [ChannelText] {
        let profile = profile.trimsAppliedForExport.alignmentLevelsFolded   // T35: trims as extra shelves; T43: levels in the preamps
        if profile.isStereoLinked || profile.eq(for: .left) == profile.eq(for: .right) {
            return [ChannelText(channel: nil, text: export(profile, channel: .left, date: date, slotCount: slotCount))]
        }
        return AudioChannel.allCases.map { ch in
            let title = "\(profile.name) — \(ch == .left ? "Left" : "Right")"
            return ChannelText(channel: ch, text: export(profile.eq(for: ch), title: title, notes: profile.notes,
                                                         date: date, slotCount: slotCount))
        }
    }

    /// Writes ``exportPerChannel(_:date:slotCount:)`` to disk: `url` itself for a linked profile,
    /// otherwise one file per channel named by inserting `-L` / `-R` before the extension
    /// (`room.txt` → `room-L.txt`, `room-R.txt`). Returns the written URLs (left first).
    @discardableResult
    public static func writePerChannel(_ profile: Profile, to url: URL, date: Date? = nil,
                                       slotCount: Int? = nil) throws -> [URL] {
        try exportPerChannel(profile, date: date, slotCount: slotCount).map { part in
            let target = fileURL(url, suffix: part.fileSuffix)
            try Data(part.text.utf8).write(to: target, options: .atomic)
            return target
        }
    }

    /// `url` with `suffix` inserted before the extension.
    public static func fileURL(_ url: URL, suffix: String) -> URL {
        guard !suffix.isEmpty else { return url }
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent + suffix
        let dir = url.deletingLastPathComponent()
        return ext.isEmpty ? dir.appendingPathComponent(stem) : dir.appendingPathComponent(stem).appendingPathExtension(ext)
    }

    static func line(_ n: Int, _ f: PEQFilter) -> String {
        let state = f.enabled ? "ON " : "OFF"
        let type: String
        switch f.kind {
        case .peaking: type = "PK"
        case .lowShelf: type = "LSC"
        case .highShelf: type = "HSC"
        case .tilt: return line(n, f.tiltAsShelf!.shelf)   // only by a direct call: `export` decomposes tilts first
        case .lowPass: type = "LPQ"
        case .highPass: type = "HPQ"
        }
        let head = String(format: "Filter %2d: ", n) + state + " " + type.padding(toLength: 9, withPad: " ", startingAt: 0)
        let fc = "Fc " + leftPad(NumberFormat.frequency4(f.frequency), 7) + " Hz"
        let q = "Q " + leftPad(NumberFormat.q4(f.q), 6)
        if f.kind.hasGain {
            return head + fc + "  Gain " + leftPad(NumberFormat.fixed(f.gainDB, 2), 6) + " dB  " + q
        }
        return head + fc + "  " + q
    }

    static func leftPad(_ s: String, _ n: Int) -> String {
        s.count >= n ? s : String(repeating: " ", count: n - s.count) + s
    }
}

/// Shared line parser for Equalizer APO and REW Generic text.
struct EQTextParser {
    enum Dialect { case equalizerAPO, rew }
    let dialect: Dialect
    let options: ImportOptions

    private static func re(_ p: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: p, options: [.caseInsensitive])
    }
    private static let num = "([-+0-9.eE]+)"
    private static let reNone = re("^\\s*(?:(?:ON|OFF)\\s+)?None\\b")
    private static let reType = re("^\\s*(ON|OFF)\\s+([A-Za-z][A-Za-z0-9]*)")
    private static let reFreq = re("\\bFc\\s*\(num)\\s*(k?)\\s*Hz")
    private static let reGain = re("\\bGain\\s*\(num)\\s*dB")
    private static let reQ = re("\\bQ\\s*\(num)")
    private static let reBW = re("\\bBW\\s*Oct\\s*\(num)")
    private static let reBWOther = re("\\bBW\\s*/\\s*\\d+")
    private static let reSlope = re("^\\s*\(num)\\s*dB")
    private static let rePreamp = re("^\\s*\(num)\\s*dB")

    func parse(_ text: String) throws -> ImportedEQ {
        var left = EQSettings(), right = EQSettings()
        var selection: Set<AudioChannel> = [.left, .right]
        var warnings: [ImportWarning] = []
        var metadata: [String: String] = [:]
        var sawData = false
        var warnedEmptySelection = false
        var alignment = ChannelAlignment.none
        var delayMS: [AudioChannel: Double] = [.left: 0, .right: 0]

        for (idx, rawLine) in splitLines(text).enumerated() {
            let lineNo = idx + 1
            var line = rawLine
            if let hash = line.firstIndex(of: "#") { line = String(line[..<hash]) }
            line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            guard let colon = line.firstIndex(of: ":") else {
                if dialect == .equalizerAPO { warnings.append(.init(line: lineNo, message: "ignored line without a command")) }
                continue
            }
            let command = line[..<colon].trimmingCharacters(in: .whitespaces)
            let params = String(line[line.index(after: colon)...])
            let lc = command.lowercased()

            if lc == "preamp" {
                let v = try parsePreamp(params, lineNo: lineNo, raw: rawLine)
                sawData = true
                if selection.isEmpty { warnEmpty(&warnings, &warnedEmptySelection, lineNo); continue }
                if selection.contains(.left) { left.preampDB += v }
                if selection.contains(.right) { right.preampDB += v }
            } else if lc.hasPrefix("filter") && (lc.count == 6 || lc.dropFirst(6).trimmingCharacters(in: .whitespaces).allSatisfy(\.isNumber)) {
                guard let f = try parseFilter(params, lineNo: lineNo, raw: rawLine, warnings: &warnings) else { continue }
                sawData = true
                if selection.isEmpty { warnEmpty(&warnings, &warnedEmptySelection, lineNo); continue }
                if selection.contains(.left) { left.filters.append(f) }
                if selection.contains(.right) { right.filters.append(f) }
            } else if lc == "channel" {
                selection = []
                warnedEmptySelection = false
                var other: [String] = []
                for tok in params.split(whereSeparator: { $0 == " " || $0 == "\t" }).map({ $0.uppercased() }) {
                    switch tok {
                    case "L", "1": selection.insert(.left)
                    case "R", "2": selection.insert(.right)
                    case "ALL": selection = [.left, .right]
                    default: other.append(tok)
                    }
                }
                if !other.isEmpty {
                    warnings.append(.init(line: lineNo, message: "channels \(other.joined(separator: " ")) not supported; ignored"))
                }
            } else if lc == "delay" {
                guard let ms = try parseDelay(params, lineNo: lineNo, raw: rawLine) else {
                    warnings.append(.init(line: lineNo, message: "negative delay not supported; ignored")); continue
                }
                sawData = true
                if selection.isEmpty { warnEmpty(&warnings, &warnedEmptySelection, lineNo); continue }
                for ch in selection { delayMS[ch, default: 0] += ms }
            } else if lc == "copy" {
                if let inv = Self.polarityCopy(params) {
                    sawData = true
                    for ch in inv { alignment[ch].inverted.toggle() }
                } else {
                    warnings.append(.init(line: lineNo, message: "Copy other than a polarity inversion (L=-1*L) not supported; ignored"))
                }
            } else if ["equaliser", "equalizer", "dated", "notes"].contains(lc) {
                metadata[lc == "equalizer" ? "equaliser" : lc] = params.trimmingCharacters(in: .whitespaces)
                if lc.hasPrefix("equali"), !params.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("generic") {
                    warnings.append(.init(line: lineNo, message: "equaliser '\(params.trimmingCharacters(in: .whitespaces))' is not Generic; only Generic-format lines can be imported"))
                }
            } else {
                warnings.append(.init(line: lineNo, message: "command '\(command)' not supported; ignored"))
            }
        }
        guard sawData else { throw ProfileCodecError.noEQData }
        for ch in AudioChannel.allCases {
            let ms = delayMS[ch] ?? 0
            if ms > ChannelTrim.delayRange.upperBound {
                warnings.append(.init(line: nil, message: String(format: "%@ delay %.2f ms is longer than 10 ms; clamped",
                                                                 ch == .left ? "left" : "right", ms)))
            }
            alignment[ch].delayMS = ms
        }
        let eq = left == right ? StereoEQ(linked: left) : StereoEQ(left: left, right: right)
        return ImportedEQ(eq: eq, warnings: warnings, metadata: metadata, alignment: alignment)
    }

    private static let reDelay = re("^\\s*\(num)\\s*(ms|samples?)\\b")

    /// `Delay: <t> ms` / `<n> samples` → ms (nil for a negative value).
    private func parseDelay(_ params: String, lineNo: Int, raw: String) throws -> Double? {
        let p = params.replacingOccurrences(of: ",", with: ".")
        let ns = p as NSString
        guard let m = Self.reDelay.firstMatch(in: p, range: NSRange(location: 0, length: ns.length)) else {
            throw ProfileCodecError.malformedLine(line: lineNo, text: raw, reason: "expected 'Delay: <number> ms' or 'Delay: <number> samples'")
        }
        let v = try number(ns.substring(with: m.range(at: 1)), field: "delay", lineNo: lineNo)
        guard v >= 0 else { return nil }
        return ns.substring(with: m.range(at: 2)).lowercased() == "ms" ? v : v / options.sampleRate * 1000
    }

    /// The channels a `Copy:` line inverts when every assignment is a pure polarity inversion of a supported channel
    /// onto itself (`L=-1*L`, `L=-L`, `R=-1.0*R`), nil otherwise.
    static func polarityCopy(_ params: String) -> [AudioChannel]? {
        var out: [AudioChannel] = []
        for tok in params.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
            let parts = tok.split(separator: "=", maxSplits: 1).map { $0.uppercased() }
            guard parts.count == 2 else { return nil }
            let ch: AudioChannel
            switch parts[0] { case "L", "1": ch = .left; case "R", "2": ch = .right; default: return nil }
            var e = parts[1]
            guard e.hasSuffix(parts[0]) else { return nil }
            e.removeLast(parts[0].count)
            if e.hasSuffix("*") { e.removeLast() }
            guard e == "-" || (Double(e).map { $0 == -1 } ?? false) else { return nil }
            out.append(ch)
        }
        return out.isEmpty ? nil : out
    }

    private func warnEmpty(_ w: inout [ImportWarning], _ flag: inout Bool, _ line: Int) {
        if !flag { w.append(.init(line: line, message: "no supported channel selected; lines ignored until next Channel command")) }
        flag = true
    }

    private func parsePreamp(_ params: String, lineNo: Int, raw: String) throws -> Double {
        let p = params.replacingOccurrences(of: ",", with: ".")
        guard let s = Self.capture(Self.rePreamp, p, 1) else {
            throw ProfileCodecError.malformedLine(line: lineNo, text: raw, reason: "expected 'Preamp: <number> dB'")
        }
        return try number(s, field: "preamp", lineNo: lineNo)
    }

    /// Returns nil for skipped rows (None, unsupported types — with a warning).
    private func parseFilter(_ paramsIn: String, lineNo: Int, raw: String,
                             warnings: inout [ImportWarning]) throws -> PEQFilter? {
        let params = paramsIn.replacingOccurrences(of: ",", with: ".")
        if Self.matches(Self.reNone, params) { return nil }
        if Self.matches(Self.reBWOther, params) {
            throw ProfileCodecError.malformedLine(line: lineNo, text: raw,
                reason: "non-Generic REW equaliser format; export the filters with the Generic equaliser")
        }
        let ns = params as NSString
        guard let m = Self.reType.firstMatch(in: params, range: NSRange(location: 0, length: ns.length)) else {
            throw ProfileCodecError.malformedLine(line: lineNo, text: raw, reason: "expected 'ON|OFF <type> Fc <f> Hz …'")
        }
        let enabled = ns.substring(with: m.range(at: 1)).uppercased() == "ON"
        let typeToken = ns.substring(with: m.range(at: 2))
        let type = typeToken.uppercased()
        let rest = ns.substring(from: m.range.location + m.range.length)

        let kind: PEQFilter.Kind
        switch type {
        case "PK", "PEQ", "MODAL": kind = .peaking
        case "LP", "LPQ": kind = .lowPass
        case "HP", "HPQ": kind = .highPass
        case "LS", "LSC": kind = .lowShelf
        case "HS", "HSC": kind = .highShelf
        default:
            warnings.append(.init(line: lineNo, message: "filter type '\(typeToken)' not supported; skipped"))
            return nil
        }

        // Frequency (required).
        let rns = rest as NSString
        guard let fm = Self.reFreq.firstMatch(in: rest, range: NSRange(location: 0, length: rns.length)) else {
            throw ProfileCodecError.malformedLine(line: lineNo, text: raw, reason: "missing 'Fc <frequency> Hz'")
        }
        let fcString = rns.substring(with: fm.range(at: 1))
        let kilo = fm.range(at: 2).length > 0
        var fc = try number(fcString, field: "Fc", lineNo: lineNo)
        if kilo { fc *= 1000 } else if Self.isThousandsSeparated(fcString) { fc *= 1000 }
        guard fc > 0 else { throw ProfileCodecError.invalidValue(line: lineNo, field: "Fc", value: fcString, reason: "must be > 0") }

        // Gain (required for peaking/shelves, ignored otherwise).
        var gain = 0.0
        if kind.hasGain {
            guard let g = Self.capture(Self.reGain, rest, 1) else {
                throw ProfileCodecError.malformedLine(line: lineNo, text: raw, reason: "missing 'Gain <dB> dB' for \(typeToken)")
            }
            gain = try number(g, field: "Gain", lineNo: lineNo)
        }

        // Width: Q, BW Oct, or slope "x dB" right after the type.
        var q: Double?
        var bw: Double?
        var slopeDB: Double?
        if let s = Self.capture(Self.reQ, rest, 1) { q = try number(s, field: "Q", lineNo: lineNo) }
        if kind == .peaking || kind == .lowPass || kind == .highPass, let s = Self.capture(Self.reBW, rest, 1) {
            bw = try number(s, field: "BW", lineNo: lineNo)
        }
        if kind == .lowShelf || kind == .highShelf, let s = Self.capture(Self.reSlope, rest, 1) {
            slopeDB = try number(s, field: "slope", lineNo: lineNo)
        }
        for (name, v) in [("Q", q), ("BW", bw), ("slope", slopeDB)] {
            if let v, v <= 0 {
                throw ProfileCodecError.invalidValue(line: lineNo, field: name, value: String(v), reason: "must be > 0")
            }
        }

        var freq = fc
        let finalQ: Double
        switch kind {
        case .peaking:
            if let bw {
                // Equalizer APO: alpha = sin(w0)·sinh(ln2/2·BW·w0/sin(w0)); Biquad uses alpha = sin(w0)/(2Q).
                let w0 = 2 * Double.pi * min(fc, 0.4999 * options.sampleRate) / options.sampleRate
                finalQ = 1 / (2 * sinh(log(2) / 2 * bw * w0 / sin(w0)))
            } else if let q {
                finalQ = q
            } else {
                throw ProfileCodecError.malformedLine(line: lineNo, text: raw, reason: "missing 'Q <value>' or 'BW Oct <value>'")
            }
        case .lowPass, .highPass:
            if let bw {
                let w0 = 2 * Double.pi * min(fc, 0.4999 * options.sampleRate) / options.sampleRate
                finalQ = 1 / (2 * sinh(log(2) / 2 * bw * w0 / sin(w0)))
            } else {
                finalQ = q ?? 1 / 2.0.squareRoot()
            }
        case .tilt:   // never parsed: Equalizer APO and REW text have no tilt type
            finalQ = q ?? 1 / 2.0.squareRoot()
        case .lowShelf, .highShelf:
            let isCornerType = !type.hasSuffix("C")
            let low = kind == .lowShelf
            // Equalizer APO precedence: a slope ("x dB") overrides Q; no width → S = 0.9 at centre.
            if let slopeDB {
                let s = slopeDB / 12
                guard let qq = ShelfConversion.q(fromSlope: s, gainDB: gain) else {
                    throw ProfileCodecError.invalidValue(line: lineNo, field: "slope", value: String(slopeDB),
                                                         reason: "too steep for \(gain) dB gain")
                }
                finalQ = qq
                if isCornerType { freq = ShelfConversion.centreFrequency(corner: fc, gainDB: gain, slope: s, lowShelf: low) }
            } else if let q {
                finalQ = q
                if isCornerType {
                    let s = ShelfConversion.slope(fromQ: q, gainDB: gain)
                    guard s > 0, s.isFinite else {
                        throw ProfileCodecError.invalidValue(line: lineNo, field: "Q", value: String(q), reason: "too high for a corner-frequency shelf")
                    }
                    freq = ShelfConversion.centreFrequency(corner: fc, gainDB: gain, slope: s, lowShelf: low)
                }
            } else {
                finalQ = ShelfConversion.q(fromSlope: 0.9, gainDB: gain) ?? 1 / 2.0.squareRoot()
            }
        }
        return PEQFilter(kind: kind, frequency: freq, gainDB: gain, q: finalQ, enabled: enabled)
    }

    private func number(_ s: String, field: String, lineNo: Int) throws -> Double {
        guard let v = Double(s), v.isFinite else {
            throw ProfileCodecError.invalidValue(line: lineNo, field: field, value: s, reason: "not a number")
        }
        return v
    }

    /// Equalizer APO's REW workaround: "1.000" (≥ 5 chars, '.' 4th from last, no exponent) means 1000.
    static func isThousandsSeparated(_ s: String) -> Bool {
        let c = Array(s)
        return c.count >= 5 && !s.contains("e") && !s.contains("E") && c[c.count - 4] == "."
    }

    static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    static func capture(_ re: NSRegularExpression, _ s: String, _ group: Int) -> String? {
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)),
              m.range(at: group).location != NSNotFound else { return nil }
        return ns.substring(with: m.range(at: group))
    }
}
