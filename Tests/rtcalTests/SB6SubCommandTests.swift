import Foundation
import RTCore
import RTProfile
import XCTest
@testable import rtcal

/// SB6: `rtcal sub show/set/remove/align` edit a stored profile's bass management.
final class SB6SubCommandTests: RTCalTestCase {
    private var profileStore: ProfileStore { ProfileStore(directory: store, trash: RTCalEnvironment.trash) }

    private func stored(_ name: String = "Desk") throws -> Profile {
        try XCTUnwrap(profileStore.loadAll().profiles.first { $0.name == name })
    }

    private func makeProfile(leftDelay: Double = 0, rightDelay: Double = 0) throws {
        var p = Profile(name: "Desk")
        p.alignment.left.delayMS = leftDelay
        p.alignment.right.delayMS = rightDelay
        _ = try profileStore.save(p)
    }

    /// A measurement file as `measure` writes it with a loopback: phase relative to the impulse peak (here a pure
    /// delay, so ~0) and the arrival time in `acousticDelaySeconds`.
    private func writeMeasurement(_ name: String, delayMS: Double?, inverted: Bool = false, gainDB: Double = 0,
                                  phase: Bool = true) throws -> String {
        let grid = FrequencyGrid.logSpaced(fmin: 10, fmax: 2_000, pointsPerOctave: 48)
        var doc = MeasurementDocument(source: "synthetic", label: name, response: FrequencyResponse(
            frequencies: grid, magnitudeDB: grid.map { _ in gainDB - 20 },
            phaseDeg: phase ? grid.map { _ in inverted ? 180 : 0 } : nil))
        doc.acousticDelaySeconds = delayMS.map { $0 / 1000 }
        let p = path(name + ".json")
        try doc.write(to: URL(fileURLWithPath: p))
        return p
    }

