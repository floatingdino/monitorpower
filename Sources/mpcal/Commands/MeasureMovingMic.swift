import ArgumentParser
import Foundation
import MPAudio
import MPCore
import MPMeasure

/// `mpcal measure --method`.
enum MeasureMethodOption: String, ExpressibleByArgument, Codable {
    case sweep
    case movingMic = "moving-mic"
}

/// T38: `mpcal measure --method moving-mic` — one continuous capture of `[silence(pre-roll) + periodic pink noise]`,
/// analysed with `MovingMicAnalysis` (averaged recorded spectrum ÷ played spectrum, or ÷ the loopback channel).
/// The same safety checks as a sweep: mandatory `--level` (≤ −6 dBFS), virtual outputs only unless
/// `--allow-physical-output`, an announcement before playing; the noise peaks exactly at `--level`.
extension MeasureCommand {
    /// Everything decided before any audio happens (moving mic).
    struct MovingMicPlanInfo: Encodable {
        var method = "moving-mic"
        var output: DeviceInfo
        var outputChannels: [Int]
        var input: DeviceInfo
        var inputChannel: Int
        var loopbackChannel: Int?
        var sampleRate: Double
        var levelDBFS: Double
        var noise: NoiseInfo
        var preRollSeconds: Double
        var captureSeconds: Double
        var playbackSeconds: Double
        var allowPhysicalOutput: Bool
    }

    struct NoiseInfo: Codable, Equatable {
        var kind = "periodic pink noise"
        var periodSamples: Int
        var bandLow: Double
        var bandHigh: Double
        var rmsDBFS: Double
        var crestFactorDB: Double
        var frequencyResolutionHz: Double
    }

    /// Resolves devices and applies the same safety and consistency checks as a sweep. No audio I/O.
    func movingMicPlan(devices: [DeviceInfo]) throws -> (MovingMicPlanInfo, PeriodicPinkNoise) {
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
        let noise = PeriodicPinkNoise(sampleRate: fs, levelDBFS: level)
        let info = NoiseInfo(periodSamples: noise.period, bandLow: noise.band.lowerBound, bandHigh: noise.band.upperBound,
                             rmsDBFS: noise.rmsDBFS, crestFactorDB: noise.crestFactorDB, frequencyResolutionHz: noise.binWidth)
        let plan = MovingMicPlanInfo(output: out, outputChannels: outChannels, input: inp, inputChannel: inChannel,
                                     loopbackChannel: loopbackChannel, sampleRate: fs, levelDBFS: level, noise: info,
                                     preRollSeconds: preRoll, captureSeconds: capture, playbackSeconds: preRoll + capture,
                                     allowPhysicalOutput: allowPhysicalOutput)
        return (plan, noise)
    }

    static func announcement(_ p: MovingMicPlanInfo) -> String {
        let kind = p.output.isVirtual ? "virtual device" : "PHYSICAL device"
        let chans = p.outputChannels.count == 1 ? "output channel \(p.outputChannels[0])"
            : "output channels \(p.outputChannels.map(String.init).joined(separator: ", ")) (same noise on each)"
        var s = String(format: "About to record %.1f s of silence, then play %.1f s of periodic pink noise %@–%@ Hz at %.1f dBFS peak (%.1f dBFS rms) on %@ \"%@\" [%@] %@; ",
                       p.preRollSeconds, p.captureSeconds, Fmt.hz(p.noise.bandLow), Fmt.hz(p.noise.bandHigh), p.levelDBFS,
                       p.noise.rmsDBFS, kind, p.output.name, p.output.uid, chans)
        s += "recording \"\(p.input.name)\" input channel \(p.inputChannel)"
        if let l = p.loopbackChannel { s += " (+ loopback channel \(l), used as the reference)" }
        s += String(format: ". Move the mic slowly around the listening area while the noise plays. Total %.1f s at %d Hz.",
                    p.playbackSeconds, Int(p.sampleRate))
        return s
    }

