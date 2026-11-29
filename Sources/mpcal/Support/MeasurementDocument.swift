import Foundation
import MPCore
import MPCurves
import MPMeasure

/// Codable snapshot of `MPMeasure.QualityReport` (which is not Codable and is still evolving).
struct QualitySummary: Codable, Equatable {
    struct Issue: Codable, Equatable {
        var severity: String
        var code: String
        var message: String
    }
    struct Band: Codable, Equatable {
        var centerFrequency: Double
        var snrDB: Double
    }

    /// "pass", "warn" or "fail".
    var verdict: String
    var issues: [Issue]
    var clippedSampleCount: Int
    var peakDBFS: Double
    var rmsDBFS: Double
    var noiseFloorDBFS: Double?
    var bandSNR: [Band]
    var irPeakToNoiseDB: Double?

    init(_ q: QualityReport) {
        verdict = String(describing: q.verdict)
        issues = q.issues.map { Issue(severity: String(describing: $0.severity), code: $0.code.rawValue, message: $0.message) }
        clippedSampleCount = q.clippedSampleCount
        peakDBFS = q.peakDBFS
        rmsDBFS = q.rmsDBFS
        noiseFloorDBFS = q.noiseFloorDBFS
        bandSNR = q.bandSNR.map { Band(centerFrequency: $0.centerFrequency, snrDB: $0.snrDB) }
        irPeakToNoiseDB = q.irPeakToNoiseDB
    }

    static let severityOrder = ["pass", "warn", "fail"]
    var severityRank: Int { Self.severityOrder.firstIndex(of: verdict) ?? 2 }
}

/// Info about the microphone calibration applied to a measurement.
struct MicCalSummary: Codable, Equatable {
    var path: String
    var format: String
    var points: Int
    var sensitivityDB: Double?
    var sensitivityFrequencyHz: Double?
    var serialNumber: String?

    init(path: String, cal: MicCalibration) {
        self.path = path
        format = cal.format.rawValue
        points = cal.response.count
        sensitivityDB = cal.sensitivityDB
        sensitivityFrequencyHz = cal.sensitivityFrequencyHz
        serialNumber = cal.serialNumber
    }
}

/// Devices and channels a measurement was captured with.
struct CaptureInfo: Codable, Equatable {
    var output: DeviceInfo
    var outputChannel: Int
    var input: DeviceInfo
    var inputChannel: Int
    var loopbackChannel: Int?
    var sampleRate: Double
    var appliedGainDB: Double
    var reportedRoundTripFrames: Int
    var usedPrivateAggregate: Bool
    var overloadCount: Int
    var discontinuityCount: Int
}

/// A saved measurement (`--save <file>.json`): the response plus everything needed to interpret it.
struct MeasurementDocument: Codable, Equatable {
    static let formatIdentifier = "monitorpower.measurement"
    static let currentVersion = 1

    var format: String = MeasurementDocument.formatIdentifier
    var version: Int = MeasurementDocument.currentVersion
    var createdAt: Date
    /// How the response was produced: "measure", "analyze", "average", "import" or "synthetic".
    var source: String
    var label: String?
    /// Measured magnitude (dB, unsmoothed) after mic calibration; this is what `fit`/`verify` use.
    var response: FrequencyResponse
    /// Response before mic calibration (present only when a calibration was applied).
    var uncalibratedResponse: FrequencyResponse?
    var quality: QualitySummary?
    var sweep: SweepConfig?
    var latencySamples: Int?
    var latencySeconds: Double?
    /// Loopback-referenced delay (measurement latency − loopback latency), when a loopback was recorded.
    var acousticDelaySamples: Int?
    var capture: CaptureInfo?
    var micCalibration: MicCalSummary?
    /// Recording file this was analysed from (`analyze`) or saved to (`measure --save-wav`).
    var recordingPath: String?
    var recordingChannel: Int?
    /// Input files of an `average`.
    var averagedFrom: [String]?

    init(createdAt: Date = Date(), source: String, label: String? = nil, response: FrequencyResponse) {
        self.createdAt = createdAt; self.source = source; self.label = label; self.response = response
    }

    // MARK: I/O

    func write(to url: URL) throws {
        try CalJSON.encoder().encode(self).write(to: url, options: .atomic)
    }

    /// Reads a measurement JSON document. Other files (REW / AutoEq / CSV frequency-response
    /// tables) are accepted too and wrapped as an "import" document.
    static func load(_ path: String) throws -> MeasurementDocument {
        let url = fileURL(path)
        guard let data = try? Data(contentsOf: url) else {
            throw CLIError.notFound("Cannot read measurement file \(path)")
        }
        let trimmed = data.first(where: { !($0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09) })
        if trimmed == UInt8(ascii: "{") {
            let doc: MeasurementDocument
            do { doc = try CalJSON.decoder().decode(MeasurementDocument.self, from: data) } catch {
                throw CLIError.failure("\(path) is not a valid measurement file: \(error)", code: "parse-error")
            }
            guard doc.format == formatIdentifier else {
                throw CLIError.failure("\(path): unknown format \"\(doc.format)\"", code: "parse-error")
            }
            try doc.validate(path: path)
            return doc
        }
        do {
            let table = try ResponseFileParser.parse(contentsOf: url)
            var doc = MeasurementDocument(source: "import", label: url.deletingPathExtension().lastPathComponent,
                                          response: FrequencyResponse(frequencies: table.response.frequencies,
                                                                      magnitudeDB: table.response.magnitudeDB))
            doc.recordingPath = path
            return doc
        } catch {
            throw CLIError.failure("\(path) is neither a measurement JSON nor a response table: \(error)", code: "parse-error")
        }
    }

