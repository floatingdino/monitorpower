import Foundation

/// Collects conformance outcomes and writes the machine-readable report.
///
/// Every `record` rewrites `<tmp>/MonitorPowerConformance/conformance-report.json` (+ `.md`), and,
/// when the environment variable `MP_CONFORMANCE_REPORT=<path>` is set, the JSON to `<path>` and
/// the Markdown table next to it (`<path>.md`). Rewriting on every record keeps the files complete
/// whatever subset of tests (`--filter`) runs and in whatever order.
final class ConformanceReport {
    static let shared = ConformanceReport()

    struct Note: Codable { var topic: String; var lines: [String] }

    struct Document: Codable {
        var generator = "MonitorPower T10 ConformanceTests"
        var generatedAt: String
        var outcomes: [Conformance.Outcome]
        var notes: [Note]
    }

    private var outcomes: [String: Conformance.Outcome] = [:]
    private var notes: [String: Note] = [:]
    private let lock = NSLock()

    static var defaultURL: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("MonitorPowerConformance", isDirectory: true)
            .appendingPathComponent("conformance-report.json")
    }

    func record(_ o: Conformance.Outcome) {
        lock.lock(); outcomes[o.id] = o; lock.unlock()
        print(Conformance.summary(o))
        flush()
    }

    func note(_ topic: String, _ lines: [String]) {
        lock.lock(); notes[topic] = Note(topic: topic, lines: lines); lock.unlock()
        for l in lines { print("[T10] \(topic): \(l)") }
        flush()
    }

    func flush() {
        lock.lock()
        let doc = Document(generatedAt: ISO8601DateFormatter().string(from: Date()),
                           outcomes: outcomes.values.sorted { $0.id < $1.id },
                           notes: notes.values.sorted { $0.topic < $1.topic })
        lock.unlock()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(doc) else { return }
        let md = Data(Self.markdown(doc).utf8)
        var targets = [Self.defaultURL]
        if let p = ProcessInfo.processInfo.environment["MP_CONFORMANCE_REPORT"], !p.isEmpty {
            targets.append(URL(fileURLWithPath: p))
        }
        for url in targets {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
            try? md.write(to: url.appendingPathExtension("md"), options: .atomic)
        }
    }

    static func markdown(_ doc: Document) -> String {
        func f(_ v: Double?, _ d: Int = 2) -> String { v.map { String(format: "%.\(d)f", $0) } ?? "—" }
        var s = "| Case | Verdict | Tight band rms before→after (max after) | Loose band rms before→after | Overall rms before→after | Filters | Preamp dB | Pred. rms/max | Result |\n"
        s += "|---|---|---|---|---|---|---|---|---|\n"
        for o in doc.outcomes {
            let result: String
            if o.knownIssue != nil { result = o.pass ? "PASS (unexpected!)" : "XFAIL" }
            else { result = o.pass ? (o.refused ? "PASS (refused)" : "PASS") : "FAIL" }
            let tight = o.tight.map { "\(f($0.beforeRMS))→\(f($0.afterRMS)) (\(f($0.afterMax)))" } ?? "—"
            let loose = o.loose.map { "\(f($0.beforeRMS))→\(f($0.afterRMS))" } ?? "—"
            let overall = o.overall.map { "\(f($0.beforeRMS))→\(f($0.afterRMS))" } ?? "—"
            let pred = o.predictionRMS.map { "\(f($0))/\(f(o.predictionMax))" } ?? "—"
            s += "| \(o.id) | \(o.verdict) | \(tight) | \(loose) | \(overall) | \(o.refused ? "—" : String(o.filterCount)) | \(o.refused ? "—" : f(o.preampDB)) | \(pred) | \(result) |\n"
        }
        let failing = doc.outcomes.filter { !$0.pass || $0.knownIssue != nil }
        if !failing.isEmpty {
            s += "\nReasons:\n\n"
            for o in failing {
                s += "- **\(o.id)**: " + (o.failures.isEmpty ? "(none)" : o.failures.joined(separator: "; "))
                if let k = o.knownIssue {
                    let ids = k.components(separatedBy: " | ").map { $0.components(separatedBy: " (").first ?? $0 }
                    s += " — expected failure: " + ids.joined(separator: ", ")
                }
                s += "\n"
            }
        }
        for n in doc.notes {
            s += "\n**\(n.topic)**\n\n" + n.lines.map { "    " + $0 }.joined(separator: "\n") + "\n"
        }
        return s
    }
}
