import Foundation

/// Configuration for `AutoEqCatalog`.
///
/// AutoEq's code is MIT, but its measurement data and results carry no licence, so MonitorPower
/// never bundles them: everything is fetched on demand from GitHub raw at a pinned commit and
/// cached locally, and every created profile carries attribution (`AutoEqAttribution`).
public struct AutoEqConfiguration: Sendable {
    /// Which commit of the AutoEq repo to read.
    public enum CommitSelection: Sendable, Equatable {
        /// A fixed commit SHA (7–40 hex characters). Reproducible; needs no GitHub API call.
        case pinned(String)
        /// The head of `branch`, resolved to a SHA through the unauthenticated GitHub API
        /// (60 requests/hour; the resolution is cached for `latestResolutionMaxAge` and revalidated
        /// with `If-None-Match`, which GitHub does not count against the limit).
        case latest(branch: String)
    }

    /// Commit verified on 2026-11-29 (results/INDEX.md: 8 850 entries, 6 033 models).
    public static let defaultPinnedCommit = "7ae0f56d53074872b028649617a22bbb4232feb7"

    /// `~/Library/Caches/MonitorPower/AutoEq/` (not created until something is cached).
    public static var defaultCacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("MonitorPower", isDirectory: true)
            .appendingPathComponent("AutoEq", isDirectory: true)
    }

    /// `owner/name` on GitHub.
    public var repository: String
    public var commit: CommitSelection
    /// Base for file downloads (`<base>/<repository>/<sha>/results/…`).
    public var rawBaseURL: URL
    /// Base for the GitHub REST API (only used for `.latest`).
    public var apiBaseURL: URL
    /// Base for human-facing links in attribution (`<base>/<repository>/tree/<sha>/results/…`).
    public var webBaseURL: URL
    /// Where the parsed index and downloaded result files are cached.
    public var cacheDirectory: URL
    /// Default ordering of multiple measurements of one model.
    public var sourcePreference: AutoEqSourcePreference
    /// How long a `.latest` → SHA resolution is reused before asking GitHub again.
    public var latestResolutionMaxAge: TimeInterval

    public init(repository: String = "jaakkopasanen/AutoEq",
                commit: CommitSelection = .pinned(AutoEqConfiguration.defaultPinnedCommit),
                rawBaseURL: URL = URL(string: "https://raw.githubusercontent.com")!,
                apiBaseURL: URL = URL(string: "https://api.github.com")!,
                webBaseURL: URL = URL(string: "https://github.com")!,
                cacheDirectory: URL = AutoEqConfiguration.defaultCacheDirectory,
                sourcePreference: AutoEqSourcePreference = .default,
                latestResolutionMaxAge: TimeInterval = 6 * 3600) {
        self.repository = repository; self.commit = commit; self.rawBaseURL = rawBaseURL
        self.apiBaseURL = apiBaseURL; self.webBaseURL = webBaseURL; self.cacheDirectory = cacheDirectory
        self.sourcePreference = sourcePreference; self.latestResolutionMaxAge = latestResolutionMaxAge
    }
}

/// A loaded, searchable AutoEq results index at one commit.
public struct AutoEqIndex: Sendable {
    /// Where this index came from.
    public enum Origin: Sendable, Equatable {
        /// Downloaded just now.
        case network
        /// Read from the disk cache for the requested commit.
        case cache
        /// The network failed (`reason`); this is the most recently cached index, which may be at a
        /// different commit than requested.
        case staleCache(reason: String)
    }

    /// Commit SHA the entries (and every result fetched through them) belong to.
    public let commit: String
    /// When the index was downloaded from GitHub.
    public let fetchedAt: Date
    public let origin: Origin
    /// Every result in index order.
    public let entries: [AutoEqEntry]
    /// List lines the parser could not read (0 for a healthy index).
    public let skippedLines: Int
    private let engine: AutoEqSearchEngine

    public init(commit: String, fetchedAt: Date, entries: [AutoEqEntry], skippedLines: Int = 0,
                origin: Origin = .cache, preference: AutoEqSourcePreference = .default) {
        self.commit = commit; self.fetchedAt = fetchedAt; self.entries = entries
        self.skippedLines = skippedLines; self.origin = origin
        engine = AutoEqSearchEngine(entries: entries, preference: preference)
    }

    /// All models (entries grouped by normalised name), alphabetical.
    public var models: [AutoEqModel] { engine.models }

