import ArgumentParser
import Foundation
import MPCore
import MPMeasure

struct AverageCommand: CalCommand {
    static let configuration = CommandConfiguration(
        commandName: "average",
        abstract: "Spatially average several measurements (e.g. mic positions around the listening seat).",
        discussion: """
        Power averaging (default) is the robust choice for different positions; vector averaging \
        needs phase and suits repeats at one position. Responses on different grids are resampled \
        onto the first measurement's grid. --align lo:hi first levels every response to the common \
        mean over that band. The quality verdict of the result is the worst input verdict.
        """)

    enum Method: String, ExpressibleByArgument, CaseIterable { case power, vector }

    @OptionGroup var global: GlobalOptions
    @Argument(help: "Measurement JSON files (two or more).") var measurements: [String]
    @Option(help: "Save the averaged measurement JSON here.") var save: String?
    @Option(help: "power | vector.") var method: Method = .power
    @Option(help: "Level-align responses over this band before averaging, e.g. 200:2000.") var align: FrequencyBand?
    @Option(help: "Label stored in the result.") var label: String?

    func validate() throws {
        guard measurements.count >= 2 else { throw ValidationError("Give at least two measurement files") }
    }

    static func average(_ docs: [MeasurementDocument], paths: [String], method: Method,
                        align: FrequencyBand?, label: String?) throws -> MeasurementDocument {
        guard let first = docs.first else { throw CLIError.usage("Nothing to average") }
        let grid = first.response.frequencies
        let responses: [FrequencyResponse] = try docs.enumerated().map { i, d in
            if d.response.frequencies == grid { return d.response }
            guard let r = d.response.resampled(to: grid, extrapolation: .hold) else {
                throw CLIError.failure("Cannot resample \(paths[i]) onto the first measurement's grid")
            }
            return r
        }
        let avg: FrequencyResponse
        do {
            avg = try ResponseAverager.average(responses, method: method == .power ? .power : .vector,
                                               alignment: align.map { .band(lower: $0.low, upper: $0.high) } ?? MPMeasure.LevelAlignment.none)
        } catch MeasurementError.missingPhase {
            throw CLIError.usage("Vector averaging needs phase in every measurement; use --method power")
        } catch {
            throw CLIError.failure("Averaging failed: \(error)")
        }
        var doc = MeasurementDocument(source: "average", label: label, response: avg)
        doc.averagedFrom = paths
        doc.sweep = first.sweep
        doc.micCalibration = docs.allSatisfy({ $0.micCalibration == first.micCalibration }) ? first.micCalibration : nil
        doc.quality = docs.compactMap(\.quality).max(by: { $0.severityRank < $1.severityRank })
        return doc
    }

    func execute(_ io: CommandIO) throws {
        let docs = try measurements.map(MeasurementDocument.load)
        if Set(docs.map { $0.micCalibration?.path ?? "" }).count > 1 {
            io.warn("inputs use different mic calibrations")
        }
        let doc = try Self.average(docs, paths: measurements, method: method, align: align, label: label)
        if let save {
            do { try doc.write(to: fileURL(save)) } catch {
                throw CLIError.failure("Cannot write \(save): \(error.localizedDescription)", code: "io-error")
            }
        }
        try io.emit(doc) {
            var s = "Averaged \(docs.count) measurements (\(method.rawValue))\n" + MeasurementPipeline.summary(doc)
            if let save { s += "\nSaved measurement to \(save)" }
            return s
        }
    }
}
