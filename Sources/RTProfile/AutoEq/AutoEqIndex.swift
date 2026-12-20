import Foundation

/// Physical type of a headphone, from the AutoEq result directory name
/// (`over-ear`, `in-ear`, `earbud`, or a rig-prefixed form such as `711 in-ear`).
public enum AutoEqFormFactor: String, Codable, CaseIterable, Sendable {
    case overEar = "over-ear"
    case inEar = "in-ear"
    case earbud
    case unknown

    public init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        self = AutoEqFormFactor(rawValue: s) ?? .unknown
    }
}

/// One published AutoEq result: a headphone model as measured by one source on one rig.
///
/// `pathComponents` are the **decoded** directory names under `results/` exactly as in the repo
/// (`["crinacle", "GRAS 43AG-7 over-ear", "Sennheiser HD 600"]`); URLs are built from them by
/// `AutoEqCatalog` with strict per-component percent-encoding.
public struct AutoEqEntry: Codable, Hashable, Sendable, Identifiable {
    /// Display name as listed in the index (e.g. `1MORE Aero (ANC Off)`).
    public var name: String
    /// Who measured it (first path component), e.g. `oratory1990`, `crinacle`, `Rtings`.
    public var source: String
    /// Measurement rig when the directory names one (e.g. `GRAS 43AG-7`, `711`, `HMS II.3`).
    public var rig: String?
    public var formFactor: AutoEqFormFactor
    /// Decoded directory names under `results/`: source, rig/form directory, model directory.
    public var pathComponents: [String]

    public init(name: String, source: String, rig: String?, formFactor: AutoEqFormFactor, pathComponents: [String]) {
        self.name = name; self.source = source; self.rig = rig; self.formFactor = formFactor
        self.pathComponents = pathComponents
    }

    /// Builds an entry from decoded path components `[source, rigDir…, model]`, deriving rig and
    /// form factor from the middle directory. Returns nil for unsafe or too-short paths.
    public init?(name: String? = nil, pathComponents: [String]) {
        guard pathComponents.count >= 2, pathComponents.allSatisfy(AutoEqEntry.isSafeComponent) else { return nil }
        let rigDir = pathComponents.count > 2 ? pathComponents[1..<(pathComponents.count - 1)].joined(separator: " ") : ""
        let (rig, form) = AutoEqEntry.splitRigDirectory(rigDir)
        let model = pathComponents[pathComponents.count - 1]
        let display = AutoEqEntry.cleanDisplayName(name ?? model)
        self.init(name: display.isEmpty ? AutoEqEntry.cleanDisplayName(model) : display,
                  source: pathComponents[0], rig: rig, formFactor: form, pathComponents: pathComponents)
    }

    /// `source/rigDir/model` (decoded, `/`-separated). Unique within an index.
    public var relativePath: String { pathComponents.joined(separator: "/") }
    public var id: String { relativePath }

    /// The model directory name, which is also the file-name stem of the result files.
    public var fileStem: String { pathComponents[pathComponents.count - 1] }

    /// Short human description of who/what measured it, e.g. `crinacle · GRAS 43AG-7 · over-ear`.
    public var sourceDescription: String {
        var parts = [source]
        if let rig { parts.append(rig) }
        if formFactor != .unknown { parts.append(formFactor.rawValue) }
        return parts.joined(separator: " · ")
    }

    /// Splits `GRAS 43AG-7 over-ear` → (`GRAS 43AG-7`, `.overEar`); `in-ear` → (nil, `.inEar`).
    static func splitRigDirectory(_ dir: String) -> (String?, AutoEqFormFactor) {
        let trimmed = dir.trimmingCharacters(in: .whitespaces)
        for form in [AutoEqFormFactor.overEar, .inEar, .earbud] {
            if trimmed == form.rawValue { return (nil, form) }
            if trimmed.hasSuffix(" " + form.rawValue) {
                let rig = String(trimmed.dropLast(form.rawValue.count + 1)).trimmingCharacters(in: .whitespaces)
                return (rig.isEmpty ? nil : rig, form)
            }
        }
        return (trimmed.isEmpty ? nil : trimmed, .unknown)
    }

    /// Rejects components that could escape the cache directory or produce ambiguous URLs.
    static func isSafeComponent(_ c: String) -> Bool {
        let t = c.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && t != "." && t != ".." && !c.contains("/") && !c.contains("\\")
            && !c.contains("\0") && !c.contains("\n") && !c.contains("\r")
    }