    func executeMovingMic(_ io: CommandIO) throws {
        let devices = try MPCalEnvironment.deviceProvider.devices()
        let (p, noise) = try movingMicPlan(devices: devices)
        let micCal = try MeasurementPipeline.loadMicCal(micCal, inverted: micCalInvert)
        io.note(Self.announcement(p))
        if dryRun {
            struct DryRun: Encodable { var dryRun = true; var plan: MovingMicPlanInfo }
            try io.emit(DryRun(plan: p)) { "Dry run: nothing was played." }
            return
        }
        let preSamples = Int((p.preRollSeconds * p.sampleRate).rounded())
        let signal = [Float](repeating: 0, count: preSamples) + noise.samples(count: Int((p.captureSeconds * p.sampleRate).rounded()))
        let channels = [p.inputChannel] + (p.loopbackChannel.map { [$0] } ?? [])
        let session = PlayRecordSession.Configuration(
            outputDeviceUID: p.output.uid, outputChannels: p.outputChannels,
            inputDeviceUID: p.input.uid, inputChannels: channels,
            sampleRate: p.sampleRate, maxOutputGainDB: p.levelDBFS, tailSeconds: 0,
            allowPhysicalOutput: p.allowPhysicalOutput && p.output.isPhysical)
        let captured: CapturedAudio
        do { captured = try MPCalEnvironment.audioRunner.playRecord(session, signal: signal) } catch let e as MPAudioError {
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
        let result: MovingMicResult
        do {
            result = try MovingMicAnalysis.analyze(recording: captured.recording[0],
                                                   loopback: p.loopbackChannel == nil ? nil : captured.recording[1],
                                                   preRollSamples: preSamples, noise: noise)
        } catch {
            throw CLIError.failure("Analysis failed: \(error)", code: "analysis-failed")
        }
        var doc = MeasurementDocument(source: "measure", label: label, response: result.response)
        if let (cal, info) = micCal {
            doc.uncalibratedResponse = result.response
            doc.response = cal.apply(to: result.response)
            doc.micCalibration = info
        }
        doc.method = MeasureMethodOption.movingMic.rawValue
        doc.movingMic = MovingMicDocumentInfo(noise: p.noise, preRollSeconds: p.preRollSeconds, captureSeconds: p.captureSeconds,
                                              reference: result.reference.rawValue, frames: result.frameCount,
                                              analysedSeconds: result.analysedSeconds)
        doc.quality = QualitySummary(result.quality)
        doc.capture = CaptureInfo(
            output: p.output, outputChannel: p.outputChannels[0], outputChannels: p.outputChannels,
            input: p.input, inputChannel: p.inputChannel,
            loopbackChannel: p.loopbackChannel, sampleRate: captured.sampleRate, appliedGainDB: captured.appliedGainDB,
            reportedRoundTripFrames: captured.reportedRoundTripFrames, usedPrivateAggregate: captured.usedPrivateAggregate,
            overloadCount: captured.overloadCount, discontinuityCount: captured.discontinuityCount)
        if let saveWav { doc.recordingPath = saveWav; doc.recordingChannel = 0 }
        if let save {
            do { try doc.write(to: fileURL(save)) } catch {
                throw CLIError.failure("Cannot write \(save): \(error.localizedDescription)", code: "io-error")
            }
        }
        try io.emit(doc) {
            var s = "Method: moving mic (\(result.frameCount) spectra over \(Fmt.num(result.analysedSeconds, 1)) s, reference: \(result.reference.rawValue)); magnitude only, no delay or IR.\n"
            s += MeasurementPipeline.summary(doc)
            if let save { s += "\nSaved measurement to \(save)" }
            if let saveWav { s += "\nSaved recording to \(saveWav)" }
            return s
        }
    }
}

/// Moving-mic details stored in a measurement document (T38).
struct MovingMicDocumentInfo: Codable, Equatable {
    var noise: MeasureCommand.NoiseInfo
    var preRollSeconds: Double
    var captureSeconds: Double
    /// "loopback" or "generated".
    var reference: String
    var frames: Int
    var analysedSeconds: Double
}
