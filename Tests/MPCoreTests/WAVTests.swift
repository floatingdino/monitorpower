import AVFoundation
import XCTest
@testable import MPCore

final class WAVTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("MPCoreWAVTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func signal(channels: Int, frames: Int) -> [[Float]] {
        (0..<channels).map { c in
            (0..<frames).map { (i: Int) -> Float in
                let t = Double(i)
                let a: Double = 0.9 * sin(t * 0.01 * Double(c + 1))
                let b: Double = 0.05 * cos(t * 1.3)
                return Float(a + b) * 0.95
            }
        }
    }

    func roundTrip(_ fmt: WAV.SampleFormat, channels: Int, rate: Double, tolerance: Float) throws {
        let x = signal(channels: channels, frames: 10_007)
        let url = dir.appendingPathComponent("t-\(fmt)-\(channels).wav")
        try WAV.write(channels: x, sampleRate: rate, to: url, format: fmt)
        let y = try WAV.read(url: url)
        XCTAssertEqual(y.sampleRate, rate)
        XCTAssertEqual(y.channels.count, channels)
        XCTAssertEqual(y.frameCount, x[0].count)
        XCTAssertEqual(y.bitDepth, fmt == .int16 ? 16 : fmt == .int24 ? 24 : 32)
        XCTAssertEqual(y.isFloat, fmt == .float32)
        var maxErr: Float = 0
        for c in 0..<channels { for i in 0..<x[c].count { maxErr = max(maxErr, abs(x[c][i] - y.channels[c][i])) } }
        XCTAssertLessThanOrEqual(maxErr, tolerance, "\(fmt) max error \(maxErr)")
    }

    func testFloat32RoundTripIsExact() throws {
        try roundTrip(.float32, channels: 1, rate: 48_000, tolerance: 0)
        try roundTrip(.float32, channels: 4, rate: 96_000, tolerance: 0)
    }

    func testInt16RoundTrip() throws {
        try roundTrip(.int16, channels: 2, rate: 44_100, tolerance: 1.0 / 32_768)
    }

    func testInt24RoundTrip() throws {
        try roundTrip(.int24, channels: 3, rate: 48_000, tolerance: 1.0 / 8_388_608)
    }

    func testIntegerClipping() throws {
        let url = dir.appendingPathComponent("clip.wav")
        try WAV.write(channels: [[1.5, -1.5, 0.5]], sampleRate: 48_000, to: url, format: .int16)
        let y = try WAV.read(url: url)
        XCTAssertEqual(y.channels[0][0], 1 - 1.0 / 32_768, accuracy: 1e-6)
        XCTAssertEqual(y.channels[0][1], -1, accuracy: 1e-6)
        XCTAssertEqual(y.channels[0][2], 0.5, accuracy: 1e-6)
    }

    func testOverwriteAndErrors() throws {
        let url = dir.appendingPathComponent("o.wav")
        try WAV.write(channels: [[0.1, 0.2, 0.3, 0.4]], sampleRate: 48_000, to: url)
        try WAV.write(channels: [[0.5]], sampleRate: 48_000, to: url)
        XCTAssertEqual(try WAV.read(url: url).channels, [[0.5]])
        XCTAssertThrowsError(try WAV.write(channels: [], sampleRate: 48_000, to: url))
        XCTAssertThrowsError(try WAV.write(channels: [[0], [0, 0]], sampleRate: 48_000, to: url))
        XCTAssertThrowsError(try WAV.read(url: dir.appendingPathComponent("missing.wav")))
    }

    // MARK: - T20: exact lengths

    /// Regression: a mono Float32 file written by AVAudioFile (with its JUNK/FLLR chunks) of
    /// 223266 frames used to read back as 223232 frames (AVAudioFile's mono float read stops at a
    /// 1024-frame boundary). The saved sweep in `measurements/` showed exactly this.
    func testMonoFloatFileWrittenByAVAudioFileReadsAllFrames() throws {
        let n = 223_266
        let url = dir.appendingPathComponent("avf-mono.wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000.0, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let x = signal(channels: 1, frames: n)[0]
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                       interleaved: false)
            let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(n))!
            buf.frameLength = AVAudioFrameCount(n)
            x.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: n) }
            try file.write(from: buf)
        }
        let y = try WAV.read(url: url)
        XCTAssertEqual(y.frameCount, n)
        XCTAssertTrue(y.channels[0] == x, "samples differ")
    }

    /// Every format × channel count × awkward length round-trips with the exact frame count, float
    /// bit-exact and integer formats exactly on their quantisation grid (a second write of what was
    /// read produces identical bytes).
    func testExactLengthsForAllFormats() throws {
        let lengths = [1, 2, 3, 1023, 1025, 4097, 10_007, 223_266]
        for fmt in [WAV.SampleFormat.int16, .int24, .float32] {
            for channels in 1...3 {
                for n in lengths {
                    let x = signal(channels: channels, frames: n)
                    let url = dir.appendingPathComponent("len-\(fmt)-\(channels)-\(n).wav")
                    try WAV.write(channels: x, sampleRate: 48_000, to: url, format: fmt)
                    let y = try WAV.read(url: url)
                    XCTAssertEqual(y.frameCount, n, "\(fmt) \(channels)ch \(n)")
                    XCTAssertEqual(y.channels.count, channels)
                    XCTAssertTrue(y.channels.allSatisfy { $0.count == n })
                    if fmt == .float32 { XCTAssertTrue(y.channels == x, "\(fmt) \(channels)ch \(n) not bit-exact") }
                    let url2 = dir.appendingPathComponent("len2-\(fmt)-\(channels)-\(n).wav")
                    try WAV.write(channels: y.channels, sampleRate: 48_000, to: url2, format: fmt)
                    XCTAssertTrue(try Data(contentsOf: url) == Data(contentsOf: url2), "\(fmt) \(channels)ch \(n) rewrite differs")
                    XCTAssertTrue(try WAV.read(url: url2).channels == y.channels)
                }
            }
        }
    }

    /// Files written by other tools: 8-bit unsigned, 32-bit int, 64-bit float and
    /// WAVE_FORMAT_EXTENSIBLE, with an odd-sized chunk before `data`.
    func testReadsOtherWAVLayouts() throws {
        func riff(format: UInt16, channels: UInt16, bits: UInt16, extensible: Bool, payload: [UInt8]) -> Data {
            var d = Data()
            func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
            func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
            let blockAlign = channels * bits / 8
            d.append(contentsOf: Array("RIFF".utf8)); u32(0); d.append(contentsOf: Array("WAVE".utf8))
            d.append(contentsOf: Array("LIST".utf8)); u32(3); d.append(contentsOf: [1, 2, 3, 0]) // odd + pad
            d.append(contentsOf: Array("fmt ".utf8)); u32(extensible ? 40 : 16)
            u16(extensible ? 0xFFFE : format); u16(channels); u32(44_100); u32(44_100 * UInt32(blockAlign))
            u16(blockAlign); u16(bits)
            if extensible {
                u16(22); u16(bits); u32(0)
                u16(format); d.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA,
                                                   0x00, 0x38, 0x9B, 0x71])
            }
            d.append(contentsOf: Array("data".utf8)); u32(UInt32(payload.count)); d.append(contentsOf: payload)
            let size = UInt32(d.count - 8)
            d.replaceSubrange(4..<8, with: withUnsafeBytes(of: size.littleEndian) { Array($0) })
            return d
        }
        func bytes<T>(_ values: [T]) -> [UInt8] { values.withUnsafeBytes { Array($0) } }

        let u8 = dir.appendingPathComponent("u8.wav")
        try riff(format: 1, channels: 1, bits: 8, extensible: false, payload: [128, 255, 0]).write(to: u8)
        let a = try WAV.read(url: u8)
        XCTAssertEqual(a.channels, [[0, 127.0 / 128, -1]])
        XCTAssertEqual(a.bitDepth, 8)

        let i32 = dir.appendingPathComponent("i32.wav")
        try riff(format: 1, channels: 2, bits: 32, extensible: true,
                 payload: bytes([Int32.min, Int32(1 << 30), 0, Int32.max].map(\.littleEndian))).write(to: i32)
        let b = try WAV.read(url: i32)
        XCTAssertEqual(b.sampleRate, 44_100)
        XCTAssertEqual(b.channels[0], [-1, 0])
        XCTAssertEqual(b.channels[1][0], 0.5)
        XCTAssertEqual(b.channels[1][1], 1, accuracy: 1e-6)
        XCTAssertFalse(b.isFloat)

        let f64 = dir.appendingPathComponent("f64.wav")
        try riff(format: 3, channels: 1, bits: 64, extensible: false, payload: bytes([0.25, -0.5, 1.0])).write(to: f64)
        let c = try WAV.read(url: f64)
        XCTAssertEqual(c.channels, [[0.25, -0.5, 1.0]])
        XCTAssertTrue(c.isFloat)
        XCTAssertEqual(c.bitDepth, 64)
    }
}
