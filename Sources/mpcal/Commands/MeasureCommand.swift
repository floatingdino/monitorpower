import ArgumentParser
import Foundation
import MPAudio
import MPCore
import MPMeasure

/// Sweep shape options shared by `measure` and `analyze`.
struct SweepOptions: ParsableArguments {
    @Option(name: .customLong("start"), help: "Sweep start frequency, Hz.") var start: Double = 20
    @Option(name: .customLong("end"), help: "Sweep end frequency, Hz (≤ sample rate / 2; ≥ 22 kHz keeps 20 kHz accurate).")
    var end: Double = 22_000
    @Option(help: "Sweep duration in seconds (adjusted slightly for a synchronised sweep).") var duration: Double = 3
    @Option(help: "Number of back-to-back sweeps, synchronously averaged.") var repeats: Int = 1
    @Option(help: "Leading silence, seconds (also the noise-floor window).") var lead: Double = 0.5
    @Option(help: "Trailing silence, seconds.") var tail: Double = 1
    @Option(help: "Silence between repeats, seconds.") var gap: Double = 1

    func validate() throws {
        guard start > 0, end > start else { throw ValidationError("Need 0 < --start < --end") }
        guard duration > 0, duration <= 60 else { throw ValidationError("--duration must be in (0, 60] s") }
        guard (1...32).contains(repeats) else { throw ValidationError("--repeats must be 1…32") }
        guard lead >= 0, lead <= 10, tail >= 0, tail <= 10, gap >= 0, gap <= 10 else {
            throw ValidationError("--lead/--tail/--gap must be in [0, 10] s")
        }
    }

    func config(sampleRate: Double, levelDBFS: Double) throws -> SweepConfig {
        guard end <= sampleRate / 2 else {
            throw CLIError.usage("--end \(Fmt.hz(end)) Hz is above Nyquist (\(Fmt.hz(sampleRate / 2)) Hz at \(Int(sampleRate)) Hz)")
        }
        return SweepConfig(startFrequency: start, endFrequency: end, duration: duration, sampleRate: sampleRate,
                           amplitudeDBFS: levelDBFS, leadingSilence: lead, trailingSilence: tail,
                           repeats: repeats, interSweepGap: gap)
    }
}

/// A comma-separated list of 0-based channels, e.g. `0,1` (T23: `--out-channel` takes one or several, and is repeatable).
struct ChannelList: ExpressibleByArgument, Equatable {
    var channels: [Int]
    init(_ channels: [Int]) { self.channels = channels }
    init?(argument: String) {
        let parts = argument.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var out: [Int] = []
        for p in parts {
            guard let v = Int(p) else { return nil }
            out.append(v)
        }
        guard !out.isEmpty else { return nil }
        channels = out
    }
    var defaultValueDescription: String { channels.map(String.init).joined(separator: ",") }

    /// Flattens repeated options into sorted unique channels.
    static func flatten(_ lists: [ChannelList]) -> [Int] { Array(Set(lists.flatMap(\.channels))).sorted() }
}

/// Audio-safety rules for `measure`.
enum MeasureSafety {
    /// Loudest allowed sweep peak, dBFS.
    static let maxLevelDBFS = -6.0

    /// A non-finite level is a usage error (64); a level above the −6 dBFS limit is an audio-safety refusal (3).
    static func checkLevel(_ level: Double) throws {
        guard level.isFinite else { throw ValidationError("--level must be a finite dBFS value") }
        guard level <= maxLevelDBFS else {
            throw CLIError.safety("--level \(Fmt.num(level, 1)) dBFS is louder than the \(Fmt.num(maxLevelDBFS, 0)) dBFS safety limit; refusing to play")
        }
    }

    /// Refuses physical (non-virtual) outputs unless explicitly allowed.
    static func checkOutput(_ device: DeviceInfo, allowPhysical: Bool) throws {
        if device.isPhysical && !allowPhysical {
            throw CLIError.safety("Refusing to play on \"\(device.name)\" [\(device.uid)]: it is a physical output "
                                  + "(transport \(device.transport)). Only virtual devices are allowed by default. "
                                  + "Pass --allow-physical-output if you really want sound on this device.")
        }
    }
}

