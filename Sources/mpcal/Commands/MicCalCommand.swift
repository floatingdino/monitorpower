import ArgumentParser
import Foundation
import MPAudio
import MPCore
import MPCurves
import MPMeasure

/// `mpcal miccal` (T26): derive a calibration file for an uncalibrated mic from a known reference.
struct MicCalCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "miccal",
        abstract: "Mic transfer calibration: derive a cal file for an uncalibrated mic from a reference.",
        discussion: """
        Methods: substitution (calibrated reference mic, then the DUT, same position), side-by-side \
        (both mics recorded at once on two input channels), loopback (electrical loopback into a \
        line input; flat source), known-response (a source whose response is already known, e.g. a \
        speaker measured earlier with a calibrated mic).

        DUT calibration = DUT measurement − reference measurement corrected by the reference cal (or \
        − the known response), smoothed, 0 dB at 1 kHz (the removed level is written as the \
        "*1000Hz" sensitivity header) and held flat outside the trustworthy range, which comes from \
        both measurements' usable range and effective SNR. The file stores the mic's response \
        (subtract to correct), like vendor files.

        `derive` works offline from saved measurement JSON / response files; `measure` plays one \
        sweep (same safety rules as `mpcal measure`) and derives straight away.
        """,
        subcommands: [MicCalDeriveCommand.self, MicCalMeasureCommand.self])
}

/// `--method` values.
enum MicCalMethodArgument: String, ExpressibleByArgument, CaseIterable {
    case substitution
    case sideBySide = "side-by-side"
    case loopback
    case knownResponse = "known-response"

    var method: MicTransferMethod {
        switch self {
        case .substitution: return .substitution
        case .sideBySide: return .sideBySide
        case .loopback: return .loopback
        case .knownResponse: return .knownResponse
        }
    }
}

extension MicCalibrationFileStyle: ExpressibleByArgument {
    public init?(argument: String) {
        switch argument.lowercased() {
        case "rew", "dayton", "txt": self = .rew
        case "minidsp", "umik": self = .miniDSP
        default: return nil
        }
    }
    public static var allValueStrings: [String] { ["rew", "minidsp"] }
}

/// `--smoothing default|none|<N>`.
struct MicCalSmoothingArgument: ExpressibleByArgument, Equatable {
    var smoothing: MicTransferSmoothing
    init(_ s: MicTransferSmoothing) { smoothing = s }
    init?(argument: String) {
        let a = argument.lowercased().replacingOccurrences(of: "1/", with: "")
        switch a {
        case "default": smoothing = .default
        case "none", "0": smoothing = .none
        default:
            guard let n = Int(a), (1...96).contains(n) else { return nil }
            smoothing = .fractionalOctave(n)
        }
    }
    var defaultValueDescription: String { "default" }
}

/// Options shared by `miccal derive` and `miccal measure`: how to derive and where to write.
struct MicCalDeriveOptions: ParsableArguments {
    @Option(help: "Reference mic calibration file (reference-mic methods). Applied to the reference measurement.")
    var referenceCal: String?
    @Flag(help: "The reference calibration file stores the correction (add it) rather than the mic's response.")
    var referenceCalInvert = false
    @Option(help: ArgumentHelp("Smoothing: default (1/12 oct, narrowing to 1/24 oct below 50 Hz), none, or N for constant 1/N octave.",
                               valueName: "default|none|N"))
    var smoothing = MicCalSmoothingArgument(.default)
    @Option(help: "Minimum combined effective SNR (dB) for a frequency to be trusted.") var minSnr: Double = 20
    @Option(help: ArgumentHelp("Limit the trustworthy range to lo:hi Hz (e.g. 30:18k).", valueName: "lo:hi"))
    var range: FrequencyBand?
    @Option(help: "Normalisation frequency, Hz (the curve is 0 dB here).") var normalizeAt: Double = 1000
    @Option(help: "Output grid density, points per octave.") var pointsPerOctave: Double = 24
    @Option(help: "Cal file layout: rew (Dayton-style *1000Hz header) or minidsp (Sens Factor header).")
    var format: MicCalibrationFileStyle = .rew
    @Flag(help: "Write the correction (negated response) instead of the mic's response; load such a file with --mic-cal-invert.")
    var writeCorrection = false
    @Option(help: "Serial number of the DUT, written into the file.") var serial: String?
    @Option(help: "Free-form label, written as a comment.") var label: String?
    @Option(help: "Write the calibration file here.") var save: String?

