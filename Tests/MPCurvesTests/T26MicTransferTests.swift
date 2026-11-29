import Foundation
import MPCore
import XCTest
@testable import MPCurves

/// T26: mic transfer calibration core (pure synthetic responses) and cal-file writers.
final class T26MicTransferTests: XCTestCase {
    let grid = FrequencyGrid.logSpaced(fmin: 10, fmax: 24_000, pointsPerOctave: 48)

    func curve(_ filters: [PEQFilter], offset: Double = 0, on g: [Double]? = nil) -> FrequencyResponse {
        let g = g ?? grid
        let r = FilterCascade.response(filters: filters, frequencies: g, sampleRate: 192_000)
        return FrequencyResponse(frequencies: g, magnitudeDB: r.magnitudeDB.map { $0 + offset })
    }

    /// Speaker + room-ish source, the DUT mic (LF roll-off, presence peak) and the reference mic.
    lazy var source = curve([PEQFilter(kind: .highPass, frequency: 45, gainDB: 0, q: 0.7),
                             PEQFilter(kind: .peaking, frequency: 120, gainDB: 6, q: 4),
                             PEQFilter(kind: .peaking, frequency: 2_500, gainDB: -4, q: 2),
                             PEQFilter(kind: .highShelf, frequency: 8_000, gainDB: -3, q: 0.7)], offset: -20)
    lazy var dutMic = curve([PEQFilter(kind: .lowShelf, frequency: 60, gainDB: -4, q: 0.7),
                             PEQFilter(kind: .peaking, frequency: 7_500, gainDB: 3, q: 1.2),
                             PEQFilter(kind: .highShelf, frequency: 14_000, gainDB: 2.5, q: 0.7)])
    lazy var refMic = curve([PEQFilter(kind: .peaking, frequency: 10_000, gainDB: 1.5, q: 2),
                             PEQFilter(kind: .lowShelf, frequency: 25, gainDB: -2, q: 0.7)])

    func expectedDUT(_ f: Double) -> Double { dutMic.magnitude(at: f)! - dutMic.magnitude(at: 1000)! }

    func assertRecovers(_ r: MicTransferResult, tolerance: Double, file: StaticString = #filePath, line: UInt = #line) {
        var worst = 0.0
        for (f, ok) in zip(r.calibration.response.frequencies, r.trusted) where ok {
            worst = max(worst, abs(r.calibration.deviation(at: f) - expectedDUT(f)))
        }
        XCTAssertLessThan(worst, tolerance, "worst error inside the trusted range", file: file, line: line)
    }

    // MARK: Recovery

    func testSubstitutionRecoversTheDUTCurveAndOffset() throws {
        let dut = MicTransferInput(response: source + dutMic + 4)          // DUT 4 dB more gain
        let ref = MicTransferInput(response: source + refMic)
        let cal = MicCalibration(response: refMic)
        let r = try MicTransferCalibrator.derive(dut: dut, reference: ref, referenceCalibration: cal, method: .substitution,
                                                 options: MicTransferOptions(smoothing: .none))
        assertRecovers(r, tolerance: 0.02)
        XCTAssertEqual(r.offsetDB, 4 + dutMic.magnitude(at: 1000)!, accuracy: 0.01)
        XCTAssertEqual(r.calibration.deviation(at: 1000), 0, accuracy: 1e-9)
        XCTAssertEqual(r.calibration.sensitivityDB!, r.offsetDB, accuracy: 1e-12)
        XCTAssertEqual(r.calibration.sensitivityFrequencyHz, 1000)
        XCTAssertFalse(r.calibration.inverted)
        XCTAssertTrue(r.trusted.allSatisfy { $0 }, "no quality data: the whole overlap is trusted")
        XCTAssertTrue(r.warnings.contains { $0.code == .noQualityData })
        XCTAssertFalse(r.notes.isEmpty)
        // Applying the derived calibration to the DUT measurement gives what the calibrated reference saw.
        let corrected = r.calibration.apply(to: dut.response)
        let truth = source + 4 + dutMic.magnitude(at: 1000)!
        for f in [50.0, 300, 3000, 12_000] { XCTAssertEqual(corrected.magnitude(at: f)!, truth.magnitude(at: f)!, accuracy: 0.03) }
    }

