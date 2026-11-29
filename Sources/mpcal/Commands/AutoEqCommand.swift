import ArgumentParser
import Foundation
import MPProfile

/// Options shared by the AutoEq commands.
struct AutoEqOptions: ParsableArguments {
    /// Environment variable that overrides the default AutoEq cache directory.
    static let cacheEnvironmentVariable = "MPCAL_AUTOEQ_CACHE"

    @Option(name: .long, help: ArgumentHelp(
        "AutoEq download cache directory.",
        discussion: "Default: $\(AutoEqOptions.cacheEnvironmentVariable) if set, else ~/Library/Caches/MonitorPower/AutoEq.",
        valueName: "dir"))
    var cache: String?

    func cacheDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let c = cache, !c.isEmpty { return URL(fileURLWithPath: (c as NSString).expandingTildeInPath, isDirectory: true) }
        if let e = environment[Self.cacheEnvironmentVariable], !e.isEmpty {
            return URL(fileURLWithPath: (e as NSString).expandingTildeInPath, isDirectory: true)
        }
        return AutoEqConfiguration.defaultCacheDirectory
    }

    func catalog() -> AutoEqCatalog {
        AutoEqCatalog(configuration: AutoEqConfiguration(cacheDirectory: cacheDirectory()),
                      transport: MPCalEnvironment.autoEqTransportFactory())
    }
}

/// `--form-factor` values.
extension AutoEqFormFactor: ExpressibleByArgument {}

/// Runs async work from a synchronous command (the catalog is an actor).
private final class BlockingBox<T>: @unchecked Sendable { var result: Result<T, Error>? }

func runBlocking<T>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
    let box = BlockingBox<T>()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        do { box.result = .success(try await body()) } catch { box.result = .failure(error) }
        done.signal()
    }
    done.wait()
    return try box.result!.get()
}

enum AutoEqSupport {
    static func describe(_ origin: AutoEqIndex.Origin) -> String {
        switch origin {
        case .network: return "downloaded"
        case .cache: return "cached"
        case .staleCache(let reason): return "stale-cache (\(reason))"
        }
    }

    static func loadIndex(_ catalog: AutoEqCatalog) throws -> AutoEqIndex {
        do { return try runBlocking { try await catalog.loadIndex() } } catch {
            throw CLIError.failure("Cannot load the AutoEq index: \(error.localizedDescription)", code: "autoeq-error")
        }
    }

    struct EntryInfo: Encodable {
        var name: String
        var source: String
        var rig: String?
        var formFactor: String
        var path: String
        init(_ e: AutoEqEntry) {
            name = e.name; source = e.source; rig = e.rig; formFactor = e.formFactor.rawValue; path = e.relativePath
        }
    }
}

