import Foundation

/// Errors thrown by `MeasurementHistoryStore`.
public enum MeasurementHistoryError: Error, Equatable, LocalizedError {
    case entryNotFound(String)
    case ambiguous(String)
    case unreadable(url: URL, message: String)

    public var errorDescription: String? {
        switch self {
        case .entryNotFound(let r): return "No history entry “\(r)”"
        case .ambiguous(let r): return "“\(r)” matches more than one history entry; use more of the id"
        case .unreadable(let url, let m): return "Cannot read \(url.lastPathComponent): \(m)"
        }
    }
}

/// JSON-file store of measurement history (T37), next to the profile store.
///
/// Layout under `directory` (the app's support directory / `mpcal --store`):
/// - `History/<uuid>.json` — one `MeasurementHistoryEntry` per file;
/// - `History/retired.json` — curve (snapshot) ids of deleted or pruned entries, so the profile migration never
///   brings them back.
///
/// **Cap / prune policy.** At most `maxEntriesPerOutput` (default 50) entries per output (`HistoryOutput.key`). Saving
/// an entry that takes its output over the cap removes that output's oldest entries for good (they are small derived
/// files, not recordings; the profiles keep their own snapshots). A user's *delete* goes through the trash handler
/// (the Trash by default) unless `permanently` is set.
///
/// **Migration.** `migrate(profiles:assignments:)` adds an entry (origin `.profile`) for every measured profile's
/// stored snapshots that no entry holds yet and that were not retired. It only reads profiles, never rewrites them,
/// and is idempotent, so callers may run it on every load.
///
/// Writes are atomic; one instance serialises its own operations with a lock. Nothing is created by `init`.
public final class MeasurementHistoryStore: @unchecked Sendable {
    public static let defaultMaxEntriesPerOutput = 50
    public static let directoryName = "History"

    /// Root (support) directory.
    public let directory: URL
    public let maxEntriesPerOutput: Int
    public var historyDirectory: URL { directory.appendingPathComponent(Self.directoryName, isDirectory: true) }
    var retiredURL: URL { historyDirectory.appendingPathComponent("retired.json") }

    private let lock = NSRecursiveLock()
    private let now: @Sendable () -> Date
    private let trash: ProfileStore.TrashHandler

