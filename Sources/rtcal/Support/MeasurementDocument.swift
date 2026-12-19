import Foundation
import RTCore
import RTCurves
import RTMeasure

/// The measurement document's quality section, mapped from `RTMeasure.QualityReport` (Codable with a
/// stable schema since T20). Keeps the original summary keys (older documents still decode) and adds
/// the T19 per-band/usable-range data; every added key is optional.
struct QualitySummary: Codable, Equatable {
    struct Issue: Codable, Equatable {
        var severity: String
        var code: String
        var message: String
    }
    struct Band: Codable, Equatable {
        var centerFrequency: Double
        /// Raw (pre-deconvolution) SNR, dB.
        var snrDB: Double
        /// Effective SNR of the reported response, dB (what the verdict uses).
        var effectiveSNRDB: Double?
        /// Background noise in the octave, dBFS.
        var noiseDBFS: Double?
    }
    struct Range: Codable, Equatable {
        var low: Double
        var high: Double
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
    /// Frequency range whose effective SNR reaches the fail threshold: what `fit` may use.
    var usableRange: Range?
    /// Octave bands (centres, Hz) below the effective-SNR fail threshold.
    var unreliableBands: [Double]?
    /// Octave bands between the fail and warn thresholds.
    var marginalBands: [Double]?
    /// How to bring weak bands up (longer sweep / repeats / level).
    var recommendation: SweepRecommendation?
    /// Narrow lines in the background noise (machinery, mains…).
    var tonalNoise: TonalNoise?
    /// 50/60 Hz mains hum, when detected.
    var mainsHum: MainsHum?
    /// Mean of the silent samples (linear, full scale 1).
    var dcOffset: Double?
    /// Broadband silence RMS incl. DC/drift, dBFS.
    var rawNoiseFloorDBFS: Double?
    /// Share of the in-band noise below 100 Hz (0…1).
    var lowFrequencyNoiseFraction: Double?

    init(_ q: QualityReport) {
        verdict = q.verdict.name
        issues = q.issues.map { Issue(severity: $0.severity.name, code: $0.code.rawValue, message: $0.message) }
        clippedSampleCount = q.clippedSampleCount
        peakDBFS = q.peakDBFS
        rmsDBFS = q.rmsDBFS
        noiseFloorDBFS = q.noiseFloorDBFS
        bandSNR = q.bandSNR.map { Band(centerFrequency: $0.centerFrequency, snrDB: $0.snrDB,
                                       effectiveSNRDB: $0.effectiveSNRDB, noiseDBFS: $0.noiseDBFS) }
        irPeakToNoiseDB = q.irPeakToNoiseDB
        usableRange = q.usableRange.map { Range(low: $0.lowerBound, high: $0.upperBound) }
        unreliableBands = q.unreliableBands
        marginalBands = q.marginalBands
        recommendation = q.recommendation
        tonalNoise = q.tonalNoise
        mainsHum = q.mainsHum
        dcOffset = q.dcOffset
        rawNoiseFloorDBFS = q.rawNoiseFloorDBFS
        lowFrequencyNoiseFraction = q.lowFrequencyNoiseFraction
    }

    static let severityOrder = ["pass", "warn", "fail"]
    var severityRank: Int { Self.severityOrder.firstIndex(of: verdict) ?? 2 }

    /// `usableRange` as a closed range (nil when absent or inverted).
    var usableClosedRange: ClosedRange<Double>? {
        guard let r = usableRange, r.low > 0, r.high >= r.low else { return nil }
        return r.low...r.high
    }
}

/// Preamp compensation applied by `measure --compensate-preamp` / `verify --compensate-preamp`.
struct PreampCompensation: Codable, Equatable {
    /// Profile whose preamp was compensated ("name (uuid)" or a file path).
    var profile: String
    /// The profile's preamp, dB (≤ 0 normally).
    var preampDB: Double
    /// dB added to the response so its level matches the uncorrected scale (= −preampDB).
    var responseOffsetDB: Double
    /// Extra sweep level used to keep the SNR (measure only), dB.
    var sweepBoostDB: Double?
}

/// Info about the microphone calibration applied to a measurement.
struct MicCalSummary: Codable, Equatable {
    var path: String
    var format: String
    var points: Int
    var sensitivityDB: Double?
    var sensitivityFrequencyHz: Double?
    var serialNumber: String?
    /// True when the file was applied as a correction (added) instead of a response (T23, `--mic-cal-invert`).
    var inverted: Bool?

