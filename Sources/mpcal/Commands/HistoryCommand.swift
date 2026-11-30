import ArgumentParser
import Foundation
import MPCore
import MPProfile

/// `mpcal history` (T37): the measurement history per output kept next to the profiles (`<store>/History/`).
struct HistoryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "history",
        abstract: "Measurement history per output: list, show, compare (drift check), delete, add.",
        discussion: """
        Every `fit --save-profile` (and the app's measurement wizard) keeps the measurement in the history of \
        the output it was measured on: date, mic calibration, positions, quality, sweep settings, the profile it \
        produced and the mic-corrected response(s) as small log-grid curves. Measured profiles saved before the \
        history existed show up on first use (their stored measurements are read, never rewritten). At most \
        \(MeasurementHistoryStore.defaultMaxEntriesPerOutput) entries are kept per output; older ones are removed \
        when a new one is saved.

        Entries are referenced by id, a unique id prefix, or `latest`. `compare A B` shows how B differs from A; \
        `compare A --profile P` is the drift check: A against the measurement P was fitted to, inside P's corrected \
        band. Both smooth to 1/3 octave and level-align over 200 Hz–2 kHz; more than \(Int(MeasurementDrift.thresholdDB)) dB \
        means the room or speaker position seems to have changed.
        """,
        subcommands: [List.self, Show.self, Compare.self, Delete.self, Add.self],
        defaultSubcommand: List.self)

    /// One entry without its curves (list output).
    struct Summary: Encodable {
        var id: UUID
        var date: Date
        var origin: String
        var label: String
        var output: String
        var outputKey: String
        var channels: [String]
        var positions: Int
        var micCalibration: String?
        var sweep: MeasurementHistoryEntry.Sweep?
        var quality: String?
        var usableRangeMin: Double?
        var usableRangeMax: Double?
        var profileID: UUID?
        var profileName: String?
        var targetID: String?

        init(_ e: MeasurementHistoryEntry) {
            id = e.id; date = e.date; origin = e.origin.rawValue; label = e.label
            output = e.output.displayName; outputKey = e.output.key
            channels = e.curves.map { $0.channel?.rawValue ?? "both" }
            positions = e.positionCount; micCalibration = e.micCalibration; sweep = e.sweep
            quality = e.quality?.verdict
            usableRangeMin = e.quality?.usableRange?.lowerBound; usableRangeMax = e.quality?.usableRange?.upperBound
            profileID = e.profileID; profileName = e.profileName; targetID = e.targetID
        }
    }

    // MARK: list

    struct List: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "List measurements per output, newest first, with a drift check of each output's latest one.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var selector: DeviceSelector

        struct Group: Encodable {
            var output: String
            var outputKey: String
            var entries: [Summary]
            /// Latest entry vs the measurement of the profile assigned to the output (nil: nothing to compare).
            var drift: MeasurementDrift.Report?
            var driftNote: String?
        }
        struct Output: Encodable {
            var outputs: [Group]
            var migrated: Int
            var issues: [String]
        }

        func execute(_ io: CommandIO) throws {
            let ctx = context
            let history = HistorySupport.store(ctx)
            let migrated = HistorySupport.migrate(ctx, io: io)
            let (all, issues) = history.loadAll()
            issues.forEach { io.warn($0.description) }
            var entries = all
            if !selector.isEmpty {
                let s = try selector.select()
                entries = entries.filter { $0.output.matches(uid: s.uid, name: s.name, dataSource: s.match.dataSource, pair: s.pair) }
            }
            let store = ctx.profileStore
            let profiles = store.loadAll().profiles
            let table = store.loadAssignments().table
            var groups: [Group] = []
            var order: [String] = []
            var byKey: [String: [MeasurementHistoryEntry]] = [:]
            for e in entries {
                if byKey[e.output.key] == nil { order.append(e.output.key) }
                byKey[e.output.key, default: []].append(e)
            }
            for key in order {
                let es = byKey[key] ?? []
                let drift = es.first.flatMap { HistorySupport.drift(of: $0, profiles: profiles, table: table) }
                groups.append(Group(output: es[0].output.displayName, outputKey: key, entries: es.map(Summary.init),
                                    drift: drift, driftNote: drift?.driftNote))
            }
            try io.emit(Output(outputs: groups, migrated: migrated, issues: issues.map(\.description))) {
                guard !groups.isEmpty else { return "No measurement history in \(ctx.storeDirectory.path)." }
                var parts: [String] = []
                for g in groups {
                    var s = "\(g.output)\n" + Fmt.table(["ID", "DATE", "MEASUREMENT", "QUALITY", "MIC", "PROFILE"], g.entries.map {
                        [String($0.id.uuidString.prefix(8)), HistorySupport.date($0.date), $0.label.isEmpty ? $0.channels.joined(separator: "+") : $0.label,
                         $0.quality ?? "-", $0.micCalibration ?? "-", $0.profileName ?? "-"]
                    })
                    if let n = g.driftNote { s += "\nDrift: \(n)" }
                    parts.append(s)
                }
                if migrated > 0 { parts.append("Added \(migrated) measurement(s) from saved profiles.") }
                return parts.joined(separator: "\n\n")
            }
        }
    }

    // MARK: show

    struct Show: CalCommand {
        static let configuration = CommandConfiguration(commandName: "show", abstract: "Show one history entry (with its curves in --json).")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Entry id, unique id prefix, or `latest`.") var entry: String

        struct Output: Encodable { var summary: Summary; var entry: MeasurementHistoryEntry }

        func execute(_ io: CommandIO) throws {
            let ctx = context
            HistorySupport.migrate(ctx, io: io)
            let e = try HistorySupport.resolve(entry, ctx)
            try io.emit(Output(summary: Summary(e), entry: e)) {
                var lines = ["\(e.label.isEmpty ? "Measurement" : e.label)  [\(e.id.uuidString)]",
                             "Output: \(e.output.displayName)" + (e.outputChannels.map { " (channels \($0.map(String.init).joined(separator: ",")))" } ?? ""),
                             "Date: \(HistorySupport.date(e.date)) — \(e.origin.displayName)",
                             "Curves: " + e.curves.map { "\($0.channel?.rawValue ?? "both") (\($0.response.count) points" + ($0.positions.map { ", \($0.count) positions" } ?? "") + ")" }
                                 .joined(separator: ", ")]
                if let m = e.micCalibration { lines.append("Mic calibration: \(m)" + (e.micCalibrationInverted ? " (inverted)" : "")) }
                if let i = e.inputDevice { lines.append("Input: \(i)") }
                if let s = e.sweep, !s.summary.isEmpty { lines.append("Sweep: \(s.summary)") }
                if let q = e.quality {
                    lines.append("Quality: \(q.verdict ?? "unknown")" + (q.usableRange.map { ", usable \(Fmt.hz($0.lowerBound))–\(Fmt.hz($0.upperBound)) Hz" } ?? ""))
                    for n in q.notes { lines.append("  - \(n)") }
                }
                if let p = e.profileName ?? e.profileID?.uuidString { lines.append("Profile: \(p)" + (e.targetID.map { " (target \($0))" } ?? "")) }
                if !e.notes.isEmpty { lines.append("Notes: \(e.notes)") }
                return lines.joined(separator: "\n")
            }
        }
    }

    // MARK: compare

    struct Compare: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "compare",
            abstract: "How entry B differs from entry A, or entry A from a profile's fitted measurement (drift check).")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Entry A (id, prefix or `latest`).") var a: String
        @Argument(help: "Entry B. Omit with --profile.") var b: String?
        @Option(help: "Compare A with the measurement this profile was fitted to, inside its corrected band.") var profile: String?
        @Option(help: ArgumentHelp("Limit the compared band (entry-vs-entry only).", valueName: "lo:hi")) var band: FrequencyBand?

        func validate() throws {
            if (b == nil) == (profile == nil) { throw ValidationError("Give either a second entry or --profile") }
            if band != nil && profile != nil { throw ValidationError("--band applies to entry-vs-entry comparisons only (the drift check uses the profile's corrected band)") }
        }

        struct Output: Encodable {
            var a: Summary
            var b: Summary?
            var profileID: UUID?
            var profileName: String?
            var report: MeasurementDrift.Report
            var summary: String
            var thresholdDB: Double
            var exceedsThreshold: Bool
            var driftNote: String?
        }

        func execute(_ io: CommandIO) throws {
            let ctx = context
            HistorySupport.migrate(ctx, io: io)
            let ea = try HistorySupport.resolve(a, ctx)
            let report: MeasurementDrift.Report
            var eb: MeasurementHistoryEntry?
            var prof: Profile?
            if let profile {
                let p = try ProfileSupport.resolve(profile, in: ctx.profileStore)
                guard let r = MeasurementDrift.check(ea.curves.map { ($0.channel, $0.response) }, against: p) else {
                    throw CLIError.failure("“\(p.name)” has no stored measurement to compare with", code: "no-measurement")
                }
                report = r; prof = p
            } else {
                let other = try HistorySupport.resolve(b ?? "", ctx)
                report = MeasurementDrift.compare(other, to: ea, band: band?.range ?? 20...20_000)
                eb = other
            }
            guard !report.channels.isEmpty else { throw CLIError.failure("The measurements don't overlap in frequency", code: "no-overlap") }
            try io.emit(Output(a: Summary(ea), b: eb.map(Summary.init), profileID: prof?.id, profileName: prof?.name, report: report,
                               summary: report.summary, thresholdDB: MeasurementDrift.thresholdDB,
                               exceedsThreshold: report.exceedsThreshold, driftNote: report.driftNote)) {
                var lines: [String] = []
                if let p = prof {
                    lines.append("\(String(ea.id.uuidString.prefix(8))) (\(HistorySupport.date(ea.date))) vs the measurement “\(p.name)” was fitted to:")
                } else if let eb {
                    lines.append("\(String(eb.id.uuidString.prefix(8))) (\(HistorySupport.date(eb.date))) vs \(String(ea.id.uuidString.prefix(8))) (\(HistorySupport.date(ea.date))):")
                }
                for c in report.channels where report.channels.count > 1 {
                    lines.append("  \(c.channel?.rawValue ?? "both"): max \(Fmt.num(c.comparison.maxDeviationDB, 1)) dB at \(Fmt.hz(c.comparison.maxDeviationFrequency)) Hz, RMS \(Fmt.num(c.comparison.rmsDeviationDB, 1)) dB")
                }
                lines.append(report.summary)
                if prof != nil { lines.append(report.driftNote ?? "Within \(Int(MeasurementDrift.thresholdDB)) dB: no drift.") }
                return lines.joined(separator: "\n")
            }
        }
    }

    // MARK: delete

    struct Delete: CalCommand {
        static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a history entry (moved to the Trash by default).")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Entry id or unique id prefix.") var entry: String
        @Flag(help: "Delete the file permanently instead of moving it to the Trash.") var permanent = false

        struct Output: Encodable { var deleted: UUID; var permanent: Bool }

        func execute(_ io: CommandIO) throws {
            let ctx = context
            guard entry.lowercased() != "latest" else { throw CLIError.usage("Name the entry to delete by id") }
            let e = try HistorySupport.resolve(entry, ctx)
            do { try HistorySupport.store(ctx).delete(id: e.id, permanently: permanent) } catch {
                throw CLIError.failure("Cannot delete \(e.id.uuidString): \(error.localizedDescription)", code: "io-error")
            }
            try io.emit(Output(deleted: e.id, permanent: permanent)) {
                "Deleted history entry \(e.id.uuidString)" + (permanent ? " permanently" : "; it is in the Trash")
            }
        }
    }

    // MARK: add

    struct Add: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "add",
            abstract: "Add measurement file(s) to the history (one file, or left then right).",
            discussion: "The output comes from the measurement's capture info unless --device/--match-uid/--match-name is given.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Measurement file (`measure --save`), or two: left then right.") var measurements: [String]
        @OptionGroup var selector: DeviceSelector
        @Option(help: "Label for the entry.") var label: String?

        func validate() throws {
            guard (1...2).contains(measurements.count) else { throw ValidationError("Give one measurement file, or two (left then right)") }
        }

        struct Output: Encodable { var added: Summary; var pruned: [UUID] }

        func execute(_ io: CommandIO) throws {
            let ctx = context
            let docs = try measurements.map { try MeasurementDocument.load($0) }
            var e = HistorySupport.entry(documents: docs, origin: .imported)
            if !selector.isEmpty {
                let s = try selector.select()
                e.output = HistoryOutput(match: s.match)
            }
            if let label { e.label = label }
            let pruned: [UUID]
            do { pruned = try HistorySupport.store(ctx).save(e) } catch {
                throw CLIError.failure("Cannot save the history entry: \(error.localizedDescription)", code: "io-error")
            }
            try io.emit(Output(added: Summary(e), pruned: pruned)) {
                "Added \(e.id.uuidString) to the history of \(e.output.displayName)" + (pruned.isEmpty ? "" : " (removed \(pruned.count) old entr\(pruned.count == 1 ? "y" : "ies"))")
            }
        }
    }
}