    /// Resolves a model name to one entry in a single call (T20).
    ///
    /// The name matches when exactly one model matches it exactly (ignoring case, accents, spacing
    /// and punctuation) → `.exact`, or when the search has a single hit → `.unique`. Several
    /// candidates → `.ambiguous` (best first); none → `.notFound`. `source` picks the measurer
    /// (case-insensitive; default: the model's preferred entry); a model without it gives
    /// `.sourceUnavailable`. `formFactor` filters as in `search`.
    public func resolve(modelName: String, source: String? = nil, formFactor: AutoEqFormFactor? = nil,
                        candidateLimit: Int = 10) -> AutoEqResolution {
        let hits = search(modelName, formFactor: formFactor, limit: max(2, candidateLimit))
        guard !hits.isEmpty else { return .notFound }
        let exact = hits.filter { $0.match == .exact }
        let chosen: AutoEqModel, isExact: Bool
        if exact.count == 1 { chosen = exact[0].model; isExact = true }
        else if hits.count == 1 { chosen = hits[0].model; isExact = false }
        else { return .ambiguous((exact.count > 1 ? exact : hits).map(\.model)) }
        var entry = chosen.preferred
        if let source {
            guard let e = chosen.entries.first(where: { $0.source.compare(source, options: .caseInsensitive) == .orderedSame }) else {
                return .sourceUnavailable(model: chosen, requested: source)
            }
            entry = e
        }
        return isExact ? .exact(entry, model: chosen) : .unique(entry, model: chosen)
    }

    /// Fuzzy search by model name. Case, accents, spacing and punctuation are ignored; results are
    /// ranked exact > prefix > word-prefix > substring > fuzzy, then shorter names, then models with
    /// more measurements. `formFactor` keeps only matching measurements. Empty query → `[]`.
    public func search(_ query: String, formFactor: AutoEqFormFactor? = nil, limit: Int = 50) -> [AutoEqSearchResult] {
        engine.search(query, formFactor: formFactor, limit: limit)
    }
}

/// Outcome of `AutoEqIndex.resolve(modelName:source:formFactor:candidateLimit:)`.
public enum AutoEqResolution: Sendable, Equatable {
    /// Exactly one model has this exact name; `entry` is its preferred (or requested-source) entry.
    case exact(AutoEqEntry, model: AutoEqModel)
    /// Not an exact name, but the only search hit.
    case unique(AutoEqEntry, model: AutoEqModel)
    /// Several models match; the candidates, best first.
    case ambiguous([AutoEqModel])
    /// No model matches.
    case notFound
    /// The model was found but has no measurement by the requested source.
    case sourceUnavailable(model: AutoEqModel, requested: String)

    /// The resolved entry for `.exact` / `.unique`, else nil.
    public var entry: AutoEqEntry? {
        switch self {
        case .exact(let e, _), .unique(let e, _): e
        default: nil
        }
    }
}

/// A fetched AutoEq profile with the warnings `fetchProfile` drops.
public struct AutoEqProfileFetch: Sendable {
    /// The profile (`AutoEqResult.makeProfile`).
    public var profile: Profile
    /// Non-fatal notes: codec warnings, missing/unreadable measurement CSV.
    public var warnings: [String]
    /// The full result (texts, curves, attribution).
    public var result: AutoEqResult
}