struct MeasureCommand: CalCommand {
    static let configuration = CommandConfiguration(
        commandName: "measure",
        abstract: "Play a log sweep, record it, analyse, apply mic calibration and save the measurement.",
        discussion: """
        SAFETY: plays only on virtual outputs (e.g. Wing Simulator) unless --allow-physical-output \
        is given. --level is mandatory (peak dBFS, at most −6); start low (−40) and raise \
        gradually. Before playing, the exact signal, level and device are printed. Use --dry-run \
        to see that plan without playing anything. System default devices, volumes and sample \
        rates are never changed: both devices must already run at the same nominal rate.

        Channels are 0-based. --out-channel takes one channel, a comma-separated list (0,1) or \
        is repeated; the same sweep plays on every listed channel at the same level. That lets a \
        loopback cable on one output and a speaker on another be driven together. \
        --loopback-channel records an extra input channel carrying a cable loopback of one of the \
        driven outputs; it is analysed as a timing reference and the acoustic delay (measurement − \
        loopback, sub-sample, immune to unreported device latency) is reported. To calibrate left \
        and right separately, measure each speaker channel on its own (plus the loopback output, if \
        any) and pass both files to `mpcal fit --measurement-left … --measurement-right …`.

        --compensate-preamp <profile> is for re-measuring with that profile live (correction \
        engine running): its preamp attenuates the sweep, so the sweep is played |preamp| dB louder \
        (never above the −6 dBFS limit) to keep the SNR, and −preamp dB is added to the response so \
        levels compare with the uncorrected measurement.

        The saved JSON (--save) contains the frequency response (mic calibration applied), the \
        uncalibrated response, the quality report, device info, sweep configuration and the \
        calibration used; --save-wav writes the raw recorded channels (measurement first, then \
        loopback) as a float WAV that `mpcal analyze` can re-process.
        """)

    @OptionGroup var global: GlobalOptions

    @Option(help: "Output device (name, unique part of a name, or UID).") var output: String
    @Option(help: ArgumentHelp("0-based output channel(s) to drive: one, a list (0,1), or repeat the option. Every listed channel plays the same sweep.",
                               valueName: "n[,n…]"))
    var outChannel: [ChannelList]
    @Option(help: "Input device (name, unique part of a name, or UID).") var input: String
    @Option(help: "0-based input channel to record (the microphone).") var inChannel: Int
    @Option(parsing: .unconditional, help: ArgumentHelp(
        "Sweep peak level in dBFS (required, ≤ −6). Example: --level -40.", valueName: "dBFS"))
    var level: Double
    @OptionGroup var sweep: SweepOptions
    @Option(help: "Mic calibration file (miniDSP, REW .cal/.txt, Dayton, CSV).") var micCal: String?
    @Flag(help: "The mic calibration file stores the correction (add it) rather than the mic's response (subtract it).")
    var micCalInvert = false
    @Option(help: "0-based input channel carrying a loopback of one driven output, used as timing reference.")
    var loopbackChannel: Int?
    @Option(help: "Profile (name/id/.mpprofile) live during this measurement: play |preamp| dB louder and add it back to the response.")
    var compensatePreamp: String?
    @Option(help: "Save the measurement JSON here.") var save: String?
    @Option(help: "Save the raw recording (measurement channel, then loopback) as a WAV here.") var saveWav: String?
    @Option(help: "Free-form label stored in the measurement.") var label: String?
    @Flag(help: "Allow playing on a physical (non-virtual) output device. Sound will come out of it.")
    var allowPhysicalOutput = false
    @Flag(help: "Resolve devices and print the plan, but do not play or record.") var dryRun = false
    @Option(help: ArgumentHelp("sweep (default) or moving-mic: continuous periodic pink noise while you move the mic slowly around the listening area (magnitude only, no delay/IR; T38).",
                               valueName: "method"))
    var method: MeasureMethodOption = .sweep
    @Option(help: "Moving-mic capture length, seconds (5–60; 20–30 recommended). Ignored for sweeps.") var capture: Double = 25
    @Option(help: "Moving-mic background-noise pre-roll (nothing plays), seconds (0.5–10). Ignored for sweeps.") var preRoll: Double = 1.5

    /// The driven output channels, sorted and unique.
    var outChannels: [Int] { ChannelList.flatten(outChannel) }