/// Glue between mpcal's documents/stores and `MeasurementHistoryStore` (also used by `fit --save-profile`).
enum HistorySupport {
    static func store(_ ctx: CalContext) -> MeasurementHistoryStore {
        MeasurementHistoryStore(directory: ctx.storeDirectory, trash: MPCalEnvironment.trash)
    }

    /// Runs the (idempotent) profile migration. Returns the number of entries added; problems become warnings.
    @discardableResult
    static func migrate(_ ctx: CalContext, io: CommandIO) -> Int {
        let ps = ctx.profileStore
        do {
            return try store(ctx).migrate(profiles: ps.loadAll().profiles, assignments: ps.loadAssignments().table).count
        } catch {
            io.warn("couldn't add saved profiles' measurements to the history: \(error.localizedDescription)")
            return 0
        }
    }

    static func resolve(_ ref: String, _ ctx: CalContext) throws -> MeasurementHistoryEntry {
        do { return try store(ctx).resolve(ref) } catch let e as MeasurementHistoryError {
            throw CLIError.notFound(e.errorDescription ?? "\(e)")
        }
    }

    /// The output and driven channels from measurement documents' capture info.
    static func output(for docs: [MeasurementDocument]) -> (HistoryOutput, [Int]?) {
        guard let cap = docs.first?.capture else { return (.unknown, nil) }
        var channels: [Int] = []
        for d in docs { channels += d.capture?.outputChannels ?? d.capture.map { [$0.outputChannel] } ?? [] }
        var pair: ChannelPair?
        if docs.count == 2, let l = docs[0].capture?.outputChannel, let r = docs[1].capture?.outputChannel {
            let p = ChannelPair(l, r)
            if p.isWellFormed, p != .front { pair = p }
        }
        return (HistoryOutput(deviceUID: cap.output.uid, deviceName: cap.output.name, dataSource: cap.output.outputDataSource, pair: pair),
                channels.isEmpty ? nil : channels)
    }