    /// Trims whitespace and invisible format characters (e.g. a stray U+200B in the index).
    static func cleanDisplayName(_ s: String) -> String {
        let scalars = s.unicodeScalars.filter { !($0.properties.generalCategory == .format) }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Parser for AutoEq's `results/INDEX.md`.
///
/// Observed format (commit `7ae0f56`, 2026-11-29; 8 850 entries, ~850 kB):
///
///     # Index
///     This is a list of all equalization profiles. Target is in parentheses if there are results …
///
///     - [Sennheiser HD 600](./oratory1990/over-ear/Sennheiser%20HD%20600) by oratory1990
///     - [Sennheiser HD 600](./crinacle/GRAS%2043AG-7%20over-ear/Sennheiser%20HD%20600) by crinacle on GRAS 43AG-7
///     - [1MORE Aero (ANC Off)](./HypetheSonics/GRAS%20RA0045%20in-ear/1MORE%20Aero%20(ANC%20Off)) by HypetheSonics on GRAS RA0045
///
/// Link targets percent-encode spaces and non-ASCII but leave `(`, `)`, `&`, `+`, `'`, `,` raw, and
/// three real names have unbalanced parentheses, so the target is taken up to the last `) by `
/// (balanced scanning only as a fallback). Source, rig and form factor are taken
/// from the decoded path (the `by … on …` suffix carries the same information). Lines of any
/// other shape are skipped and counted.
public enum AutoEqIndexParser {
    /// Parse output: entries in index order plus the number of list lines that were skipped.
    public struct Output: Sendable, Equatable {
        public var entries: [AutoEqEntry]
        public var skippedLines: Int
    }

    /// Parses INDEX.md text. Throws `AutoEqError.malformedIndex` when no entry can be read.
    /// Duplicate paths are dropped (first wins).
    public static func parse(_ text: String) throws -> Output {
        var entries: [AutoEqEntry] = []
        var seen = Set<String>()
        var skipped = 0
        for rawLine in text.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("- [") || line.hasPrefix("* [") else { continue }
            guard let entry = parseLine(line) else { skipped += 1; continue }
            if seen.insert(entry.relativePath).inserted { entries.append(entry) }
        }
        if entries.isEmpty {
            throw AutoEqError.malformedIndex(reason: skipped > 0
                ? "none of \(skipped) list lines had the expected \"- [Name](./source/rig/Name)\" shape"
                : "no list entries found")
        }
        return Output(entries: entries, skippedLines: skipped)
    }

    /// Parses one `- [Name](./path) by source[ on rig]` line.
    static func parseLine(_ line: String) -> AutoEqEntry? {
        let chars = Array(line)
        // Name: from after "- [" to the first "](".
        var i = 3
        var nameEnd: Int?
        while i + 1 < chars.count {
            if chars[i] == "]" && chars[i + 1] == "(" { nameEnd = i; break }
            i += 1
        }
        guard let ne = nameEnd else { return nil }
        let name = unescapeMarkdown(String(chars[3..<ne]))
        // Link target. Real names contain unbalanced parentheses ("… on-off-off)", "… (Type E
        // eartips"), so anchor on the last ") by " (or a final ")"), and only fall back to
        // balanced scanning when neither exists.
        let targetStart = ne + 2
        let rest = String(chars[targetStart...])
        let targetEnd: Int
        if let r = rest.range(of: ") by ", options: .backwards) {
            targetEnd = targetStart + rest.distance(from: rest.startIndex, to: r.lowerBound)
        } else if rest.hasSuffix(")") {
            targetEnd = chars.count - 1
        } else {
            var j = targetStart, depth = 1
            while j < chars.count {
                if chars[j] == "(" { depth += 1 } else if chars[j] == ")" { depth -= 1; if depth == 0 { break } }
                j += 1
            }
            guard depth == 0 else { return nil }
            targetEnd = j
        }
        guard targetEnd >= targetStart else { return nil }
        var target = String(chars[targetStart..<targetEnd]).trimmingCharacters(in: .whitespaces)
        if target.hasPrefix("<") && target.hasSuffix(">") { target = String(target.dropFirst().dropLast()) }
        if target.hasPrefix("./") { target.removeFirst(2) }
        if target.hasPrefix("/") || target.contains("://") { return nil }
        let rawParts = target.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var parts: [String] = []
        for p in rawParts {
            guard let d = p.removingPercentEncoding else { return nil }
            parts.append(d)
        }
        return AutoEqEntry(name: name, pathComponents: parts)
    }

    private static func unescapeMarkdown(_ s: String) -> String {
        guard s.contains("\\") else { return s }
        var out = ""
        var escape = false
        for c in s {
            if escape { out.append(c); escape = false } else if c == "\\" { escape = true } else { out.append(c) }
        }
        return out
    }
}
