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

/// Errors of ``TargetLibrary`` operations on user targets (T48).
public enum TargetLibraryError: Error, Equatable, LocalizedError {
    case notFound(id: String)
    /// The target is the active target of these profiles; switch them to another target first.
    case inUse(id: String, name: String, profiles: [String])

    public var errorDescription: String? {
        switch self {
        case .notFound(let id): return "The target “\(id)” is not in the library."
        case .inUse(_, let name, let profiles):
            let list = profiles.map { "“\($0)”" }.joined(separator: ", ")
            return "“\(name)” is the target of \(profiles.count == 1 ? "the profile" : "the profiles") \(list). Switch "
                + (profiles.count == 1 ? "it" : "them") + " to another target first."
        }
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
        // T48: a file exported from the target editor comes back as an editable user target with its exact nodes.
        if let text = try? String(contentsOf: url, encoding: .utf8), text.contains("# mp-node:") {
            let t = try EditableTarget.parse(text)
            let header = text.split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? ""
            let prefix = "# MonitorPower custom target:"
            let name = header.hasPrefix(prefix) ? String(header.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                : url.deletingPathExtension().lastPathComponent
            return try saveUserTarget(t, name: name)
        }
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

    // MARK: User targets (T48)

    /// Id prefix of targets made in the target editor (`user.<8 hex>`; stable across renames).
    public static let userTargetIDPrefix = "user."

    /// True for a target made in the target editor (it reopens with its own nodes).
    public func isEditorTarget(id: String) -> Bool { curve(id: id)?.editorData != nil && !isBuiltIn(id: id) }

    /// A new, unused user target id.
    public func newUserTargetID() -> String {
        while true {
            let id = Self.userTargetIDPrefix + UUID().uuidString.prefix(8).lowercased()
            if curve(id: id) == nil { return id }
        }
    }

    /// A display name not used by any target: `base`, else `base 2`, `base 3`, …
    public func uniqueName(_ base: String, excluding id: String? = nil) -> String {
        let taken = Set(all.filter { $0.id != id }.map { $0.displayName.lowercased() })
        let b = base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Custom target" : base.trimmingCharacters(in: .whitespacesAndNewlines)
        if !taken.contains(b.lowercased()) { return b }
        var n = 2
        while taken.contains("\(b) \(n)".lowercased()) { n += 1 }
        return "\(b) \(n)"
    }

    /// The editable form of target `id` (its own nodes when made in the editor, else resampled and simplified).
    public func editableTarget(id: String) -> EditableTarget? { curve(id: id).map { EditableTarget(curve: $0) } }

    /// Saves an edited target as a named user target and returns it. `id` nil creates a new target (new stable id);
    /// an existing user target id is overwritten in place (same id, so profiles keep referring to it). Built-in ids
    /// are refused. Throws ``EditableTargetError`` for an invalid target.
    @discardableResult
    public func saveUserTarget(_ target: EditableTarget, name: String, id: String? = nil, sourceID: String? = nil,
                               sourceName: String? = nil) throws -> TargetCurve {
        if let id, isBuiltIn(id: id) { throw TargetRegistryError.builtInConflict(id: id) }
        let previous = id.flatMap { self.curve(id: $0) }?.editorData
        let made = try target.targetCurve(id: id ?? newUserTargetID(), displayName: uniqueName(name, excluding: id),
                                          sourceID: sourceID ?? previous?.sourceID, sourceName: sourceName ?? previous?.sourceName)
        try save(made)
        return made
    }

    /// Renames a custom target (the id stays).
    @discardableResult
    public func rename(id: String, to name: String) throws -> TargetCurve {
        guard !isBuiltIn(id: id) else { throw TargetRegistryError.builtInConflict(id: id) }
        guard var c = curve(id: id) else { throw TargetLibraryError.notFound(id: id) }
        c.displayName = uniqueName(name, excluding: id)
        try save(c)
        return c
    }

    /// Duplicates any target (built-in, imported or user) as a new user target named `name` (default "<name> copy").
    @discardableResult
    public func duplicate(id: String, name: String? = nil) throws -> TargetCurve {
        guard let c = curve(id: id) else { throw TargetLibraryError.notFound(id: id) }
        let source = c.editorData.map { ($0.sourceID, $0.sourceName) } ?? (c.id, c.displayName)
        return try saveUserTarget(EditableTarget(curve: c), name: name ?? "\(c.displayName) copy",
                                  sourceID: source.0, sourceName: source.1)
    }

    /// CSV/text of target `id` in the format the target import reads (see `EditableTarget.csv(name:)`).
    public func exportCSV(id: String) throws -> String {
        guard let c = curve(id: id) else { throw TargetLibraryError.notFound(id: id) }
        return EditableTarget(curve: c).csv(name: c.displayName)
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
