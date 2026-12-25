import Foundation

/// A file that could not be loaded. Loading never throws for a bad file; it is skipped and
/// reported here instead.
public struct LoadIssue: Equatable, Sendable, CustomStringConvertible {
    public var url: URL
    public var message: String
    public var description: String { "\(url.lastPathComponent): \(message)" }
}

/// A change made through a `ProfileStore`. Changes made by other processes or by editing files
/// directly are not observed.
public enum ProfileStoreChange: Equatable, Sendable {
    case profileSaved(UUID)
    case profileDeleted(UUID)
    case assignmentsChanged
}

/// Errors thrown by `ProfileStore`.
public enum ProfileStoreError: Error, Equatable, LocalizedError {
    case profileNotFound(UUID)
    case unreadable(url: URL, message: String)

    public var errorDescription: String? {
        switch self {
        case .profileNotFound(let id): return "No profile with id \(id)"
        case .unreadable(let url, let m): return "Cannot read \(url.lastPathComponent): \(m)"
        }
    }
}

/// JSON-file store for profiles and device assignments.
///
/// Layout under `directory`:
/// - `Profiles/<uuid>.json` — one `Profile` per file (named by id, so renaming never moves files);
/// - `assignments.json` — the `AssignmentTable`.
///
/// All writes are atomic (write to a temporary file, then rename), so readers — including other
/// processes — see either the old or the new file, never a torn one. Operations on one store
/// instance are serialised by a lock and are safe to call from any thread. Directories are created
/// lazily on first write; nothing is touched by `init`.
///
/// Loads re-read a file only when it changed on disk (`FileStamp`), so polling is cheap and edits by other processes
/// still show up on the next load.
public final class ProfileStore: @unchecked Sendable {
    /// `~/Library/Application Support/Roomtone/`. Only computed, never created, by this property.
    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Roomtone", isDirectory: true)
    }

    /// Where the app kept its data before it was renamed from MonitorPower to Roomtone.
    public static var legacyDirectory: URL {
        defaultDirectory.deletingLastPathComponent().appendingPathComponent("MonitorPower", isDirectory: true)
    }

    /// One-time move of the pre-rename data folder to the current one. Does nothing unless `legacy`
    /// exists and `current` does not, so it never merges or overwrites. Returns true when it moved the folder.
    @discardableResult
    public static func migrateLegacyDirectoryIfNeeded(from legacy: URL = ProfileStore.legacyDirectory,
                                                      to current: URL = ProfileStore.defaultDirectory,
                                                      fileManager: FileManager = .default) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: legacy.path, isDirectory: &isDirectory), isDirectory.boolValue,
              !fileManager.fileExists(atPath: current.path) else { return false }
        do {
            try fileManager.moveItem(at: legacy, to: current)
            return true
        } catch {
            return false
        }
    }

    /// Root directory of this store.
    public let directory: URL
    /// Directory holding one JSON file per profile.
    public var profilesDirectory: URL { directory.appendingPathComponent("Profiles", isDirectory: true) }
    /// The assignments file.
    public var assignmentsURL: URL { directory.appendingPathComponent("assignments.json") }

    private let lock = NSRecursiveLock()
    private let observerLock = NSLock()
    private var observers: [UUID: @Sendable (ProfileStoreChange) -> Void] = [:]
    /// Decoded files, each valid while the file on disk keeps its stamp (guarded by `lock`).
    private var profileCache: [URL: (stamp: FileStamp, profile: Profile)] = [:]
    private var assignmentsCache: (stamp: FileStamp, table: AssignmentTable)?
    private let now: @Sendable () -> Date
    private let trash: TrashHandler

    /// Moves a file somewhere recoverable (the user's Trash by default).
    public typealias TrashHandler = @Sendable (URL) throws -> Void

    /// `FileManager.trashItem` — the default for `delete`. Tests must inject their own handler so
    /// they never touch the user's Trash.
    public static let systemTrash: TrashHandler = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    /// - Parameters:
    ///   - directory: root directory (default `defaultDirectory`). Tests must pass a temp directory.
    ///   - now: clock used for `modifiedAt`/`createdAt` stamps (injectable for tests).
    ///   - trash: how `delete` disposes of a profile file unless `permanently` is set (default:
    ///     the user's Trash via `FileManager.trashItem`). Tests must inject a closure.
    public init(directory: URL = ProfileStore.defaultDirectory, now: @escaping @Sendable () -> Date = { Date() },
                trash: @escaping TrashHandler = ProfileStore.systemTrash) {
        self.directory = directory
        self.now = now
        self.trash = trash
    }

    // MARK: Observation

    /// Registers a callback invoked (synchronously, on the mutating thread, outside the store's
    /// lock) after each change. Returns a token for `removeObserver`.
    @discardableResult
    public func addObserver(_ callback: @escaping @Sendable (ProfileStoreChange) -> Void) -> UUID {
        let token = UUID()
        observerLock.lock(); observers[token] = callback; observerLock.unlock()
        return token
    }

    /// Unregisters an observer.
    public func removeObserver(_ token: UUID) {
        observerLock.lock(); observers[token] = nil; observerLock.unlock()
    }

    /// An `AsyncStream` of changes; the observer is removed when the stream terminates.
    public func changes() -> AsyncStream<ProfileStoreChange> {
        AsyncStream { continuation in
            let token = self.addObserver { continuation.yield($0) }
            continuation.onTermination = { [weak self] _ in self?.removeObserver(token) }
        }
    }

    private func notify(_ change: ProfileStoreChange) {
        observerLock.lock(); let cbs = Array(observers.values); observerLock.unlock()
        for cb in cbs { cb(change) }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    // MARK: Profiles

    /// File URL for a profile id.
    public func url(for id: UUID) -> URL { profilesDirectory.appendingPathComponent("\(id.uuidString).json") }

    /// Loads every profile, sorted by name (then id). Unreadable/corrupt files and duplicate ids
    /// are skipped and returned in `issues`. A missing directory yields an empty result.
    public func loadAll() -> (profiles: [Profile], issues: [LoadIssue]) {
        locked {
            let fm = FileManager.default
            guard let urls = try? fm.contentsOfDirectory(at: profilesDirectory, includingPropertiesForKeys: nil,
                                                         options: [.skipsHiddenFiles]) else { return ([], []) }
            let present = Set(urls.map(\.path))
            profileCache = profileCache.filter { present.contains($0.key.path) }
            var profiles: [Profile] = [], issues: [LoadIssue] = [], seen = Set<UUID>()
            for url in urls.filter({ $0.pathExtension.lowercased() == "json" })
                .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                do {
                    let p = try cachedProfile(at: url)
                    if seen.contains(p.id) {
                        issues.append(LoadIssue(url: url, message: "duplicate profile id \(p.id); skipped"))
                        continue
                    }
                    seen.insert(p.id); profiles.append(p)
                } catch {
                    issues.append(LoadIssue(url: url, message: Self.describe(error)))
                }
            }
            profiles.sort { ($0.name.localizedLowercase, $0.id.uuidString) < ($1.name.localizedLowercase, $1.id.uuidString) }
            return (profiles, issues)
        }
    }

    /// Loads one profile by id. Throws `profileNotFound` or `unreadable`.
    public func load(id: UUID) throws -> Profile {
        try locked {
            let u = url(for: id)
            guard FileManager.default.fileExists(atPath: u.path) else { throw ProfileStoreError.profileNotFound(id) }
            do { return try cachedProfile(at: u) } catch {
                throw ProfileStoreError.unreadable(url: u, message: Self.describe(error))
            }
        }
    }

    /// Writes `profile` atomically. When `touch` is true, `modifiedAt` is set to now. Returns the
    /// profile as stored.
    @discardableResult
    public func save(_ profile: Profile, touch: Bool = true) throws -> Profile {
        var p = profile
        if touch { p.touch(now()) }
        try locked {
            try ensureDirectory(profilesDirectory)
            let data = try ProfileJSON.encoder().encode(p)
            try data.write(to: url(for: p.id), options: .atomic)
        }
        notify(.profileSaved(p.id))
        return p
    }

    /// Deletes a profile's file: moved to the Trash (recoverable) via the store's trash handler,
    /// or removed for good when `permanently` is true. When `removeAssignments` is true, references
    /// to it in the assignments file are removed too. Throws `profileNotFound` if absent, or the
    /// handler's error (nothing else changes then).
    ///
    /// Changed in T20: this used to remove the file permanently.
    public func delete(id: UUID, removeAssignments: Bool = true, permanently: Bool = false) throws {
        var assignmentsChanged = false
        try locked {
            let u = url(for: id)
            guard FileManager.default.fileExists(atPath: u.path) else { throw ProfileStoreError.profileNotFound(id) }
            if permanently { try FileManager.default.removeItem(at: u) } else { try trash(u) }
            profileCache[u] = nil
            if removeAssignments {
                let (table, _) = loadAssignments()
                var t = table
                t.removeReferences(to: id)
                if t != table { try writeAssignments(t); assignmentsChanged = true }
            }
        }
        notify(.profileDeleted(id))
        if assignmentsChanged { notify(.assignmentsChanged) }
    }

    /// Saves a copy of a profile with a new id, fresh dates and `name` (default "<name> copy").
    @discardableResult
    public func duplicate(id: UUID, name: String? = nil) throws -> Profile {
        var p = try load(id: id)
        p.id = UUID()
        p.name = name ?? "\(p.name) copy"
        p.createdAt = now().roundedToMilliseconds
        return try save(p, touch: true)
    }

    /// Renames a profile and saves it.
    @discardableResult
    public func rename(id: UUID, to name: String) throws -> Profile {
        var p = try load(id: id)
        p.name = name
        return try save(p)
    }

    // MARK: Assignments

    /// Loads the assignments file. Missing → empty table, no issue. Corrupt → empty table plus an
    /// issue (the bad file is left in place until the next write, which moves it aside).
    public func loadAssignments() -> (table: AssignmentTable, issue: LoadIssue?) {
        locked {
            let u = assignmentsURL
            guard FileManager.default.fileExists(atPath: u.path) else { assignmentsCache = nil; return (AssignmentTable(), nil) }
            let stamp = FileStamp(u)   // before the read: a write in between only costs one more read
            if let c = assignmentsCache, c.stamp == stamp { return (c.table, nil) }
            do {
                let table = try ProfileJSON.decoder().decode(AssignmentTable.self, from: Data(contentsOf: u))
                assignmentsCache = stamp.map { ($0, table) }
                return (table, nil)
            } catch {
                return (AssignmentTable(), LoadIssue(url: u, message: Self.describe(error)))
            }
        }
    }

    /// Replaces the assignments file atomically.
    public func saveAssignments(_ table: AssignmentTable) throws {
        try locked { try writeAssignments(table) }
        notify(.assignmentsChanged)
    }

    /// Load-modify-save of the assignments under the store lock. Returns the new table.
    @discardableResult
    public func updateAssignments(_ body: (inout AssignmentTable) throws -> Void) throws -> AssignmentTable {
        let t: AssignmentTable = try locked {
            var (table, _) = loadAssignments()
            try body(&table)
            try writeAssignments(table)
            return table
        }
        notify(.assignmentsChanged)
        return t
    }

    /// Resolves an output to a stored profile (nil if bypassed, unassigned, or the profile is missing/corrupt).
    public func resolveProfile(uid: String?, name: String?, dataSource: String?) -> Profile? {
        guard let id = loadAssignments().table.resolveProfileID(uid: uid, name: name, dataSource: dataSource) else { return nil }
        return try? load(id: id)
    }

    private func writeAssignments(_ table: AssignmentTable) throws {
        try ensureDirectory(directory)
        let u = assignmentsURL
        if FileManager.default.fileExists(atPath: u.path),
           (try? ProfileJSON.decoder().decode(AssignmentTable.self, from: Data(contentsOf: u))) == nil {
            // Keep a corrupt file for inspection rather than silently overwriting it.
            let stamp = Int(now().timeIntervalSince1970)
            let aside = directory.appendingPathComponent("assignments.corrupt-\(stamp).json")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: u, to: aside)
        }
        try ProfileJSON.encoder().encode(table).write(to: u, options: .atomic)
    }

    // MARK: Helpers

    private func ensureDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// `decodeProfile`, skipped while the file is unchanged. Call under `lock`.
    private func cachedProfile(at url: URL) throws -> Profile {
        let stamp = FileStamp(url)   // before the read: a write in between only costs one more read
        if let c = profileCache[url], c.stamp == stamp { return c.profile }
        profileCache[url] = nil
        let p = try Self.decodeProfile(at: url)
        if let stamp { profileCache[url] = (stamp, p) }
        return p
    }

    static func decodeProfile(at url: URL) throws -> Profile {
        let data = try Data(contentsOf: url)
        return try ProfileJSON.decoder().decode(Profile.self, from: data)
    }

    static func describe(_ error: Error) -> String {
        if let d = error as? DecodingError {
            switch d {
            case .dataCorrupted(let c): return "corrupt JSON: \(c.debugDescription)" + path(c.codingPath)
            case .keyNotFound(let k, let c): return "missing key '\(k.stringValue)'" + path(c.codingPath)
            case .typeMismatch(_, let c), .valueNotFound(_, let c): return "invalid value: \(c.debugDescription)" + path(c.codingPath)
            @unknown default: return "\(d)"
            }
        }
        return error.localizedDescription
    }

    private static func path(_ p: [CodingKey]) -> String {
        p.isEmpty ? "" : " at " + p.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".")
    }
}

/// Identity of a file's contents without reading them. The change time (which programs cannot set back, unlike the
/// modification time) moves with every write, and an atomic replace also brings a new inode.
private struct FileStamp: Equatable {
    var device: dev_t
    var inode: ino_t
    var size: off_t
    var changedSeconds: Int
    var changedNanoseconds: Int

    init?(_ url: URL) {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        device = st.st_dev; inode = st.st_ino; size = st.st_size
        changedSeconds = st.st_ctimespec.tv_sec; changedNanoseconds = st.st_ctimespec.tv_nsec
    }
}
