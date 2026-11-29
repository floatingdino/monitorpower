import XCTest
import MPCore
@testable import MPProfile

final class FIRExportTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws { dir = try makeTempDir() }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testImpulseResponseMatchesCascadeResponse() throws {
        let fs = 48_000.0, n = 16_384
        let eq = EQSettings(preampDB: -3, filters: [
            PEQFilter(kind: .peaking, frequency: 1000, gainDB: 6, q: 2),
            PEQFilter(kind: .lowShelf, frequency: 100, gainDB: -4, q: 0.7),
            PEQFilter(kind: .highPass, frequency: 30, gainDB: 0, q: 0.707),
        ])
        let ir = try FIRExport.impulseResponse(of: eq, sampleRate: fs, length: n)
        XCTAssertEqual(ir.count, n)
        let spec = FFT.forward(real: ir.map(Double.init))
        for bin in [40, 100, 341, 1000, 3000] {  // ~117 Hz … 8.8 kHz
            let f = Double(bin) * fs / Double(n)
            let mag = 20 * log10(hypot(spec.real[bin], spec.imag[bin]))
            let expected = eq.response(on: [f], sampleRate: fs).magnitudeDB[0]
            XCTAssertEqual(mag, expected, accuracy: 0.01, "at \(f) Hz")
        }
    }

    func testFadeOut() throws {
        let ir = try FIRExport.impulseResponse(of: EQSettings(), sampleRate: 48_000, length: 8, fadeOutLength: 8)
        XCTAssertEqual(ir[0], 1, accuracy: 0.05)  // first fade sample ≈ 0.96
        XCTAssertEqual(ir[7], 0, accuracy: 1e-7)
        XCTAssertThrowsError(try FIRExport.impulseResponse(of: EQSettings(), sampleRate: 48_000, length: 0))
    }

    func testWriteMonoAndStereoWAV() throws {
        let taps: [Float] = [1, 0.5, -0.25, 0.125]
        let mono = dir.appendingPathComponent("mono.wav")
        try FIRExport.writeWAV(taps: taps, sampleRate: 48_000, to: mono)
        let a = try WAV.read(url: mono)
        XCTAssertEqual(a.channels, [taps]); XCTAssertEqual(a.sampleRate, 48_000); XCTAssertTrue(a.isFloat)

        let stereo = dir.appendingPathComponent("stereo.wav")
        try FIRExport.writeWAV(left: taps, right: taps.map { -$0 }, sampleRate: 44_100, to: stereo)
        let b = try WAV.read(url: stereo)
        XCTAssertEqual(b.channels.count, 2); XCTAssertEqual(b.channels[1], taps.map { -$0 })

        XCTAssertThrowsError(try FIRExport.writeWAV(taps: [], sampleRate: 48_000, to: mono))
        XCTAssertThrowsError(try FIRExport.writeWAV(left: [1], right: [1, 2], sampleRate: 48_000, to: stereo)) {
            XCTAssertEqual($0 as? FIRExport.Error, .channelLengthMismatch)
        }
    }

    func testProfileImpulseWAV() throws {
        var p = sampleProfile()
        let url = dir.appendingPathComponent("p.wav")
        try FIRExport.writeImpulseWAV(for: p, sampleRate: 48_000, length: 4096, to: url)
        XCTAssertEqual(try WAV.read(url: url).channels.count, 1)
        p.channelOverrides = ChannelOverrides(right: EQSettings(preampDB: -1))
        try FIRExport.writeImpulseWAV(for: p, sampleRate: 48_000, length: 4096, to: url)
        let a = try WAV.read(url: url)
        XCTAssertEqual(a.channels.count, 2)
        XCTAssertEqual(a.channels[1][0], Float(pow(10, -1.0 / 20)), accuracy: 1e-6)
    }
}

final class NativeProfileCodecTests: XCTestCase {
    func testRoundTripAndNewID() throws {
        let p = sampleProfile()
        let data = try NativeProfileCodec.export(p)
        XCTAssertEqual(try NativeProfileCodec.parse(data), p)
        let imported = try NativeProfileCodec.parse(data, assignNewID: true)
        XCTAssertNotEqual(imported.id, p.id)
        XCTAssertEqual(imported.source, .importedFile)
        XCTAssertEqual(imported.filters, p.filters)
    }

    func testFileRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("x.\(NativeProfileCodec.fileExtension)")
        let p = sampleProfile()
        try NativeProfileCodec.write(p, to: url)
        XCTAssertEqual(try NativeProfileCodec.read(from: url), p)
    }

    func testFormatParseNative() throws {
        let text = String(decoding: try NativeProfileCodec.export(sampleProfile()), as: UTF8.self)
        XCTAssertEqual(ProfileFormat.detect(text), .native)
        let r = try ProfileFormat.native.parse(text)
        XCTAssertEqual(r.eq.left.filters, sampleProfile().filters)
        XCTAssertEqual(r.metadata["name"], "Living room")
    }

    func testMalformed() {
        XCTAssertThrowsError(try NativeProfileCodec.parse(Data("{\"name\": 3}".utf8))) { e in
            guard case .invalidDocument? = e as? ProfileCodecError else { return XCTFail("\(e)") }
        }
    }
}