    func testSetAddsAndEditsASubAndShowReportsIt() throws {
        try makeProfile()
        XCTAssertEqual(rtcal(["sub", "set", "Desk", "--level", "2"]).code, 64, "adding needs --channel")
        let r = rtcal(["sub", "set", "Desk", "--channel", "2", "--crossover", "90", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        var bm = try XCTUnwrap(try stored().bassManagement)
        XCTAssertEqual(bm.subwoofers.map(\.outputChannel), [2])
        XCTAssertEqual(bm.crossover.frequency, 90)
        XCTAssertEqual(bm.crossover.slope, .lr4)
        XCTAssertTrue(bm.highPassMains)

        XCTAssertEqual(rtcal(["sub", "set", "Desk", "--level=-4.5", "--delay", "1.2", "--invert",
                              "--slope", "lr2", "--no-high-pass-mains", "--name", "Left sub"]).code, 0)
        bm = try XCTUnwrap(try stored().bassManagement)
        XCTAssertEqual(bm.subwoofers[0].levelDB, -4.5)
        XCTAssertEqual(bm.subwoofers[0].delayMS, 1.2)
        XCTAssertTrue(bm.subwoofers[0].inverted)
        XCTAssertEqual(bm.subwoofers[0].outputChannel, 2, "unchanged options keep their value")
        XCTAssertEqual(bm.crossover.slope, .lr2)
        XCTAssertFalse(bm.highPassMains)

        XCTAssertEqual(rtcal(["sub", "set", "Desk", "--index", "1", "--channel", "2"]).code, 64, "same output twice")
        XCTAssertEqual(rtcal(["sub", "set", "Desk", "--index", "5", "--channel", "4"]).code, 64)
        XCTAssertEqual(rtcal(["sub", "set", "Desk", "--index", "1", "--channel", "3"]).code, 0)
        XCTAssertEqual(try stored().bassManagement?.subwoofers.count, 2)

        let show = rtcal(["sub", "show", "Desk"])
        XCTAssertEqual(show.code, 0, show.err)
        XCTAssertTrue(show.out.contains("Left sub on output 3"), show.out)
        XCTAssertTrue(show.out.contains("inverted"), show.out)
        let j = try rtcal(["sub", "Desk", "--json"]).json()
        XCTAssertEqual(j["active"] as? Bool, true)
        XCTAssertEqual((j["subwoofers"] as? [Any])?.count, 2)
    }

    func testRemoveOneThenAll() throws {
        try makeProfile()
        XCTAssertEqual(rtcal(["sub", "set", "Desk", "--channel", "2"]).code, 0)
        XCTAssertEqual(rtcal(["sub", "set", "Desk", "--index", "1", "--channel", "3"]).code, 0)
        XCTAssertEqual(rtcal(["sub", "remove", "Desk"]).code, 64, "needs --index or --all")
        XCTAssertEqual(rtcal(["sub", "remove", "Desk", "--index", "0"]).code, 0)
        XCTAssertEqual(try stored().bassManagement?.subwoofers.map(\.outputChannel), [3])
        XCTAssertEqual(rtcal(["sub", "remove", "Desk", "--index", "0"]).code, 0)
        XCTAssertNil(try stored().bassManagement, "no subs left → no bass management")
        XCTAssertEqual(rtcal(["sub", "set", "Desk", "--channel", "2"]).code, 0)
        XCTAssertEqual(rtcal(["sub", "remove", "Desk", "--all"]).code, 0)
        XCTAssertNil(try stored().bassManagement)
        XCTAssertTrue(rtcal(["sub", "show", "Desk"]).out.contains("no subwoofers"))
    }

    func testAlignAFarSubDelaysTheMainsKeepingTheirOffset() throws {
        try makeProfile(leftDelay: 0.3, rightDelay: 0)
        XCTAssertEqual(rtcal(["sub", "set", "Desk", "--channel", "2"]).code, 0)
        let mains = try writeMeasurement("mains", delayMS: 3.0)
        let sub = try writeMeasurement("sub", delayMS: 4.5, inverted: true, gainDB: 3)

        let dry = rtcal(["sub", "align", "Desk", "--mains", mains, "--sub", sub, "--json"])
        XCTAssertEqual(dry.code, 0, dry.err)
        let j = try dry.json()
        XCTAssertEqual(try XCTUnwrap(j["relativeDelayMS"] as? Double), -1.5, accuracy: 0.021)
        XCTAssertEqual(try XCTUnwrap(j["levelDB"] as? Double), -3, accuracy: 0.01)
        XCTAssertEqual(j["inverted"] as? Bool, true)
        XCTAssertEqual(j["applied"] as? Bool, false)
        XCTAssertEqual(try stored().bassManagement?.subwoofers[0].levelDB, 0, "nothing saved without --apply")

        for _ in 0..<2 {  // applying twice changes nothing more
            let r = rtcal(["sub", "align", "Desk", "--mains", mains, "--sub", sub, "--apply"])
            XCTAssertEqual(r.code, 0, r.err)
            XCTAssertTrue(r.out.contains("Saved"), r.out)
            let p = try stored()
            let s = try XCTUnwrap(p.bassManagement?.subwoofers.first)
            XCTAssertEqual(s.levelDB, -3, accuracy: 0.01)
            XCTAssertEqual(s.delayMS, 0)
            XCTAssertTrue(s.inverted)
            XCTAssertEqual(p.alignment.right.delayMS, 1.5, accuracy: 0.021)
            XCTAssertEqual(p.alignment.left.delayMS - p.alignment.right.delayMS, 0.3, accuracy: 1e-9)
        }
    }

    func testAlignANearSubDelaysTheSub() throws {
        try makeProfile()
        XCTAssertEqual(rtcal(["sub", "set", "Desk", "--channel", "2"]).code, 0)
        let mains = try writeMeasurement("mains", delayMS: 4.0)
        let sub = try writeMeasurement("sub", delayMS: 1.8)
        XCTAssertEqual(rtcal(["sub", "align", "Desk", "--mains", mains, "--sub", sub, "--apply"]).code, 0)
        let p = try stored()
        XCTAssertEqual(try XCTUnwrap(p.bassManagement?.subwoofers.first).delayMS, 2.2, accuracy: 0.021)
        XCTAssertEqual(p.alignment.left.delayMS, 0)
        XCTAssertEqual(p.alignment.right.delayMS, 0)
    }

    func testAlignRefusesWithoutTimingOrPhaseOrASub() throws {
        try makeProfile()
        let mains = try writeMeasurement("mains", delayMS: 3)
        let sub = try writeMeasurement("sub", delayMS: 4)
        let noSub = rtcal(["sub", "align", "Desk", "--mains", mains, "--sub", sub])
        XCTAssertEqual(noSub.code, 64)
        XCTAssertTrue(noSub.err.contains("no subwoofer"), noSub.err)

        XCTAssertEqual(rtcal(["sub", "set", "Desk", "--channel", "2"]).code, 0)
        let untimed = try writeMeasurement("untimed", delayMS: nil)
        let r1 = rtcal(["sub", "align", "Desk", "--mains", mains, "--sub", untimed])
        XCTAssertEqual(r1.code, 1)
        XCTAssertTrue(r1.err.contains("loopback"), r1.err)
        let magOnly = try writeMeasurement("mag", delayMS: 3, phase: false)
        let r2 = rtcal(["sub", "align", "Desk", "--mains", magOnly, "--sub", sub])
        XCTAssertEqual(r2.code, 1)
        XCTAssertTrue(r2.err.contains("no phase"), r2.err)
    }
}