    func testDefaultSmoothingStaysCloseToTheTruth() throws {
        let r = try MicTransferCalibrator.derive(dut: MicTransferInput(response: source + dutMic),
                                                 reference: MicTransferInput(response: source + refMic),
                                                 referenceCalibration: MicCalibration(response: refMic), method: .sideBySide)
        assertRecovers(r, tolerance: 0.1)
        XCTAssertEqual(r.smoothing, .default)
    }

    func testInvertedReferenceCalibrationIsHonoured() throws {
        let correctionFile = MicCalibration(response: refMic.offset(by: 0).negatedForTest(), inverted: true)
        let r = try MicTransferCalibrator.derive(dut: MicTransferInput(response: source + dutMic),
                                                 reference: MicTransferInput(response: source + refMic),
                                                 referenceCalibration: correctionFile, method: .substitution,
                                                 options: MicTransferOptions(smoothing: .none))
        assertRecovers(r, tolerance: 0.02)
    }

    func testLoopbackIsFlatSourceAndKnownResponseUsesTheFile() throws {
        let input = curve([PEQFilter(kind: .highPass, frequency: 8, gainDB: 0, q: 0.7),
                           PEQFilter(kind: .lowPass, frequency: 21_000, gainDB: 0, q: 0.7)], offset: -6)
        let lb = try MicTransferCalibrator.derive(dut: MicTransferInput(response: input), reference: nil, method: .loopback,
                                                  options: MicTransferOptions(smoothing: .none))
        for f in [20.0, 1000, 20_000] {
            XCTAssertEqual(lb.calibration.deviation(at: f), input.magnitude(at: f)! - input.magnitude(at: 1000)!, accuracy: 0.02)
        }
        XCTAssertEqual(lb.offsetDB, -6, accuracy: 0.01)

        let known = try MicTransferCalibrator.derive(dut: MicTransferInput(response: source + dutMic),
                                                     reference: MicTransferInput(response: source), method: .knownResponse,
                                                     options: MicTransferOptions(smoothing: .none))
        assertRecovers(known, tolerance: 0.02)
        XCTAssertFalse(known.warnings.contains { $0.code == .levelMismatch }, "level mismatch is only checked for reference mics")
    }

    // MARK: Trustworthy range

    func testTrustedRangeFromUsableRangeAndSNRHoldsEdgesFlat() throws {
        let snr = FrequencyResponse(frequencies: [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000],
                                    magnitudeDB: [5, 18, 30, 40, 50, 50, 50, 45, 35, 15])
        let dut = MicTransferInput(response: source + dutMic, usableRange: 40...18_000, effectiveSNR: snr)
        let ref = MicTransferInput(response: source + refMic, usableRange: 20...20_000)
        let r = try MicTransferCalibrator.derive(dut: dut, reference: ref, referenceCalibration: MicCalibration(response: refMic),
                                                 method: .substitution, options: MicTransferOptions(smoothing: .none))
        // SNR crosses 20 dB a bit above 63 Hz (interpolated) and a bit below 16 kHz.
        XCTAssertGreaterThan(r.trustedRange.lowerBound, 63)
        XCTAssertLessThan(r.trustedRange.lowerBound, 90)
        XCTAssertGreaterThan(r.trustedRange.upperBound, 10_000)
        XCTAssertLessThan(r.trustedRange.upperBound, 16_000)
        assertRecovers(r, tolerance: 0.02)
        let lowEdge = r.calibration.deviation(at: r.trustedRange.lowerBound)
        let highEdge = r.calibration.deviation(at: r.trustedRange.upperBound)
        for f in [10.0, 20, 40, 60] { XCTAssertEqual(r.calibration.deviation(at: f), lowEdge, accuracy: 1e-9, "held flat below") }
        for f in [16_500.0, 20_000, 24_000] { XCTAssertEqual(r.calibration.deviation(at: f), highEdge, accuracy: 1e-9, "held flat above") }
        XCTAssertFalse(r.flaggedFrequencies.isEmpty)
        XCTAssertTrue(r.flaggedFrequencies.allSatisfy { !r.trustedRange.contains($0) })
        XCTAssertEqual(r.trusted.count, r.calibration.response.count)
        XCTAssertNotEqual(r.unheld.magnitude(at: 20)!, lowEdge, "the unheld curve keeps the raw ratio")
        XCTAssertTrue(r.warnings.contains { $0.code == .narrowTrustedRange })
        XCTAssertFalse(r.warnings.contains { $0.code == .noQualityData })

        // User limits narrow it further.
        let limited = try MicTransferCalibrator.derive(dut: dut, reference: ref, referenceCalibration: MicCalibration(response: refMic),
                                                       method: .substitution, options: MicTransferOptions(limits: 100...10_000))
        XCTAssertGreaterThanOrEqual(limited.trustedRange.lowerBound, 100)
        XCTAssertLessThanOrEqual(limited.trustedRange.upperBound, 10_000)
    }

