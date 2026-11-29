import AVFoundation
import Foundation

/// WAV file read/write to planar `[[Float]]` (one array per channel, samples in [-1, 1]).
public enum WAV {
    /// On-disk sample encoding for writing.
    public enum SampleFormat: Sendable, Equatable {
        case int16, int24, float32

        var bitDepth: Int { switch self { case .int16: 16; case .int24: 24; case .float32: 32 } }
        var isFloat: Bool { self == .float32 }
    }

    /// Errors from WAV I/O.
    public enum Error: Swift.Error, Equatable {
        case invalidChannelData(String)
        case bufferAllocationFailed
    }

    /// Decoded audio: planar channels plus sample rate and the file's on-disk bit depth.
    public struct Audio: Sendable, Equatable {
        public var channels: [[Float]]
        public var sampleRate: Double
        /// Bits per sample of the source file (16, 24, 32 …).
        public var bitDepth: Int
        /// True when the source file stored float samples.
        public var isFloat: Bool

        public var frameCount: Int { channels.first?.count ?? 0 }
    }

    /// Reads any WAV (or other Core Audio–readable PCM file) into planar Float32 channels.
    public static func read(url: URL) throws -> Audio {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let frames = AVAudioFrameCount(file.length)
        let channelCount = Int(format.channelCount)
        let fileSettings = file.fileFormat.settings
        let bits = (fileSettings[AVLinearPCMBitDepthKey] as? Int) ?? 0
        let isFloat = (fileSettings[AVLinearPCMIsFloatKey] as? Bool) ?? false
        guard frames > 0 else {
            return Audio(channels: Array(repeating: [], count: channelCount), sampleRate: format.sampleRate,
                         bitDepth: bits, isFloat: isFloat)
        }
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw Error.bufferAllocationFailed
        }
        try file.read(into: buf)
        let n = Int(buf.frameLength)
        var channels = [[Float]]()
        if let data = buf.floatChannelData {
            for ch in 0..<channelCount { channels.append(Array(UnsafeBufferPointer(start: data[ch], count: n))) }
        }
        return Audio(channels: channels, sampleRate: format.sampleRate, bitDepth: bits, isFloat: isFloat)
    }

    /// Writes planar channels (all the same length) as a WAV file. Integer formats clip to
    /// [-1, 1). The file is fully written and closed when this returns.
    public static func write(channels: [[Float]], sampleRate: Double, to url: URL,
                             format: SampleFormat = .float32) throws {
        guard !channels.isEmpty else { throw Error.invalidChannelData("no channels") }
        let n = channels[0].count
        guard channels.allSatisfy({ $0.count == n }) else {
            throw Error.invalidChannelData("channels have different lengths")
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels.count,
            AVLinearPCMBitDepthKey: format.bitDepth,
            AVLinearPCMIsFloatKey: format.isFloat,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: settings,
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            guard n > 0 else { return }
            guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(n)),
                  let data = buf.floatChannelData else { throw Error.bufferAllocationFailed }
            buf.frameLength = AVAudioFrameCount(n)
            for (ch, samples) in channels.enumerated() {
                samples.withUnsafeBufferPointer { src in
                    if format.isFloat {
                        data[ch].update(from: src.baseAddress!, count: n)
                    } else {
                        // Clip so the integer converter never wraps.
                        let maxV = Float(1) - Float(1) / Float(1 << (format.bitDepth - 1))
                        for i in 0..<n { data[ch][i] = min(max(src[i], -1), maxV) }
                    }
                }
            }
            try file.write(from: buf)
        }
    }
}
