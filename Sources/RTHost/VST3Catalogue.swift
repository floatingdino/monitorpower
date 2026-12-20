import Foundation

/// A `.vst3` bundle (or one of its classes) that was skipped, and why.
public struct VST3ScanIssue: Codable, Sendable, Equatable, Identifiable {
    /// Bundle path.
    public var path: String
    /// Bundle file name without extension.
    public var name: String
    public var reason: String
    public var id: String { path }
}

/// A plug-in that is refused until the user allows it again (see ``VST3Catalogue``).
public struct VST3QuarantineEntry: Codable, Sendable, Equatable, Identifiable {
    /// ``PluginIdentifier/stringValue``.
    public var plugin: String
    public var name: String
    public var reason: String
    public var date: Date
    public var id: String { plugin }
}

/// Installed VST3 effects (S04), found without ever running plug-in code in this process.
///
/// **Scanning.** Every `.vst3` bundle under the search directories is handed to the `rtvst3scan` helper
/// (`rtvst3scan scan <bundle>`), one process per bundle with a time limit. A bundle that crashes, hangs or fails
/// there becomes a ``VST3ScanIssue`` with the reason; the host is unaffected. Results are cached on disk per
/// bundle and reused until the bundle's modification date changes, so a normal launch runs no plug-in code.
///
/// **Probing.** Before a class is first instantiated in the app it is instantiated, set up and rendered once in
/// the helper (`rtvst3scan probe`). A crash or hang there quarantines the plug-in instead of crashing the app.
/// A passed probe is cached with the bundle's modification date.
///
/// **Quarantine.** A plug-in is quarantined when its probe crashed or hung, or when Roomtone itself died while
/// loading, preparing or opening the editor of that plug-in (detected on the next launch from an in-flight marker).
/// A quarantined plug-in is not loaded: its slot is kept as unavailable with the reason and its saved state, and
/// audio keeps running without it. ``clearQuarantine(for:)`` (the app's "Allow again") lifts it.
///
/// VST3 plug-ins run **inside Roomtone's process** (there is no system service like the Audio Unit hosting
/// service to isolate them), so the helper and the quarantine reduce, but cannot remove, the risk that a plug-in
/// crashes the app. See docs/host.md.
public final class VST3Catalogue: @unchecked Sendable {

    public struct Configuration: Sendable {
        /// Folders searched (recursively) for `.vst3` bundles; earlier folders win on duplicate class IDs.
        public var searchDirectories: [URL]
        /// Scan cache (JSON). nil = memory only.
        public var cacheURL: URL?
        /// Quarantine and in-flight markers (JSON). nil = memory only.
        public var quarantineURL: URL?
        /// The `rtvst3scan` executable. nil = scanning and loading are unavailable (reported, never a crash).
        public var helperURL: URL?
        /// Per-bundle scan limit, seconds.
        public var scanTimeout: TimeInterval
        /// Per-class probe limit, seconds.
        public var probeTimeout: TimeInterval

        public init(searchDirectories: [URL], cacheURL: URL?, quarantineURL: URL?, helperURL: URL?,
                    scanTimeout: TimeInterval = 30, probeTimeout: TimeInterval = 30) {
            self.searchDirectories = searchDirectories; self.cacheURL = cacheURL; self.quarantineURL = quarantineURL
            self.helperURL = helperURL; self.scanTimeout = scanTimeout; self.probeTimeout = probeTimeout
        }

        /// `~/Library/Audio/Plug-Ins/VST3`, `/Library/Audio/Plug-Ins/VST3`, then `$RT_VST3_PATH` (colon-separated);
        /// cache in `~/Library/Caches/Roomtone`, quarantine in `~/Library/Application Support/Roomtone`.
        public static var standard: Configuration {
            let fm = FileManager.default
            var dirs = [fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Audio/Plug-Ins/VST3", isDirectory: true),
                        URL(fileURLWithPath: "/Library/Audio/Plug-Ins/VST3", isDirectory: true)]
            if let extra = ProcessInfo.processInfo.environment["RT_VST3_PATH"] {
                dirs += extra.split(separator: ":").map { URL(fileURLWithPath: String($0), isDirectory: true) }
            }
            let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Roomtone", isDirectory: true)
            let support = (fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support"))
                .appendingPathComponent("Roomtone", isDirectory: true)
            return Configuration(searchDirectories: dirs, cacheURL: caches.appendingPathComponent("VST3Catalogue.json"),
                                 quarantineURL: support.appendingPathComponent("vst3-quarantine.json"),
                                 helperURL: locateHelper())
        }
    }

