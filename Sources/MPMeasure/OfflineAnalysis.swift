import Foundation
import MPCore

/// Errors from re-analysing saved recordings.
public enum OfflineAnalysisError: Error, Equatable, Sendable {
    /// The recording's sample rate differs from the sweep configuration's.
    case sampleRateMismatch(recording: Double, sweep: Double)
    /// A requested channel does not exist in the file.
    case channelOutOfRange(channel: Int, channelCount: Int)
    /// The saved playback file does not match the sweep regenerated from the configuration
    /// (`maxDifference` = largest absolute sample difference over the overlapping part).
    case sweepMismatch(maxDifference: Double)
}

/// One analysed channel of a saved recording.
public struct OfflineChannelResult: Sendable {
    /// 0-based channel index in the WAV file.
    public var channel: Int
    /// The analysis of that channel.
    public var result: MeasurementResult
}

/// Re-analysis of recordings saved to disk (e.g. by `mpprobe` with `MPPROBE_SAVE`), so captures can
/// be inspected and used as regression fixtures without any audio hardware. Pure file I/O.
public enum OfflineAnalysis {
    /// Analyses channels of a recorded WAV against the sweep described by `sweep`.
    ///
    /// The recording must start at the start of playback (as `PlayRecordSession` captures do) and
    /// may be longer than the playback buffer (extra capture tail is used as noise sample).
    /// - Parameters:
    ///   - recordingURL: multi-channel WAV (any PCM/float format Core Audio reads).
    ///   - sweep: the configuration the playback was generated from.
    ///   - playbackURL: optional saved playback WAV (channel 0 is compared against
    ///     `LogSweep(config: sweep).playback`; a mismatch above 1e-4 throws `.sweepMismatch`).
    ///   - channels: channels to analyse (default: all).
    /// - Throws: `OfflineAnalysisError`, WAV read errors, `MeasurementError`.
    public static func analyze(recordingURL: URL, sweep: SweepConfig, playbackURL: URL? = nil,
                               channels: [Int]? = nil,
                               config: AnalysisConfig = AnalysisConfig()) throws -> [OfflineChannelResult] {
        let audio = try WAV.read(url: recordingURL)
        guard abs(audio.sampleRate - sweep.sampleRate) < 0.5 else {
            throw OfflineAnalysisError.sampleRateMismatch(recording: audio.sampleRate, sweep: sweep.sampleRate)
        }
        let s = LogSweep(config: sweep)
        if let playbackURL {
            let pb = try WAV.read(url: playbackURL)
            guard abs(pb.sampleRate - sweep.sampleRate) < 0.5 else {
                throw OfflineAnalysisError.sampleRateMismatch(recording: pb.sampleRate, sweep: sweep.sampleRate)
            }
            let ref = pb.channels.first ?? []
            let n = min(ref.count, s.playback.count)
            var maxDiff: Float = n == 0 ? .infinity : 0
            for i in 0..<n { maxDiff = max(maxDiff, abs(ref[i] - s.playback[i])) }
            // The saved file may be a little shorter (trailing zeros); content must match.
            guard maxDiff <= 1e-4, n >= s.playback.count - s.trailingSamples else {
                throw OfflineAnalysisError.sweepMismatch(maxDifference: Double(maxDiff))
            }
        }
        let wanted = channels ?? Array(audio.channels.indices)
        return try wanted.map { ch in
            guard audio.channels.indices.contains(ch) else {
                throw OfflineAnalysisError.channelOutOfRange(channel: ch, channelCount: audio.channels.count)
            }
            return OfflineChannelResult(channel: ch,
                                        result: try MeasurementAnalyzer.analyze(recording: audio.channels[ch], sweep: s, config: config))
        }
    }
}