    func validate() throws {
        guard minSnr.isFinite, (0...120).contains(minSnr) else { throw ValidationError("--min-snr must be in [0, 120] dB") }
        guard normalizeAt.isFinite, normalizeAt > 0 else { throw ValidationError("--normalize-at must be > 0 Hz") }
        guard (3...96).contains(pointsPerOctave) else { throw ValidationError("--points-per-octave must be in [3, 96]") }
        if referenceCalInvert, referenceCal == nil { throw ValidationError("--reference-cal-invert needs --reference-cal") }
    }

    var options: MicTransferOptions {
        MicTransferOptions(smoothing: smoothing.smoothing, normalizationFrequency: normalizeAt, minimumSNRDB: minSnr,
                           limits: range?.range, pointsPerOctave: pointsPerOctave)
    }

    func loadReferenceCal() throws -> (MicCalibration, MicCalSummary)? {
        try MeasurementPipeline.loadMicCal(referenceCal, inverted: referenceCalInvert)
    }
}

/// Turning measurement documents into transfer inputs, running the derivation and reporting.
enum MicCalSupport {
    /// The document's effective SNR per band (at the band centres), or nil.
    static func effectiveSNR(_ q: QualitySummary?) -> FrequencyResponse? {
        guard let q else { return nil }
        let pts = q.bandSNR.compactMap { b in b.effectiveSNRDB.map { (b.centerFrequency, $0) } }
            .filter { $0.0 > 0 && $0.1.isFinite }.sorted { $0.0 < $1.0 }
        var f: [Double] = [], v: [Double] = []
        for (a, b) in pts where f.last.map({ a > $0 }) ?? true { f.append(a); v.append(b) }
        if f.count == 1 { return FrequencyResponse(frequencies: [f[0] / 2, f[0] * 2], magnitudeDB: [v[0], v[0]]) }
        return f.isEmpty ? nil : FrequencyResponse(frequencies: f, magnitudeDB: v)
    }

    /// A transfer input from a document: `uncalibrated` picks the response before mic calibration.
    static func input(_ doc: MeasurementDocument, uncalibrated: Bool) -> MicTransferInput {
        let r = uncalibrated ? (doc.uncalibratedResponse ?? doc.response) : doc.response
        return MicTransferInput(response: FrequencyResponse(frequencies: r.frequencies, magnitudeDB: r.magnitudeDB),
                                usableRange: doc.quality?.usableClosedRange, effectiveSNR: effectiveSNR(doc.quality))
    }

    /// The DUT side: always the uncalibrated response (a cal applied by mistake is removed again).
    static func dutInput(_ docs: [(path: String, doc: MeasurementDocument)], io: CommandIO) -> MicTransferInput {
        for (p, d) in docs where d.micCalibration != nil {
            io.note("note: \(p) was measured with a mic calibration applied; using its uncalibrated response")
        }
        return MicTransferInput.combining(docs.map { input($0.doc, uncalibrated: true) })!
    }

    /// The reference side for `method`, honouring calibrations saved in the documents.
    static func referenceInput(_ docs: [(path: String, doc: MeasurementDocument)], method: MicTransferMethod,
                               hasReferenceCal: Bool, io: CommandIO) -> MicTransferInput? {
        guard !docs.isEmpty else { return nil }
        var inputs: [MicTransferInput] = []
        for (p, d) in docs {
            if method.usesReferenceMic {
                if hasReferenceCal {
                    if d.micCalibration != nil {
                        io.note("note: \(p) already had a calibration applied; using its uncalibrated response with --reference-cal")
                    }
                    inputs.append(input(d, uncalibrated: true))
                } else if let c = d.micCalibration {
                    io.note("note: using the calibrated response saved in \(p) (calibration \(c.path))")
                    inputs.append(input(d, uncalibrated: false))
                } else {
                    io.warn("\(p) has no mic calibration and no --reference-cal was given: the result is relative to an uncalibrated reference mic")
                    inputs.append(input(d, uncalibrated: false))
                }
            } else {
                inputs.append(input(d, uncalibrated: false))
            }
        }
        return MicTransferInput.combining(inputs)
    }