    /// Name of the helper executable.
    public static let helperName = "rtvst3scan"

    /// `$RT_VST3_HELPER`, else `rtvst3scan` next to the running executable (the app bundle's `Contents/MacOS`, or
    /// SwiftPM's build folder for the command-line tools), else next to the loaded test bundle.
    public static func locateHelper() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let env = ProcessInfo.processInfo.environment["RT_VST3_HELPER"], !env.isEmpty { candidates.append(URL(fileURLWithPath: env)) }
        if let exe = Bundle.main.executableURL { candidates.append(exe.deletingLastPathComponent().appendingPathComponent(helperName)) }
        for b in Bundle.allBundles where b.bundlePath.hasSuffix(".xctest") {
            candidates.append(b.bundleURL.deletingLastPathComponent().appendingPathComponent(helperName))
        }
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    private static let sharedLock = NSLock()
    private static var _shared: VST3Catalogue?
    /// The catalogue ``PluginSlot/load(_:policy:timeout:slotID:)`` uses for VST3 identifiers.
    public static var shared: VST3Catalogue {
        get { sharedLock.withLock { if _shared == nil { _shared = VST3Catalogue(configuration: .standard) }; return _shared! } }
        set { sharedLock.withLock { _shared = newValue } }
    }

    public let configuration: Configuration
    private let lock = NSLock()
    private let scanGate = NSLock()
    private var cache: CacheFile
    private var quarantine: QuarantineFile

    // MARK: Persistence models

    struct CachedBundle: Codable {
        var modified: Double
        var plugins: [PluginDescriptor]
        var issue: String?
        /// Class IDs that passed the probe at `modified`.
        var probed: [String]
    }

    struct CacheFile: Codable {
        var version = 1
        var bundles: [String: CachedBundle] = [:]
        /// Bundle paths in search order (so duplicates resolve the same way every time).
        var order: [String] = []
    }

    struct InFlight: Codable {
        var plugin: String
        var name: String
        var activity: String
        var pid: Int32
        var date: Date
    }

    struct QuarantineFile: Codable {
        var version = 1
        var quarantined: [String: VST3QuarantineEntry] = [:]
        var inFlight: [String: InFlight] = [:]
    }

    public init(configuration: Configuration) {
        self.configuration = configuration
        cache = Self.read(CacheFile.self, configuration.cacheURL) ?? CacheFile()
        if cache.version != 1 { cache = CacheFile() }
        quarantine = Self.read(QuarantineFile.self, configuration.quarantineURL) ?? QuarantineFile()
        adoptCrashedInFlight()
    }

    private static func read<T: Decodable>(_ type: T.Type, _ url: URL?) -> T? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(type, from: data)
    }

    private static func write<T: Encodable>(_ value: T, _ url: URL?) {
        guard let url else { return }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? enc.encode(value).write(to: url, options: .atomic)
    }

    // MARK: Listing

    /// VST3 effects from the cache (memory, loaded from disk at init). Never scans and never runs plug-in code.
    public func plugins() -> [PluginDescriptor] {
        let c = lock.withLock { cache }
        var seen = Set<PluginIdentifier>()
        var out: [PluginDescriptor] = []
        for path in c.order {
            for d in c.bundles[path]?.plugins ?? [] where seen.insert(d.identifier).inserted { out.append(d) }
        }
        return out.sorted { ($0.manufacturerName.lowercased(), $0.name.lowercased()) < ($1.manufacturerName.lowercased(), $1.name.lowercased()) }
    }

