import ArgumentParser
import Foundation
import MPCore
import MPCurves

struct TargetsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "targets",
        abstract: "List, inspect and import target curves.",
        discussion: "Imported targets are stored as JSON in <store>/Targets and can be used by id anywhere a target is accepted.",
        subcommands: [List.self, Show.self, Import.self],
        defaultSubcommand: List.self)

    struct Entry: Encodable {
        var id: String
        var name: String
        var category: String
        var builtIn: Bool
        var isApproximation: Bool
        var description: String
        var attribution: String
    }

    static func entry(_ c: TargetCurve, builtIn: Bool) -> Entry {
        Entry(id: c.id, name: c.displayName, category: c.category.rawValue, builtIn: builtIn,
              isApproximation: c.isApproximation, description: c.description, attribution: c.attribution)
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
                    [$0.id, $0.name + ($0.isApproximation ? " (approx.)" : ""), $0.category, $0.builtIn ? "built-in" : "imported"]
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
            do { curve = try TargetCurve.load(contentsOf: fileURL(file), id: id, displayName: name, category: cat) } catch {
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
}
