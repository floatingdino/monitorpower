import Foundation
import MPCore
import MPEngine
import MPProfile
import XCTest

/// Hardware-free checks of ``LiveSelfTest``'s pure parts (T24): the analysis on synthetic stereo recordings,
/// failure detection, and the JSON shape the app's `--live-selftest` writes.
final class LiveSelfTestTests: XCTestCase {

    /// Renders `source` through `eq` (per channel) and prepends `delay` zeros, like a Wing loopback recording.
    private func syntheticRecording(_ source: [Float], eq: StereoEQ, delay: Int) throws -> [[Float]] {
        let r = EQRenderer()
        try r.setEQ(eq, immediate: true)
        var bufs = [source, source]
        r.process(&bufs)
        return bufs.map { [Float](repeating: 0, count: delay) + $0 + [Float](repeating: 0, count: 2_000) }
    }

    func testReferenceEQMatchesTestProfiles() {
        XCTAssertEqual(LiveSelfTest.referenceEQ, StereoEQ(left: TestProfiles.speakers, right: TestProfiles.headphonesRight))
        XCTAssertFalse(LiveSelfTest.referenceEQ.isLinked)
    }

    func testNoiseMatchesTestNoise() {
        var a = LiveSelfTest.Noise(seed: 1234), b = Noise(seed: 1234)
        XCTAssertEqual(a.block(1_000, amplitude: 0.1), b.block(1_000, amplitude: 0.1))
    }

    func testAnalysisFrequenciesAreThirdOctave100To16k() {
        let f = LiveSelfTest.analysisFrequencies
        XCTAssertEqual(f.first!, 100, accuracy: 1e-9)
        // Same grid the original live test used: 100 Hz · 2^(n/3) up to 16 kHz (last point 12.8 kHz; 16.13 kHz is
        // just above the limit).
        XCTAssertEqual(f.last!, 12_800, accuracy: 1e-6)
        XCTAssertEqual(f.count, 22)
        XCTAssertEqual(f, DSPCheck.logFrequencies(from: 100, to: 16_000, perOctave: 3))
    }

    func testAnalyzeStereoSyntheticRecordingPasses() throws {
        let rate = 48_000.0
        var rng = LiveSelfTest.Noise(seed: 1234)
        let noise = rng.block(Int(3 * rate), amplitude: 0.1)
        let rec = try syntheticRecording(noise, eq: LiveSelfTest.referenceEQ, delay: 1_234)
        let res = LiveSelfTest.analyze(source: noise, recording: rec, eq: LiveSelfTest.referenceEQ, sampleRate: rate)
        XCTAssertEqual(res.count, 2)
        for c in res {
            XCTAssertEqual(c.lagFrames, 1_234)
            XCTAssertTrue(c.passed, "ch\(c.channel): \(String(describing: c.maxErrorDB))")
            XCTAssertLessThan(try XCTUnwrap(c.maxErrorDB), 0.05)
        }
    }

    /// Swapped channels (left EQ on the right and vice versa) must fail: the two EQs differ by several dB.
    func testAnalyzeDetectsWrongEQ() throws {
        let rate = 48_000.0
        var rng = LiveSelfTest.Noise(seed: 7)
        let noise = rng.block(Int(3 * rate), amplitude: 0.1)
        let eq = LiveSelfTest.referenceEQ
        let rec = try syntheticRecording(noise, eq: StereoEQ(left: eq.right, right: eq.left), delay: 500)
        let res = LiveSelfTest.analyze(source: noise, recording: rec, eq: eq, sampleRate: rate)
        XCTAssertEqual(res.count, 2)
        for c in res {
            XCTAssertFalse(c.passed)
            XCTAssertGreaterThan(try XCTUnwrap(c.maxErrorDB), 1)
            XCTAssertNotNil(c.worstFrequencyHz)
        }
    }

    func testAnalyzeSilentRecordingReportsNoCorrelation() {
        let rate = 48_000.0
        var rng = LiveSelfTest.Noise(seed: 1)
        let noise = rng.block(Int(3 * rate), amplitude: 0.1)
        let silent = [[Float]](repeating: [Float](repeating: 0, count: noise.count + 10_000), count: 2)
        let res = LiveSelfTest.analyze(source: noise, recording: silent, eq: LiveSelfTest.referenceEQ, sampleRate: rate)
        XCTAssertEqual(res.map(\.passed), [false, false])
        XCTAssertEqual(res.map(\.lagFrames), [nil, nil])
        XCTAssertNotNil(res[0].note)
    }

    func testResultJSONRoundTripAndKeys() throws {
        let perm = LiveSelfTest.PermissionSnapshot(systemAudioCapture: "notDetermined", microphone: "authorized")
        let r = LiveSelfTest.Result(
            outcome: .pass, message: "ok", timestamp: Date(timeIntervalSince1970: 1_800_000_000),
            permissionsBefore: perm, permissionsAfter: perm, sourceDeviceUID: LiveSelfTest.x32UID,
            outputDeviceUID: LiveSelfTest.wingUID, sampleRate: 48_000, thresholdDB: 0.5,
            channels: [.init(channel: 0, lagFrames: 10, maxErrorDB: 0.1, worstFrequencyHz: 1_000, passed: true)],
            engine: LiveSelfTest.EngineNumbers(CorrectionEngine.Status(sampleRate: 48_000)),
            startAttempts: 1, permissionWaitedSeconds: 0.5)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let data = try enc.encode(r)
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try dec.decode(LiveSelfTest.Result.self, from: data), r)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["outcome"] as? String, "pass")
        for k in ["message", "timestamp", "permissionsBefore", "permissionsAfter", "channels", "engine", "thresholdDB"] {
            XCTAssertNotNil(obj[k], k)
        }
        XCTAssertTrue(r.summary.hasPrefix("live self-test: pass"))
    }
}
