import ArgumentParser
import Foundation
import MPCore
import MPCurves
import MPProfile

/// Options every leaf command accepts.
struct GlobalOptions: ParsableArguments {
    @Flag(name: .long, help: "Print machine-readable JSON on stdout (notes and warnings go to stderr).")
    var json = false

    @Option(name: .long, help: ArgumentHelp(
        "Store directory for profiles, assignments and imported targets.",
        discussion: "Default: $\(CalContext.storeEnvironmentVariable) if set, else ~/Library/Application Support/MonitorPower.",
        valueName: "dir"))
    var store: String?
}

/// Resolved per-invocation environment: store locations.
struct CalContext {
    /// Environment variable that overrides the default store directory.
    static let storeEnvironmentVariable = "MPCAL_STORE"

    let storeDirectory: URL

    init(global: GlobalOptions, environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let s = global.store, !s.isEmpty {
            storeDirectory = URL(fileURLWithPath: (s as NSString).expandingTildeInPath, isDirectory: true)
        } else if let e = environment[Self.storeEnvironmentVariable], !e.isEmpty {
            storeDirectory = URL(fileURLWithPath: (e as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            storeDirectory = ProfileStore.defaultDirectory
        }
    }

    var profileStore: ProfileStore { ProfileStore(directory: storeDirectory, trash: MPCalEnvironment.trash) }
    var targets: TargetLibrary { TargetLibrary(directory: storeDirectory.appendingPathComponent("Targets", isDirectory: true)) }
}

/// Built-in targets plus user-imported targets persisted as JSON files (`<store>/Targets/<id>.json`).
struct TargetLibrary {
    let directory: URL

    /// Registry with built-ins and every readable imported target; unreadable files are reported.
    func load() -> (registry: TargetRegistry, issues: [String]) {
        var reg = TargetRegistry()
        var issues: [String] = []
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles]) else { return (reg, []) }
        for url in urls.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            do {
                let curve = try CalJSON.decoder().decode(TargetCurve.self, from: Data(contentsOf: url))
                try reg.register(curve)
            } catch {
                issues.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return (reg, issues)
    }

    /// File that holds an imported target.
    func url(for id: String) -> URL {
        let safe = id.map { c -> Character in
            c.isLetter || c.isNumber || c == "." || c == "-" || c == "_" ? c : "_"
        }
        return directory.appendingPathComponent(String(safe) + ".json")
    }

    /// Persists an imported target (replacing an earlier import with the same id).
    func save(_ curve: TargetCurve) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try CalJSON.encoder().encode(curve).write(to: url(for: curve.id), options: .atomic)
    }

    /// Resolves `ref` as a target id (built-in or imported) or, failing that, as a target file
    /// (CSV / REW / AutoEq) to load ad hoc.
    func resolve(_ ref: String) throws -> TargetCurve {
        let (reg, _) = load()
        if let c = reg.curve(id: ref) { return c }
        let path = (ref as NSString).expandingTildeInPath
        if FileManager.default.fileExists(atPath: path) {
            do { return try TargetCurve.load(contentsOf: URL(fileURLWithPath: path)) } catch {
                throw CLIError.failure("Cannot read target file \(ref): \(error.localizedDescription)", code: "parse-error")
            }
        }
        if let retired = TargetCurve.retiredBuiltIns[ref] {
            throw CLIError.notFound("\(retired.name) (\"\(ref)\") is no longer built in. Use \(retired.replacement), "
                + "or import the curve with `mpcal targets import <file>`.")
        }
        let ids = reg.all.map(\.id).joined(separator: ", ")
        throw CLIError.notFound("No target with id \"\(ref)\" and no such file. Known ids: \(ids)")
    }
}

/// Parses `lo:hi` frequency bands (e.g. `100:10000`, `100:10k`).
struct FrequencyBand: ExpressibleByArgument, Equatable, CustomStringConvertible {
    var low: Double
    var high: Double

    init(low: Double, high: Double) { self.low = low; self.high = high }

    init?(argument: String) {
        let parts = argument.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let lo = Self.parseHz(String(parts[0])), let hi = Self.parseHz(String(parts[1])),
              lo > 0, hi > lo else { return nil }
        low = lo; high = hi
    }

    static func parseHz(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces).lowercased()
        if t.hasSuffix("k"), let v = Double(t.dropLast()) { return v * 1000 }
        return Double(t)
    }

    var range: ClosedRange<Double> { low...high }
    var description: String { "\(Fmt.hz(low)):\(Fmt.hz(high))" }
}

/// Reads a file path argument relative to the current directory, expanding `~`.
func fileURL(_ path: String) -> URL {
    URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
}