struct AutoEqCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "autoeq",
        abstract: "Search AutoEq's published headphone corrections and import one as a profile.",
        discussion: """
        Data is fetched on demand from the AutoEq GitHub repository at a pinned commit and cached \
        (--cache). AutoEq measurement data belongs to its measurers and is not licensed for \
        redistribution; imported profiles keep an attribution, which is printed on import.
        """,
        subcommands: [Search.self, Import.self])

    struct Search: CalCommand {
        static let configuration = CommandConfiguration(commandName: "search", abstract: "Search headphone models by name.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var autoEq: AutoEqOptions
        @Argument(help: "Model name or part of it (fuzzy; case, spacing and punctuation are ignored).") var query: String
        @Option(help: "over-ear | in-ear | earbud.") var formFactor: AutoEqFormFactor?
        @Option(help: "Maximum number of models.") var limit: Int = 20

        func validate() throws {
            guard (1...500).contains(limit) else { throw ValidationError("--limit must be 1…500") }
            guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { throw ValidationError("Query must not be empty") }
        }

        struct Model: Encodable { var name: String; var match: String; var sources: [String]; var entries: [AutoEqSupport.EntryInfo] }
        struct Output: Encodable { var query: String; var commit: String; var origin: String; var results: [Model] }

        func execute(_ io: CommandIO) throws {
            let index = try AutoEqSupport.loadIndex(autoEq.catalog())
            if case .staleCache(let reason) = index.origin { io.warn("offline (\(reason)); using a cached index at \(index.commit)") }
            let hits = index.search(query, formFactor: formFactor, limit: limit)
            let models = hits.map { h in
                Model(name: h.model.name, match: String(describing: h.match), sources: h.model.sources,
                      entries: h.model.entries.map(AutoEqSupport.EntryInfo.init))
            }
            try io.emit(Output(query: query, commit: index.commit, origin: AutoEqSupport.describe(index.origin), results: models)) {
                guard !models.isEmpty else { return "No AutoEq results for \"\(query)\"." }
                return Fmt.table(["MODEL", "SOURCES"], models.map { m in
                    [m.name, m.entries.map { e in e.rig.map { "\(e.source) (\($0))" } ?? e.source }.joined(separator: ", ")]
                })
            }
        }
    }

    struct Import: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "import",
            abstract: "Fetch an AutoEq result and save it as a headphone profile.",
            discussion: """
            <name> must match one model exactly (as listed by `profile autoeq search`), or be the \
            only search hit. --source picks a measurer (default: the preferred one, e.g. oratory1990).
            """)
        @OptionGroup var global: GlobalOptions
        @OptionGroup var autoEq: AutoEqOptions
        @Argument(help: "Headphone model name.") var model: String
        @Option(help: "Measurer to use, e.g. oratory1990, crinacle, Rtings.") var source: String?
        @Option(help: "Only consider this form factor: over-ear | in-ear | earbud.") var formFactor: AutoEqFormFactor?
        @Option(help: "Profile name (default \"<Model> (<source>)\").") var name: String?
        @Option(help: "Also assign the profile to this output device (name or UID of a present device).") var assignDevice: String?
        @Option(help: "Data-source qualifier for --assign-device, e.g. \"Headphones\".") var dataSource: String?

        struct Output: Encodable {
            var profile: ProfileCommand.Summary
            var entry: AutoEqSupport.EntryInfo
            var attribution: AutoEqAttribution
            var notice: String
            var warnings: [String]
            var assignedTo: String?
        }

        /// Chooses the index entry for `model`/`source`.
        static func choose(_ model: String, source: String?, formFactor: AutoEqFormFactor?,
                           in index: AutoEqIndex) throws -> AutoEqEntry {
            let hits = index.search(model, formFactor: formFactor, limit: 10)
            guard let top = hits.first else { throw CLIError.notFound("No AutoEq model matches \"\(model)\"") }
            let exact = hits.filter { $0.match == .exact }
            let chosen: AutoEqModel
            if exact.count == 1 { chosen = exact[0].model } else if hits.count == 1 { chosen = top.model } else {
                throw CLIError.usage("\"\(model)\" matches several models; use the exact name: "
                                     + hits.map { $0.model.name }.joined(separator: "; "))
            }
            guard let source else { return chosen.preferred }
            if let e = chosen.entries.first(where: { $0.source.compare(source, options: .caseInsensitive) == .orderedSame }) { return e }
            throw CLIError.notFound("\(chosen.name) has no measurement by \"\(source)\"; available: \(chosen.sources.joined(separator: ", "))")
        }

        func execute(_ io: CommandIO) throws {
            let store = context.profileStore
            // Resolve the device first so a typo fails before any download.
            let device = try assignDevice.map {
                try DeviceResolver.resolve($0, among: try MPCalEnvironment.deviceProvider.devices(), direction: .output)
            }
            let catalog = autoEq.catalog()
            let index = try AutoEqSupport.loadIndex(catalog)
            if case .staleCache(let reason) = index.origin { io.warn("offline (\(reason)); using a cached index at \(index.commit)") }
            let entry = try Self.choose(model, source: source, formFactor: formFactor, in: index)
            let commit = index.commit
            let result: AutoEqResult
            do { result = try runBlocking { try await catalog.fetchResult(for: entry, commit: commit) } } catch {
                throw CLIError.failure("Cannot fetch \(entry.name) (\(entry.sourceDescription)): \(error.localizedDescription)",
                                       code: "autoeq-error")
            }
            let saved: Profile
            do { saved = try store.save(result.makeProfile(name: name)) } catch {
                throw CLIError.failure("Cannot save profile: \(error.localizedDescription)", code: "io-error")
            }
            var assigned: String?
            if let d = device {
                try store.updateAssignments { $0.assign(saved.id, to: DeviceMatch(deviceUID: d.uid, deviceName: d.name, dataSource: dataSource)) }
                assigned = "\(d.name) [\(d.uid)]" + (dataSource.map { " / \($0)" } ?? "")
            }
            result.warnings.forEach { io.warn($0) }
            let summary = ProfileCommand.summary(saved, table: store.loadAssignments().table)
            try io.emit(Output(profile: summary, entry: .init(entry), attribution: result.attribution,
                               notice: AutoEqAttribution.notice, warnings: result.warnings, assignedTo: assigned)) {
                var lines = ["Imported \"\(saved.name)\" (\(saved.id.uuidString)): \(saved.filters.count) filters, "
                             + "preamp \(Fmt.db(saved.preampDB, 2)) dB",
                             ProfileSupport.filterRows(saved.filters),
                             "Attribution:", result.attribution.notesText]
                if let assigned { lines.append("Assigned to \(assigned)") }
                return lines.joined(separator: "\n")
            }
        }
    }
}