    struct Report: Encodable {
        struct Range: Encodable { var low: Double; var high: Double }
        struct Point: Encodable { var frequency: Double; var dB: Double; var trusted: Bool }
        var method: String
        var dut: [String]
        var reference: [String]
        var referenceCalibration: MicCalSummary?
        var offsetDB: Double
        var normalizationFrequency: Double
        var trustedRange: Range
        var smoothing: String
        var repeatSpreadDB: Double?
        var reflectionRippleDB: Double?
        var warnings: [MicTransferWarning]
        var notes: [String]
        var format: String
        var storesCorrection: Bool
        var savedTo: String?
        var points: [Point]
    }

    /// Derives, writes (`--save`) and reports. Throws CLIError (exit 1) when nothing can be derived.
    static func run(dut: MicTransferInput, reference: MicTransferInput?, referenceCal: (MicCalibration, MicCalSummary)?,
                    method: MicTransferMethod, opts: MicCalDeriveOptions, dutNames: [String], referenceNames: [String],
                    io: CommandIO) throws {
        let result: MicTransferResult
        do {
            result = try MicTransferCalibrator.derive(dut: dut, reference: reference, referenceCalibration: referenceCal?.0,
                                                      method: method, options: opts.options)
        } catch let e as MicTransferError {
            throw CLIError.failure("Cannot derive a calibration: \(e.localizedDescription)", code: "miccal-failed")
        }
        var cal = result.calibration
        cal.serialNumber = opts.serial
        let tr = result.trustedRange
        var comments = [
            "MonitorPower mic transfer calibration (\(method.displayName))",
            "Normalised to 0 at \(Fmt.hz(opts.normalizeAt)) Hz; header level = DUT minus reference there: \(Fmt.db(result.offsetDB, 2)) (relative, not absolute)",
            "Trustworthy from \(Fmt.hz(tr.lowerBound)) to \(Fmt.hz(tr.upperBound)) Hz; held flat outside",
            "Smoothing: \(result.smoothing)",
        ]
        if let l = opts.label { comments.append(l) }
        if let save = opts.save {
            do { try cal.write(to: fileURL(save), style: opts.format, comments: comments, asCorrection: opts.writeCorrection) } catch {
                throw CLIError.failure("Cannot write \(save): \(error.localizedDescription)", code: "io-error")
            }
        }
        for w in result.warnings { io.warn(w.message) }
        let pts = zip(zip(cal.response.frequencies, cal.response.magnitudeDB), result.trusted).map {
            Report.Point(frequency: $0.0, dB: $0.1, trusted: $1)
        }
        let report = Report(method: method.rawValue, dut: dutNames, reference: referenceNames, referenceCalibration: referenceCal?.1,
                            offsetDB: result.offsetDB, normalizationFrequency: opts.normalizeAt,
                            trustedRange: .init(low: tr.lowerBound, high: tr.upperBound), smoothing: result.smoothing.description,
                            repeatSpreadDB: result.repeatSpreadDB, reflectionRippleDB: result.reflectionRippleDB,
                            warnings: result.warnings, notes: result.notes, format: opts.format.rawValue,
                            storesCorrection: opts.writeCorrection, savedTo: opts.save, points: pts)
        try io.emit(report) {
            var lines = ["Mic transfer calibration (\(method.displayName))"]
            lines.append("Trustworthy range: \(Fmt.hz(tr.lowerBound))–\(Fmt.hz(tr.upperBound)) Hz (outside: held flat, flagged)")
            lines.append("Level vs reference at \(Fmt.hz(opts.normalizeAt)) Hz: \(Fmt.db(result.offsetDB, 2)) dB (written as the sensitivity header)")
            if let s = result.repeatSpreadDB { lines.append("Repeat spread: \(Fmt.num(s, 2)) dB") }
            if let r = result.reflectionRippleDB { lines.append("Unsmoothed ripple: \(Fmt.num(r, 2)) dB RMS") }
            let shown = MeasurementPipeline.summaryFrequencies.filter { $0 >= cal.response.frequencies.first! && $0 <= cal.response.frequencies.last! }
            lines.append("DUT response, dB (* = outside the trustworthy range):")
            lines.append("  " + shown.map { f in
                "\(Fmt.hz(f)):\(Fmt.db(cal.deviation(at: f)))" + (tr.contains(f) ? "" : "*")
            }.joined(separator: " "))
            lines.append(contentsOf: result.notes.map { "Note: \($0)" })
            if let save = opts.save {
                lines.append("Saved \(opts.format == .miniDSP ? "miniDSP" : "REW")-style calibration to \(save)"
                             + (opts.writeCorrection ? " (stores the correction: load with --mic-cal-invert)" : ""))
            }
            return lines.joined(separator: "\n")
        }
    }
}

