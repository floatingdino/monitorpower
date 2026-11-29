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
            (0..<frames).map { i in Float(0.9 * sin(Double(i) * 0.01 * Double(c + 1)) + 0.05 * cos(Double(i) * 1.3)) * 0.95 }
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
}