    func validate() throws {
        // The −6 dBFS limit is checked in execute() so a refusal exits 3 (audio safety), not 64.
        guard level.isFinite else { throw ValidationError("--level must be a finite dBFS value") }
        guard !outChannel.isEmpty else { throw ValidationError("Missing expected argument '--out-channel <n[,n…]>'") }
        guard outChannels.allSatisfy({ $0 >= 0 }), inChannel >= 0 else { throw ValidationError("Channels are 0-based and must be ≥ 0") }
        guard outChannels.count <= 64 else { throw ValidationError("At most 64 output channels") }
        if let l = loopbackChannel {
            guard l >= 0 else { throw ValidationError("--loopback-channel must be ≥ 0") }
            guard l != inChannel else { throw ValidationError("--loopback-channel must differ from --in-channel") }
        }
        if method == .movingMic {
            guard capture.isFinite, (5...60).contains(capture) else { throw ValidationError("--capture must be 5…60 s") }
            guard preRoll.isFinite, (0.5...10).contains(preRoll) else { throw ValidationError("--pre-roll must be 0.5…10 s") }
            guard compensatePreamp == nil else { throw ValidationError("--compensate-preamp is only supported for sweeps") }
        }
    }

    /// Everything decided before any audio happens.
    struct Plan: Encodable {
        var output: DeviceInfo
        /// First driven output channel (kept for older readers; see `outputChannels`).
        var outputChannel: Int
        /// Every driven output channel (T23).
        var outputChannels: [Int]
        var input: DeviceInfo
        var inputChannel: Int
        var loopbackChannel: Int?
        var sampleRate: Double
        var sweep: SweepConfig
        var levelDBFS: Double
        var playbackSeconds: Double
        var allowPhysicalOutput: Bool
        var preampCompensation: PreampCompensation?
    }

    /// Sweep level and compensation for a profile preamp `preampDB` (≤ 0) on top of `level`: boost by
    /// −preamp but never above `MeasureSafety.maxLevelDBFS`; the response always gets −preamp back.
    static func compensated(level: Double, preampDB: Double, profile: String) -> (level: Double, PreampCompensation) {
        let want = max(0, -preampDB)
        let effective = min(level + want, MeasureSafety.maxLevelDBFS)
        let boost = max(0, effective - level)
        return (level + boost, PreampCompensation(profile: profile, preampDB: preampDB, responseOffsetDB: -preampDB,
                                                  sweepBoostDB: boost))
    }

    /// Resolves devices and applies every safety and consistency check. Performs no audio I/O.
    func plan(devices: [DeviceInfo], compensation: (preampDB: Double, profile: String)? = nil) throws -> Plan {
        try MeasureSafety.checkLevel(level)
        let out = try DeviceResolver.resolve(output, among: devices, direction: .output)
        try MeasureSafety.checkOutput(out, allowPhysical: allowPhysicalOutput)
        let inp = try DeviceResolver.resolve(input, among: devices, direction: .input)
        for ch in outChannels where ch >= out.outputChannels {
            throw CLIError.usage("--out-channel \(ch) does not exist on \(out.name) (\(out.outputChannels) output channels, 0-based)")
        }
        for ch in [inChannel] + (loopbackChannel.map { [$0] } ?? []) where ch >= inp.inputChannels {
            throw CLIError.usage("Input channel \(ch) does not exist on \(inp.name) (\(inp.inputChannels) input channels, 0-based)")
        }
        let fs = out.sampleRate
        guard fs > 0 else { throw CLIError.failure("\(out.name) reports no sample rate") }
        guard abs(inp.sampleRate - fs) < 0.5 else {
            throw CLIError.usage("\(out.name) runs at \(Int(fs)) Hz but \(inp.name) at \(Int(inp.sampleRate)) Hz; "
                                 + "set both to the same rate in Audio MIDI Setup (mpcal never changes rates)")
        }
        var effectiveLevel = level
        var comp: PreampCompensation?
        if let c = compensation {
            (effectiveLevel, comp) = Self.compensated(level: level, preampDB: c.preampDB, profile: c.profile)
        }
        try MeasureSafety.checkLevel(effectiveLevel)
        let cfg = try sweep.config(sampleRate: fs, levelDBFS: effectiveLevel)
        let s = LogSweep(config: cfg)
        return Plan(output: out, outputChannel: outChannels[0], outputChannels: outChannels, input: inp, inputChannel: inChannel,
                    loopbackChannel: loopbackChannel, sampleRate: fs, sweep: cfg, levelDBFS: effectiveLevel,
                    playbackSeconds: Double(s.playback.count) / fs, allowPhysicalOutput: allowPhysicalOutput,
                    preampCompensation: comp)
    }