struct MicCalDeriveCommand: CalCommand {
    static let configuration = CommandConfiguration(
        commandName: "derive",
        abstract: "Derive a mic calibration offline from saved measurements (no audio I/O).",
        discussion: """
        --dut and --reference take measurement JSON files (from measure / analyze / average) or \
        response tables (REW / AutoEq / CSV). Repeat an option to average several measurements; \
        their spread is checked. Measurement JSON is preferred: it carries the usable range and \
        effective SNR that bound the trustworthy range.

        substitution / side-by-side: --reference is the calibrated reference mic's measurement. \
        Give its calibration with --reference-cal (the reference's uncalibrated response is used), \
        or omit it when the reference measurement already had the calibration applied. \
        known-response: --reference is the source's known response (already calibrated). \
        loopback: no --reference needed (flat source); one may be given.
        """)

    @OptionGroup var global: GlobalOptions
    @Option(help: "How the reference was obtained.") var method: MicCalMethodArgument
    @Option(help: "DUT measurement file (repeatable: averaged).") var dut: [String] = []
    @Option(help: "Reference measurement / known response file (repeatable: averaged).") var reference: [String] = []
    @OptionGroup var derive: MicCalDeriveOptions

    func validate() throws {
        guard !dut.isEmpty else { throw ValidationError("Missing expected argument '--dut <dut>'") }
        if reference.isEmpty, method != .loopback {
            throw ValidationError("--method \(method.rawValue) needs --reference")
        }
        if derive.referenceCal != nil, !method.method.usesReferenceMic {
            throw ValidationError("--reference-cal applies only to --method substitution or side-by-side")
        }
    }

    func execute(_ io: CommandIO) throws {
        let dutDocs = try dut.map { ($0, try MeasurementDocument.load($0)) }
        let refDocs = try reference.map { ($0, try MeasurementDocument.load($0)) }
        let refCal = try derive.loadReferenceCal()
        let dutInput = MicCalSupport.dutInput(dutDocs, io: io)
        let refInput = MicCalSupport.referenceInput(refDocs, method: method.method, hasReferenceCal: refCal != nil, io: io)
        try MicCalSupport.run(dut: dutInput, reference: refInput, referenceCal: refCal, method: method.method, opts: derive,
                              dutNames: dut, referenceNames: reference, io: io)
    }
}

struct MicCalMeasureCommand: CalCommand {
    static let configuration = CommandConfiguration(
        commandName: "measure",
        abstract: "Play one sweep, record the DUT (and reference), and derive a mic calibration.",
        discussion: """
        SAFETY: the same rules as `mpcal measure`: plays only on virtual outputs unless \
        --allow-physical-output is given, --level is mandatory (peak dBFS, at most −6), and the \
        exact signal, level and device are printed before playing. --dry-run prints the plan only.

        side-by-side: --dut-channel and --reference-channel are recorded simultaneously from \
        --input (one sweep); --reference-cal is the reference mic's calibration. \
        loopback: --dut-channel records a cable loopback of the driven output (flat source), or, with \
        --reference-channel, relative to another input. \
        known-response: --dut-channel records the source whose response --known holds (measured \
        earlier with a calibrated mic at the same position and level). \
        substitution needs a mic swap between two sweeps: run `mpcal measure` for each mic and then \
        `mpcal miccal derive --method substitution`.
        """)

