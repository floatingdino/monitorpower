import ArgumentParser
import Foundation
import RTCore
import RTProfile

/// Which output a rule addresses: a present device (looked up), or a UID / name rule given directly.
struct DeviceSelector: ParsableArguments {
    @Option(help: "Output device present now (name, unique part of a name, or UID); its UID is used.")
    var device: String?
    @Option(help: "Address an output by UID without looking it up (works for absent devices).") var matchUid: String?
    @Option(help: "Address an output by name (fallback rule, case-insensitive; no lookup).") var matchName: String?
    @Option(help: "Data-source qualifier, e.g. \"Headphones\" vs \"Internal Speakers\".") var dataSource: String?
    @Option(help: ArgumentHelp("Stereo pair of 0-based output channels the rule is for, e.g. 2,3 (= app outputs 3–4). Omit for the device's default pair.",
                               valueName: "l,r"))
    var pair: String?

    var isEmpty: Bool { device == nil && matchUid == nil && matchName == nil }

    func validate() throws {
        let n = [device, matchUid, matchName].compactMap { $0 }.count
        if n > 1 { throw ValidationError("Use only one of --device, --match-uid, --match-name") }
        if let pair, ChannelPair.parse(pair) == nil {
            throw ValidationError("--pair needs two distinct 0-based channels, e.g. --pair 2,3")
        }
        if pair != nil && isEmpty { throw ValidationError("--pair needs --device, --match-uid or --match-name") }
    }

    var channelPair: ChannelPair? { pair.flatMap(ChannelPair.parse) }

    /// The rule key plus the identity used for resolution.
    struct Selection {
        var match: DeviceMatch
        var uid: String?
        var name: String?
        var dataSource: String?
        var description: String
        /// Explicit pair (nil = default pair).
        var pair: ChannelPair? = nil
    }

    func select() throws -> Selection {
        let p = channelPair
        let pairText = p.map { " outputs \($0.displayName) (channels \($0))" } ?? ""
        if let device {
            let d = try DeviceResolver.resolve(device, among: try RTCalEnvironment.deviceProvider.devices(), direction: .output)
            if let p, !p.fits(outputChannels: d.outputChannels) {
                throw CLIError.usage("--pair \(p): \(d.name) has \(d.outputChannels) output channel(s) (0…\(max(0, d.outputChannels - 1)))")
            }
            return Selection(match: DeviceMatch(deviceUID: d.uid, deviceName: d.name, dataSource: dataSource, pair: p),
                             uid: d.uid, name: d.name, dataSource: dataSource ?? d.outputDataSource,
                             description: "\(d.name) [\(d.uid)]" + (dataSource.map { " / \($0)" } ?? "") + pairText, pair: p)
        }
        if let matchUid {
            return Selection(match: .uid(matchUid, dataSource: dataSource, pair: p), uid: matchUid, name: nil, dataSource: dataSource,
                             description: "uid \(matchUid)" + (dataSource.map { " / \($0)" } ?? "") + pairText, pair: p)
        }
        if let matchName {
            return Selection(match: .name(matchName, dataSource: dataSource, pair: p), uid: nil, name: matchName, dataSource: dataSource,
                             description: "name \"\(matchName)\"" + (dataSource.map { " / \($0)" } ?? "") + pairText, pair: p)
        }
        throw CLIError.usage("Specify an output with --device, --match-uid or --match-name")
    }
}

