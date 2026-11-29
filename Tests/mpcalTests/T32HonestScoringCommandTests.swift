import Foundation
import MPCore
import MPFit
import MPProfile
import XCTest
@testable import mpcal

/// T32: `fit` and `verify` report the regions left alone, the correctable-band error and a plain summary.
final class T32HonestScoringCommandTests: MPCalTestCase {
    /// Measured from 20 Hz: roll-off below ~45 Hz, a 70 Hz mode, a narrow null at 160 Hz.
    func writeExample(_ name: String = "ex.json") throws -> String {
        let g = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        let shape = [PEQFilter(kind: .highPass, frequency: 45, gainDB: 0, q: 0.707),
                     PEQFilter(kind: .peaking, frequency: 70, gainDB: 6, q: 5),
                     PEQFilter(kind: .peaking, frequency: 160, gainDB: -18, q: 10)]
        let c = FilterCascade.response(filters: shape, frequencies: g, sampleRate: 48_000)
        let doc = MeasurementDocument(source: "synthetic", response: FrequencyResponse(frequencies: g, magnitudeDB: c.magnitudeDB.map { $0 + 80 }))
        let p = path(name)
        try doc.write(to: URL(fileURLWithPath: p))
        return p
    }

    func testFitJSONHasRegionsCorrectableErrorAndSummary() throws {
        let m = try writeExample()
        let r = mpcal(["fit", "--measurement", m, "--target", "flat", "--preset", "room", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let obj = try r.json()
        // Existing fields stay.
        for k in ["filters", "preampDB", "before", "after", "warnings", "bandMin", "bandMax"] { XCTAssertNotNil(obj[k], k) }
        let regions = try XCTUnwrap(obj["regions"] as? [[String: Any]])
        let reasons = regions.compactMap { $0["reason"] as? String }
        XCTAssertTrue(reasons.contains("rolloff-low"), "\(reasons)")
        XCTAssertTrue(reasons.contains("null"), "\(reasons)")
        XCTAssertTrue(regions.allSatisfy { ($0["explanation"] as? String)?.isEmpty == false && $0["lowHz"] is Double && $0["highHz"] is Double })
        let after = try XCTUnwrap(obj["after"] as? [String: Any])
        let corrAfter = try XCTUnwrap(obj["correctableAfter"] as? [String: Any])
        XCTAssertNotNil(obj["correctableBefore"] as? [String: Any])
        XCTAssertLessThan(try XCTUnwrap(corrAfter["rmsDB"] as? Double), try XCTUnwrap(after["rmsDB"] as? Double))
        let summary = try XCTUnwrap(obj["summary"] as? [String: Any])
        let text = try XCTUnwrap(summary["text"] as? String)
        XCTAssertTrue(text.contains("left alone (room null"), text)
        XCTAssertNotNil(summary["items"] as? [[String: Any]])
    }

    func testFitTextStatesThemPlainly() throws {
        let m = try writeExample()
        let r = mpcal(["fit", "--measurement", m, "--target", "flat", "--preset", "room"])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(r.out.contains("Error in the correctable band: RMS"), r.out)
        XCTAssertTrue(r.out.contains("Error vs target: RMS"), "the full-band line stays")
        XCTAssertTrue(r.out.contains("Left alone by design:"), r.out)
        XCTAssertTrue(r.out.contains("[rolloff-low]"), r.out)
        XCTAssertTrue(r.out.contains("Summary: "), r.out)
    }

    func testStereoFitChannelsCarryTheFields() throws {
        let l = try writeExample("l.json"), rr = try writeExample("r.json")
        let r = mpcal(["fit", "--measurement-left", l, "--measurement-right", rr, "--target", "flat", "--preset", "room", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let obj = try r.json()
        XCTAssertFalse((obj["regions"] as? [Any] ?? []).isEmpty)
        let stereo = try XCTUnwrap(obj["stereo"] as? [String: Any])
        for ch in ["left", "right"] {
            let c = try XCTUnwrap(stereo[ch] as? [String: Any])
            XCTAssertFalse((c["regions"] as? [Any] ?? []).isEmpty, ch)
            XCTAssertNotNil(c["correctableAfter"], ch)
            XCTAssertNotNil(c["summary"], ch)
        }
    }

    func testVerifyFlipsToPassWithRegionsFromTheProfile() throws {
        let m = try writeExample()
        XCTAssertEqual(mpcal(["fit", "--measurement", m, "--target", "flat", "--preset", "room", "--save-profile", "--name", "Ex"]).code, 0)
        // Without regions the roll-off octaves fail.
        let plain = mpcal(["verify", "--measurement", m, "--target", "flat", "--profile", "Ex", "--regions", "none", "--json"])
        XCTAssertEqual(plain.code, MPCalExit.verificationFailed, plain.out)
        let p = try plain.json()
        XCTAssertEqual(p["pass"] as? Bool, false)
        XCTAssertEqual((p["regions"] as? [Any])?.count, 0)

        // Default (auto): the profile's own fit says what was left alone.
        let honest = mpcal(["verify", "--measurement", m, "--target", "flat", "--profile", "Ex", "--json"])
        XCTAssertEqual(honest.code, 0, honest.out + honest.err)
        let h = try honest.json()
        XCTAssertEqual(h["pass"] as? Bool, true)
        XCTAssertTrue((h["regionsSource"] as? String)?.contains("Ex") == true)
        let bands = try XCTUnwrap(h["bands"] as? [[String: Any]])
        let bottom = try XCTUnwrap(bands.first { abs(($0["centerFrequency"] as? Double ?? 0) - 15.625) < 0.01 })
        XCTAssertEqual(bottom["status"] as? String, "left-alone")
        XCTAssertEqual(bottom["leftAlone"] as? Bool, true)
        XCTAssertEqual(bottom["pass"] as? Bool, true)
        XCTAssertEqual(bottom["leftAloneReason"] as? String, "rolloff-low")
        XCTAssertNotNil(bottom["leftAloneExplanation"] as? String)
        XCTAssertFalse((h["leftAloneBands"] as? [Double] ?? []).isEmpty)
        let corr = try XCTUnwrap(h["correctable"] as? [String: Any])
        XCTAssertLessThan(try XCTUnwrap(corr["rmsDB"] as? Double), try XCTUnwrap(h["rmsDB"] as? Double))
        let summary = try XCTUnwrap(h["summary"] as? String)
        XCTAssertTrue(summary.hasPrefix("Pass: within ±3.0 dB of the target in every corrected octave; left alone by design: "), summary)
        // Old fields are still there.
        for k in ["rmsDB", "maxAbsDB", "maxAbsFrequency", "toleranceDB", "notAssessedBands"] { XCTAssertNotNil(h[k], k) }

        let text = mpcal(["verify", "--measurement", m, "--target", "flat", "--profile", "Ex"])
        XCTAssertEqual(text.code, 0)
        XCTAssertTrue(text.out.contains("left alone by design ("), text.out)
        XCTAssertTrue(text.out.contains("Correctable band: RMS"), text.out)
        XCTAssertTrue(text.out.contains("Summary: Pass"), text.out)
    }

    func testVerifyPresetDetectsRegionsOnTheMeasurementAndDefaultsToNone() throws {
        let m = try writeExample()
        // No profile: auto finds nothing, so behaviour is unchanged.
        let none = try mpcal(["verify", "--measurement", m, "--target", "flat", "--json"]).json()
        XCTAssertEqual((none["regions"] as? [Any])?.count, 0)
        XCTAssertNil(none["regionsSource"] as? String)
        let room = try mpcal(["verify", "--measurement", m, "--target", "flat", "--regions", "room", "--json"]).json()
        let reasons = (room["regions"] as? [[String: Any]] ?? []).compactMap { $0["reason"] as? String }
        XCTAssertTrue(reasons.contains("rolloff-low"), "\(reasons)")
        XCTAssertTrue((room["regionsSource"] as? String)?.contains("room preset") == true)
    }

    func testVerifySummaryIsPure() throws {
        let r = FitRegion(reason: .null, lowHz: 150, highHz: 170, frequencyHz: 160, depthDB: -15)
        var out = VerifyCommand.Output(pass: false, target: "flat", bandMin: 20, bandMax: 20_000, toleranceDB: 3, rmsToleranceDB: nil,
                                       targetOffsetDB: 0, rmsDB: 1, maxAbsDB: 4, maxAbsFrequency: 1000,
                                       bands: [.init(centerFrequency: 1000, rmsDB: 2, maxAbsDB: 4, meanDB: 0, pass: false, status: "fail"),
                                               .init(centerFrequency: 125, rmsDB: 0, maxAbsDB: 0, meanDB: 0, pass: true, status: "left-alone",
                                                     leftAlone: true, leftAloneReason: .null, leftAloneExplanation: r.explanation)],
                                       appliedProfile: nil, preampCompensation: nil, usableRangeClamp: nil)
        out.regions = [r]
        XCTAssertEqual(VerifyCommand.summary(out),
                       "Fail: 1 kHz deviates more than ±3.0 dB; left alone by design: dip at 160 Hz (room null — try moving the speaker).")
    }
}
