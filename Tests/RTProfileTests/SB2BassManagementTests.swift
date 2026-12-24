import Foundation
import RTCore
import XCTest
@testable import RTProfile

/// SB2: subwoofer / bass-management model and its place in the profile JSON.
final class SB2BassManagementTests: XCTestCase {
    private func profile(_ bm: BassManagement? = nil) -> Profile {
        var p = Profile(name: "Desk", kind: .speakers,
                        filters: [PEQFilter(kind: .peaking, frequency: 60, gainDB: -6, q: 3)], preampDB: -4,
                        createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        p.bassManagement = bm
        return p
    }

    private let sample = BassManagement(
        crossover: Crossover(frequency: 90, slope: .lr4), highPassMains: true,
        subwoofers: [Subwoofer(name: "Sub", outputChannel: 2,
                               eq: EQSettings(preampDB: -3, filters: [PEQFilter(kind: .peaking, frequency: 42, gainDB: -8, q: 4)]),
                               levelDB: -2.5, delayMS: 1.2, inverted: true)])

    func testOldJSONDecodesWithoutBassManagementAndNilIsNotWritten() throws {
        let old = """
        {"schemaVersion":1,"id":"\(UUID().uuidString)","name":"Old","kind":"speakers","filters":[],"preampDB":-3,
         "measurements":[],"notes":"","createdAt":"2026-01-01T00:00:00Z","modifiedAt":"2026-01-01T00:00:00Z",
         "source":"manual","pluginChain":[]}
        """
        let p = try ProfileJSON.decoder().decode(Profile.self, from: Data(old.utf8))
        XCTAssertNil(p.bassManagement)
        XCTAssertTrue(p.unknownFields.isEmpty)
        let text = String(data: try ProfileJSON.encoder().encode(profile()), encoding: .utf8)!
        XCTAssertFalse(text.contains("bassManagement"))
    }

    func testRoundTripAndLenientDecoding() throws {
        let back = try ProfileJSON.decoder().decode(Profile.self, from: ProfileJSON.encoder().encode(profile(sample)))
        XCTAssertEqual(back.bassManagement, sample)
        XCTAssertTrue(back.unknownFields.isEmpty, "bassManagement is a known key")

        let lenient = #"{"subwoofers":[{"outputChannel":3,"levelDB":40,"delayMS":-2}]}"#
        let bm = try JSONDecoder().decode(BassManagement.self, from: Data(lenient.utf8))
        XCTAssertEqual(bm.crossover, Crossover())
        XCTAssertTrue(bm.highPassMains)
        XCTAssertEqual(bm.subwoofers.count, 1)
        XCTAssertEqual(bm.subwoofers[0].outputChannel, 3)
        XCTAssertEqual(bm.subwoofers[0].levelDB, Subwoofer.levelRange.upperBound)
        XCTAssertEqual(bm.subwoofers[0].delayMS, 0)
        XCTAssertEqual(bm.subwoofers[0].eq, EQSettings())
        XCTAssertThrowsError(try JSONDecoder().decode(Subwoofer.self, from: Data("{}".utf8)), "the output channel is required")
    }

    func testFiltersFollowTheCrossoverAndTheMainsSwitch() {
        var bm = sample
        XCTAssertEqual(bm.mainFilters, bm.crossover.highPassFilters)
        XCTAssertEqual(bm.subFilters, bm.crossover.lowPassFilters)
        bm.highPassMains = false
        XCTAssertTrue(bm.mainFilters.isEmpty, "full-range mains")
        bm.highPassMains = true
        bm.subwoofers = []
        XCTAssertFalse(bm.isActive)
        XCTAssertTrue(bm.mainFilters.isEmpty, "no sub, no high-pass")
    }

    func testAtMostFourSubwoofersAndClampedTrims() {
        var bm = BassManagement(subwoofers: (0..<6).map { Subwoofer(outputChannel: $0 + 2) })
        XCTAssertEqual(bm.subwoofers.count, BassManagement.maxSubwoofers)
        bm.subwoofers.append(Subwoofer(outputChannel: 9))
        XCTAssertEqual(bm.subwoofers.count, BassManagement.maxSubwoofers)
        var s = Subwoofer(outputChannel: -3, levelDB: -99, delayMS: 99)
        XCTAssertEqual(s.outputChannel, 0)
        XCTAssertEqual(s.levelDB, Subwoofer.levelRange.lowerBound)
        XCTAssertEqual(s.delayMS, ChannelTrim.delayRange.upperBound)
        s.levelDB = .infinity
        XCTAssertEqual(s.levelDB, 0)
    }

    func testUsableSubwoofersOnADevice() {
        let bm = BassManagement(subwoofers: [Subwoofer(name: "A", outputChannel: 2), Subwoofer(name: "B", outputChannel: 1),
                                             Subwoofer(name: "C", outputChannel: 2), Subwoofer(name: "D", outputChannel: 7)])
        let r = bm.usableSubwoofers(deviceOutputChannels: 4, reserved: [0, 1])
        XCTAssertEqual(r.usable.map(\.name), ["A"])
        XCTAssertEqual(r.problems.count, 3)
        XCTAssertTrue(r.problems[0].contains("overlaps"), r.problems[0])
        XCTAssertTrue(r.problems[1].contains("shares"), r.problems[1])
        XCTAssertTrue(r.problems[2].contains("not on this device"), r.problems[2])
    }

    func testMainsDelayForALateSubKeepsTheLeftRightOffset() {
        var p = Profile(name: "Desk")
        p.alignment.right.delayMS = 0.4
        XCTAssertTrue(p.setMainsDelay(forSubwoofer: 1.5))
        XCTAssertEqual(p.alignment.left.delayMS, 1.5, accuracy: 1e-9)
        XCTAssertEqual(p.alignment.right.delayMS, 1.9, accuracy: 1e-9)
        XCTAssertTrue(p.setMainsDelay(forSubwoofer: 1.5), "applying it twice changes nothing")
        XCTAssertEqual(p.alignment.right.delayMS, 1.9, accuracy: 1e-9)
        XCTAssertTrue(p.setMainsDelay(forSubwoofer: 0))
        XCTAssertEqual(p.alignment.left.delayMS, 0, accuracy: 1e-9)
        XCTAssertEqual(p.alignment.right.delayMS, 0.4, accuracy: 1e-9)
        XCTAssertFalse(p.setMainsDelay(forSubwoofer: 9.9), "the later channel hits the 10 ms limit")
    }

    func testSummaryAndExportWarning() {
        XCTAssertEqual(sample.summary, "Sub on output 3 · 90 Hz LR4, mains high-passed")
        XCTAssertEqual(BassManagement().summary, "None")
        XCTAssertNil(profile().bassManagementExportWarning(formatName: "X"))
        XCTAssertNil(profile(BassManagement()).bassManagementExportWarning(formatName: "X"))
        let w = profile(sample).bassManagementExportWarning(formatName: "EqualizerAPO")
        XCTAssertNotNil(w)
        XCTAssertTrue(w!.contains("EqualizerAPO"))
    }

    func testRetargetAndTrimsKeepBassManagement() {
        var p = profile(sample)
        p.trims = ToneTrims(bassDB: 2, trebleDB: 0)
        XCTAssertEqual(p.applyingTrims(headroom: { _ in 0 }).bassManagement, sample)
    }
}
