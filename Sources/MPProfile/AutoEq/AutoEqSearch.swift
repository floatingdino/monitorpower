import Foundation

/// Order in which measurements of the same model are offered (first = default pick).
///
/// Sources named in `order` come first, in that order; all others follow in index order. Within
/// one source, index order is kept (AutoEq lists its preferred rig first).
///
/// **Default** (`.default`): oratory1990, crinacle, Rtings, Super Review, HypetheSonics,
/// Innerfidelity, Headphone.com Legacy, then everything else. Rationale: oratory1990 is AutoEq's
/// own first choice and measures on a GRAS 43AG-class (Harman-compatible) rig with a consistent
/// method; crinacle has the largest catalogue on GRAS/711 couplers; Rtings and Super Review measure
/// many consumer models on standard rigs (HMS II.3 / B&K 5128); HypetheSonics uses GRAS RA0045;
/// Innerfidelity and Headphone.com are older but carefully compensated archives. Hobbyist sources
/// (various couplers, less documentation) come after. This matches the order AutoEq itself uses in
/// `results/INDEX.md` for the top sources, while promoting the rig-documented commercial labs.
public struct AutoEqSourcePreference: Sendable, Equatable, Codable {
    /// Preferred source names, most preferred first (compared case-insensitively).
    public var order: [String]

    public init(order: [String]) { self.order = order }

    public static let `default` = AutoEqSourcePreference(order: [
        "oratory1990", "crinacle", "Rtings", "Super Review", "HypetheSonics",
        "Innerfidelity", "Headphone.com Legacy",
    ])

    /// Keep AutoEq's own index order for everything.
    public static let indexOrder = AutoEqSourcePreference(order: [])

    /// Rank of `source` (lower is better); unlisted sources share `order.count`.
    public func rank(of source: String) -> Int {
        let s = source.lowercased()
        return order.firstIndex { $0.lowercased() == s } ?? order.count
    }
}

/// One headphone model: every index entry whose name normalises to the same key, best first.
public struct AutoEqModel: Sendable, Identifiable, Equatable {
    /// Normalised grouping key (folded tokens separated by spaces).
    public var id: String
    /// Display name (from the preferred entry).
    public var name: String
    /// All measurements of this model, ordered by `AutoEqSourcePreference`; never empty.
    public var entries: [AutoEqEntry]

    /// The default measurement to use.
    public var preferred: AutoEqEntry { entries[0] }
    /// Distinct sources, in preference order.
    public var sources: [String] {
        var seen = Set<String>(); return entries.map(\.source).filter { seen.insert($0).inserted }
    }
}

/// How a model matched a query; higher is better.
public enum AutoEqMatchKind: Int, Comparable, Sendable, CaseIterable {
    /// Every query word is within a small edit distance of a word start (typo tolerance).
    case fuzzy
    /// Every query word occurs somewhere in the name.
    case substring
    /// Every query word starts a word (or letter/digit run) of the name, e.g. `hd600` → `Sennheiser HD 600`.
    case wordPrefix
    /// The name starts with the query.
    case prefix
    /// The name equals the query (ignoring case, accents, spacing and punctuation).
    case exact

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// A search hit.
public struct AutoEqSearchResult: Sendable, Equatable {
    public var model: AutoEqModel
    public var match: AutoEqMatchKind
}

/// Case-, diacritic- and punctuation-insensitive text keys used for grouping and search.
enum AutoEqText {
    /// Scalars the Foundation folding leaves alone but users type without the mark.
    private static let extraFolds: [Character: String] = [
        "ø": "o", "æ": "ae", "œ": "oe", "ß": "ss", "ł": "l", "đ": "d", "ð": "d", "þ": "th", "ı": "i",
    ]