    static func announcement(_ p: Plan) -> String {
        let kind = p.output.isVirtual ? "virtual device" : "PHYSICAL device"
        let chans = p.outputChannels.count == 1 ? "output channel \(p.outputChannels[0])"
            : "output channels \(p.outputChannels.map(String.init).joined(separator: ", ")) (same sweep on each)"
        var s = String(format: "About to play a %.1f s log sweep %@–%@ Hz (x%d) at %.1f dBFS peak on %@ \"%@\" [%@] %@; ",
                       p.sweep.duration, Fmt.hz(p.sweep.startFrequency), Fmt.hz(p.sweep.endFrequency), p.sweep.repeats,
                       p.levelDBFS, kind, p.output.name, p.output.uid, chans)
        s += "recording \"\(p.input.name)\" input channel \(p.inputChannel)"
        if let l = p.loopbackChannel { s += " (+ loopback channel \(l))" }
        s += String(format: ". Total %.1f s at %d Hz.", p.playbackSeconds, Int(p.sampleRate))
        if let c = p.preampCompensation {
            s += String(format: " Preamp compensation for %@: sweep +%.1f dB, response %+.1f dB.", c.profile,
                        c.sweepBoostDB ?? 0, c.responseOffsetDB)
        }
        return s
    }

    func execute(_ io: CommandIO) throws {
        try MeasureSafety.checkLevel(level)
        if method == .movingMic { return try executeMovingMic(io) }
        let devices = try MPCalEnvironment.deviceProvider.devices()
        var compensation: (preampDB: Double, profile: String)?
        if let ref = compensatePreamp {
            let prof = try ProfileSupport.resolveOrLoad(ref, in: context.profileStore)
            compensation = (prof.preampDB, "\(prof.name) (\(prof.id.uuidString))")
        }
        let p = try plan(devices: devices, compensation: compensation)
        if let c = p.preampCompensation, let boost = c.sweepBoostDB, boost < c.responseOffsetDB - 1e-9 {
            io.warn(String(format: "the %.1f dB sweep boost for the preamp is capped at %.1f dB by the %.0f dBFS limit; SNR will be %.1f dB lower than uncorrected",
                           c.responseOffsetDB, boost, MeasureSafety.maxLevelDBFS, c.responseOffsetDB - boost))
        }
        let micCal = try MeasurementPipeline.loadMicCal(micCal, inverted: micCalInvert)
        io.note(Self.announcement(p))
        if dryRun {
            struct DryRun: Encodable { var dryRun = true; var plan: Plan }
            try io.emit(DryRun(plan: p)) { "Dry run: nothing was played." }
            return
        }
        let sweepSignal = LogSweep(config: p.sweep)
        let channels = [p.inputChannel] + (p.loopbackChannel.map { [$0] } ?? [])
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
        if let saveWav {
            do { try WAV.write(channels: captured.recording, sampleRate: captured.sampleRate, to: fileURL(saveWav)) } catch {
                throw CLIError.failure("Cannot write \(saveWav): \(error.localizedDescription)", code: "io-error")
            }
        }
        var outcome = try MeasurementPipeline.analyze(
            recording: captured.recording[0], loopback: p.loopbackChannel == nil ? nil : captured.recording[1],
            sweep: sweepSignal, micCal: micCal, source: "measure", label: label,
            responseOffsetDB: p.preampCompensation?.responseOffsetDB ?? 0)
        outcome.document.preampCompensation = p.preampCompensation
        outcome.document.capture = CaptureInfo(
            output: p.output, outputChannel: p.outputChannel, outputChannels: p.outputChannels,
            input: p.input, inputChannel: p.inputChannel,
            loopbackChannel: p.loopbackChannel, sampleRate: captured.sampleRate, appliedGainDB: captured.appliedGainDB,
            reportedRoundTripFrames: captured.reportedRoundTripFrames, usedPrivateAggregate: captured.usedPrivateAggregate,
            overloadCount: captured.overloadCount, discontinuityCount: captured.discontinuityCount)
        if let saveWav { outcome.document.recordingPath = saveWav; outcome.document.recordingChannel = 0 }
        let doc = outcome.document
        if let save {
            do { try doc.write(to: fileURL(save)) } catch {
                throw CLIError.failure("Cannot write \(save): \(error.localizedDescription)", code: "io-error")
            }
        }
        try io.emit(doc) {
            var s = MeasurementPipeline.summary(doc)
            if let save { s += "\nSaved measurement to \(save)" }
            if let saveWav { s += "\nSaved recording to \(saveWav)" }
            return s
        }
    }
}

