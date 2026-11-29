import MPCore
import XCTest
@testable import MPCurves

final class TargetImportTests: XCTestCase {
    private func assertParseError(
        _ text: String, _ code: ResponseFileParseError.Code, line: Int?,
        file: StaticString = #filePath, lineNo: UInt = #line
    ) {
        XCTAssertThrowsError(try ResponseFileParser.parse(text), file: file, line: lineNo) { error in
            guard let e = error as? ResponseFileParseError else {
                return XCTFail("wrong error type \(error)", file: file, line: lineNo)
            }
            XCTAssertEqual(e.code, code, "\(e)", file: file, line: lineNo)
            XCTAssertEqual(e.line, line, "\(e)", file: file, line: lineNo)
            if let line { XCTAssertTrue(e.description.hasPrefix("line \(line): "), file: file, line: lineNo) }
        }
    }

    func testGenericCSVWithHeaderAndComments() throws {
        let text = """
        # my target
        Frequency, dB
        20, 4.5
        1000, 0
        // trailing comment
        20000, -3.0
        """
        let t = try ResponseFileParser.parse(text)
        XCTAssertEqual(t.response.frequencies, [20, 1000, 20000])
        XCTAssertEqual(t.response.magnitudeDB, [4.5, 0, -3])
        XCTAssertNil(t.response.phaseDeg)
        XCTAssertEqual(t.format, .generic)
        XCTAssertEqual(t.columnNames ?? [], ["Frequency", "dB"])
    }

    func testTSVWhitespaceAndCRLF() throws {
        let tsv = try ResponseFileParser.parse("20\t1.5\r\n100\t-0.5\r\n")
        XCTAssertEqual(tsv.response.magnitudeDB, [1.5, -0.5])
        let ws = try ResponseFileParser.parse("\u{FEFF}  20    1.5\n 100 -0.5  \n\n")
        XCTAssertEqual(ws.response.frequencies, [20, 100])
        XCTAssertEqual(ws.response.magnitudeDB, [1.5, -0.5])
    }

    func testDecimalComma() throws {
        let semi = try ResponseFileParser.parse("Freq;Gain\n20,5;-1,25\n1000;0\n")
        XCTAssertEqual(semi.response.frequencies, [20.5, 1000])
        XCTAssertEqual(semi.response.magnitudeDB, [-1.25, 0])
        let tab = try ResponseFileParser.parse("20,5\t-1,25\n1000,0\t0,5\n")
        XCTAssertEqual(tab.response.magnitudeDB, [-1.25, 0.5])
        let space = try ResponseFileParser.parse("20,5 -1,25\n1000,0 0,5\n")
        XCTAssertEqual(space.response.frequencies, [20.5, 1000])
        XCTAssertEqual(space.response.magnitudeDB, [-1.25, 0.5])
    }

    func testREWExportWithPhase() throws {
        let text = """
        * Measurement data measured by REW V5.20.13
        * Source: Scarlett 2i4 USB, L
        * Format: 1/48 octave smoothing
        * Dated: 29-Nov-2026 10:00:00
        * Freq(Hz) SPL(dB) Phase(degrees)
        20.000000 75.123 -45.20
        25.000000 76.000 -40.00
        1000.000000 80.000 10.5
        """
        let t = try ResponseFileParser.parse(text)
        XCTAssertEqual(t.format, .rew)
        XCTAssertEqual(t.response.frequencies, [20, 25, 1000])
        XCTAssertEqual(t.response.magnitudeDB, [75.123, 76, 80])
        XCTAssertEqual(t.response.phaseDeg ?? [], [-45.2, -40, 10.5])
        XCTAssertEqual(t.headerLines.count, 5)
        XCTAssertEqual(t.headerLines.first?.line, 1)

        let curve = try TargetCurve.parse(text, id: "c", displayName: "C")
        guard case .tabulated(let r) = curve.shape else { return XCTFail() }
        XCTAssertNil(r.phaseDeg, "targets drop phase")
        XCTAssertEqual(curve.category, .custom)
    }

    func testREWCommaSeparated() throws {
        let t = try ResponseFileParser.parse("* REW export\n20.0, 70.0, 1.0\n40.0, 71.0, 2.0\n")
        XCTAssertEqual(t.response.magnitudeDB, [70, 71])
        XCTAssertEqual(t.response.phaseDeg ?? [], [1, 2])
    }

    func testAutoEqCSVWithExtraColumns() throws {
        let text = """
        frequency,raw,error,smoothed
        20.00,3.86,0.1,3.80
        20.20,3.89,0.1,3.81
        """
        let t = try ResponseFileParser.parse(text)
        XCTAssertEqual(t.format, .autoEq)
        XCTAssertEqual(t.response.magnitudeDB, [3.86, 3.89])
        XCTAssertNil(t.response.phaseDeg)
        // Column selection by header name, even when not in column 1.
        let swapped = try ResponseFileParser.parse("smoothed,frequency,raw\n1,20,5\n2,40,6\n")
        XCTAssertEqual(swapped.response.frequencies, [20, 40])
        XCTAssertEqual(swapped.response.magnitudeDB, [5, 6])
    }