    /// Lower-cased alphanumeric words of `s` after case/diacritic/width folding.
    static func words(_ s: String) -> [[Unicode.Scalar]] {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                               locale: Locale(identifier: "en_US_POSIX")).lowercased()
        var words: [[Unicode.Scalar]] = []
        var cur: [Unicode.Scalar] = []
        func flush() { if !cur.isEmpty { words.append(cur); cur = [] } }
        for ch in folded {
            if let rep = extraFolds[ch] { cur.append(contentsOf: rep.unicodeScalars); continue }
            for u in ch.unicodeScalars {
                let p = u.properties
                if p.generalCategory == .format || p.generalCategory == .nonspacingMark { continue }
                if p.isAlphabetic || p.numericType != nil { cur.append(u) } else { flush() }
            }
        }
        flush()
        return words
    }

    static func groupKey(_ s: String) -> String {
        words(s).map { String(String.UnicodeScalarView($0)) }.joined(separator: " ")
    }
}

/// Pre-normalised name: all words concatenated (as scalar values), offsets where words (and
/// letter↔digit runs) begin, and a 64-bit character-presence mask used to skip hopeless fuzzy checks.
struct AutoEqSearchKey: Sendable {
    let compact: [UInt32]
    let boundaries: [Int]
    let mask: UInt64

    init(_ name: String) {
        var compact: [UInt32] = []
        var boundaries: [Int] = []
        for w in AutoEqText.words(name) {
            for (k, u) in w.enumerated() {
                if k == 0 { boundaries.append(compact.count) } else if Self.isDigit(u) != Self.isDigit(w[k - 1]) {
                    boundaries.append(compact.count)
                }
                compact.append(u.value)
            }
        }
        self.compact = compact; self.boundaries = boundaries
        mask = compact.reduce(0) { $0 | Self.bit($1) }
    }

    static func isDigit(_ u: Unicode.Scalar) -> Bool { u.properties.numericType != nil }
    static func bit(_ v: UInt32) -> UInt64 { 1 << UInt64(v % 64) }

    func hasPrefix(_ q: [UInt32], at start: Int) -> Bool {
        guard start + q.count <= compact.count else { return false }
        for k in 0..<q.count where compact[start + k] != q[k] { return false }
        return true
    }

    func contains(_ q: [UInt32]) -> Bool {
        guard !q.isEmpty, q.count <= compact.count else { return q.isEmpty }
        for s in 0...(compact.count - q.count) where compact[s] == q[0] && hasPrefix(q, at: s) { return true }
        return false
    }

    /// Smallest optimal-string-alignment distance between `q` and a prefix of `compact[start...]`
    /// whose length is within `maxDist` of `q.count`; nil when it exceeds `maxDist`.
    /// `scratch` is reused between calls to avoid allocation.
    func prefixDistance(_ q: [UInt32], at start: Int, maxDist: Int, scratch: inout [Int]) -> Int? {
        let n = q.count
        let m = min(compact.count - start, n + maxDist)
        guard n > 0, m >= max(1, n - maxDist) else { return nil }
        let w = m + 1
        if scratch.count < 3 * w { scratch = [Int](repeating: 0, count: 3 * w) }
        return compact.withUnsafeBufferPointer { c -> Int? in
            q.withUnsafeBufferPointer { qq -> Int? in
                scratch.withUnsafeMutableBufferPointer { buf -> Int? in
                    // Rows rotate through three slices: prev2, prev, cur.
                    var p2 = 0, p1 = w, cu = 2 * w
                    for j in 0...m { buf[p1 + j] = j }
                    for i in 1...n {
                        buf[cu] = i
                        var rowMin = i
                        let qi = qq[i - 1]
                        for j in 1...m {
                            let cj = c[start + j - 1]
                            var v = Swift.min(buf[p1 + j] + 1, buf[cu + j - 1] + 1, buf[p1 + j - 1] + (qi == cj ? 0 : 1))
                            if i > 1, j > 1, qi == c[start + j - 2], qq[i - 2] == cj { v = Swift.min(v, buf[p2 + j - 2] + 1) }
                            buf[cu + j] = v
                            if v < rowMin { rowMin = v }
                        }
                        if rowMin > maxDist { return nil }
                        (p2, p1, cu) = (p1, cu, p2)
                    }
                    var best = Int.max
                    for j in Swift.max(1, n - maxDist)...m { best = Swift.min(best, buf[p1 + j]) }
                    return best <= maxDist ? best : nil
                }
            }
        }
    }
}