    /// - Parameters:
    ///   - directory: the support directory (the `ProfileStore` directory). Tests must pass a temp directory.
    ///   - trash: how `delete` disposes of an entry unless `permanently` (default: the user's Trash). Tests inject one.
    public init(directory: URL = ProfileStore.defaultDirectory, maxEntriesPerOutput: Int = MeasurementHistoryStore.defaultMaxEntriesPerOutput,
                now: @escaping @Sendable () -> Date = { Date() }, trash: @escaping ProfileStore.TrashHandler = ProfileStore.systemTrash) {
        self.directory = directory
        self.maxEntriesPerOutput = max(1, maxEntriesPerOutput)
        self.now = now
        self.trash = trash
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    public func url(for id: UUID) -> URL { historyDirectory.appendingPathComponent("\(id.uuidString).json") }

    // MARK: Reading

    /// Every readable entry, newest first. Unreadable files are skipped and reported.
    public func loadAll() -> (entries: [MeasurementHistoryEntry], issues: [LoadIssue]) {
        locked {
            guard let urls = try? FileManager.default.contentsOfDirectory(at: historyDirectory, includingPropertiesForKeys: nil,
                                                                          options: [.skipsHiddenFiles]) else { return ([], []) }
            var out: [MeasurementHistoryEntry] = [], issues: [LoadIssue] = [], seen = Set<UUID>()
            for u in urls where u.pathExtension.lowercased() == "json" && UUID(uuidString: u.deletingPathExtension().lastPathComponent) != nil {
                do {
                    let e = try ProfileJSON.decoder().decode(MeasurementHistoryEntry.self, from: Data(contentsOf: u))
                    guard seen.insert(e.id).inserted else {
                        issues.append(LoadIssue(url: u, message: "duplicate history id \(e.id); skipped")); continue
                    }
                    out.append(e)
                } catch {
                    issues.append(LoadIssue(url: u, message: ProfileStore.describe(error)))
                }
            }
            return (Self.sorted(out), issues)
        }
    }

    /// Newest first, ties by id.
    static func sorted(_ es: [MeasurementHistoryEntry]) -> [MeasurementHistoryEntry] {
        es.sorted { ($0.date, $0.id.uuidString) > ($1.date, $1.id.uuidString) }
    }

    /// The entries of one output (`HistoryOutput.key`), newest first.
    public func entries(forOutputKey key: String) -> [MeasurementHistoryEntry] {
        loadAll().entries.filter { $0.output.key == key }
    }

    public func load(id: UUID) throws -> MeasurementHistoryEntry {
        try locked {
            let u = url(for: id)
            guard FileManager.default.fileExists(atPath: u.path) else { throw MeasurementHistoryError.entryNotFound(id.uuidString) }
            do { return try ProfileJSON.decoder().decode(MeasurementHistoryEntry.self, from: Data(contentsOf: u)) } catch {
                throw MeasurementHistoryError.unreadable(url: u, message: ProfileStore.describe(error))
            }
        }
    }

    /// Finds an entry by full id, unique id prefix (case-insensitive), or `latest` (the newest entry overall).
    public func resolve(_ ref: String) throws -> MeasurementHistoryEntry {
        let all = loadAll().entries
        let r = ref.trimmingCharacters(in: .whitespaces)
        if r.lowercased() == "latest" {
            guard let e = all.first else { throw MeasurementHistoryError.entryNotFound(ref) }
            return e
        }
        if let id = UUID(uuidString: r), let e = all.first(where: { $0.id == id }) { return e }
        let matches = all.filter { $0.id.uuidString.lowercased().hasPrefix(r.lowercased()) }
        guard !r.isEmpty, let first = matches.first else { throw MeasurementHistoryError.entryNotFound(ref) }
        guard matches.count == 1 else { throw MeasurementHistoryError.ambiguous(ref) }
        return first
    }

    // MARK: Writing

    /// Saves `entry` atomically, then prunes its output to `maxEntriesPerOutput`. Returns the ids pruned.
    @discardableResult
    public func save(_ entry: MeasurementHistoryEntry) throws -> [UUID] {
        try locked {
            try FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
            try ProfileJSON.encoder().encode(entry).write(to: url(for: entry.id), options: .atomic)
            return try prune(outputKey: entry.output.key)
        }
    }

    /// Deletes an entry: to the Trash via the trash handler, or for good when `permanently`. Its curve ids are retired
    /// so the profile migration does not re-create it.
    public func delete(id: UUID, permanently: Bool = false) throws {
        try locked {
            let u = url(for: id)
            guard FileManager.default.fileExists(atPath: u.path) else { throw MeasurementHistoryError.entryNotFound(id.uuidString) }
            let curveIDs = (try? load(id: id))?.curves.map(\.id) ?? []
            if permanently { try FileManager.default.removeItem(at: u) } else { try trash(u) }
            try retire(curveIDs)
        }
    }

    /// Applies the cap to one output (or every output when `outputKey` is nil): its oldest entries beyond
    /// `maxEntriesPerOutput` are removed permanently. Returns the removed ids.
    @discardableResult
    public func prune(outputKey: String? = nil) throws -> [UUID] {
        try locked {
            let all = loadAll().entries
            var removed: [UUID] = [], retiredCurves: [UUID] = []
            let groups = Dictionary(grouping: all.filter { outputKey == nil || $0.output.key == outputKey }, by: { $0.output.key })
            for (_, es) in groups where es.count > maxEntriesPerOutput {
                for e in Self.sorted(es).dropFirst(maxEntriesPerOutput) {
                    try? FileManager.default.removeItem(at: url(for: e.id))
                    removed.append(e.id); retiredCurves += e.curves.map(\.id)
                }
            }
            if !retiredCurves.isEmpty { try retire(retiredCurves) }
            return removed
        }
    }

    // MARK: Migration

    /// Adds an entry for each measured profile whose stored snapshots no entry holds yet (and that weren't retired).
    /// The output is the profile's first assignment rule (default-pair rules first), else `.unknown`. Profiles are
    /// only read. Returns the entries added.
    @discardableResult
    public func migrate(profiles: [Profile], assignments: AssignmentTable) throws -> [MeasurementHistoryEntry] {
        try locked {
            let existing = loadAll().entries
            var known = Set(existing.flatMap { $0.curves.map(\.id) })
            known.formUnion(loadRetired())
            var added: [MeasurementHistoryEntry] = []
            for p in profiles where p.source == .measured && !p.measurements.isEmpty {
                let ids = p.measurements.map(\.id)
                guard !ids.contains(where: known.contains) else { continue }
                let rules = assignments.assignments.filter { $0.profileID == p.id }
                let rule = rules.first { $0.match.pair == nil } ?? rules.first
                let output = rule.map { HistoryOutput(match: $0.match) } ?? .unknown
                let e = MeasurementHistoryEntry(profile: p, output: output, origin: .profile)
                try FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
                try ProfileJSON.encoder().encode(e).write(to: url(for: e.id), options: .atomic)
                known.formUnion(ids)
                added.append(e)
            }
            if !added.isEmpty { _ = try prune() }
            return added
        }
    }

    // MARK: Retired ids

    private struct Retired: Codable { var schemaVersion = 1; var curveIDs: [UUID] }

    func loadRetired() -> Set<UUID> {
        guard let d = try? Data(contentsOf: retiredURL), let r = try? ProfileJSON.decoder().decode(Retired.self, from: d) else { return [] }
        return Set(r.curveIDs)
    }

    private func retire(_ ids: [UUID]) throws {
        guard !ids.isEmpty else { return }
        var set = loadRetired()
        set.formUnion(ids)
        try FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
        let sorted = set.sorted { $0.uuidString < $1.uuidString }
        try ProfileJSON.encoder().encode(Retired(curveIDs: sorted)).write(to: retiredURL, options: .atomic)
    }
}