    func testUnsortedRowsAreSorted() throws {
        let t = try ResponseFileParser.parse("1000 0\n20 3\n100 1\n")
        XCTAssertEqual(t.response.frequencies, [20, 100, 1000])
        XCTAssertEqual(t.response.magnitudeDB, [3, 1, 0])
    }

    func testMalformedInputs() {
        assertParseError("", .empty, line: nil)
        assertParseError("# only comments\nfreq,db\n", .empty, line: nil)
        assertParseError("20 1\n", .tooFewPoints, line: 1)
        assertParseError("20 1\n40 abc\n", .invalidNumber, line: 2)
        assertParseError("freq db\n20 1\n40\n", .missingColumn, line: 3)
        assertParseError("0 1\n40 2\n", .nonPositiveFrequency, line: 1)
        assertParseError("20 1\n-40 2\n", .nonPositiveFrequency, line: 2)
        assertParseError("20 1\n40 nan\n", .nonFinite, line: 2)
        assertParseError("20 1\n40 2\nhello world\n", .unexpectedText, line: 3)
        assertParseError("40 1\n20 2\n40 3\n", .duplicateFrequency, line: 3)
        assertParseError("20 1\n20 2\n", .duplicateFrequency, line: 2)
    }

    func testLoadFromFileUsesFileName() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mpcurves-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("My Target.csv")
        try "frequency,raw\n20,1\n20000,-1\n".write(to: url, atomically: true, encoding: .utf8)
        let c = try TargetCurve.load(contentsOf: url)
        XCTAssertEqual(c.id, "custom.My Target")
        XCTAssertEqual(c.displayName, "My Target")
        XCTAssertEqual(c.level(at: 20), 1)

        XCTAssertThrowsError(try TargetCurve.load(contentsOf: dir.appendingPathComponent("missing.csv"))) {
            XCTAssertEqual(($0 as? ResponseFileParseError)?.code, .unreadable)
        }
    }
}

final class MicCalibrationTests: XCTestCase {
    func testMiniDSPUMIK1() throws {
        let text = """
        "Sens Factor =-1.378dB, SERNO: 7001234"
        10.054\t-3.2
        20.0\t-1.0
        1000\t0.0
        10000\t1.5
        20000\t2.0
        """
        let cal = try MicCalibration.parse(text, fileName: "7001234_90deg.txt")
        XCTAssertEqual(cal.format, .miniDSP)
        XCTAssertEqual(cal.sensitivityDB ?? 0, -1.378, accuracy: 1e-12)
        XCTAssertNil(cal.sensitivityFrequencyHz)
        XCTAssertEqual(cal.serialNumber, "7001234")
        XCTAssertEqual(cal.orientation, .ninetyDegrees)
        XCTAssertEqual(cal.response.count, 5)
        XCTAssertNil(cal.response.phaseDeg)
    }

    func testMiniDSPUMIK2WithAGainAndOnAxisName() throws {
        let text = "\"Sens Factor =-5.183dB, AGain =18dB, SERNO: 8001234\"\n20 0.5\n20000 -1\n"
        let cal = try MicCalibration.parse(text, fileName: "8001234.txt")
        XCTAssertEqual(cal.sensitivityDB ?? 0, -5.183, accuracy: 1e-12)
        XCTAssertEqual(cal.serialNumber, "8001234")
        XCTAssertNil(cal.orientation)
        XCTAssertEqual(try MicCalibration.parse(text, fileName: "8001234_0deg.txt").orientation, .onAxis)
        XCTAssertEqual(try MicCalibration.parse(text, fileName: "cal 90°.txt").orientation, .ninetyDegrees)
    }

    func testDaytonEMM6() throws {
        let text = "\"*1000Hz\t-37.5\"\n20\t-0.8\n1000\t0\n20000\t3.1\n"
        let cal = try MicCalibration.parse(text, fileName: "EMM6 cal.txt")
        XCTAssertEqual(cal.format, .dayton)
        XCTAssertEqual(cal.sensitivityDB, -37.5)
        XCTAssertEqual(cal.sensitivityFrequencyHz, 1000)
        XCTAssertNil(cal.serialNumber)
        let unquoted = try MicCalibration.parse("*1000Hz -42,1\n20 0\n20000 1\n")
        XCTAssertEqual(unquoted.sensitivityDB ?? 0, -42.1, accuracy: 1e-12)
        XCTAssertEqual(unquoted.format, .dayton)
    }