    func testCombinedSNRIsWorseThanEither() throws {
        // 23 dB each → combined 20 dB: just trusted at 20, not at 21.
        let snr = FrequencyResponse(frequencies: [10, 30_000], magnitudeDB: [23, 23])
        let dut = MicTransferInput(response: source + dutMic, effectiveSNR: snr)
        let ref = MicTransferInput(response: source + refMic, effectiveSNR: snr)
        XCTAssertNoThrow(try MicTransferCalibrator.derive(dut: dut, reference: ref, method: .substitution,
                                                          options: MicTransferOptions(minimumSNRDB: 19.9)))
        XCTAssertThrowsError(try MicTransferCalibrator.derive(dut: dut, reference: ref, method: .substitution,
                                                              options: MicTransferOptions(minimumSNRDB: 21))) {
            XCTAssertEqual($0 as? MicTransferError, .noTrustedRange)
        }
    }

    func testReferenceCalibrationCoverageLimitsTrust() throws {
        let partial = MicCalibration(response: refMic.trimmed(to: 30...16_000))
        let r = try MicTransferCalibrator.derive(dut: MicTransferInput(response: source + dutMic),
                                                 reference: MicTransferInput(response: source + refMic),
                                                 referenceCalibration: partial, method: .substitution)
        XCTAssertGreaterThanOrEqual(r.trustedRange.lowerBound, 30 * 0.995)
        XCTAssertLessThanOrEqual(r.trustedRange.upperBound, 16_000 * 1.005)
        XCTAssertTrue(r.warnings.contains { $0.code == .referenceCalibrationLimited })
    }

    func testErrors() {
        let dut = MicTransferInput(response: source + dutMic)
        XCTAssertThrowsError(try MicTransferCalibrator.derive(dut: dut, reference: nil, method: .substitution)) {
            XCTAssertEqual($0 as? MicTransferError, .referenceRequired(.substitution))
        }
        XCTAssertThrowsError(try MicTransferCalibrator.derive(dut: dut, reference: nil, referenceCalibration: MicCalibration(response: refMic),
                                                              method: .loopback)) {
            XCTAssertEqual($0 as? MicTransferError, .referenceCalibrationNotApplicable(.loopback))
        }
        let high = MicTransferInput(response: (source + refMic).trimmed(to: 2000...20_000))
        XCTAssertThrowsError(try MicTransferCalibrator.derive(dut: dut, reference: high, method: .knownResponse)) {
            XCTAssertEqual($0 as? MicTransferError, .normalizationOutOfSpan(1000))
        }
        let disjoint = MicTransferInput(response: dut.response.trimmed(to: 10...100))
        XCTAssertThrowsError(try MicTransferCalibrator.derive(dut: disjoint, reference: high, method: .knownResponse)) {
            XCTAssertEqual($0 as? MicTransferError, .noOverlap)
        }
        let bad = MicTransferInput(response: FrequencyResponse(frequencies: [100], magnitudeDB: [0]))
        XCTAssertThrowsError(try MicTransferCalibrator.derive(dut: bad, reference: nil, method: .loopback)) {
            XCTAssertEqual($0 as? MicTransferError, .invalidResponse("DUT"))
        }
        let unusable = MicTransferInput(response: dut.response, usableRange: 5_000...6_000)
        XCTAssertThrowsError(try MicTransferCalibrator.derive(dut: unusable, reference: MicTransferInput(response: source),
                                                              method: .knownResponse, options: MicTransferOptions(limits: 20...2000))) {
            XCTAssertEqual($0 as? MicTransferError, .noTrustedRange)
        }
    }