/// Search over grouped models. Built once per index (≈ thousands of names); each query is a
/// linear scan with early-outs, well under a few milliseconds for the full AutoEq index.
struct AutoEqSearchEngine: Sendable {
    let models: [AutoEqModel]
    private let keys: [AutoEqSearchKey]

    init(entries: [AutoEqEntry], preference: AutoEqSourcePreference) {
        var order: [String] = []
        var buckets: [String: [(Int, AutoEqEntry)]] = [:]
        for (i, e) in entries.enumerated() {
            let key = AutoEqText.groupKey(e.name)
            guard !key.isEmpty else { continue }
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append((i, e))
        }
        var models: [AutoEqModel] = []
        models.reserveCapacity(order.count)
        for key in order {
            let sorted = buckets[key]!.sorted { a, b in
                let ra = preference.rank(of: a.1.source), rb = preference.rank(of: b.1.source)
                return ra != rb ? ra < rb : a.0 < b.0
            }.map(\.1)
            models.append(AutoEqModel(id: key, name: sorted[0].name, entries: sorted))
        }
        models.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        self.models = models
        keys = models.map { AutoEqSearchKey($0.name) }
    }

    /// Allowed edit distance for a query word of `length` characters.
    static func fuzzBudget(_ length: Int) -> Int { length >= 8 ? 2 : (length >= 4 ? 1 : 0) }

    func search(_ query: String, formFactor: AutoEqFormFactor?, limit: Int) -> [AutoEqSearchResult] {
        let qWords = AutoEqText.words(query)
        guard !qWords.isEmpty, limit > 0 else { return [] }
        let qWords32 = qWords.map { $0.map(\.value) }
        let qCompact = Array(qWords32.joined())
        let qMasks = qWords32.map { $0.reduce(UInt64(0)) { $0 | AutoEqSearchKey.bit($1) } }
        var scratch: [Int] = []
        var hits: [(AutoEqSearchResult, Int, Int)] = []   // + compact length and alphabetical rank for tie-breaks
        for (idx, key) in keys.enumerated() {
            guard let kind = match(qWords32, qMasks, qCompact, key, &scratch) else { continue }
            var model = models[idx]
            if let formFactor {
                model.entries = model.entries.filter { $0.formFactor == formFactor }
                if model.entries.isEmpty { continue }
                model.name = model.entries[0].name
            }
            hits.append((AutoEqSearchResult(model: model, match: kind), key.compact.count, idx))
        }
        hits.sort { a, b in
            if a.0.match != b.0.match { return a.0.match > b.0.match }
            if a.1 != b.1 { return a.1 < b.1 }
            if a.0.model.entries.count != b.0.model.entries.count {
                return a.0.model.entries.count > b.0.model.entries.count
            }
            return a.2 < b.2   // models are stored alphabetically
        }
        return hits.prefix(limit).map(\.0)
    }

    private func match(_ qWords: [[UInt32]], _ qMasks: [UInt64], _ qCompact: [UInt32], _ key: AutoEqSearchKey,
                       _ scratch: inout [Int]) -> AutoEqMatchKind? {
        if key.compact == qCompact { return .exact }
        if key.hasPrefix(qCompact, at: 0) { return .prefix }
        var worst = AutoEqMatchKind.exact
        for (wi, w) in qWords.enumerated() {
            let kind: AutoEqMatchKind
            if key.boundaries.contains(where: { key.hasPrefix(w, at: $0) }) {
                kind = .wordPrefix
            } else if key.contains(w) {
                kind = .substring
            } else {
                // Each distinct query character absent from the name costs at least one edit.
                let budget = Self.fuzzBudget(w.count)
                guard budget > 0, (qMasks[wi] & ~key.mask).nonzeroBitCount <= budget,
                      key.boundaries.contains(where: { key.prefixDistance(w, at: $0, maxDist: budget, scratch: &scratch) != nil })
                else { return nil }
                kind = .fuzzy
            }
            worst = min(worst, kind)
        }
        return worst
    }
}