    func testREWCalWithPhaseAndOrientationComment() throws {
        let text = """
        * Calibration for mic S/N 12345, 0 degree orientation
        20 -0.5 2.0
        1000 0 0
        20000 1.0 -5.0
        """
        let cal = try MicCalibration.parse(text, fileName: "mic.cal")
        XCTAssertEqual(cal.serialNumber, "12345")
        XCTAssertEqual(cal.orientation, .onAxis)
        XCTAssertEqual(cal.response.phaseDeg ?? [], [2, 0, -5])
        XCTAssertNil(cal.sensitivityDB)
    }

    func testGenericCSVCal() throws {
        let cal = try MicCalibration.parse("Frequency,Correction dB\n20,1\n20000,-1\n")
        XCTAssertEqual(cal.format, .generic)
        XCTAssertEqual(cal.response.magnitudeDB, [1, -1])
    }

    func testMalformedCal() {
        XCTAssertThrowsError(try MicCalibration.parse("\"Sens Factor =-1.3dB, SERNO: 7001234\"\n20\tx\n")) {
            let e = $0 as? ResponseFileParseError
            XCTAssertEqual(e?.code, .invalidNumber)
            XCTAssertEqual(e?.line, 2)
        }
        XCTAssertThrowsError(try MicCalibration.parse("\"Sens Factor =-1.3dB\"\n")) {
            XCTAssertEqual(($0 as? ResponseFileParseError)?.code, .empty)
        }
    }

    func testApplySubtractsDeviation() {
        // Mic over-reads by +2 dB at 10 kHz and under-reads by 1 dB at 100 Hz.
        let cal = MicCalibration(response: FrequencyResponse(
            frequencies: [100, 1000, 10000], magnitudeDB: [-1, 0, 2]))
        let measured = FrequencyResponse(frequencies: [100, 1000, 10000], magnitudeDB: [80, 80, 80])
        let corrected = cal.apply(to: measured)
        XCTAssertEqual(corrected.magnitudeDB, [81, 80, 78])
        XCTAssertEqual(corrected.frequencies, measured.frequencies)

        // A measurement of a flat source through the mic equals the cal; applying gives flat.
        let throughMic = FrequencyResponse(frequencies: [100, 1000, 10000], magnitudeDB: [-1, 0, 2])
        XCTAssertEqual(cal.apply(to: throughMic).magnitudeDB, [0, 0, 0])
    }

    func testApplyInterpolatesAndHoldsFlatOutsideRange() {
        let cal = MicCalibration(response: FrequencyResponse(
            frequencies: [100, 400], magnitudeDB: [-2, 4]))
        let measured = FrequencyResponse(
            frequencies: [10, 50, 100, 200, 400, 1000, 30000],
            magnitudeDB: Array(repeating: 0, count: 7))
        let out = cal.apply(to: measured).magnitudeDB
        XCTAssertEqual(out[0], 2, accuracy: 1e-12, "held at first value below range")
        XCTAssertEqual(out[1], 2, accuracy: 1e-12)
        XCTAssertEqual(out[2], 2, accuracy: 1e-12)
        XCTAssertEqual(out[3], -1, accuracy: 1e-12, "log-f midpoint of -2..4 is 1, subtracted")
        XCTAssertEqual(out[4], -4, accuracy: 1e-12)
        XCTAssertEqual(out[5], -4, accuracy: 1e-12, "held at last value above range")
        XCTAssertEqual(out[6], -4, accuracy: 1e-12)
        XCTAssertEqual(cal.deviation(at: 200), 1, accuracy: 1e-12)
    }

    func testApplyPhase() {
        let withPhase = MicCalibration(response: FrequencyResponse(
            frequencies: [100, 1000], magnitudeDB: [0, 0], phaseDeg: [10, 20]))
        let m = FrequencyResponse(frequencies: [100, 1000], magnitudeDB: [0, 0], phaseDeg: [50, 50])
        XCTAssertEqual(withPhase.apply(to: m).phaseDeg ?? [], [40, 30])
        let noPhaseCal = MicCalibration(response: FrequencyResponse(frequencies: [100, 1000], magnitudeDB: [1, 1]))
        XCTAssertEqual(noPhaseCal.apply(to: m).phaseDeg ?? [], [50, 50], "phase passed through")
        let noPhaseMeas = FrequencyResponse(frequencies: [100, 1000], magnitudeDB: [0, 0])
        XCTAssertNil(withPhase.apply(to: noPhaseMeas).phaseDeg)
    }

    func testLoadFromFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mpcurves-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("700-1234_90deg.txt")
        try "\"Sens Factor =0.5dB\"\n20\t1\n20000\t-1\n".write(to: url, atomically: true, encoding: .utf8)
        let cal = try MicCalibration.load(contentsOf: url)
        XCTAssertEqual(cal.serialNumber, "700-1234")
        XCTAssertEqual(cal.orientation, .ninetyDegrees)
        XCTAssertEqual(cal.sourceName, "700-1234_90deg.txt")
    }
}