    /// Rejects responses whose arrays disagree (synthesized decoding does not check).
    func validate(path: String) throws {
        let r = response
        guard r.count >= 2, r.magnitudeDB.count == r.count, r.phaseDeg == nil || r.phaseDeg!.count == r.count,
              zip(r.frequencies, r.frequencies.dropFirst()).allSatisfy({ $0 < $1 }), r.frequencies.first! > 0 else {
            throw CLIError.failure("\(path): response arrays are inconsistent or not ascending", code: "parse-error")
        }
    }
}

/// Shared analysis step of `measure` and `analyze`.
enum MeasurementPipeline {
    struct Outcome {
        var result: MeasurementResult
        var document: MeasurementDocument
    }

    /// Loads a mic calibration file.
    static func loadMicCal(_ path: String?) throws -> (MicCalibration, MicCalSummary)? {
        guard let path else { return nil }
        do {
            let cal = try MicCalibration.load(contentsOf: fileURL(path))
            return (cal, MicCalSummary(path: path, cal: cal))
        } catch {
            throw CLIError.failure("Cannot read mic calibration \(path): \(error.localizedDescription)", code: "parse-error")
        }
    }

    /// Analyses a recording of `sweep.playback` (index 0 aligned with playback start), applies the
    /// mic calibration, and measures the delay against an optional loopback channel.
    static func analyze(recording: [Float], loopback: [Float]?, sweep: LogSweep,
                        micCal: (MicCalibration, MicCalSummary)?, source: String, label: String?) throws -> Outcome {
        let result: MeasurementResult
        do { result = try MeasurementAnalyzer.analyze(recording: recording, sweep: sweep) } catch {
            throw CLIError.failure("Analysis failed: \(error)", code: "analysis-failed")
        }
        var doc = MeasurementDocument(source: source, label: label, response: result.response)
        if let (cal, info) = micCal {
            doc.uncalibratedResponse = result.response
            doc.response = cal.apply(to: result.response)
            doc.micCalibration = info
        }
        doc.quality = QualitySummary(result.quality)
        doc.sweep = sweep.config
        doc.latencySamples = result.latencySamples
        doc.latencySeconds = result.latencySeconds
        if let loopback {
            let ref = try MeasurementAnalyzer.analyze(recording: loopback, sweep: sweep)
            doc.acousticDelaySamples = result.latencySamples - ref.latencySamples
        }
        return Outcome(result: result, document: doc)
    }

    /// Standard display frequencies for summaries.
    static let summaryFrequencies: [Double] = [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]

    /// Human-readable summary of a measurement document.
    static func summary(_ doc: MeasurementDocument) -> String {
        var lines: [String] = []
        if let q = doc.quality {
            lines.append("Verdict: \(q.verdict.uppercased())")
            for i in q.issues { lines.append("  - [\(i.severity)] \(i.message)") }
            lines.append("Input peak \(Fmt.db(q.peakDBFS)) dBFS, sweep rms \(Fmt.db(q.rmsDBFS)) dBFS, noise floor "
                         + "\(Fmt.db(q.noiseFloorDBFS)) dBFS, IR peak/noise \(Fmt.db(q.irPeakToNoiseDB)) dB")
            if !q.bandSNR.isEmpty {
                lines.append("Band SNR (dB): " + q.bandSNR.map { "\(Fmt.hz($0.centerFrequency)):\(String(format: "%.0f", $0.snrDB))" }
                    .joined(separator: " "))
            }
        }
        if let l = doc.latencySamples {
            lines.append("Latency: \(l) samples" + (doc.latencySeconds.map { String(format: " (%.2f ms)", $0 * 1000) } ?? ""))
        }
        if let a = doc.acousticDelaySamples, let fs = doc.sweep?.sampleRate {
            lines.append(String(format: "Delay vs loopback: %d samples (%.2f ms, ≈ %.2f m at 343 m/s)",
                                a, Double(a) / fs * 1000, Double(a) / fs * 343))
        }
        if let c = doc.micCalibration {
            lines.append("Mic calibration: \(c.path) (\(c.format), \(c.points) points)")
        }
        let r = doc.response.smoothed(octaveFraction: 3)
        if let range = r.range {
            lines.append("Response, 1/3-oct smoothed (dB):")
            let pts = summaryFrequencies.filter { range.contains($0) }
            lines.append("  " + pts.map { "\(Fmt.hz($0)):\(Fmt.db(r.magnitude(at: $0)))" }.joined(separator: " "))
            lines.append("  range \(Fmt.hz(range.lowerBound))–\(Fmt.hz(range.upperBound)) Hz, \(r.count) points")
        }
        return lines.joined(separator: "\n")
    }
}
