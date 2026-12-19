import Foundation

/// On-disk cache for the AutoEq catalog. Layout under the caller-supplied directory:
///
///     latest-<repo>-<branch>.json          // last "latest" → SHA resolution {sha, resolvedAt, etag}
///     commits/<sha>/index.json             // parsed index {commit, fetchedAt, sourceURL, entries…}
///     commits/<sha>/results/<source>/<rig>/<Model>/<file>   // downloaded result files, verbatim
///
/// Everything is keyed by commit SHA, so entries never go stale; deleting the directory is always
/// safe. Writes are atomic; unreadable files are treated as misses.
struct AutoEqDiskCache: Sendable {
    let directory: URL

    struct StoredIndex: Codable, Sendable {
        static let currentFormat = 1
        var formatVersion: Int
        var repository: String
        var commit: String
        var fetchedAt: Date
        var sourceURL: String
        var skippedLines: Int
        var entries: [AutoEqEntry]
    }

    struct LatestResolution: Codable, Sendable {
        var sha: String
        var resolvedAt: Date
        var etag: String?
    }

    private var commitsDirectory: URL { directory.appendingPathComponent("commits", isDirectory: true) }

    private func commitDirectory(_ sha: String) -> URL { commitsDirectory.appendingPathComponent(sha, isDirectory: true) }

    func readIndex(commit: String) -> StoredIndex? {
        let url = commitDirectory(commit).appendingPathComponent("index.json")
        guard let data = try? Data(contentsOf: url),
              let s = try? ProfileJSON.decoder().decode(StoredIndex.self, from: data),
              s.formatVersion == StoredIndex.currentFormat, s.commit == commit, !s.entries.isEmpty
        else { return nil }
        return s
    }

    func writeIndex(_ index: StoredIndex) throws {
        let dir = commitDirectory(index.commit)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try ProfileJSON.encoder().encode(index).write(to: dir.appendingPathComponent("index.json"), options: .atomic)
    }

    /// The cached index with the latest `fetchedAt`, across all commits.
    func mostRecentIndex() -> StoredIndex? {
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: commitsDirectory, includingPropertiesForKeys: nil)
        else { return nil }
        return dirs.compactMap { readIndex(commit: $0.lastPathComponent) }.max { $0.fetchedAt < $1.fetchedAt }
    }

    private func latestURL(repository: String, branch: String) -> URL {
        let safe = "\(repository)-\(branch)".map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." ? $0 : "_" }
        return directory.appendingPathComponent("latest-\(String(safe)).json")
    }

    func readLatest(repository: String, branch: String) -> LatestResolution? {
        guard let data = try? Data(contentsOf: latestURL(repository: repository, branch: branch)) else { return nil }
        return try? ProfileJSON.decoder().decode(LatestResolution.self, from: data)
    }

    func writeLatest(_ r: LatestResolution, repository: String, branch: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try ProfileJSON.encoder().encode(r).write(to: latestURL(repository: repository, branch: branch), options: .atomic)
    }

    /// `pathComponents` must already be validated with `AutoEqEntry.isSafeComponent`.
    private func fileURL(commit: String, pathComponents: [String]) -> URL {
        pathComponents.reduce(commitDirectory(commit)) { $0.appendingPathComponent($1) }
    }

    func readFile(commit: String, pathComponents: [String]) -> Data? {
        let data = try? Data(contentsOf: fileURL(commit: commit, pathComponents: pathComponents))
        return (data?.isEmpty ?? true) ? nil : data
    }

    func writeFile(_ data: Data, commit: String, pathComponents: [String]) throws {
        let url = fileURL(commit: commit, pathComponents: pathComponents)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