    @OptionGroup var global: GlobalOptions
    @Option(help: "side-by-side, loopback or known-response.") var method: MicCalMethodArgument
    @Option(help: "Output device (name, unique part of a name, or UID).") var output: String
    @Option(help: ArgumentHelp("0-based output channel(s) to drive: one, a list (0,1), or repeat the option.", valueName: "n[,n…]"))
    var outChannel: [ChannelList]
    @Option(help: "Input device (name, unique part of a name, or UID).") var input: String
    @Option(help: "0-based input channel of the DUT (the mic or input being calibrated).") var dutChannel: Int
    @Option(help: "0-based input channel of the reference mic (side-by-side) or reference input (loopback).")
    var referenceChannel: Int?
    @Option(help: "Known source response file (known-response).") var known: String?
    @Option(parsing: .unconditional, help: ArgumentHelp("Sweep peak level in dBFS (required, ≤ −6). Example: --level -40.", valueName: "dBFS"))
    var level: Double
    @OptionGroup var sweep: SweepOptions
    @Option(help: "Save the DUT measurement JSON here.") var saveDut: String?
    @Option(help: "Save the reference measurement JSON here.") var saveReference: String?
    @Flag(help: "Allow playing on a physical (non-virtual) output device. Sound will come out of it.")
    var allowPhysicalOutput = false
    @Flag(help: "Resolve devices and print the plan, but do not play or record.") var dryRun = false
    @OptionGroup var derive: MicCalDeriveOptions

    func validate() throws {
        guard level.isFinite else { throw ValidationError("--level must be a finite dBFS value") }
        guard !outChannel.isEmpty else { throw ValidationError("Missing expected argument '--out-channel <n[,n…]>'") }
        guard dutChannel >= 0, (referenceChannel ?? 0) >= 0 else { throw ValidationError("Channels are 0-based and must be ≥ 0") }
        if let r = referenceChannel, r == dutChannel { throw ValidationError("--reference-channel must differ from --dut-channel") }
        switch method {
        case .substitution:
            throw ValidationError("substitution needs a mic swap between two sweeps: run `mpcal measure` for the reference and for the DUT at the same position, then `mpcal miccal derive --method substitution`")
        case .sideBySide:
            guard referenceChannel != nil else { throw ValidationError("--method side-by-side needs --reference-channel") }
            guard known == nil else { throw ValidationError("--known applies only to --method known-response") }
        case .loopback:
            guard known == nil else { throw ValidationError("--known applies only to --method known-response") }
        case .knownResponse:
            guard known != nil else { throw ValidationError("--method known-response needs --known <file>") }
            guard referenceChannel == nil else { throw ValidationError("--reference-channel does not apply to --method known-response") }
        }
        if derive.referenceCal != nil, method != .sideBySide {
            throw ValidationError("--reference-cal applies only to --method side-by-side here")
        }
        if saveReference != nil, referenceChannel == nil { throw ValidationError("--save-reference needs --reference-channel") }
    }

    /// The equivalent `mpcal measure` invocation for the DUT channel: reusing its parser and `plan`
    /// applies exactly the same safety and device checks.
    func measureArguments() -> [String] {
        var a = ["--output", output, "--input", input, "--in-channel", String(dutChannel), "--level=\(level)",
                 "--start=\(sweep.start)", "--end=\(sweep.end)", "--duration=\(sweep.duration)", "--repeats=\(sweep.repeats)",
                 "--lead=\(sweep.lead)", "--tail=\(sweep.tail)", "--gap=\(sweep.gap)"]
        for c in ChannelList.flatten(outChannel) { a += ["--out-channel", String(c)] }
        if allowPhysicalOutput { a.append("--allow-physical-output") }
        return a
    }

    struct Plan: Encodable {
        var method: String
        var measure: MeasureCommand.Plan
        var dutChannel: Int
        var referenceChannel: Int?
        var known: String?
    }