    func testRangeNotContainingTheNormalisationFrequencyIsFlagged() throws {
        let dut = MicTransferInput(response: source + dutMic, usableRange: 2_000...20_000)
        let r = try MicTransferCalibrator.derive(dut: dut, reference: MicTransferInput(response: source), method: .knownResponse)
        XCTAssertGreaterThanOrEqual(r.trustedRange.lowerBound, 2000)
        XCTAssertTrue(r.warnings.contains { $0.code == .normalizationOutsideTrustedRange })
    }

    // MARK: Warnings

    func testLevelMismatchRepeatsAndReflectionWarnings() throws {
        let ref = MicTransferInput(response: source + refMic)
        let loud = try MicTransferCalibrator.derive(dut: MicTransferInput(response: source + dutMic + 20), reference: ref,
                                                    method: .substitution)
        XCTAssertTrue(loud.warnings.contains { $0.code == .levelMismatch })
        XCTAssertFalse(loud.warnings.contains { $0.code == .reflectionRipple })

        // Repeats: one repeat has an extra 2 dB bump at 3 kHz.
        let a = source + dutMic, b = a + curve([PEQFilter(kind: .peaking, frequency: 3000, gainDB: 2, q: 2)])
        let combined = MicTransferInput.combining([MicTransferInput(response: a), MicTransferInput(response: b)])!
        XCTAssertEqual(combined.repeats.count, 2)
        let rep = try MicTransferCalibrator.derive(dut: combined, reference: ref, method: .substitution)
        XCTAssertEqual(try XCTUnwrap(rep.repeatSpreadDB), 2, accuracy: 0.3)
        XCTAssertTrue(rep.warnings.contains { $0.code == .inconsistentRepeats })
        let same = MicTransferInput.combining([MicTransferInput(response: a), MicTransferInput(response: a + 3)])!
        let ok = try MicTransferCalibrator.derive(dut: same, reference: ref, method: .substitution)
        XCTAssertLessThan(try XCTUnwrap(ok.repeatSpreadDB), 0.01, "a pure level change is not a shape spread")
        XCTAssertFalse(ok.warnings.contains { $0.code == .inconsistentRepeats })

        // A reflection that only one mic sees: |1 + 0.5 e^{-jωτ}|, τ = 2 ms.
        let comb = FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { f in
            let w = 2 * Double.pi * f * 0.002
            return 20 * log10(((1 + 0.5 * cos(w)) * (1 + 0.5 * cos(w)) + 0.25 * sin(w) * sin(w)).squareRoot())
        })
        let rippled = try MicTransferCalibrator.derive(dut: MicTransferInput(response: source + dutMic + comb), reference: ref,
                                                       method: .sideBySide)
        XCTAssertGreaterThan(try XCTUnwrap(rippled.reflectionRippleDB), 1)
        let w = try XCTUnwrap(rippled.warnings.first { $0.code == .reflectionRipple })
        XCTAssertTrue(w.message.contains("Gate"), w.message)
    }

    // MARK: Smoothing

    func testSmoothingBandwidthsAndSlopePreservation() {
        let s = MicTransferSmoothing.default
        XCTAssertEqual(s.bandwidthOctaves(at: 1000), 1.0 / 12, accuracy: 1e-12)
        XCTAssertEqual(s.bandwidthOctaves(at: 200), 1.0 / 12, accuracy: 1e-12)
        XCTAssertEqual(s.bandwidthOctaves(at: 50), 1.0 / 24, accuracy: 1e-12)
        XCTAssertEqual(s.bandwidthOctaves(at: 20), 1.0 / 24, accuracy: 1e-12)
        XCTAssertLessThan(s.bandwidthOctaves(at: 100), 1.0 / 12)
        XCTAssertGreaterThan(s.bandwidthOctaves(at: 100), 1.0 / 24)
        // A straight line in dB over log f (incl. the edges) is unchanged.
        let line = FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { 3 * log2($0 / 1000) })
        for m in [MicTransferSmoothing.default, .fractionalOctave(3)] {
            let out = m.apply(to: line)
            for (x, y) in zip(out.magnitudeDB, line.magnitudeDB) { XCTAssertEqual(x, y, accuracy: 1e-9) }
        }
        // A narrow spike is spread out.
        var spike = FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { _ in 0 })
        let k = grid.firstIndex { $0 >= 5000 }!
        spike.magnitudeDB[k] = 6
        XCTAssertLessThan(MicTransferSmoothing.fractionalOctave(6).apply(to: spike).magnitudeDB[k], 3)
        XCTAssertEqual(MicTransferSmoothing.none.apply(to: spike).magnitudeDB, spike.magnitudeDB)
    }

    // MARK: Writers

    func testWrittenFilesRoundTripThroughTheParser() throws {
        let r = try MicTransferCalibrator.derive(dut: MicTransferInput(response: source + dutMic + 2.5),
                                                 reference: MicTransferInput(response: source + refMic),
                                                 referenceCalibration: MicCalibration(response: refMic), method: .substitution)
        var cal = r.calibration
        cal.serialNumber = "7106789"
        cal.orientation = .ninetyDegrees
        let comments = ["MonitorPower test", "1000Hz 5 is not a header", "Sens Factor = 9 dB should not be read",
                        "serial 999 and 90 deg are just words", "\"quoted\nmultiline"]
        for style in MicCalibrationFileStyle.allCases {
            for asCorrection in [false, true] {
                let text = cal.fileText(style: style, comments: comments, asCorrection: asCorrection)
                let back = try MicCalibration.parse(text).withInversion(asCorrection)
                XCTAssertEqual(back.format, style == .rew ? .dayton : .miniDSP, "\(style)")
                XCTAssertEqual(back.response.count, cal.response.count)
                XCTAssertEqual(back.sensitivityDB!, r.offsetDB, accuracy: 0.001, "\(style)")
                XCTAssertEqual(back.sensitivityFrequencyHz, style == .rew ? 1000 : nil)
                XCTAssertEqual(back.serialNumber, "7106789", "\(style)")
                XCTAssertEqual(back.orientation, .ninetyDegrees)
                for f in stride(from: 10.0, through: 24_000, by: 97) {
                    XCTAssertEqual(back.correction(at: f), cal.correction(at: f), accuracy: 0.001, "\(style) \(asCorrection) \(f)")
                }
                XCTAssertEqual(text.contains("CORRECTION"), asCorrection)
            }
        }
        // An inverted calibration is written as the mic response unless asked otherwise.
        let inv = MicCalibration(response: refMic.negatedForTest(), inverted: true)
        let back = try MicCalibration.parse(inv.fileText())
        XCTAssertFalse(back.inverted)
        XCTAssertEqual(back.correction(at: 10_000), inv.correction(at: 10_000), accuracy: 0.001)
        // Without a sensitivity frequency the rew style writes no header (plain REW text).
        let plain = try MicCalibration.parse(MicCalibration(response: refMic).fileText())
        XCTAssertEqual(plain.format, .rew)
        XCTAssertNil(plain.sensitivityDB)
    }

    func testWriteToFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("t26-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        let cal = MicCalibration(response: dutMic, sensitivityDB: -1.25, sensitivityFrequencyHz: 1000)
        try cal.write(to: url, style: .miniDSP)
        let back = try MicCalibration.load(contentsOf: url)
        XCTAssertEqual(back.format, .miniDSP)
        XCTAssertEqual(back.sensitivityDB!, -1.25, accuracy: 1e-4)
        XCTAssertEqual(back.deviation(at: 7500), cal.deviation(at: 7500), accuracy: 0.001)
    }
}

private extension FrequencyResponse {
    func negatedForTest() -> FrequencyResponse {
        FrequencyResponse(frequencies: frequencies, magnitudeDB: magnitudeDB.map { -$0 })
    }
}
