import Foundation
import MPAppKit
import MPEngine
import XCTest

/// `--live-selftest` argument handling and output (T24). Never runs the live measurement.
final class LiveSelfTestCommandTests: XCTestCase {
    func testNotRequested() {
        XCTAssertNil(LiveSelfTestCommand.request(arguments: ["app"], environment: [:]))
        XCTAssertNil(LiveSelfTestCommand.request(arguments: ["app", "--list-targets"], environment: ["MP_LIVE_SELFTEST_OUT": ""]))
    }

    func testArgumentForms() throws {
        let a = try LiveSelfTestCommand.request(arguments: ["app", "--live-selftest", "/tmp/x.json"], environment: [:])!.get()
        XCTAssertEqual(a, .init(outputPath: "/tmp/x.json", permissionWaitSeconds: 60))
        let b = try LiveSelfTestCommand.request(arguments: ["app", "--live-selftest=/tmp/y.json"], environment: [:])!.get()
        XCTAssertEqual(b.outputPath, "/tmp/y.json")
        // Argument wins over the environment; wait override.
        let c = try LiveSelfTestCommand.request(arguments: ["app", "--live-selftest", "/a.json"],
                                                environment: ["MP_LIVE_SELFTEST_OUT": "/b.json", "MP_LIVE_SELFTEST_WAIT": "5"])!.get()
        XCTAssertEqual(c, .init(outputPath: "/a.json", permissionWaitSeconds: 5))
        let d = try LiveSelfTestCommand.request(arguments: ["app"], environment: ["MP_LIVE_SELFTEST_OUT": "/b.json"])!.get()
        XCTAssertEqual(d.outputPath, "/b.json")
        let e = try LiveSelfTestCommand.request(arguments: ["app", "--live-selftest", "rel/out.json"], environment: [:])!.get()
        XCTAssertTrue(e.outputPath.hasPrefix("/") && e.outputPath.hasSuffix("/rel/out.json"))
    }

    func testMissingPathIsUsageError() {
        XCTAssertEqual(LiveSelfTestCommand.request(arguments: ["app", "--live-selftest"], environment: [:]), .failure(.missingPath))
        XCTAssertEqual(LiveSelfTestCommand.request(arguments: ["app", "--live-selftest", "--x"], environment: [:]), .failure(.missingPath))
    }

    func testWriteProducesPrettyJSONAndExitCodes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-selftest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let perm = LiveSelfTest.PermissionSnapshot(systemAudioCapture: "notDetermined", microphone: "notDetermined")
        var r = LiveSelfTest.Result(outcome: .permissionMissing, message: "m", timestamp: Date(), permissionsBefore: perm,
                                    permissionsAfter: perm, sourceDeviceUID: "x", outputDeviceUID: "w", sampleRate: nil,
                                    thresholdDB: 0.5, channels: [], engine: nil, startAttempts: 1, permissionWaitedSeconds: 0)
        let path = dir.appendingPathComponent("sub/out.json").path
        XCTAssertEqual(LiveSelfTestCommand.write(r, to: path), 1)
        let text = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(text.contains("\n  \"outcome\" : \"permissionMissing\""))
        r.outcome = .pass
        XCTAssertEqual(LiveSelfTestCommand.exitCode(for: r), 0)
        for o in [LiveSelfTest.Outcome.fail, .error, .skippedNoSimulators] { r.outcome = o; XCTAssertEqual(LiveSelfTestCommand.exitCode(for: r), 1) }
    }
}