    func execute(_ io: CommandIO) throws {
        try MeasureSafety.checkLevel(level)
        let measure: MeasureCommand
        do { measure = try MeasureCommand.parse(measureArguments()) } catch {
            throw CLIError.usage(MeasureCommand.message(for: error))
        }
        let devices = try MPCalEnvironment.deviceProvider.devices()
        let p = try measure.plan(devices: devices)
        if let r = referenceChannel, r >= p.input.inputChannels {
            throw CLIError.usage("--reference-channel \(r) does not exist on \(p.input.name) (\(p.input.inputChannels) input channels, 0-based)")
        }
        // Load every file before any sound.
        let refCal = try derive.loadReferenceCal()
        let knownDoc = try known.map { try MeasurementDocument.load($0) }

        var announcement = MeasureCommand.announcement(p)
        announcement += " DUT on input channel \(dutChannel)" + (referenceChannel.map { ", reference on input channel \($0) (recorded at the same time)" } ?? "") + "."
        io.note(announcement)
        if dryRun {
            struct DryRun: Encodable { var dryRun = true; var plan: Plan }
            try io.emit(DryRun(plan: Plan(method: method.rawValue, measure: p, dutChannel: dutChannel, referenceChannel: referenceChannel,
                                          known: known))) { "Dry run: nothing was played." }
            return
        }

        let sweepSignal = LogSweep(config: p.sweep)
        let channels = [dutChannel] + (referenceChannel.map { [$0] } ?? [])
        let session = PlayRecordSession.Configuration(
            outputDeviceUID: p.output.uid, outputChannels: p.outputChannels,
            inputDeviceUID: p.input.uid, inputChannels: channels,
            sampleRate: p.sampleRate, maxOutputGainDB: p.levelDBFS, tailSeconds: 0.5,
            allowPhysicalOutput: p.allowPhysicalOutput && p.output.isPhysical)
        let captured: CapturedAudio
        do { captured = try MPCalEnvironment.audioRunner.playRecord(session, signal: sweepSignal.playback) } catch let e as MPAudioError {
            if case .physicalOutputNotAllowed = e { throw CLIError.safety(e.description) }
            throw CLIError.failure("Audio I/O failed: \(e.description)", code: "audio-error")
        }
        guard captured.recording.count == channels.count else {
            throw CLIError.failure("Audio I/O returned \(captured.recording.count) channels, expected \(channels.count)", code: "audio-error")
        }
        if !captured.isClean {
            io.warn("audio I/O was not clean (\(captured.overloadCount) overloads, \(captured.discontinuityCount) discontinuities); consider re-measuring")
        }

        func analyse(_ index: Int, channel: Int, cal: (MicCalibration, MicCalSummary)?, label: String) throws -> MeasurementDocument {
            let outcome = try MeasurementPipeline.analyze(recording: captured.recording[index], loopback: nil, sweep: sweepSignal,
                                                          micCal: cal, source: "measure", label: label)
            var doc = outcome.document
            doc.capture = CaptureInfo(output: p.output, outputChannel: p.outputChannel, outputChannels: p.outputChannels,
                                      input: p.input, inputChannel: channel, loopbackChannel: nil, sampleRate: captured.sampleRate,
                                      appliedGainDB: captured.appliedGainDB, reportedRoundTripFrames: captured.reportedRoundTripFrames,
                                      usedPrivateAggregate: captured.usedPrivateAggregate, overloadCount: captured.overloadCount,
                                      discontinuityCount: captured.discontinuityCount)
            return doc
        }
        let dutDoc = try analyse(0, channel: dutChannel, cal: nil, label: derive.label.map { "\($0) (DUT)" } ?? "miccal DUT")
        var refDoc: MeasurementDocument?
        if let r = referenceChannel {
            refDoc = try analyse(1, channel: r, cal: method == .sideBySide ? refCal : nil,
                                 label: derive.label.map { "\($0) (reference)" } ?? "miccal reference")
        }
        for (doc, path) in [(Optional(dutDoc), saveDut), (refDoc, saveReference)] {
            guard let doc, let path else { continue }
            do { try doc.write(to: fileURL(path)) } catch {
                throw CLIError.failure("Cannot write \(path): \(error.localizedDescription)", code: "io-error")
            }
            io.note("Saved measurement to \(path)")
        }
        if let v = dutDoc.quality, v.verdict == "fail" { io.warn("the DUT measurement failed its quality check: \(v.issues.first?.message ?? "")") }
        if let v = refDoc?.quality, v.verdict == "fail" { io.warn("the reference measurement failed its quality check: \(v.issues.first?.message ?? "")") }

        if method == .sideBySide, refCal == nil {
            io.warn("no --reference-cal: the result is relative to an uncalibrated reference mic")
        }
        let dutInput = MicCalSupport.input(dutDoc, uncalibrated: true)
        var refInput: MicTransferInput?
        var refNames: [String] = []
        if let refDoc {
            refInput = MicCalSupport.input(refDoc, uncalibrated: true)
            refNames = [saveReference ?? "input channel \(referenceChannel!)"]
        } else if let knownDoc, let known {
            refInput = MicCalSupport.input(knownDoc, uncalibrated: false)
            refNames = [known]
        }
        try MicCalSupport.run(dut: dutInput, reference: refInput, referenceCal: method == .sideBySide ? refCal : nil,
                              method: method.method, opts: derive, dutNames: [saveDut ?? "input channel \(dutChannel)"],
                              referenceNames: refNames, io: io)
    }
}
