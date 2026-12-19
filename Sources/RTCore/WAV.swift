import AVFoundation
import Foundation

/// WAV file read/write to planar `[[Float]]` (one array per channel, samples in [-1, 1]).
///
/// RIFF/WAVE files are parsed and written natively, so the frame count is always exact (no
/// codec block rounding) and Float32 data round-trips bit-exactly. Supported on read: integer PCM
/// 8 (unsigned), 16, 24 and 32 bit; IEEE float 32 and 64 bit; plain `fmt ` and
/// `WAVE_FORMAT_EXTENSIBLE`; any number of extra chunks (`JUNK`, `FLLR`, `LIST`, odd sizes).
/// Other Core Audio–readable files (AIFF, CAF …) fall back to `AVAudioFile`, read in a loop until
/// every frame has arrived.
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
        /// The file is a RIFF/WAVE file this reader cannot decode (reason attached).
        case unsupportedFormat(String)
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

        /// Memberwise initialiser.
        public init(channels: [[Float]], sampleRate: Double, bitDepth: Int, isFloat: Bool) {
            self.channels = channels
            self.sampleRate = sampleRate
            self.bitDepth = bitDepth
            self.isFloat = isFloat
        }
    }

    /// Reads any WAV (or other Core Audio–readable PCM file) into planar Float32 channels.
    /// Integer samples are scaled by 1/2^(bits−1) (8-bit: (x−128)/128).
    public static func read(url: URL) throws -> Audio {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        if data.count >= 12, data.prefix(4) == Data("RIFF".utf8), data[8..<12] == Data("WAVE".utf8) {
            return try parseRIFF(data)
        }
        return try readWithAVAudioFile(url: url)
    }

    /// Writes planar channels (all the same length) as a WAV file. Integer formats round to the
    /// nearest step and clip to [-1, 1 − 1/2^(bits−1)]. The file is fully written and closed when
    /// this returns; an existing file is replaced.
    public static func write(channels: [[Float]], sampleRate: Double, to url: URL,
                             format: SampleFormat = .float32) throws {
        guard !channels.isEmpty else { throw Error.invalidChannelData("no channels") }
        let n = channels[0].count
        guard channels.allSatisfy({ $0.count == n }) else {
            throw Error.invalidChannelData("channels have different lengths")
        }
        try encode(channels: channels, frames: n, sampleRate: sampleRate, format: format)
            .write(to: url, options: .atomic)
    }

    // MARK: - Encoding

    static func encode(channels: [[Float]], frames n: Int, sampleRate: Double, format: SampleFormat) throws -> Data {
        let channelCount = channels.count
        let bytesPerSample = format.bitDepth / 8
        let blockAlign = channelCount * bytesPerSample
        let dataBytes = n * blockAlign
        guard dataBytes <= Int(UInt32.max) - 64 else { throw Error.invalidChannelData("too long for RIFF") }

        var out = Data()
        out.reserveCapacity(dataBytes + 64)
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func tag(_ s: String) { out.append(contentsOf: Array(s.utf8)) }

        let factBytes = format.isFloat ? 12 : 0
        tag("RIFF"); u32(UInt32(4 + 24 + factBytes + 8 + dataBytes)); tag("WAVE")
        tag("fmt "); u32(16)
        u16(format.isFloat ? 3 : 1); u16(UInt16(channelCount))
        let rate = UInt32(max(0, sampleRate.rounded()))
        u32(rate); u32(rate * UInt32(blockAlign)); u16(UInt16(blockAlign)); u16(UInt16(format.bitDepth))
        if format.isFloat { tag("fact"); u32(4); u32(UInt32(truncatingIfNeeded: n)) }
        tag("data"); u32(UInt32(dataBytes))

        var payload = [UInt8](repeating: 0, count: dataBytes)
        payload.withUnsafeMutableBytes { dst in
            switch format {
            case .float32:
                for ch in 0..<channelCount {
                    channels[ch].withUnsafeBufferPointer { src in
                        var o = ch * 4
                        for i in 0..<n {
                            dst.storeBytes(of: src[i].bitPattern.littleEndian, toByteOffset: o, as: UInt32.self)
                            o += blockAlign
                        }
                    }
                }
            case .int16, .int24:
                let bits = format.bitDepth
                let scale = Double(1 << (bits - 1))
                let maxI = Double((1 << (bits - 1)) - 1), minI = -scale
                for ch in 0..<channelCount {
                    channels[ch].withUnsafeBufferPointer { src in
                        var o = ch * bytesPerSample
                        for i in 0..<n {
                            let x = Double(src[i])
                            let q = x.isNaN ? 0 : Int32(min(max((x * scale).rounded(), minI), maxI))
                            let u = UInt32(bitPattern: q)
                            dst[o] = UInt8(truncatingIfNeeded: u)
                            dst[o + 1] = UInt8(truncatingIfNeeded: u >> 8)
                            if bits == 24 { dst[o + 2] = UInt8(truncatingIfNeeded: u >> 16) }
                            o += blockAlign
                        }
                    }
                }
            }
        }
        out.append(contentsOf: payload)
        return out
    }

    // MARK: - Decoding

    static func parseRIFF(_ data: Data) throws -> Audio {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Audio in
            func u16(_ o: Int) -> UInt16 { UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt16.self)) }
            func u32(_ o: Int) -> UInt32 { UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt32.self)) }
            func tag(_ o: Int) -> String { String(decoding: raw[o..<(o + 4)], as: UTF8.self) }

            var formatTag: UInt16?, channelCount = 0, sampleRate = 0.0, blockAlign = 0, bits = 0
            var dataRange: Range<Int>?
            var offset = 12
            while offset + 8 <= raw.count {
                let id = tag(offset)
                let size = Int(u32(offset + 4))
                let body = offset + 8
                switch id {
                case "fmt ":
                    guard size >= 16, body + 16 <= raw.count else { throw Error.unsupportedFormat("short fmt chunk") }
                    formatTag = u16(body)
                    channelCount = Int(u16(body + 2))
                    sampleRate = Double(u32(body + 4))
                    blockAlign = Int(u16(body + 12))
                    bits = Int(u16(body + 14))
                    if formatTag == 0xFFFE {
                        guard size >= 40, body + 40 <= raw.count else {
                            throw Error.unsupportedFormat("short WAVE_FORMAT_EXTENSIBLE chunk")
                        }
                        formatTag = u16(body + 24) // first two bytes of the sub-format GUID
                    }
                case "data":
                    // Streamed files may carry 0 or 0xFFFFFFFF here: take what is present.
                    let end = (size == 0 || size == Int(UInt32.max)) ? raw.count : min(raw.count, body + size)
                    dataRange = body..<end
                default:
                    break
                }
                if id == "data", formatTag != nil { break }
                offset = body + size + (size & 1) // chunks are word-aligned
            }

            guard let fmtTag = formatTag else { throw Error.unsupportedFormat("missing fmt chunk") }
            guard let range = dataRange else { throw Error.unsupportedFormat("missing data chunk") }
            guard channelCount > 0 else { throw Error.unsupportedFormat("zero channels") }
            let isFloat: Bool
            switch (fmtTag, bits) {
            case (1, 8), (1, 16), (1, 24), (1, 32): isFloat = false
            case (3, 32), (3, 64): isFloat = true
            default: throw Error.unsupportedFormat("format tag \(fmtTag), \(bits) bits")
            }
            let bytesPerSample = bits / 8
            if blockAlign < channelCount * bytesPerSample { blockAlign = channelCount * bytesPerSample }
            let frames = range.count / blockAlign

            var channels = [[Float]](repeating: [], count: channelCount)
            for ch in 0..<channelCount {
                channels[ch] = [Float](unsafeUninitializedCapacity: frames) { dst, initialised in
                    var o = range.lowerBound + ch * bytesPerSample
                    switch (isFloat, bits) {
                    case (true, 32):
                        for i in 0..<frames { dst[i] = Float(bitPattern: u32(o)); o += blockAlign }
                    case (true, _):
                        for i in 0..<frames {
                            let v = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt64.self))
                            dst[i] = Float(Double(bitPattern: v)); o += blockAlign
                        }
                    case (false, 8):
                        for i in 0..<frames { dst[i] = (Float(raw[o]) - 128) / 128; o += blockAlign }
                    case (false, 16):
                        for i in 0..<frames { dst[i] = Float(Int16(bitPattern: u16(o))) / 32_768; o += blockAlign }
                    case (false, 24):
                        for i in 0..<frames {
                            let u = UInt32(raw[o]) << 8 | UInt32(raw[o + 1]) << 16 | UInt32(raw[o + 2]) << 24
                            dst[i] = Float(Int32(bitPattern: u) >> 8) / 8_388_608; o += blockAlign
                        }
                    default:
                        for i in 0..<frames {
                            dst[i] = Float(Double(Int32(bitPattern: u32(o))) / 2_147_483_648); o += blockAlign
                        }
                    }
                    initialised = frames
                }
            }
            return Audio(channels: channels, sampleRate: sampleRate, bitDepth: bits, isFloat: isFloat)
        }
    }

    /// Non-RIFF files. `AVAudioFile.read(into:)` can return fewer frames than requested (seen on
    /// mono Float32 WAVs: stops on a 1024-frame boundary), so read until the file is exhausted.
    static func readWithAVAudioFile(url: URL) throws -> Audio {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let total = Int(file.length)
        let channelCount = Int(format.channelCount)
        let fileSettings = file.fileFormat.settings
        let bits = (fileSettings[AVLinearPCMBitDepthKey] as? Int) ?? 0
        let isFloat = (fileSettings[AVLinearPCMIsFloatKey] as? Bool) ?? false
        var channels = [[Float]](repeating: [], count: channelCount)
        for ch in 0..<channelCount { channels[ch].reserveCapacity(total) }
        let chunk: AVAudioFrameCount = 65_536
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else {
            throw Error.bufferAllocationFailed
        }
        while file.framePosition < file.length {
            try file.read(into: buf, frameCount: chunk)
            let got = Int(buf.frameLength)
            if got == 0 { break }
            guard let data = buf.floatChannelData else { throw Error.bufferAllocationFailed }
            for ch in 0..<channelCount { channels[ch].append(contentsOf: UnsafeBufferPointer(start: data[ch], count: got)) }
        }
        return Audio(channels: channels, sampleRate: format.sampleRate, bitDepth: bits, isFloat: isFloat)
    }
}
