import Foundation
import RTCore
import XCTest
@testable import RTProfile

/// T79: phase-correction storage (backward compatible), validation, export warnings and the FIR WAV.
final class T79PhaseCorrectionProfileTests: XCTestCase {
    private let curve = PhaseCorrection.Curve(frequencies: [40, 80, 160, 320, 400], phaseDeg: [360, 250, 90, 10, 0])
    private var sample: PhaseCorrection {
        PhaseCorrection(latencyMS: 12, left: curve, right: nil, bandMinHz: 40, bandMaxHz: 400, positions: 5)
    }

    private func profile(_ pc: PhaseCorrection? = nil) -> Profile {
        var p = Profile(name: "Desk", kind: .speakers, filters: [PEQFilter(kind: .peaking, frequency: 60, gainDB: -6, q: 3)],
                        preampDB: -4, createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        p.phaseCorrection = pc
        return p
    }

    // MARK: Storage

    func testOldProfilesDecodeWithoutOneAndNoneIsNotWritten() throws {
        let old = """
        {"schemaVersion":1,"id":"\(UUID().uuidString)","name":"Old","kind":"speakers","filters":[],"preampDB":-3,
         "measurements":[],"notes":"","createdAt":"2026-01-01T00:00:00Z","modifiedAt":"2026-01-01T00:00:00Z",
         "source":"manual","pluginChain":[]}
        """
        let p = try ProfileJSON.decoder().decode(Profile.self, from: Data(old.utf8))
        XCTAssertNil(p.phaseCorrection)
        XCTAssertNil(p.activePhaseCorrection)
        XCTAssertTrue(p.unknownFields.isEmpty)
        // A profile without a correction is written exactly as before: no key.
        let text = String(data: try ProfileJSON.encoder().encode(profile()), encoding: .utf8)!
        XCTAssertFalse(text.contains("phaseCorrection"))
        XCTAssertEqual(Profile(name: "New").phaseCorrection, nil, "off by default")
    }

    func testRoundTripLinkedStereoAndDisabled() throws {
        for pc in [sample,
                   PhaseCorrection(latencyMS: 8.5, left: curve, right: PhaseCorrection.Curve(frequencies: [50, 300], phaseDeg: [-90, 0])),
                   PhaseCorrection(latencyMS: 12, left: curve, enabled: false)] {
            let p = profile(pc)
            let back = try ProfileJSON.decoder().decode(Profile.self, from: try ProfileJSON.encoder().encode(p))
            XCTAssertEqual(back.phaseCorrection, pc)
            XCTAssertEqual(back, p)
            // The native sharing format carries it too.
            XCTAssertEqual(try NativeProfileCodec.parse(try NativeProfileCodec.export(p)).phaseCorrection, pc)
        }
        var off = sample; off.enabled = false
        XCTAssertFalse(off.isActive)
        XCTAssertNil(profile(off).activePhaseCorrection)
        XCTAssertEqual(off.summary, "Off")
        XCTAssertEqual(sample.summary, "40–400 Hz, 12 ms latency")
    }

    func testInvalidCurvesAreRejectedOnDecodeAndInactiveInMemory() {
        let bad = [
            #"{"latencyMS":12,"left":{"frequencies":[40,80],"phaseDeg":[10]}}"#,            // length mismatch
            #"{"latencyMS":12,"left":{"frequencies":[80,40],"phaseDeg":[10,0]}}"#,          // not ascending
            #"{"latencyMS":12,"left":{"frequencies":[40],"phaseDeg":[10]}}"#,               // too short
            #"{"latencyMS":12,"left":{"frequencies":[40,80],"phaseDeg":[10,0]},"right":{"frequencies":[],"phaseDeg":[]}}"#,
        ]
        for text in bad {
            XCTAssertThrowsError(try JSONDecoder().decode(PhaseCorrection.self, from: Data(text.utf8)), text)
        }
        let broken = PhaseCorrection(latencyMS: 12, left: .init(frequencies: [80, 40], phaseDeg: [1, 0]))
        XCTAssertFalse(broken.isActive)
        XCTAssertFalse(PhaseCorrection(latencyMS: 0, left: curve).isActive)
        XCTAssertEqual(PhaseCorrection(latencyMS: 500, left: curve).latencyMS, 50, "latency is clamped")
    }

    func testRateLimitAndTaps() {
        XCTAssertTrue(sample.isApplicable(at: 44_100))
        XCTAssertTrue(sample.isApplicable(at: 96_000))
        XCTAssertFalse(sample.isApplicable(at: 176_400))
        XCTAssertEqual(sample.latencySamples(sampleRate: 48_000), 576)
        let taps = sample.taps(for: .left, sampleRate: 48_000)
        XCTAssertEqual(taps.count, 1_153)
        XCTAssertEqual(sample.taps(for: .right, sampleRate: 48_000), taps, "linked: one curve for both channels")
        XCTAssertTrue(sample.isLinked)
    }

    // MARK: Exports

    func testWarningsForFormatsThatCannotCarryIt() {
        let p = profile(sample)
        let w = p.phaseCorrectionExportWarning(formatName: "Equalizer APO")
        XCTAssertEqual(w, "Equalizer APO cannot hold the phase correction (40–400 Hz, 12 ms latency); not exported. "
                       + "Use a Roomtone profile (.rtprofile) or a FIR WAV to keep it.")
        XCTAssertNil(p.phaseCorrectionExportWarning(formatName: "Roomtone profile", carries: true))
        XCTAssertNil(profile().phaseCorrectionExportWarning(formatName: "REW"))
        var off = sample; off.enabled = false
        XCTAssertNil(profile(off).phaseCorrectionExportWarning(formatName: "REW"), "a disabled correction is not lost by exporting")
        XCTAssertTrue(p.phaseCorrectionFIRNote(sampleRate: 48_000)?.contains("12.0 ms late") ?? false)
        XCTAssertTrue(p.phaseCorrectionFIRNote(sampleRate: 192_000)?.contains("leaves it out") ?? false)
        XCTAssertNil(profile().phaseCorrectionFIRNote(sampleRate: 48_000))
    }

    func testFIRWAVCarriesTheCorrection() throws {
        let dir = try makeTempDir()
        let url = dir.appendingPathComponent("p.wav")
        var flat = Profile(name: "Flat")
        try FIRExport.writeImpulseWAV(for: flat, sampleRate: 48_000, length: 4_096, to: url)
        let plain = try WAV.read(url: url).channels
        XCTAssertEqual(plain.count, 1)
        XCTAssertEqual(plain[0][0], 1, accuracy: 1e-6)

        flat.phaseCorrection = sample
        try FIRExport.writeImpulseWAV(for: flat, sampleRate: 48_000, length: 4_096, to: url)
        let phased = try WAV.read(url: url).channels
        XCTAssertEqual(phased.count, 1, "linked correction stays mono")
        let taps = sample.taps(for: .left, sampleRate: 48_000)
        var worst: Float = 0
        for i in 0..<4_096 { worst = max(worst, abs(phased[0][i] - (i < taps.count ? taps[i] : 0))) }
        XCTAssertLessThan(worst, 1e-6, "a flat profile's FIR is the correction's own taps")
        let peak = phased[0].indices.max { abs(phased[0][$0]) < abs(phased[0][$1]) }!
        XCTAssertEqual(Double(peak), 576, accuracy: 60, "energy sits around the latency")

        // Different left/right curves force a stereo file; above 96 kHz the correction is left out.
        flat.phaseCorrection?.right = PhaseCorrection.Curve(frequencies: [50, 300], phaseDeg: [-90, 0])
        try FIRExport.writeImpulseWAV(for: flat, sampleRate: 48_000, length: 4_096, to: url)
        XCTAssertEqual(try WAV.read(url: url).channels.count, 2)
        try FIRExport.writeImpulseWAV(for: flat, sampleRate: 192_000, length: 4_096, to: url)
        let hi = try WAV.read(url: url).channels
        XCTAssertEqual(hi[0][0], 1, accuracy: 1e-6)
    }
}