    /// Bundles skipped by the last scan (from the cache).
    public func issues() -> [VST3ScanIssue] {
        let c = lock.withLock { cache }
        return c.order.compactMap { path in
            c.bundles[path]?.issue.map { VST3ScanIssue(path: path, name: Self.bundleName(path), reason: $0) }
        }
    }

    /// True once a scan has run (now or in an earlier launch whose cache was loaded).
    public var hasScanned: Bool { lock.withLock { scannedThisSession || !cache.order.isEmpty } }
    private var scannedThisSession = false

    public func descriptor(for id: PluginIdentifier) -> PluginDescriptor? { plugins().first { $0.identifier == id } }

    static func bundleName(_ path: String) -> String { URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }

    /// `.vst3` bundles under the search directories, in search order.
    public func bundlePaths() -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        var seen = Set<String>()
        for dir in configuration.searchDirectories {
            guard let e = fm.enumerator(at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                                        options: [.skipsHiddenFiles]) else { continue }
            var found: [String] = []
            for case let url as URL in e where url.pathExtension.lowercased() == "vst3" {
                e.skipDescendants()
                found.append(url.resolvingSymlinksInPath().path)
            }
            for p in found.sorted() where seen.insert(p).inserted { out.append(p) }
        }
        return out
    }

    static func modificationStamp(_ path: String) -> Double {
        let fm = FileManager.default
        // The executable folder changes when the plug-in is updated; the bundle folder itself may not.
        let stamps = [path, path + "/Contents", path + "/Contents/MacOS"].compactMap {
            (try? fm.attributesOfItem(atPath: $0)[.modificationDate] as? Date)?.timeIntervalSince1970
        }
        return stamps.max() ?? 0
    }

    // MARK: Scanning

    /// Scan the search directories (blocking; **not on the main thread**: each new or changed bundle starts a
    /// helper process). Unchanged bundles come from the cache unless `force` is set.
    @discardableResult
    public func scan(force: Bool = false) -> (plugins: [PluginDescriptor], issues: [VST3ScanIssue]) {
        scanGate.lock(); defer { scanGate.unlock() }
        let paths = bundlePaths()
        let old = lock.withLock { cache }
        var next = CacheFile()
        next.order = paths
        for path in paths {
            let stamp = Self.modificationStamp(path)
            if !force, let c = old.bundles[path], c.modified == stamp {
                next.bundles[path] = c
                continue
            }
            next.bundles[path] = scanBundle(path, stamp: stamp)
        }
        lock.withLock { cache = next; scannedThisSession = true }
        Self.write(next, configuration.cacheURL)
        return (plugins(), issues())
    }

    private func scanBundle(_ path: String, stamp: Double) -> CachedBundle {
        guard let helper = configuration.helperURL else {
            return CachedBundle(modified: stamp, plugins: [], issue: "the VST3 scan helper (rtvst3scan) is missing", probed: [])
        }
        switch Self.runHelper(helper, ["scan", path], timeout: configuration.scanTimeout) {
        case let .failure(reason):
            return CachedBundle(modified: stamp, plugins: [], issue: reason.description, probed: [])
        case let .success(json):
            let factoryVendor = json["vendor"] as? String ?? ""
            var out: [PluginDescriptor] = []
            for c in json["classes"] as? [[String: Any]] ?? [] {
                guard c["isAudioEffect"] as? Bool == true, let uid = c["uid"] as? String,
                      let id = PluginIdentifier(vst3ClassID: uid) else { continue }
                let vendor = (c["vendor"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (factoryVendor.isEmpty ? "Unknown" : factoryVendor)
                let subs = (c["subCategories"] as? [String] ?? []).filter { $0 != "Fx" }
                out.append(PluginDescriptor(
                    identifier: id, name: c["name"] as? String ?? Self.bundleName(path), manufacturerName: vendor,
                    version: Self.packVersion(c["version"] as? String ?? ""), componentFlags: 0, isV3: false,
                    isSandboxSafe: false, canLoadInProcess: true, canLoadOutOfProcess: false, hasCustomView: true,
                    tags: subs, typeName: "VST3 Effect", bundlePath: path))
            }
            return CachedBundle(modified: stamp, plugins: out,
                                issue: out.isEmpty ? "no effect classes (instrument or controller only)" : nil, probed: [])
        }
    }

    /// "1.2.3" → `0x00010203` (missing or non-numeric parts are 0).
    static func packVersion(_ s: String) -> UInt32 {
        let parts = s.split(separator: ".").prefix(3).map { UInt32($0.prefix { $0.isNumber }) ?? 0 }
        let p = parts + [UInt32](repeating: 0, count: 3 - parts.count)
        return (min(p[0], 0xffff) << 16) | (min(p[1], 0xff) << 8) | min(p[2], 0xff)
    }

    // MARK: Probing

    /// Instantiate, set up and render the class once in the helper process. Throws
    /// ``PluginHostError/loadingRefused(_:_:)`` when the plug-in is quarantined or the probe crashed or hung (which
    /// quarantines it), ``PluginHostError/instantiationFailed(_:_:)`` when it failed cleanly. Blocking; not on the
    /// main thread. A pass is remembered until the bundle changes.
    public func probe(_ d: PluginDescriptor) throws {
        let id = d.identifier
        guard let uid = id.vst3ClassID, let path = d.bundlePath else { throw PluginHostError.pluginNotInstalled(id) }
        if let q = quarantineEntry(for: id) { throw PluginHostError.loadingRefused(id, q.reason) }
        let stamp = Self.modificationStamp(path)
        if lock.withLock({ cache.bundles[path].map { $0.modified == stamp && $0.probed.contains(uid) } ?? false }) { return }
        guard let helper = configuration.helperURL else {
            throw PluginHostError.loadingRefused(id, "the VST3 helper (rtvst3scan) is missing, so the plug-in cannot be checked safely")
        }
        switch Self.runHelper(helper, ["probe", path, uid], timeout: configuration.probeTimeout) {
        case let .failure(reason):
            switch reason {
            case .crashed, .timedOut:
                let text = "\(d.name) \(reason.description) during Roomtone's safety check, so it was not loaded"
                setQuarantine(id, name: d.name, reason: text)
                throw PluginHostError.loadingRefused(id, text)
            case .reported, .unusable:
                throw PluginHostError.instantiationFailed(id, reason.description)
            }
        case .success:
            lock.withLock {
                guard var c = cache.bundles[path], c.modified == stamp else { return }
                if !c.probed.contains(uid) { c.probed.append(uid) }
                cache.bundles[path] = c
            }
            Self.write(lock.withLock { cache }, configuration.cacheURL)
        }
    }

    // MARK: Quarantine

    public func quarantineEntry(for id: PluginIdentifier) -> VST3QuarantineEntry? {
        lock.withLock { quarantine.quarantined[id.stringValue] }
    }

    /// Everything currently refused.
    public func quarantined() -> [VST3QuarantineEntry] {
        lock.withLock { quarantine.quarantined.values.sorted { $0.name.lowercased() < $1.name.lowercased() } }
    }

    func setQuarantine(_ id: PluginIdentifier, name: String, reason: String) {
        let q = lock.withLock { () -> QuarantineFile in
            quarantine.quarantined[id.stringValue] = VST3QuarantineEntry(plugin: id.stringValue, name: name, reason: reason, date: Date())
            return quarantine
        }
        Self.write(q, configuration.quarantineURL)
    }

    /// Allow a quarantined plug-in again (it is probed afresh on the next load).
    public func clearQuarantine(for id: PluginIdentifier) {
        let (q, c) = lock.withLock { () -> (QuarantineFile, CacheFile) in
            quarantine.quarantined[id.stringValue] = nil
            if let uid = id.vst3ClassID {
                for (path, var b) in cache.bundles where b.probed.contains(uid) {
                    b.probed.removeAll { $0 == uid }
                    cache.bundles[path] = b
                }
            }
            return (quarantine, cache)
        }
        Self.write(q, configuration.quarantineURL)
        Self.write(c, configuration.cacheURL)
    }

    /// Mark the start of something that runs plug-in code in this process ("loading", "preparing", "opening the
    /// editor of"). If the process dies before ``endRisky(_:)``, the next launch quarantines the plug-in.
    func beginRisky(_ id: PluginIdentifier, name: String, activity: String) -> String {
        let token = UUID().uuidString
        let q = lock.withLock { () -> QuarantineFile in
            quarantine.inFlight[token] = InFlight(plugin: id.stringValue, name: name, activity: activity,
                                                  pid: ProcessInfo.processInfo.processIdentifier, date: Date())
            return quarantine
        }
        Self.write(q, configuration.quarantineURL)
        return token
    }

    func endRisky(_ token: String) {
        let q = lock.withLock { () -> QuarantineFile in
            quarantine.inFlight[token] = nil
            return quarantine
        }
        Self.write(q, configuration.quarantineURL)
    }

    /// In-flight markers left by a process that no longer exists become quarantine entries.
    private func adoptCrashedInFlight() {
        var changed = false
        let me = ProcessInfo.processInfo.processIdentifier
        for (token, f) in quarantine.inFlight {
            if f.pid == me { continue }
            if kill(f.pid, 0) == 0 || errno == EPERM { continue }   // another Roomtone process, still running
            quarantine.inFlight[token] = nil
            quarantine.quarantined[f.plugin] = VST3QuarantineEntry(
                plugin: f.plugin, name: f.name,
                reason: "Roomtone quit unexpectedly while \(f.activity) \(f.name), so it is switched off until you allow it again",
                date: f.date)
            changed = true
        }
        if changed { Self.write(quarantine, configuration.quarantineURL) }
    }

    // MARK: Helper process

    enum HelperFailure: Error, CustomStringConvertible {
        case crashed(signal: Int32)
        case timedOut(TimeInterval)
        /// The helper ran and said no (`"ok": false`).
        case reported(String)
        /// The helper could not be run or gave no answer.
        case unusable(String)

        var description: String {
            switch self {
            case let .crashed(signal): return "crashed (signal \(signal))"
            case let .timedOut(t): return "did not respond within \(Int(t)) s"
            case let .reported(m): return m
            case let .unusable(m): return m
            }
        }
    }

    static let resultPrefix = "RTVST3-RESULT:"

    /// Run the helper and parse its one-line JSON answer. Kills it after `timeout`.
    static func runHelper(_ helper: URL, _ arguments: [String], timeout: TimeInterval) -> Result<[String: Any], HelperFailure> {
        let process = Process()
        process.executableURL = helper
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return .failure(.unusable("could not start \(helper.lastPathComponent): \(error.localizedDescription)")) }
        // Drain stdout while the helper runs so a chatty plug-in cannot fill the pipe and stall it.
        let collected = Collected()
        let reader = DispatchQueue(label: "rt.vst3.helper.read")
        let readDone = DispatchSemaphore(value: 0)
        reader.async {
            collected.data = pipe.fileHandleForReading.readDataToEndOfFile()
            readDone.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if done.wait(timeout: .now() + 2) == .timedOut { kill(process.processIdentifier, SIGKILL); done.wait() }
            _ = readDone.wait(timeout: .now() + 2)
            return .failure(.timedOut(timeout))
        }
        _ = readDone.wait(timeout: .now() + 5)
        if process.terminationReason == .uncaughtSignal { return .failure(.crashed(signal: process.terminationStatus)) }
        let text = String(decoding: collected.data, as: UTF8.self)
        guard let line = text.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix(resultPrefix) }),
              let json = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(resultPrefix.count).utf8)) as? [String: Any] else {
            return .failure(.unusable("the scan helper gave no answer (exit status \(process.terminationStatus))"))
        }
        if json["ok"] as? Bool == true { return .success(json) }
        return .failure(.reported(json["error"] as? String ?? "failed"))
    }

    private final class Collected: @unchecked Sendable { var data = Data() }
}