struct AnalyzeCommand: CalCommand {
    static let configuration = CommandConfiguration(
        commandName: "analyze",
        abstract: "Analyse a saved sweep recording (WAV) offline: no audio I/O.",
        discussion: """
        The WAV must start at playback start (as written by measure --save-wav or the hardware \
        probe) and the sweep options must match what was played. Defaults match the probe \
        recordings in measurements/*.wav: 20 Hz–22 kHz, 3 s, −12 dBFS, 0.5 s lead, 1 s tail, one \
        sweep. Alternatively pass --sweep-config with a measurement JSON (its "sweep") or a \
        SweepConfig JSON; the sample rate always comes from the WAV.
        """)

    @OptionGroup var global: GlobalOptions
    @Option(help: "Recorded WAV file.") var recording: String
    @Option(help: "0-based channel of the WAV to analyse.") var channel: Int = 0
    @Option(help: "Measurement JSON (uses its sweep) or SweepConfig JSON; overrides the sweep options.")
    var sweepConfig: String?
    @OptionGroup var sweep: SweepOptions
    @Option(parsing: .unconditional, help: ArgumentHelp("Sweep peak level the recording was made with, dBFS.", valueName: "dBFS"))
    var level: Double = -12
    @Option(help: "0-based channel of the WAV holding a loopback (timing reference).") var loopbackChannel: Int?
    @Option(help: "Mic calibration file.") var micCal: String?
    @Flag(help: "The mic calibration file stores the correction (add it) rather than the mic's response (subtract it).")
    var micCalInvert = false
    @Option(help: "Save the measurement JSON here.") var save: String?
    @Option(help: "Free-form label stored in the measurement.") var label: String?

    func validate() throws {
        guard channel >= 0 else { throw ValidationError("--channel must be ≥ 0") }
        if let l = loopbackChannel, l < 0 || l == channel { throw ValidationError("--loopback-channel must be ≥ 0 and differ from --channel") }
        guard level.isFinite, level <= 0 else { throw ValidationError("--level must be ≤ 0 dBFS") }
    }

    static func loadSweepConfig(_ path: String) throws -> SweepConfig {
        guard let data = try? Data(contentsOf: fileURL(path)) else { throw CLIError.notFound("Cannot read \(path)") }
        if let doc = try? CalJSON.decoder().decode(MeasurementDocument.self, from: data), let s = doc.sweep { return s }
        if let s = try? CalJSON.decoder().decode(SweepConfig.self, from: data) { return s }
        throw CLIError.failure("\(path) holds neither a measurement with a sweep nor a SweepConfig", code: "parse-error")
    }

    func execute(_ io: CommandIO) throws {
        let audio: WAV.Audio
        do { audio = try WAV.read(url: fileURL(recording)) } catch {
            throw CLIError.failure("Cannot read \(recording): \(error)", code: "io-error")
        }
        for ch in [channel] + (loopbackChannel.map { [$0] } ?? []) where ch >= audio.channels.count {
            throw CLIError.usage("Channel \(ch) does not exist in \(recording) (\(audio.channels.count) channels, 0-based)")
        }
        var cfg: SweepConfig
        if let sweepConfig {
            cfg = try Self.loadSweepConfig(sweepConfig)
            cfg.sampleRate = audio.sampleRate
            guard cfg.endFrequency <= audio.sampleRate / 2 else { throw CLIError.usage("Sweep end is above the WAV's Nyquist frequency") }
        } else {
            cfg = try sweep.config(sampleRate: audio.sampleRate, levelDBFS: level)
        }
        let s = LogSweep(config: cfg)
        if audio.frameCount < s.playback.count {
            io.warn("recording (\(audio.frameCount) frames) is shorter than the sweep playback (\(s.playback.count)); check the sweep options")
        }
        let micCal = try MeasurementPipeline.loadMicCal(micCal, inverted: micCalInvert)
        var outcome = try MeasurementPipeline.analyze(
            recording: audio.channels[channel], loopback: loopbackChannel.map { audio.channels[$0] },
            sweep: s, micCal: micCal, source: "analyze", label: label)
        outcome.document.recordingPath = recording
        outcome.document.recordingChannel = channel
        let doc = outcome.document
        if let save {
            do { try doc.write(to: fileURL(save)) } catch {
                throw CLIError.failure("Cannot write \(save): \(error.localizedDescription)", code: "io-error")
            }
        }
        try io.emit(doc) {
            var t = MeasurementPipeline.summary(doc)
            if let save { t += "\nSaved measurement to \(save)" }
            return t
        }
    }
}
