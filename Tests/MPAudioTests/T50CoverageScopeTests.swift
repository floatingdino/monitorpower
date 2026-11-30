import XCTest
@testable import MPAudio

/// T50: problems vs informational findings, and the product context's default scope (device-stream tap).
final class T50CoverageScopeTests: XCTestCase {
    let speakers = AudioCoverage.Device(uid: "spk", name: "Speakers")
    let hdmi = AudioCoverage.Device(uid: "hdmi", name: "Display", transport: .hdmi)

    func testProductContextDefaultsToCorrectedDeviceOnly() {
        XCTAssertEqual(AudioCoverage.Context.product(correctedDeviceUID: "spk").tapScope, .correctedDeviceOnly)
        XCTAssertEqual(AudioCoverage.Context().tapScope, .correctedDeviceOnly)
        XCTAssertEqual(AudioCoverage.Context.product(correctedDeviceUID: nil, tapScope: .allProcesses).tapScope, .allProcesses)
    }

    func testOtherDeviceIsUncorrectedButNotAProblem() {
        let s = AudioCoverage.Snapshot(processes: [.init(pid: 50, bundleID: "com.example.chat", outputDeviceUIDs: ["hdmi"])],
                                       devices: [speakers, hdmi], defaultOutputUID: "spk")
        let limited = AudioCoverage.classify(s, context: .init(correctedDeviceUID: "spk", tapScope: .correctedDeviceOnly, ignoredPIDs: [1]))
        XCTAssertEqual(limited.uncorrected.map(\.pid), [50])
        XCTAssertTrue(limited.problems.isEmpty)
        XCTAssertEqual(limited.informational.map(\.pid), [50])
        XCTAssertFalse(limited.allCorrected, "it really isn't corrected")
        XCTAssertTrue(limited.noProblems, "but that's intended")

        let global = AudioCoverage.classify(s, context: .init(correctedDeviceUID: "spk", tapScope: .allProcesses, ignoredPIDs: [1]))
        XCTAssertTrue(global.allCorrected)
        XCTAssertTrue(global.noProblems)
        XCTAssertEqual(global.informational.map(\.pid), [50])
    }

    func testProblemsSortBeforeInformational() {
        let r = AudioCoverage.classify(.init(processes: [
            .init(pid: 60, bundleID: "a", name: "Alpha", outputDeviceUIDs: ["hdmi"]),   // other device: informational
            .init(pid: 61, bundleID: "z", name: "Zed"),                                 // excluded: problem
        ], devices: [speakers, hdmi], defaultOutputUID: "spk"),
        context: .init(correctedDeviceUID: "spk", tapScope: .correctedDeviceOnly, excludedPIDs: [61], ignoredPIDs: [1]))
        XCTAssertEqual(r.findings.map(\.pid), [61, 60])
        XCTAssertEqual(r.findings.map(\.isProblem), [true, false])
        XCTAssertFalse(r.noProblems)
    }
}
