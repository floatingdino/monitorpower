import Foundation
import MPCore
import MPCurves

/// Built-in targets, loaded without tripping MPCurves' resource accessor inside the .app.
///
/// MPCurves' SwiftPM-generated `Bundle.module` only looks next to `Bundle.main.bundleURL` (the .app
/// root, which code signing forbids putting anything in) and at an absolute build path. Touching
/// `TargetCurve.builtIns`, `.harmanOverEar2018` or `.harmanInEar2019` inside a relocated .app would
/// therefore hit its `preconditionFailure`. This loader never touches those statics when running
/// from an app bundle: it reads the same CSVs from `Contents/Resources/MonitorPower_MPCurves.bundle`
/// (where scripts/bundle.sh copies it). Outside an app bundle (swift run, tests) the statics are fine.
public enum BuiltInTargets {
    static let resourceBundleName = "MonitorPower_MPCurves.bundle"

    /// Locations checked for the MPCurves resource bundle, most specific first.
    static func candidateResourceBundles() -> [URL] {
        var urls: [URL] = []
        if let r = Bundle.main.resourceURL { urls.append(r.appendingPathComponent(resourceBundleName)) }
        urls.append(Bundle.main.bundleURL.appendingPathComponent(resourceBundleName))
        if let exe = Bundle.main.executableURL?.deletingLastPathComponent() {
            urls.append(exe.appendingPathComponent(resourceBundleName))
        }
        return urls
    }

    /// All built-in targets in picker order. Headphone targets are skipped (with `problem` set) if
    /// their data can't be found inside an app bundle.
    public static func load() -> (targets: [TargetCurve], problem: String?) {
        var out: [TargetCurve] = [.flat, .harmanInRoom, .bk1974, .xCurve]
        let insideApp = Bundle.main.bundleURL.pathExtension == "app"
        let fm = FileManager.default
        if let bundle = candidateResourceBundles().first(where: { fm.fileExists(atPath: $0.appendingPathComponent("harman-over-ear-2018.csv").path) }) {
            do {
                out.append(try tabulated(bundle, "harman-over-ear-2018", id: "headphone.harman-oe-2018",
                                         name: "Harman over-ear 2018", category: .headphoneOverEar,
                                         description: "Harman's 2018 over-ear headphone target, normalised to 0 dB at 1 kHz."))
                out.append(try tabulated(bundle, "harman-in-ear-2019", id: "headphone.harman-ie-2019",
                                         name: "Harman in-ear 2019", category: .headphoneInEar,
                                         description: "Harman's 2019 in-ear target, normalised to 0 dB at 1 kHz."))
                return (out, nil)
            } catch {
                return (out, "Built-in headphone targets unreadable: \(error)")
            }
        }
        if !insideApp {
            out.append(.harmanOverEar2018)
            out.append(.harmanInEar2019)
            return (out, nil)
        }
        return (out, "Built-in headphone targets missing from the app bundle (\(resourceBundleName)).")
    }

    private static func tabulated(_ bundle: URL, _ file: String, id: String, name: String,
                                  category: TargetCategory, description: String) throws -> TargetCurve {
        let table = try ResponseFileParser.parse(contentsOf: bundle.appendingPathComponent("\(file).csv"))
        return TargetCurve(
            id: id, displayName: name, category: category, description: description,
            attribution: "Harman International (Olive, Welti et al.). Data: AutoEq targets, © Jaakko Pasanen, MIT License.",
            shape: .tabulated(FrequencyResponse(frequencies: table.response.frequencies, magnitudeDB: table.response.magnitudeDB)))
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