struct ProfileCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "profile",
        abstract: "Manage stored EQ profiles and which output device uses which profile.",
        discussion: """
        Profiles are referenced by name (case-insensitive), full id, or a unique id prefix. \
        Resolution order for an output: global bypass, then the most specific rule \
        (UID+data source > UID > name+data source > name), then the default profile.
        """,
        subcommands: [List.self, Show.self, Delete.self, Rename.self, Duplicate.self, Import.self, Export.self,
                      Assign.self, Unassign.self, Bypass.self, Resolve.self, Default.self, Retarget.self, AutoEqCommand.self],
        defaultSubcommand: List.self)

    struct Summary: Encodable {
        var id: UUID
        var name: String
        var kind: String
        var source: String
        var filterCount: Int
        var preampDB: Double
        var stereoLinked: Bool
        var targetID: String?
        var createdAt: Date
        var modifiedAt: Date
        var isDefault: Bool
        var assignedTo: [String]
    }

    static func describe(_ m: DeviceMatch) -> String {
        var s = m.deviceUID.map { "uid \($0)" } ?? m.deviceName.map { "name \"\($0)\"" } ?? "?"
        if let n = m.deviceName, m.deviceUID != nil { s += " (\(n))" }
        if let d = m.dataSource { s += " / \(d)" }
        if let p = m.pair { s += " pair \(p)" }
        return s
    }

    static func summary(_ p: Profile, table: AssignmentTable) -> Summary {
        Summary(id: p.id, name: p.name, kind: p.kind.rawValue, source: p.source.rawValue, filterCount: p.filters.count,
                preampDB: p.preampDB, stereoLinked: p.isStereoLinked, targetID: p.targetID, createdAt: p.createdAt,
                modifiedAt: p.modifiedAt, isDefault: table.defaultProfileID == p.id,
                assignedTo: table.assignments.filter { $0.profileID == p.id }
                    .map { describe($0.match) + ($0.bypassed ? " [bypassed]" : "") })
    }

    // MARK: list

    struct List: CalCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List stored profiles.")
        @OptionGroup var global: GlobalOptions

        struct Output: Encodable {
            var profiles: [Summary]
            var defaultProfileID: UUID?
            var globalBypass: Bool
            var issues: [String]
        }

        func execute(_ io: CommandIO) throws {
            let store = context.profileStore
            let (profiles, issues) = store.loadAll()
            let (table, tIssue) = store.loadAssignments()
            let allIssues = issues.map(\.description) + (tIssue.map { [$0.description] } ?? [])
            allIssues.forEach { io.warn($0) }
            let summaries = profiles.map { ProfileCommand.summary($0, table: table) }
            try io.emit(Output(profiles: summaries, defaultProfileID: table.defaultProfileID,
                               globalBypass: table.globalBypass, issues: allIssues)) {
                guard !summaries.isEmpty else { return "No profiles in \(context.storeDirectory.path)." }
                var s = Fmt.table(["ID", "NAME", "KIND", "FILTERS", "PREAMP", "ASSIGNED"], summaries.map {
                    [String($0.id.uuidString.prefix(8)), $0.name + ($0.isDefault ? " (default)" : ""), $0.kind,
                     "\($0.filterCount)", Fmt.db($0.preampDB, 1), $0.assignedTo.joined(separator: "; ")]
                })
                if table.globalBypass { s += "\nGlobal bypass is ON." }
                return s
            }
        }
    }

    // MARK: show

    struct Show: CalCommand {
        static let configuration = CommandConfiguration(commandName: "show", abstract: "Show one profile's filters and assignments.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Profile name or id.") var profile: String

        struct Output: Encodable { var summary: Summary; var profile: Profile }

        func execute(_ io: CommandIO) throws {
            let store = context.profileStore
            let p = try ProfileSupport.resolve(profile, in: store)
            let s = ProfileCommand.summary(p, table: store.loadAssignments().table)
            try io.emit(Output(summary: s, profile: p)) {
                var lines = ["\(p.name)  [\(p.id.uuidString)]", "Kind: \(p.kind.rawValue), source: \(p.source.rawValue)"
                             + (p.targetID.map { ", target: \($0)" } ?? ""),
                             "Preamp: \(Fmt.db(p.preampDB, 2)) dB"]
                if p.isStereoLinked {
                    lines.append(ProfileSupport.filterRows(p.filters))
                } else {
                    for ch in AudioChannel.allCases {
                        let eq = p.eq(for: ch)
                        lines.append("\(ch.rawValue) (preamp \(Fmt.db(eq.preampDB, 2)) dB):")
                        lines.append(ProfileSupport.filterRows(eq.filters))
                    }
                }
                if let pc = p.phaseCorrection { lines.append("Phase correction: \(pc.summary)") }
                if !p.measurements.isEmpty { lines.append("Measurements: \(p.measurements.count)") }
                let instant = p.instantTargetIDs
                if !instant.isEmpty { lines.append("Instant targets (`profile retarget`): " + instant.joined(separator: ", ")) }
                lines.append("Retarget: " + ((try? p.refitPlan().summary) ?? (p.refitUnavailableReason ?? "unavailable")))
                if !p.notes.isEmpty { lines.append("Notes: \(p.notes)") }
                lines.append("Assigned to: " + (s.assignedTo.isEmpty ? "-" : s.assignedTo.joined(separator: "; "))
                             + (s.isDefault ? " (default profile)" : ""))
                return lines.joined(separator: "\n")
            }
        }
    }

    // MARK: delete / rename / duplicate

    struct Delete: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "delete",
            abstract: "Delete a profile (moved to the Trash by default) and remove its assignments.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Profile name or id.") var profile: String
        @Flag(help: "Delete the file permanently instead of moving it to the Trash.") var permanent = false

        struct Output: Encodable { var deleted: UUID; var name: String; var permanent: Bool }

        func execute(_ io: CommandIO) throws {
            let store = context.profileStore
            let p = try ProfileSupport.resolve(profile, in: store)
            do { try store.delete(id: p.id, removeAssignments: true, permanently: permanent) } catch {
                throw CLIError.failure("Cannot delete \(p.name): \(error.localizedDescription)", code: "io-error")
            }
            try io.emit(Output(deleted: p.id, name: p.name, permanent: permanent)) {
                "Deleted \"\(p.name)\" (\(p.id.uuidString))" + (permanent ? " permanently" : "; it is in the Trash")
            }
        }
    }

    struct Rename: CalCommand {
        static let configuration = CommandConfiguration(commandName: "rename", abstract: "Rename a profile.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Profile name or id.") var profile: String
        @Argument(help: "New name.") var newName: String

        func validate() throws {
            if newName.trimmingCharacters(in: .whitespaces).isEmpty { throw ValidationError("New name must not be empty") }
        }

        func execute(_ io: CommandIO) throws {
            let store = context.profileStore
            let p = try ProfileSupport.resolve(profile, in: store)
            let r = try store.rename(id: p.id, to: newName)
            try io.emit(ProfileCommand.summary(r, table: store.loadAssignments().table)) {
                "Renamed \"\(p.name)\" to \"\(r.name)\""
            }
        }
    }

    struct Duplicate: CalCommand {
        static let configuration = CommandConfiguration(commandName: "duplicate", abstract: "Copy a profile under a new id.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Profile name or id.") var profile: String
        @Option(help: "Name of the copy (default \"<name> copy\").") var name: String?

        func execute(_ io: CommandIO) throws {
            let store = context.profileStore
            let p = try ProfileSupport.resolve(profile, in: store)
            let c = try store.duplicate(id: p.id, name: name)
            try io.emit(ProfileCommand.summary(c, table: store.loadAssignments().table)) {
                "Duplicated \"\(p.name)\" as \"\(c.name)\" (\(c.id.uuidString))"
            }
        }
    }

    // MARK: import / export

    struct Import: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "import",
            abstract: "Import an EQ file as a new profile.",
            discussion: """
            Formats: eqapo (Equalizer APO / AutoEq ParametricEQ.txt), rew (REW filter settings text), \
            camilladsp (YAML), rtprofile (Roomtone JSON; gets a fresh id). auto detects from content.
            """)
        @OptionGroup var global: GlobalOptions
        @Argument(help: "EQ file.") var file: String
        @Option(help: "auto | eqapo | rew | camilladsp | rtprofile.") var format: ImportFormat = .auto
        @Option(help: "Profile name (default: file name, or the name inside an .rtprofile).") var name: String?
        @Option(help: "speakers | headphones | other.") var kind: Profile.Kind?
        @Option(help: "Sample rate used to convert bandwidth-in-octaves to Q.") var sampleRate: Double = 48_000

        struct Output: Encodable { var profile: Summary; var format: String; var warnings: [String] }

        func execute(_ io: CommandIO) throws {
            let store = context.profileStore
            let (p, warnings, fmt) = try ProfileSupport.importProfile(from: file, format: format, name: name, kind: kind,
                                                                     sampleRate: sampleRate)
            let saved: Profile
            do { saved = try store.save(p) } catch {
                throw CLIError.failure("Cannot save profile: \(error.localizedDescription)", code: "io-error")
            }
            warnings.forEach { io.warn($0) }
            try io.emit(Output(profile: ProfileCommand.summary(saved, table: store.loadAssignments().table),
                               format: fmt, warnings: warnings)) {
                "Imported \"\(saved.name)\" (\(saved.id.uuidString)) from \(fmt): \(saved.filters.count) filters, preamp \(Fmt.db(saved.preampDB, 2)) dB"
            }
        }
    }

    struct Export: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "export",
            abstract: "Export a profile to a file.",
            discussion: "fir-wav writes the EQ's impulse response (minimum phase, float WAV; stereo when channels differ).")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Profile name or id.") var profile: String
        @Option(help: "eqapo | rew | camilladsp | rtprofile | fir-wav.") var format: ExportFormat
        @Option(help: "Output file.") var out: String
        @Option(help: "Sample rate for fir-wav.") var sampleRate: Double = 48_000
        @Option(help: "FIR length in taps for fir-wav.") var firLength: Int = 32_768

        func validate() throws {
            guard (64...1_048_576).contains(firLength) else { throw ValidationError("--fir-length must be 64…1048576") }
            guard sampleRate >= 8000, sampleRate <= 384_000 else { throw ValidationError("--sample-rate must be 8000…384000") }
        }

        struct Output: Encodable { var id: UUID; var name: String; var format: String; var path: String; var warnings: [String] }

        func execute(_ io: CommandIO) throws {
            let p = try ProfileSupport.resolve(profile, in: context.profileStore)
            let w = try ProfileSupport.export(p, format: format, to: fileURL(out), sampleRate: sampleRate, firLength: firLength)
            w.forEach { io.warn($0) }
            try io.emit(Output(id: p.id, name: p.name, format: format.rawValue, path: out, warnings: w)) {
                "Exported \"\(p.name)\" as \(format.rawValue) to \(out)"
            }
        }
    }

    // MARK: assignments

    struct AssignmentOutput: Encodable {
        var action: String
        var output: String?
        var profileID: UUID?
        var profileName: String?
        var defaultProfileID: UUID?
        var globalBypass: Bool
        var assignments: [ProfileAssignment]
    }

    static func assignmentOutput(_ action: String, output: String?, profile: Profile?, table: AssignmentTable) -> AssignmentOutput {
        AssignmentOutput(action: action, output: output, profileID: profile?.id, profileName: profile?.name,
                         defaultProfileID: table.defaultProfileID, globalBypass: table.globalBypass,
                         assignments: table.assignments)
    }

    struct Assign: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "assign",
            abstract: "Use a profile for an output device (optionally only for one data source).")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Profile name or id.") var profile: String
        @OptionGroup var selector: DeviceSelector

        func execute(_ io: CommandIO) throws {
            let store = context.profileStore
            let p = try ProfileSupport.resolve(profile, in: store)
            let sel = try selector.select()
            let t = try store.updateAssignments { $0.assign(p.id, to: sel.match) }
            try io.emit(ProfileCommand.assignmentOutput("assign", output: sel.description, profile: p, table: t)) {
                "Assigned \"\(p.name)\" to \(sel.description)"
            }
        }
    }

    struct Unassign: CalCommand {
        static let configuration = CommandConfiguration(commandName: "unassign", abstract: "Remove the rule for an output device.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var selector: DeviceSelector

        func execute(_ io: CommandIO) throws {
            let store = context.profileStore
            let sel = try selector.select()
            let before = store.loadAssignments().table
            let t = try store.updateAssignments { $0.removeAssignment(for: sel.match) }
            if t.assignments.count == before.assignments.count { io.warn("no rule matched \(sel.description)") }
            try io.emit(ProfileCommand.assignmentOutput("unassign", output: sel.description, profile: nil, table: t)) {
                "Removed rules for \(sel.description)"
            }
        }
    }

    struct Bypass: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "bypass",
            abstract: "Turn bypass on/off globally, or for one output with --device/--match-uid/--match-name.")
        enum State: String, ExpressibleByArgument, CaseIterable { case on, off }
        @OptionGroup var global: GlobalOptions
        @Argument(help: "on | off.") var state: State
        @OptionGroup var selector: DeviceSelector

        func execute(_ io: CommandIO) throws {
            let store = context.profileStore
            let on = state == .on
            if selector.isEmpty {
                let t = try store.updateAssignments { $0.globalBypass = on }
                try io.emit(ProfileCommand.assignmentOutput("bypass-\(state.rawValue)", output: nil, profile: nil, table: t)) {
                    "Global bypass \(state.rawValue)"
                }
            } else {
                let sel = try selector.select()
                let t = try store.updateAssignments { $0.setBypassed(on, for: sel.match) }
                try io.emit(ProfileCommand.assignmentOutput("bypass-\(state.rawValue)", output: sel.description, profile: nil, table: t)) {
                    "Bypass \(state.rawValue) for \(sel.description)"
                }
            }
        }
    }

    struct Resolve: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "resolve", abstract: "Show which profile would apply to an output device, and why.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var selector: DeviceSelector

        struct Output: Encodable {
            var output: String
            var profileID: UUID?
            var profileName: String?
            var bypassed: Bool
            var reason: String
            var rule: ProfileAssignment?
            /// The explicit pair asked for (nil = default pair).
            var pair: ChannelPair?
            /// Whether the pair is rendered (always true for the default pair).
            var active: Bool
        }

        static func reasonText(_ r: AssignmentTable.Resolution.Reason) -> String {
            switch r {
            case .globalBypass: return "global-bypass"
            case .rule(let s):
                switch s {
                case .uidAndDataSource: return "rule:uid+data-source"
                case .uid: return "rule:uid"
                case .nameAndDataSource: return "rule:name+data-source"
                case .name: return "rule:name"
                }
            case .globalDefault: return "default-profile"
            case .noMatch: return "no-match"
            }
        }

        func execute(_ io: CommandIO) throws {
            let store = context.profileStore
            let sel = try selector.select()
            let (table, issue) = store.loadAssignments()
            if let issue { io.warn(issue.description) }
            let r = table.resolve(uid: sel.uid, name: sel.name, dataSource: sel.dataSource, pair: sel.pair, defaultPair: .front)
            var name: String?
            if let id = r.profileID {
                do { name = try store.load(id: id).name } catch { io.warn("assigned profile \(id) cannot be loaded: \(error.localizedDescription)") }
            }
            let out = Output(output: sel.description, profileID: r.profileID, profileName: name, bypassed: r.bypassed,
                             reason: Self.reasonText(r.reason), rule: r.assignment, pair: sel.pair, active: r.active)
            try io.emit(out) {
                if !r.active { return "\(sel.description): not rendered (no enabled rule for this pair)" }
                if r.bypassed { return "\(sel.description): bypassed (\(out.reason))" }
                guard let id = r.profileID else { return "\(sel.description): no correction (\(out.reason))" }
                return "\(sel.description): \"\(name ?? "?")\" (\(id.uuidString)) via \(out.reason)"
            }
        }
    }

    struct Default: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "default", abstract: "Set the profile used for outputs no rule matches, or 'none'.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Profile name or id, or 'none'.") var profile: String

        func execute(_ io: CommandIO) throws {
            let store = context.profileStore
            let p: Profile? = profile.lowercased() == "none" ? nil : try ProfileSupport.resolve(profile, in: store)
            let t = try store.updateAssignments { $0.defaultProfileID = p?.id }
            try io.emit(ProfileCommand.assignmentOutput("default", output: nil, profile: p, table: t)) {
                p.map { "Default profile: \"\($0.name)\"" } ?? "Default profile cleared"
            }
        }
    }
}