/// Fetches, caches and searches AutoEq's published headphone results and turns one into a `Profile`.
///
/// Typical use:
///
///     let catalog = AutoEqCatalog()
///     let index = try await catalog.loadIndex()          // network once, then cache
///     let hit = index.search("hd600").first!
///     let profile = try await catalog.fetchProfile(for: hit.model.preferred, in: index)
///
/// Offline behaviour: `loadIndex` serves the cached index for the configured commit without any
/// network access; if the network is needed and fails, it falls back to the most recent cached index
/// (`origin == .staleCache`). Result files are immutable at a commit, so a cached file is never
/// re-downloaded.
public actor AutoEqCatalog {
    public nonisolated let configuration: AutoEqConfiguration
    private let transport: AutoEqTransport
    private let now: @Sendable () -> Date
    private let cache: AutoEqDiskCache
    private var memoryIndex: AutoEqIndex?

    public init(configuration: AutoEqConfiguration = AutoEqConfiguration(),
                transport: AutoEqTransport = URLSessionAutoEqTransport(),
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.configuration = configuration
        self.transport = transport
        self.now = now
        cache = AutoEqDiskCache(directory: configuration.cacheDirectory)
    }

    // MARK: Commit resolution

    /// SHA of the head of `branch` via `GET /repos/<repo>/commits/<branch>` (no authentication).
    /// A resolution younger than `latestResolutionMaxAge` is reused without a request; otherwise
    /// the cached ETag is sent so an unchanged head costs no rate-limit quota. On network/rate-limit
    /// failure a previously resolved SHA (of any age) is returned if one exists.
    public func resolveLatestCommit(branch: String = "master", forceRefresh: Bool = false) async throws -> String {
        let cached = cache.readLatest(repository: configuration.repository, branch: branch)
        if !forceRefresh, let cached, now().timeIntervalSince(cached.resolvedAt) < configuration.latestResolutionMaxAge {
            return cached.sha
        }
        let url = URL(string: configuration.apiBaseURL.absoluteString.trimmingSuffix("/") + "/repos/"
                      + Self.encodeRepository(configuration.repository) + "/commits/" + Self.percentEncode(branch))!
        var headers = ["Accept": "application/vnd.github.sha", "X-GitHub-Api-Version": "2022-11-28"]
        if let etag = cached?.etag { headers["If-None-Match"] = etag }
        do {
            let response = try await get(url, headers: headers, allowNotModified: true)
            if response.statusCode == 304, let cached {
                try? cache.writeLatest(.init(sha: cached.sha, resolvedAt: now(), etag: cached.etag),
                                       repository: configuration.repository, branch: branch)
                return cached.sha
            }
            let text = String(decoding: response.body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let sha = try Self.validatedCommit(text.lowercased())
            try? cache.writeLatest(.init(sha: sha, resolvedAt: now(), etag: response.header("etag")),
                                   repository: configuration.repository, branch: branch)
            return sha
        } catch let error as AutoEqError where error.isConnectivityProblem {
            if let cached { return cached.sha }
            throw error
        }
    }

    // MARK: Index

    /// The searchable index for the configured commit.
    ///
    /// - `.pinned`: cache for that SHA if present (no network), else download `results/INDEX.md`.
    /// - `.latest`: resolve the SHA (see `resolveLatestCommit`), then as above.
    /// - `forceReload`: re-download even when cached.
    ///
    /// When the network is needed but unavailable (offline, rate-limited, 5xx) the most recently
    /// cached index of any commit is returned with `origin == .staleCache`; with no cache at all
    /// `AutoEqError.noCachedIndex` is thrown. A 404 (bad commit) is thrown, not masked.
    public func loadIndex(forceReload: Bool = false) async throws -> AutoEqIndex {
        let sha: String
        do {
            switch configuration.commit {
            case .pinned(let s): sha = try Self.validatedCommit(s)
            case .latest(let branch): sha = try await resolveLatestCommit(branch: branch)
            }
        } catch let error as AutoEqError where error.isConnectivityProblem {
            return try staleFallback(error)
        }
        if !forceReload {
            if let m = memoryIndex, m.commit == sha { return m }
            if let stored = cache.readIndex(commit: sha) {
                let index = makeIndex(stored, origin: .cache)
                memoryIndex = index
                return index
            }
        }
        let url = rawURL(commit: sha, pathComponents: ["results", "INDEX.md"])
        let body: Data
        do {
            body = try await get(url).body
        } catch let error as AutoEqError where error.isConnectivityProblem {
            return try staleFallback(error)
        }
        let parsed = try AutoEqIndexParser.parse(Self.decodeText(body))
        let stored = AutoEqDiskCache.StoredIndex(formatVersion: AutoEqDiskCache.StoredIndex.currentFormat,
                                                 repository: configuration.repository, commit: sha,
                                                 fetchedAt: now(), sourceURL: url.absoluteString,
                                                 skippedLines: parsed.skippedLines, entries: parsed.entries)
        try? cache.writeIndex(stored)
        let index = makeIndex(stored, origin: .network)
        memoryIndex = index
        return index
    }

    /// The index for the configured pinned commit (or, for `.latest`, the most recent cached one)
    /// from disk only — never touches the network. Nil when nothing is cached.
    public func cachedIndex() -> AutoEqIndex? {
        if case .pinned(let s) = configuration.commit, let sha = try? Self.validatedCommit(s),
           let stored = cache.readIndex(commit: sha) {
            return makeIndex(stored, origin: .cache)
        }
        if case .latest = configuration.commit, let stored = cache.mostRecentIndex() {
            return makeIndex(stored, origin: .cache)
        }
        return nil
    }

    private func staleFallback(_ error: AutoEqError) throws -> AutoEqIndex {
        guard let stored = cache.mostRecentIndex() else {
            throw AutoEqError.noCachedIndex(underlying: error.errorDescription ?? "\(error)")
        }
        let index = makeIndex(stored, origin: .staleCache(reason: error.errorDescription ?? "\(error)"))
        memoryIndex = index
        return index
    }

    private func makeIndex(_ s: AutoEqDiskCache.StoredIndex, origin: AutoEqIndex.Origin) -> AutoEqIndex {
        AutoEqIndex(commit: s.commit, fetchedAt: s.fetchedAt, entries: s.entries, skippedLines: s.skippedLines,
                    origin: origin, preference: configuration.sourcePreference)
    }

    // MARK: Results

    /// Downloads (or reads from cache) `<Model> ParametricEQ.txt` and, if `includeMeasurement`,
    /// `<Model>.csv` for `entry` at `commit`, and parses them. A missing or unreadable CSV is not
    /// fatal: the result then has no curves and a warning.
    public func fetchResult(for entry: AutoEqEntry, commit: String, includeMeasurement: Bool = true) async throws -> AutoEqResult {
        let sha = try Self.validatedCommit(commit)
        let peqName = "\(entry.fileStem) ParametricEQ.txt"
        let (imported, peqText): (ImportedEQ, String) = try await parsedFile(entry: entry, commit: sha, name: peqName) { data in
            let text = Self.decodeText(data)
            do {
                return (try EqualizerAPOCodec.parse(text), text)
            } catch {
                throw AutoEqError.malformedResult(file: peqName,
                                                  reason: (error as? LocalizedError)?.errorDescription ?? "\(error)")
            }
        }
        var warnings = imported.warnings.map(\.description)
        var curves: AutoEqMeasurementCurves?
        if includeMeasurement {
            let csvName = "\(entry.fileStem).csv"
            do {
                curves = try await parsedFile(entry: entry, commit: sha, name: csvName) { data in
                    try AutoEqMeasurementCurves.parse(Self.decodeText(data), fileName: csvName)
                }
            } catch {
                warnings.append("Measurement curves unavailable (\(csvName)): "
                                + ((error as? LocalizedError)?.errorDescription ?? "\(error)"))
            }
        }
        let attribution = AutoEqAttribution(
            model: entry.name, source: entry.source, rig: entry.rig, formFactor: entry.formFactor,
            repository: configuration.repository, commit: sha,
            pageURL: webURL(commit: sha, entry: entry).absoluteString,
            parametricEQURL: rawURL(commit: sha, entry: entry, file: peqName).absoluteString,
            retrievedAt: now())
        return AutoEqResult(entry: entry, commit: sha, parametricEQText: peqText,
                            imported: imported, curves: curves, attribution: attribution, warnings: warnings)
    }

    /// `fetchResult` + `AutoEqResult.makeProfile()` using the index's commit. Discards the
    /// result's warnings; use ``fetchProfileWithWarnings(for:in:includeMeasurement:name:)`` to keep them.
    public func fetchProfile(for entry: AutoEqEntry, in index: AutoEqIndex, includeMeasurement: Bool = true) async throws -> Profile {
        try await fetchResult(for: entry, commit: index.commit, includeMeasurement: includeMeasurement).makeProfile(now: now())
    }

    /// Like ``fetchProfile(for:in:includeMeasurement:)`` but also returns the non-fatal warnings
    /// (codec notes, missing measurement CSV) and the full result.
    public func fetchProfileWithWarnings(for entry: AutoEqEntry, in index: AutoEqIndex,
                                         includeMeasurement: Bool = true,
                                         name: String? = nil) async throws -> AutoEqProfileFetch {
        let result = try await fetchResult(for: entry, commit: index.commit, includeMeasurement: includeMeasurement)
        return AutoEqProfileFetch(profile: result.makeProfile(name: name, now: now()), warnings: result.warnings,
                                  result: result)
    }

    /// Cached-or-downloaded file, parsed by `parse`. Only content that parses is cached; a cached
    /// copy that no longer parses is discarded and downloaded again.
    private func parsedFile<T>(entry: AutoEqEntry, commit: String, name: String,
                               parse: (Data) throws -> T) async throws -> T {
        let components = ["results"] + entry.pathComponents + [name]
        guard components.allSatisfy(AutoEqEntry.isSafeComponent) else {
            throw AutoEqError.malformedIndex(reason: "unsafe path for \(entry.relativePath)")
        }
        if let data = cache.readFile(commit: commit, pathComponents: components), let value = try? parse(data) {
            return value
        }
        let data = try await get(rawURL(commit: commit, pathComponents: components)).body
        let value = try parse(data)
        try? cache.writeFile(data, commit: commit, pathComponents: components)
        return value
    }

    // MARK: URLs

    /// Raw download URL for a result file, e.g. `…/<sha>/results/oratory1990/over-ear/Sennheiser%20HD%20600/Sennheiser%20HD%20600%20ParametricEQ.txt`.
    public nonisolated func rawURL(commit: String, entry: AutoEqEntry, file: String) -> URL {
        rawURL(commit: commit, pathComponents: ["results"] + entry.pathComponents + [file])
    }

    /// Raw URL of `pathComponents` (each percent-encoded so only RFC 3986 unreserved characters
    /// stay literal: spaces, `(`, `)`, `&`, `+`, `'`, `,`, `#`, `?` and non-ASCII are all escaped).
    public nonisolated func rawURL(commit: String, pathComponents: [String]) -> URL {
        let path = ([commit] + pathComponents).map(Self.percentEncode).joined(separator: "/")
        return URL(string: configuration.rawBaseURL.absoluteString.trimmingSuffix("/") + "/"
                   + Self.encodeRepository(configuration.repository) + "/" + path)!
    }

    /// Human-facing GitHub page of the result directory (for attribution links).
    public nonisolated func webURL(commit: String, entry: AutoEqEntry) -> URL {
        let path = (["tree", commit, "results"] + entry.pathComponents).map(Self.percentEncode).joined(separator: "/")
        return URL(string: configuration.webBaseURL.absoluteString.trimmingSuffix("/") + "/"
                   + Self.encodeRepository(configuration.repository) + "/" + path)!
    }

    private static let unreserved: CharacterSet = {
        var s = CharacterSet()
        s.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return s
    }()

    static func percentEncode(_ component: String) -> String {
        component.addingPercentEncoding(withAllowedCharacters: unreserved) ?? component
    }

    private static func encodeRepository(_ repo: String) -> String {
        repo.split(separator: "/").map { percentEncode(String($0)) }.joined(separator: "/")
    }

    // MARK: HTTP

    private func get(_ url: URL, headers: [String: String] = [:], allowNotModified: Bool = false) async throws -> AutoEqHTTPResponse {
        let response: AutoEqHTTPResponse
        do {
            response = try await transport.send(AutoEqHTTPRequest(url: url, headers: headers))
        } catch let e as AutoEqError {
            throw e
        } catch {
            throw AutoEqError.network(reason: (error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
        switch response.statusCode {
        case 200..<300: return response
        case 304 where allowNotModified: return response
        case 404: throw AutoEqError.notFound(url: url)
        case 429: throw AutoEqError.rateLimited(resetAt: Self.resetDate(response, now: now()))
        case 403 where response.header("x-ratelimit-remaining") == "0" || response.header("retry-after") != nil:
            throw AutoEqError.rateLimited(resetAt: Self.resetDate(response, now: now()))
        default: throw AutoEqError.httpStatus(code: response.statusCode, url: url)
        }
    }

    private static func resetDate(_ r: AutoEqHTTPResponse, now: Date) -> Date? {
        if let s = r.header("x-ratelimit-reset"), let t = TimeInterval(s) { return Date(timeIntervalSince1970: t) }
        if let s = r.header("retry-after"), let t = TimeInterval(s) { return now.addingTimeInterval(t) }
        return nil
    }

    // MARK: Helpers

    /// Lower-cases and checks a commit SHA (7–40 hex digits).
    public static func validatedCommit(_ s: String) throws -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard (7...40).contains(t.count), t.allSatisfy({ $0.isHexDigit && $0.isASCII }) else {
            throw AutoEqError.invalidCommit(s)
        }
        return t
    }

    static func decodeText(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8) {
            return s.hasPrefix("\u{FEFF}") ? String(s.dropFirst()) : s
        }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }
}

extension String {
    fileprivate func trimmingSuffix(_ s: String) -> String {
        var r = self
        while r.hasSuffix(s) { r.removeLast(s.count) }
        return r
    }
}
