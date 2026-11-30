import ArgumentParser
import Foundation
import MPCore
import MPCurves

struct TargetsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "targets",
        abstract: "List, inspect, import and export target curves.",
        discussion: "Imported targets and custom targets made in the app's target editor are stored as JSON in <store>/Targets and can be used by id anywhere a target is accepted.",
        subcommands: [List.self, Show.self, Import.self, Export.self],
        defaultSubcommand: List.self)

    struct Entry: Encodable {
        var id: String
        var name: String
        var category: String
        var builtIn: Bool
        var isApproximation: Bool
        var description: String
        var attribution: String
        /// T48: made in the target editor (custom nodes).
        var custom: Bool = false
        /// T48: "limit correction to" range, Hz.
        var correctionLimit: [Double]?
    }

    static func entry(_ c: TargetCurve, builtIn: Bool) -> Entry {
        Entry(id: c.id, name: c.displayName, category: c.category.rawValue, builtIn: builtIn,
              isApproximation: c.isApproximation, description: c.description, attribution: c.attribution,
              custom: c.editorData != nil, correctionLimit: c.correctionLimit.map { [$0.lowHz, $0.highHz] })
    }

    struct List: CalCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List built-in and imported targets.")
        @OptionGroup var global: GlobalOptions
        @Option(help: "Only this category (\(TargetCategory.allCases.map(\.rawValue).joined(separator: ", "))).")
        var category: String?

        struct Output: Encodable { var targets: [Entry]; var issues: [String] }

        func execute(_ io: CommandIO) throws {
            let (reg, issues) = context.targets.load()
            if let category, TargetCategory(rawValue: category) == nil {
                throw CLIError.usage("Unknown category \"\(category)\"")
            }
            let entries = reg.all.filter { category == nil || $0.category.rawValue == category }
                .map { TargetsCommand.entry($0, builtIn: reg.isBuiltIn(id: $0.id)) }
            for i in issues { io.warn("unreadable target file \(i)") }
            try io.emit(Output(targets: entries, issues: issues)) {
                Fmt.table(["ID", "NAME", "CATEGORY", "SOURCE"], entries.map {
                    [$0.id, $0.name + ($0.isApproximation ? " (approx.)" : ""), $0.category, $0.builtIn ? "built-in" : ($0.custom ? "custom" : "imported")]
                })
            }
        }
    }

    struct Show: CalCommand {
        static let configuration = CommandConfiguration(commandName: "show", abstract: "Show a target's details and levels.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Target id (see `targets list`) or a target file.") var id: String
        @Option(help: "Points per octave of the printed/JSON curve.") var pointsPerOctave: Double = 3

        struct Output: Encodable { var target: Entry; var response: FrequencyResponse }

        func validate() throws {
            guard pointsPerOctave > 0, pointsPerOctave <= 96 else { throw ValidationError("--points-per-octave must be in (0, 96]") }
        }

        func execute(_ io: CommandIO) throws {
            let lib = context.targets
            let curve = try lib.resolve(id)
            let builtIn = TargetRegistry().isBuiltIn(id: curve.id)
            let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: pointsPerOctave)
            let r = curve.response(on: grid)
            try io.emit(Output(target: TargetsCommand.entry(curve, builtIn: builtIn), response: r)) {
                var lines = ["\(curve.displayName) [\(curve.id)]", "Category: \(curve.category.rawValue)"
                             + (curve.isApproximation ? " (approximation)" : "")]
                if !curve.description.isEmpty { lines.append(curve.description) }
                if !curve.attribution.isEmpty { lines.append("Source: \(curve.attribution)") }
                lines.append("Level (dB):")
                lines.append(Fmt.table(["Hz", "dB"], zip(r.frequencies, r.magnitudeDB).map { [Fmt.hz($0), Fmt.db($1)] }))
                return lines.joined(separator: "\n")
            }
        }
    }

    struct Import: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "import",
            abstract: "Import a target curve file (CSV/TSV, REW text export, AutoEq CSV) into the store.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Target file.") var file: String
        @Option(help: "Id to register (default custom.<file name>). Built-in ids cannot be replaced.") var id: String?
        @Option(help: "Display name (default: file name).") var name: String?
        @Option(help: "Category: \(TargetCategory.allCases.map(\.rawValue).joined(separator: ", ")).")
        var category: String = TargetCategory.custom.rawValue

        struct Output: Encodable { var target: Entry; var points: Int; var path: String }

        func validate() throws {
            guard TargetCategory(rawValue: category) != nil else { throw ValidationError("Unknown category \"\(category)\"") }
        }

        func execute(_ io: CommandIO) throws {
            let cat = TargetCategory(rawValue: category) ?? .custom
            let curve: TargetCurve
            do {
                let url = fileURL(file)
                if let text = try? String(contentsOf: url, encoding: .utf8), text.contains("# mp-node:") {
                    // T48: a file exported from the target editor keeps its nodes and correction limit.
                    let base = url.deletingPathExtension().lastPathComponent
                    curve = try EditableTarget.parse(text).targetCurve(id: id ?? "custom.\(base)", displayName: name ?? base, category: cat)
                } else {
                    curve = try TargetCurve.load(contentsOf: url, id: id, displayName: name, category: cat)
                }
            } catch {
                throw CLIError.failure("Cannot import \(file): \(error.localizedDescription)", code: "parse-error")
            }
            if TargetRegistry().isBuiltIn(id: curve.id) {
                throw CLIError.usage("\"\(curve.id)\" is a built-in target id; choose another --id")
            }
            let lib = context.targets
            try lib.save(curve)
            var points = 0
            if case .tabulated(let r) = curve.shape { points = r.count }
            try io.emit(Output(target: TargetsCommand.entry(curve, builtIn: false), points: points,
                               path: lib.url(for: curve.id).path)) {
                "Imported target \(curve.id) (\(curve.displayName), \(points) points)"
            }
        }
    }

    /// T48: writes a target as CSV in the format `targets import` (and the app's target import) reads.
    struct Export: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "export",
            abstract: "Export a target as CSV (frequency, dB at 1/12 octave; custom targets also keep their editor nodes).")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Target id (see `targets list`).") var id: String
        @Option(name: [.short, .long], help: "Output file (default: stdout).") var output: String?

        struct Output: Encodable { var target: String; var path: String?; var nodes: Int }

        func execute(_ io: CommandIO) throws {
            let curve = try context.targets.resolve(id)
            let editable = EditableTarget(curve: curve)
            let text = editable.csv(name: curve.displayName)
            if let output {
                do { try text.write(to: fileURL(output), atomically: true, encoding: .utf8) } catch {
                    throw CLIError.failure("Cannot write \(output): \(error.localizedDescription)", code: "io-error")
                }
                try io.emit(Output(target: curve.id, path: fileURL(output).path, nodes: editable.nodes.count)) {
                    "Exported \(curve.id) (\(editable.nodes.count) nodes) to \(output)"
                }
            } else {
                try io.emit(Output(target: curve.id, path: nil, nodes: editable.nodes.count)) { text.trimmingCharacters(in: .newlines) }
            }
        }
    }
}