    static func quality(_ docs: [MeasurementDocument]) -> MeasurementHistoryEntry.Quality? {
        let qs = docs.compactMap(\.quality)
        guard let worst = qs.max(by: { $0.severityRank < $1.severityRank }) else { return nil }
        let ranges = qs.compactMap(\.usableClosedRange)
        var usable: ClosedRange<Double>?
        if let lo = ranges.map(\.lowerBound).max(), let hi = ranges.map(\.upperBound).min(), hi > lo { usable = lo...hi }
        return .init(verdict: worst.verdict, usableRange: usable, notes: Array(qs.flatMap { $0.issues.map(\.message) }.prefix(5)))
    }

    static func sweep(_ docs: [MeasurementDocument]) -> MeasurementHistoryEntry.Sweep? {
        guard let s = docs.first?.sweep else { return nil }
        return .init(durationSeconds: s.duration, repeats: s.repeats, levelDBFS: s.amplitudeDBFS, sampleRate: s.sampleRate,
                     startFrequency: s.startFrequency, endFrequency: s.endFrequency)
    }

    static func micCal(_ docs: [MeasurementDocument]) -> (String?, Bool) {
        guard let m = docs.first?.micCalibration else { return (nil, false) }
        return ((m.path as NSString).lastPathComponent, m.inverted ?? false)
    }

