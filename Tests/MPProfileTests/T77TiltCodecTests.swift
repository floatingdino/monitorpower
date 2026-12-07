import Foundation
import MPCore
import XCTest
@testable import MPProfile

/// T77: formats without a tilt write it as its equivalent shelf + preamp; the native format keeps it.
final class T77TiltCodecTests: XCTestCase {
    let fs = 48_000.0
    let grid = FrequencyGrid.logSpaced(fmin: 10, fmax: 22_000, pointsPerOctave: 12)
    let eq = EQSettings(preampDB: -2, filters: [
        PEQFilter(kind: .peaking, frequency: 120, gainDB: -4, q: 3),
        PEQFilter(kind: .tilt, frequency: 1_000, gainDB: 4, q: 0.4),
        PEQFilter(kind: .tilt, frequency: 3_000, gainDB: -2.5, q: 0.5, enabled: false),
    ])

    func assertSameResponse(_ a: EQSettings, _ b: EQSettings, accuracy: Double = 0.01, file: StaticString = #filePath, line: UInt = #line) {
        let ra = a.response(on: grid, sampleRate: fs).magnitudeDB, rb = b.response(on: grid, sampleRate: fs).magnitudeDB
        let worst = zip(ra, rb).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThan(worst, accuracy, file: file, line: line)
    }

    func testTiltsAsShelvesKeepsTheResponse() {
        let d = eq.tiltsAsShelves
        XCTAssertFalse(d.filters.contains { $0.kind == .tilt })
        XCTAssertEqual(d.filters.map(\.kind), [.peaking, .highShelf, .lowShelf])
        XCTAssertEqual(d.preampDB, -4, accuracy: 1e-12, "only the enabled tilt moves the preamp")
        XCTAssertEqual(d.filters[2].enabled, false)
        assertSameResponse(eq, d, accuracy: 1e-9)
        let plain = EQSettings(preampDB: -1, filters: [PEQFilter(kind: .peaking, frequency: 1_000, gainDB: 2, q: 1)])
        XCTAssertEqual(plain.tiltsAsShelves, plain)
    }

    func testEqualizerAPORoundTrip() throws {
        let text = EqualizerAPOCodec.export(eq)
        XCTAssertTrue(text.contains("Preamp: -4 dB"), text)
        XCTAssertTrue(text.contains("ON HSC Fc 1000 Hz Gain 4 dB Q 0.4"), text)
        XCTAssertTrue(text.contains("OFF LSC Fc 3000 Hz Gain 2.5 dB Q 0.5"), text)
        let back = try EqualizerAPOCodec.parse(text).eq.left
        assertSameResponse(eq, back)
    }

    func testREWRoundTrip() throws {
        let text = REWFilterCodec.export(eq)
        XCTAssertFalse(text.lowercased().contains("tilt"))
        assertSameResponse(eq, try REWFilterCodec.parse(text).eq.left)
    }

    func testCamillaDSPRoundTripPerChannel() throws {
        let right = EQSettings(preampDB: 0, filters: [PEQFilter(kind: .tilt, frequency: 500, gainDB: -3, q: 0.35)])
        let yaml = CamillaDSPCodec.export(StereoEQ(left: eq, right: right))
        XCTAssertTrue(yaml.contains("type: Lowshelf"), yaml)
        let back = try CamillaDSPCodec.parse(yaml).eq
        assertSameResponse(eq, back.left)
        assertSameResponse(right, back.right)
    }

    func testProfileExportsAndNativeKeepsTheTilt() throws {
        let p = Profile(name: "tilt", kind: .headphones, filters: eq.filters, preampDB: eq.preampDB)
        assertSameResponse(eq, try EqualizerAPOCodec.parse(EqualizerAPOCodec.export(p)).eq.left)
        let native = try NativeProfileCodec.parse(NativeProfileCodec.export(p))
        XCTAssertEqual(native.filters, eq.filters, "native format stores the tilt as a tilt")
        // FIR export plays the tilt through the same biquads.
        let ir = try FIRExport.impulseResponse(of: eq, sampleRate: fs, length: 1 << 15)
        XCTAssertEqual(ir.count, 1 << 15)
    }
}
