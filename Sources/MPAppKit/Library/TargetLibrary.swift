import Foundation
import MPCore
import MPCurves

/// Built-in targets for the app. Thin wrapper over MPCurves' non-trapping
/// `TargetCurve.availableBuiltIns()`, which finds the bundled headphone CSVs inside a signed,
/// relocated `.app` (`Contents/Resources/MonitorPower_MPCurves.bundle`) as well as in `swift run`/tests.
public enum BuiltInTargets {
    /// All built-in targets in picker order; `problem` describes any missing tabulated target.
    public static func load() -> (targets: [TargetCurve], problem: String?) {
        let r = TargetCurve.availableBuiltIns()
        return (r.targets, r.problems.isEmpty ? nil : r.problems.joined(separator: "; "))
    }
}

/// Built-in plus imported/custom targets. Imported curves are persisted as `TargetCurve` JSON in
/// `directory` (one file per curve). Not thread-safe; owned by the main-actor app model.
public final class TargetLibrary {
    public let directory: URL
    public private(set) var registry: TargetRegistry
    public private(set) var builtInIDs: Set<String>
    /// Files that could not be loaded, and a missing-built-in note.
    public private(set) var problems: [String] = []
    private var fileNames: [String: String] = [:]   // id -> file name

    public init(directory: URL, builtIns: (targets: [TargetCurve], problem: String?) = BuiltInTargets.load()) {
        self.directory = directory
        var reg = TargetRegistry(includeBuiltIns: false)
        for t in builtIns.targets { try? reg.register(t) }
        registry = reg
        builtInIDs = Set(builtIns.targets.map(\.id))
        if let p = builtIns.problem { problems.append(p) }
        loadPersisted()
    }

    public var all: [TargetCurve] { registry.all }
    public func curve(id: String) -> TargetCurve? { registry.curve(id: id) }
    public func isBuiltIn(id: String) -> Bool { builtInIDs.contains(id) }
    public var custom: [TargetCurve] { all.filter { !isBuiltIn(id: $0.id) } }

    /// Room-category targets first, then cinema, headphones, custom (picker order within).
    public func targets(for categories: [TargetCategory]) -> [TargetCurve] {
        all.filter { categories.contains($0.category) }
    }

    private func loadPersisted() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return }
        for url in urls.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            do {
                let curve = try JSONDecoder().decode(TargetCurve.self, from: Data(contentsOf: url))
                guard !builtInIDs.contains(curve.id) else {
                    problems.append("\(url.lastPathComponent): uses a built-in id; ignored")
                    continue
                }
                try registry.register(curve)
                fileNames[curve.id] = url.lastPathComponent
            } catch {
                problems.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    /// Imports a target file (CSV / REW text / AutoEq CSV), persists it and returns it. A file with
    /// the same name as an existing custom target replaces it.
    @discardableResult
    public func importTarget(from url: URL, category: TargetCategory = .custom) throws -> TargetCurve {
        var curve = try TargetCurve.load(contentsOf: url, category: category)
        if builtInIDs.contains(curve.id) { curve.id += "-import" }
        try save(curve)
        return curve
    }

    /// Persists a custom curve (e.g. a parametric room target the user tuned).
    public func save(_ curve: TargetCurve) throws {
        guard !builtInIDs.contains(curve.id) else { throw TargetRegistryError.builtInConflict(id: curve.id) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = fileNames[curve.id] ?? Self.fileName(for: curve.id)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(curve).write(to: directory.appendingPathComponent(name), options: .atomic)
        try registry.register(curve)
        fileNames[curve.id] = name
    }

    /// Removes a custom curve; its file goes to the Trash via `trash`.
    public func remove(id: String, trash: FileTrashing) throws {
        guard !isBuiltIn(id: id) else { throw TargetRegistryError.builtInConflict(id: id) }
        if let name = fileNames[id] {
            let url = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { try trash.trash(url) }
        }
        registry.remove(id: id)
        fileNames[id] = nil
    }

    static func fileName(for id: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let safe = String(id.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return (safe.isEmpty ? "target" : safe) + ".json"
    }

    /// A custom room target from parametric controls (bass shelf + tilt on the Harman-style base).
    public static func customRoomTarget(bassShelfDB: Double, tiltDBPerOctave: Double) -> TargetCurve {
        var p = RoomTargetParameters.harmanInRoomApprox
        p.bassShelfGainDB = bassShelfDB
        p.tiltDBPerOctave = tiltDBPerOctave
        let name = "Custom room (bass \(Fmt.db(bassShelfDB, decimals: 1)), tilt \(Fmt.db(tiltDBPerOctave, decimals: 1, unit: " dB/oct")))"
        return TargetCurve.room(p, id: "room.custom", displayName: name,
                                description: "Bass shelf below 100 Hz plus a straight tilt pivoting at 1 kHz.")
    }
}