    /// An entry for measurement documents without a profile (`history add`).
    static func entry(documents docs: [MeasurementDocument], origin: MeasurementHistoryEntry.Origin) -> MeasurementHistoryEntry {
        let (out, channels) = output(for: docs)
        let (cal, inv) = micCal(docs)
        let curves: [MeasurementHistoryEntry.Curve] = docs.count == 2
            ? [.init(channel: .left, label: docs[0].label ?? "Left speaker", response: docs[0].response),
               .init(channel: .right, label: docs[1].label ?? "Right speaker", response: docs[1].response)]
            : docs.map { .init(label: $0.label ?? $0.source, response: $0.response) }
        return MeasurementHistoryEntry(date: docs.map(\.createdAt).max() ?? Date(), output: out, outputChannels: channels,
                                       origin: origin, label: docs.count == 2 ? "Left and right speakers" : (docs.first?.label ?? ""),
                                       micCalibration: cal, micCalibrationInverted: inv, inputDevice: docs.first?.capture?.input.name,
                                       sweep: sweep(docs), quality: quality(docs), curves: curves)
    }

    /// `fit --save-profile`: keeps the saved profile's measurement(s) in the history. Never fails the fit: a problem is
    /// a warning.
    static func recordFit(profile: Profile, documents docs: [MeasurementDocument], context ctx: CalContext, io: CommandIO) {
        let (out, channels) = output(for: docs)
        let (cal, inv) = micCal(docs)
        let e = MeasurementHistoryEntry(profile: profile, output: out, origin: .mpcal, date: docs.map(\.createdAt).max(),
                                        outputChannels: channels, micCalibration: cal, micCalibrationInverted: inv,
                                        inputDevice: docs.first?.capture?.input.name, sweep: sweep(docs), quality: quality(docs))
        do { try store(ctx).save(e) } catch {
            io.warn("couldn't add the measurement to the history: \(error.localizedDescription)")
        }
    }

    /// The drift check of `entry` against the profile assigned to its output (nil when none / nothing to compare).
    static func drift(of entry: MeasurementHistoryEntry, profiles: [Profile], table: AssignmentTable) -> MeasurementDrift.Report? {
        guard !entry.output.isUnknown else { return nil }
        let res = table.resolve(uid: entry.output.deviceUID, name: entry.output.deviceName, dataSource: entry.output.dataSource,
                                pair: entry.output.pair, defaultPair: .front)
        guard let id = res.profileID, let p = profiles.first(where: { $0.id == id }) else { return nil }
        return MeasurementDrift.check(entry, against: p)
    }

    static func date(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: d)
    }
}
