import Foundation
import MPAudio
import MPProfile
import XCTest
@testable import mpcal

/// Result of one CLI invocation through `MPCalRunner` with a capturing console.
struct CLIRun {
    var code: Int32
    var out: String
    var err: String

    /// stdout parsed as a JSON object (fails the test if it is not one).
    func json(file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let obj = try JSONSerialization.jsonObject(with: Data(out.utf8))
        return try XCTUnwrap(obj as? [String: Any], "stdout is not a JSON object: \(out)", file: file, line: line)
    }
}

/// Fake device list (no Core Audio).
struct FakeDevices: DeviceProvider {
    var list: [DeviceInfo]
    func devices() throws -> [DeviceInfo] { list }

    static let standard = FakeDevices(list: [
        DeviceInfo(name: "Fake Speakers USB", uid: "fake-usb-uid", transport: "usb", inputChannels: 2, outputChannels: 4,
                   sampleRate: 48_000, isDefaultInput: true, isDefaultOutput: true, isDefaultSystemOutput: true),
        DeviceInfo(name: "Fake Loop", uid: "fake-loop-uid", transport: "virtual", inputChannels: 8, outputChannels: 8,
                   sampleRate: 48_000),
        DeviceInfo(name: "Fake Aggregate", uid: "fake-agg-uid", transport: "aggregate", inputChannels: 2, outputChannels: 2,
                   sampleRate: 48_000),
        DeviceInfo(name: "Built-in Output", uid: "fake-builtin", transport: "builtIn", inputChannels: 0, outputChannels: 2,
                   sampleRate: 48_000, outputDataSource: "Headphones"),
        DeviceInfo(name: "Slow Loop", uid: "fake-slow-uid", transport: "virtual", inputChannels: 2, outputChannels: 2,
                   sampleRate: 44_100),
    ])
}

/// Fake play+record: never touches audio. Records each call (and what had been printed by then)
/// and returns the played signal delayed by `delay` frames on every requested input channel,
/// optionally passed through `process`.
final class FakeAudioRunner: AudioRunner {
    struct Call {
        var configuration: PlayRecordSession.Configuration
        var stdoutAtCall: String
        var stderrAtCall: String
    }
    var calls: [Call] = []
    var delay = 128
    var process: (([Float]) -> [Float])?
    weak var console: Console?

    func playRecord(_ c: PlayRecordSession.Configuration, signal: [Float]) throws -> CapturedAudio {
        calls.append(Call(configuration: c, stdoutAtCall: console?.capturedOut ?? "", stderrAtCall: console?.capturedErr ?? ""))
        let peak = signal.map(abs).max() ?? 0
        let ceiling = Float(pow(10, c.maxOutputGainDB / 20))
        let scale: Float = peak > ceiling ? ceiling / peak : 1
        var played = signal.map { $0 * scale }
        if let process { played = process(played) }
        let length = signal.count + Int(c.tailSeconds * c.sampleRate)
        var rec = [Float](repeating: 0, count: length)
        for i in 0..<played.count where i + delay < length { rec[i + delay] = played[i] }
        // A real `PlayRecordResult` through its public initialiser (T20).
        return CapturedAudio(PlayRecordResult(
            recording: c.inputChannels.map { _ in rec }, sampleRate: c.sampleRate, signalFrames: signal.count,
            appliedGainDB: Double(20 * log10(scale)),
            outputLatency: .init(device: delay, safetyOffset: 0, stream: 0, bufferFrames: 0),
            usedPrivateAggregate: c.outputDeviceUID != c.inputDeviceUID))
    }
}

/// Base class: fresh temp store per test, fake devices and fake audio by default.
class MPCalTestCase: XCTestCase {
    var store: URL!
    var console: Console!
    var audio: FakeAudioRunner!

    override func setUpWithError() throws {
        store = FileManager.default.temporaryDirectory.appendingPathComponent("mpcal-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        audio = FakeAudioRunner()
        MPCalEnvironment.deviceProvider = FakeDevices.standard
        MPCalEnvironment.audioRunner = audio
        // No test may reach the network: AutoEq requests fail unless a test installs its own fake.
        MPCalEnvironment.autoEqTransportFactory = { FakeAutoEqTransport.offline() }
        // Never the user's Trash: "trashed" profiles go to <temp store>/TestTrash.
        let trashDir = store.appendingPathComponent("TestTrash", isDirectory: true)
        MPCalEnvironment.trash = { url in
            try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: trashDir.appendingPathComponent(url.lastPathComponent))
        }
    }

    override func tearDownWithError() throws {
        MPCalEnvironment.deviceProvider = SystemDeviceProvider()
        MPCalEnvironment.audioRunner = SystemAudioRunner()
        MPCalEnvironment.trash = { _ in throw CocoaError(.fileWriteNoPermission) } // tests outside MPCalTestCase may not trash
        try? FileManager.default.removeItem(at: store)
    }

    /// Path inside the temp store directory.
    func path(_ name: String) -> String { store.appendingPathComponent(name).path }

    /// Runs `mpcal <args> --store <temp>` (the store option is always added so tests never touch
    /// the real Application Support directory).
    @discardableResult
    func mpcal(_ args: [String], addStore: Bool = true) -> CLIRun {
        let c = Console.capturing()
        console = c
        audio.console = c
        var a = args
        if addStore, !a.contains("--store"), !args.contains("--help") { a += ["--store", store.path] }
        let code = MPCalRunner.run(a, console: c)
        return CLIRun(code: code, out: c.capturedOut, err: c.capturedErr)
    }
}

final class MPCalSmokeTests: MPCalTestCase {
    func testRootHelpGoesToStdout() {
        let r = mpcal(["--help"])
        XCTAssertEqual(r.code, 0)
        XCTAssertTrue(r.out.contains("measure"), r.out)
        XCTAssertTrue(r.out.contains("Audio safety"))
        XCTAssertEqual(r.err, "")
    }

    func testSubcommandHelp() {
        for cmd in [["measure"], ["fit"], ["profile", "assign"], ["verify"], ["targets", "import"], ["analyze"], ["average"]] {
            let r = mpcal(cmd + ["--help"])
            XCTAssertEqual(r.code, 0, "\(cmd)")
            XCTAssertTrue(r.out.contains("USAGE: mpcal \(cmd.joined(separator: " "))"), r.out)
        }
        XCTAssertTrue(mpcal(["measure", "--help"]).out.contains("--allow-physical-output"))
    }

    func testUnknownCommandIsUsageError() {
        let r = mpcal(["frobnicate"])
        XCTAssertEqual(r.code, 64)
        XCTAssertFalse(r.err.isEmpty)
        XCTAssertEqual(r.out, "")
    }

    func testErrorsAsJSONOnStderrInJSONMode() throws {
        let r = mpcal(["profile", "show", "nope", "--json"])
        XCTAssertEqual(r.code, 1)
        XCTAssertEqual(r.out, "")
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(r.err.utf8)) as? [String: Any])
        let e = try XCTUnwrap(obj["error"] as? [String: Any])
        XCTAssertEqual(e["code"] as? String, "not-found")
        XCTAssertEqual(e["exitCode"] as? Int, 1)
    }
}
