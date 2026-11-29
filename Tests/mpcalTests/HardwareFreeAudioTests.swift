import Foundation
import MPAudio
import MPCore
import XCTest
@testable import mpcal

/// `analyze` on the real probe recordings in `measurements/*.wav` (gitignored; skipped when absent).
/// Those were recorded with a 20 Hz–22 kHz, 3 s, −12 dBFS sweep; channel 0 = cable loopback,
/// channel 1 = EMM-6 mic (60 samples after the loopback).
final class AnalyzeRecordingTests: MPCalTestCase {
    private func recording() throws -> String {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("measurements")
        let wavs = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix("rec-") && $0.hasSuffix(".wav") }.sorted()
        guard let f = wavs.first else { throw XCTSkip("no measurements/rec-*.wav recordings present") }
        return dir.appendingPathComponent(f).path
    }

    func testLoopbackChannelIsFlat() throws {
        let wav = try recording()
        let save = path("loop.json")
        let r = mpcal(["analyze", "--recording", wav, "--channel", "0", "--save", save, "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let doc = try MeasurementDocument.load(save)
        XCTAssertNotEqual(doc.quality?.verdict, "fail")
        let smooth = doc.response.smoothed(octaveFraction: 6)
        let ref = try XCTUnwrap(smooth.magnitude(at: 1000))
        XCTAssertEqual(ref, -12, accuracy: 1, "loop gain ≈ −12 dB")
        for f in [40.0, 100, 500, 2000, 8000, 16_000] {
            XCTAssertEqual(try XCTUnwrap(smooth.magnitude(at: f)), ref, accuracy: 0.6, "loopback flat at \(f) Hz")
        }
        XCTAssertGreaterThan(doc.latencySamples ?? 0, 0)
        XCTAssertEqual(doc.recordingPath, wav)
    }

    func testMicChannelAgainstLoopbackReference() throws {
        let wav = try recording()
        let r = mpcal(["analyze", "--recording", wav, "--channel", "1", "--loopback-channel", "0", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let j = try r.json()
        let delay = try XCTUnwrap(j["acousticDelaySamples"] as? Int)
        XCTAssertEqual(Double(delay), 60, accuracy: 4, "mic ≈ 0.43 m behind the loopback")
        let q = try XCTUnwrap(j["quality"] as? [String: Any])
        XCTAssertNotNil(q["verdict"] as? String)
        XCTAssertNotNil(q["bandSNR"] as? [Any])
        let human = mpcal(["analyze", "--recording", wav, "--channel", "1", "--loopback-channel", "0"])
        XCTAssertTrue(human.out.contains("Delay vs loopback"), human.out)
    }

    func testBadChannelAndMissingFile() throws {
        let wav = try recording()
        XCTAssertEqual(mpcal(["analyze", "--recording", wav, "--channel", "5"]).code, MPCalExit.usage)
        XCTAssertEqual(mpcal(["analyze", "--recording", path("missing.wav")]).code, 1)
    }
}

/// End-to-end `measure` through real Core Audio on the virtual "Wing Simulator" (output N loops to
/// input N bit-exactly; silent). Skipped when the device is absent. Never touches any other device.
final class WingSimulatorMeasureTests: MPCalTestCase {
    private func wing() throws -> DeviceInfo {
        let d = try SystemDeviceProvider().devices().first { $0.name == "Wing Simulator" && $0.isVirtual && $0.hasInput && $0.hasOutput }
        guard let d else { throw XCTSkip("Wing Simulator not installed") }
        return d
    }

    func testMeasureOnWingSimulatorIsFlat() throws {
        let w = try wing()
        XCTAssertTrue(w.isVirtual)  // safety: the measure path below plays only on this virtual device
        MPCalEnvironment.deviceProvider = SystemDeviceProvider()
        MPCalEnvironment.audioRunner = SystemAudioRunner()
        let defaultsBefore = (AudioDevice.defaultOutput()?.uid, AudioDevice.defaultInput()?.uid)
        let save = path("wing.json")
        let r = mpcal(["measure", "--output", w.uid, "--out-channel", "0", "--input", w.uid, "--in-channel", "0",
                       "--level=-40", "--duration", "1", "--save", save, "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(r.err.contains("About to play") && r.err.contains("virtual device"), r.err)
        let doc = try MeasurementDocument.load(save)
        let q = try XCTUnwrap(doc.quality)
        if !q.peakDBFS.isFinite || q.peakDBFS < -120 {
            throw XCTSkip("Recorded silence: input likely blocked by Microphone (TCC) permission for this process")
        }
        print("Wing measure: latency \(doc.latencySamples ?? -1) samples, verdict \(q.verdict), peak \(q.peakDBFS) dBFS, "
              + "issues: \(q.issues.map(\.message))")
        XCTAssertTrue(["pass", "warn"].contains(q.verdict), "verdict \(q.verdict): \(q.issues.map(\.message))")
        XCTAssertEqual(q.peakDBFS, -40, accuracy: 0.5)
        XCTAssertEqual(doc.capture?.appliedGainDB ?? 1, 0, accuracy: 0.01)
        for f in [30.0, 100, 1000, 5000, 10_000, 16_000] {
            XCTAssertEqual(try XCTUnwrap(doc.response.magnitude(at: f)), 0, accuracy: 0.25, "Wing loop flat at \(f) Hz")
        }
        XCTAssertGreaterThanOrEqual(doc.latencySamples ?? -1, 0)
        XCTAssertEqual(AudioDevice.defaultOutput()?.uid, defaultsBefore.0, "default output untouched")
        XCTAssertEqual(AudioDevice.defaultInput()?.uid, defaultsBefore.1, "default input untouched")
        XCTAssertEqual(AudioDevice.lookup(uid: w.uid)?.nominalSampleRate, w.sampleRate, "rate untouched")

        // And the measurement verifies flat.
        XCTAssertEqual(mpcal(["verify", "--measurement", save, "--target", "flat", "--band", "30:16k", "--tolerance", "0.5"]).code, 0)
    }
}