    init(path: String, cal: MicCalibration) {
        self.path = path
        format = cal.format.rawValue
        points = cal.response.count
        sensitivityDB = cal.sensitivityDB
        sensitivityFrequencyHz = cal.sensitivityFrequencyHz
        serialNumber = cal.serialNumber
        inverted = cal.inverted ? true : nil
    }
}

/// Devices and channels a measurement was captured with.
struct CaptureInfo: Codable, Equatable {
    var output: DeviceInfo
    var outputChannel: Int
    /// Every driven output channel (T23; absent in older files = just `outputChannel`).
    var outputChannels: [Int]?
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
    static let formatIdentifier = "roomtone.measurement"
    /// Identifier written before the rename from MonitorPower; still accepted when reading.
    static let legacyFormatIdentifier = "monitorpower.measurement"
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
    /// Sub-sample acoustic delay vs the loopback timing reference (T20).
    var acousticDelayFractionalSamples: Double?
    /// Acoustic delay in seconds.
    var acousticDelaySeconds: Double?
    /// Arrival of the loopback reference relative to playback start, samples (device round trip).
    var loopbackLatencySamples: Double?
    /// Preamp compensation applied to this measurement, if any.
    var preampCompensation: PreampCompensation?
    var capture: CaptureInfo?
    var micCalibration: MicCalSummary?
    /// Recording file this was analysed from (`analyze`) or saved to (`measure --save-wav`).
    var recordingPath: String?
    var recordingChannel: Int?
    /// Input files of an `average`.
    var averagedFrom: [String]?
    /// T38: "sweep" or "moving-mic" (absent in older files and for sweeps written before T38 = sweep).
    var method: String?
    /// T38: moving-mic capture details (magnitude only: no latency/delay fields are set).
    var movingMic: MovingMicDocumentInfo?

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
            guard doc.format == formatIdentifier || doc.format == legacyFormatIdentifier else {
                throw CLIError.failure("\(path): unknown format \"\(doc.format)\"", code: "parse-error")
            }
            try doc.validate(path: path)
            return doc
        }
        do {
            let response = try ResponseFileParser.measurement(contentsOf: url, includePhase: false)
            var doc = MeasurementDocument(source: "import", label: url.deletingPathExtension().lastPathComponent,
                                          response: response)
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

    /// Loads a mic calibration file (`inverted`: the file stores the correction, see `MicCalibration.inverted`).
    static func loadMicCal(_ path: String?, inverted: Bool = false) throws -> (MicCalibration, MicCalSummary)? {
        guard let path else { return nil }
        do {
            let cal = try MicCalibration.load(contentsOf: fileURL(path)).withInversion(inverted)
            return (cal, MicCalSummary(path: path, cal: cal))
        } catch {
            throw CLIError.failure("Cannot read mic calibration \(path): \(error.localizedDescription)", code: "parse-error")
        }
    }

    /// Analyses a recording of `sweep.playback` (index 0 aligned with playback start), applies the
    /// mic calibration, and measures the delay against an optional loopback channel (RTMeasure's
    /// timing-reference analysis). `responseOffsetDB` is added to the response (preamp compensation).
    static func analyze(recording: [Float], loopback: [Float]?, sweep: LogSweep,
                        micCal: (MicCalibration, MicCalSummary)?, source: String, label: String?,
                        responseOffsetDB: Double = 0) throws -> Outcome {
        let result: MeasurementResult
        var config = AnalysisConfig()
        config.level.additionalOffsetDB = responseOffsetDB
        do {
            if let loopback {
                result = try MeasurementAnalyzer.analyze(recording: recording, timingReference: loopback, sweep: sweep,
                                                         config: config)
            } else {
                result = try MeasurementAnalyzer.analyze(recording: recording, sweep: sweep, config: config)
            }
        } catch {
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
        if let t = result.timingReference {
            doc.acousticDelaySamples = Int(t.acousticDelaySamples.rounded())
            doc.acousticDelayFractionalSamples = t.acousticDelaySamples
            doc.acousticDelaySeconds = t.acousticDelaySeconds
            doc.loopbackLatencySamples = t.latencySamples
        }
        return Outcome(result: result, document: doc)
    }

    /// Usable range, weak bands, advice, noise character and DC offset as summary lines.
    static func qualityDetails(_ q: QualitySummary) -> [String] {
        var lines: [String] = []
        if let r = q.usableRange {
            lines.append("Usable range: \(Fmt.hz(r.low))–\(Fmt.hz(r.high)) Hz (effective SNR above the fail threshold)")
        } else if !q.bandSNR.isEmpty {
            lines.append("Usable range: none")
        }
        if let u = q.unreliableBands, !u.isEmpty { lines.append("Unreliable bands: " + u.map { Fmt.hz($0) + " Hz" }.joined(separator: ", ")) }
        if let m = q.marginalBands, !m.isEmpty { lines.append("Marginal bands: " + m.map { Fmt.hz($0) + " Hz" }.joined(separator: ", ")) }
        if let r = q.recommendation {
            var s = "Recommendation: "
            if !r.bands.isEmpty, r.energyScale > 1 {
                s += String(format: "×%.1f sweep energy for %@ (a %.1f s sweep, %d repeats, or +%.1f dB)",
                            r.energyScale, r.bands.map { Fmt.hz($0) + " Hz" }.joined(separator: ", "),
                            r.suggestedDuration, r.suggestedRepeats, r.levelIncreaseDB)
            } else {
                s += "no sweep change reaches the target"
            }
            if !r.unreachableBands.isEmpty {
                s += "; out of reach: " + r.unreachableBands.map { Fmt.hz($0) + " Hz" }.joined(separator: ", ")
                    + " (reduce the background noise)"
            }
            lines.append(s)
        }
        if let h = q.mainsHum {
            lines.append(String(format: "Mains hum: %g Hz, lines %@ Hz, %.0f dBFS", h.fundamental,
                                h.lineFrequencies.map { String(format: "%g", $0) }.joined(separator: ", "), h.levelDBFS))
        }
        if let t = q.tonalNoise, !t.tones.isEmpty {
            var s = "Tonal noise: " + t.tones.prefix(6).map { String(format: "%.1f", $0.frequency) }.joined(separator: ", ")
                + (t.tones.count > 6 ? ", …" : "") + String(format: " Hz (%.0f dBFS)", t.levelDBFS)
            if let f0 = t.seriesFundamental { s += String(format: ", harmonic series of %.2f Hz (%.0f rpm)", f0, 60 * f0) }
            lines.append(s)
        }
        if let dc = q.dcOffset {
            lines.append(String(format: "DC offset: %.1e (%.0f dBFS)", dc, 20 * log10(max(abs(dc), 1e-12))))
        }
        return lines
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
                if q.bandSNR.contains(where: { $0.effectiveSNRDB != nil }) {
                    lines.append("Effective SNR (dB): " + q.bandSNR.map {
                        "\(Fmt.hz($0.centerFrequency)):\($0.effectiveSNRDB.map { String(format: "%.0f", $0) } ?? "-")"
                    }.joined(separator: " "))
                }
            }
            lines.append(contentsOf: qualityDetails(q))
        }
        if let l = doc.latencySamples {
            lines.append("Latency: \(l) samples" + (doc.latencySeconds.map { String(format: " (%.2f ms)", $0 * 1000) } ?? ""))
        }
        if let a = doc.acousticDelayFractionalSamples ?? doc.acousticDelaySamples.map(Double.init), let fs = doc.sweep?.sampleRate {
            lines.append(String(format: "Delay vs loopback: %.1f samples (%.2f ms, ≈ %.2f m at 343 m/s)",
                                a, a / fs * 1000, a / fs * 343)
                         + (doc.loopbackLatencySamples.map { String(format: "; loopback round trip %.1f samples", $0) } ?? ""))
        }
        if let c = doc.preampCompensation {
            lines.append("Preamp compensation: \(Fmt.db(c.preampDB, 2)) dB preamp of \(c.profile); response +\(Fmt.num(c.responseOffsetDB, 2)) dB"
                         + (c.sweepBoostDB.map { ", sweep +\(Fmt.num($0, 2)) dB" } ?? ""))
        }
        if let c = doc.micCalibration {
            lines.append("Mic calibration: \(c.path) (\(c.format), \(c.points) points" + (c.inverted == true ? ", inverted: added as a correction" : "") + ")")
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
