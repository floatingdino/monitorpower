import Foundation
import MPCore
import MPMeasure
import MPProfile
import XCTest
@testable import MPAppKit

/// T43: profile editor channel controls (live, persisted, reach the engine), export warnings, wizard prefill from
/// simulated speaker distances through the real analysis pipeline.
@MainActor
final class T43ChannelAlignmentAppTests: XCTestCase {
    private let fitted = [PEQFilter(kind: .peaking, frequency: 80, gainDB: 3, q: 2)]

    func testEditorChannelControlsApplyLiveAndPersist() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let p = try app.save(Profile(name: "Desk", kind: .speakers, filters: fitted, preampDB: -3))
        app.assignToCurrentOutput(p.id)
        app.settings.update { $0.introAcknowledged = true }
        await app.setEngineEnabled(true)
        await waitUntil { app.engineStatus.isRunning }
        let m = app.makeProfileManager()
        m.selectedProfileID = p.id
        m.setPreamp(-8)   // an unsaved edit stays unsaved
        m.setChannelLevel(-1.26, for: .right)        // snapped to 0.5 dB
        m.setChannelDelay(centimetres: 14.4, for: .left)   // → 0.42 ms
        m.setChannelInverted(true, for: .right)
        let want = ChannelAlignment(left: ChannelTrim(delayMS: 0.42), right: ChannelTrim(levelDB: -1.5, inverted: true))
        XCTAssertEqual(m.selectedAlignment, want)
        XCTAssertEqual(app.profile(id: p.id)?.alignment, want, "saved at once")
        XCTAssertEqual(app.profile(id: p.id)?.preampDB, -3, "the draft's unsaved preamp was not saved with it")
        XCTAssertTrue(m.isDirty)
        await waitUntil { h.engine.renderedProfiles.last??.alignment == want }
        XCTAssertEqual(try ProfileStore(directory: h.paths.support).load(id: p.id).alignment, want)
        m.saveDraft()
        XCTAssertEqual(app.profile(id: p.id)?.alignment, want, "saving the draft keeps the alignment")
        XCTAssertNil(m.alignmentNote, "no positive trim, no offset note")
        m.setChannelLevel(2, for: .left)
        XCTAssertNotNil(m.alignmentNote)
        m.resetAlignment()
        XCTAssertEqual(app.profile(id: p.id)?.alignment, ChannelAlignment.none)
    }

    func testExportWarnsForREWAndCarriesAlignmentElsewhere() throws {
        var p = Profile(name: "Desk", kind: .speakers, filters: fitted, preampDB: -3)
        p.alignment = ChannelAlignment(left: ChannelTrim(delayMS: 1), right: ChannelTrim(inverted: true))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("T43-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rew = try ProfileIO.export(p, as: .rew, to: dir.appendingPathComponent("a.txt"))
        XCTAssertTrue(rew.contains { $0.contains("cannot hold") }, "\(rew)")
        XCTAssertTrue(try ProfileIO.export(p, as: .equalizerAPO, to: dir.appendingPathComponent("b.txt")).isEmpty)
        XCTAssertTrue(try ProfileIO.export(p, as: .camillaDSP, to: dir.appendingPathComponent("c.yml")).isEmpty)
        let back = try ProfileIO.importProfile(from: dir.appendingPathComponent("b.txt"))
        XCTAssertEqual(back.profile.alignment, p.alignment, "EAPO import restores delay and polarity")
        let yml = try ProfileIO.importProfile(from: dir.appendingPathComponent("c.yml"))
        XCTAssertEqual(yml.profile.alignment, p.alignment, "CamillaDSP import restores delay and polarity")
    }

    /// Speakers at 2.00 m (left) and 2.30 m (right) → the sweeps arrive 280 and 322 samples after the loopback: the
    /// wizard suggests delaying the left speaker by 42 samples = 0.875 ms, reliable, and applies it to the profile.
    func testWizardPrefillFromSimulatedDistances() throws {
        let rate = 48_000.0
        let sweep = LogSweep(config: WizardAnalysis.sweepConfig(sampleRate: rate, levelDBFS: -20, duration: 1, repeats: 1))
        func take(acousticDelay: Int) throws -> PositionMeasurement {
            let latency = 100, tail = Int(0.5 * rate)
            let n = sweep.playback.count + tail
            var mic = [Float](repeating: 0, count: n), loop = [Float](repeating: 0, count: n)
            for (i, v) in sweep.playback.enumerated() {
                if i + latency < n { loop[i + latency] = v }
                if i + latency + acousticDelay < n { mic[i + latency + acousticDelay] = 0.5 * v }
            }
            return try WizardAnalysis.analyze(take: RecordedTake(recording: [mic, loop], sampleRate: rate), sweep: sweep, micCal: nil)
        }
        let l = try take(acousticDelay: 280), r = try take(acousticDelay: 322)
        XCTAssertEqual(l.acousticDelaySamples, 280)
        XCTAssertEqual(r.acousticDelaySamples, 322)
        let s = try XCTUnwrap(WizardAlignmentPrefill.suggestion(takes: [PositionTake(spot: 1, left: l, right: r, sampleRate: rate)]))
        XCTAssertEqual(s.channel, .left)
        XCTAssertEqual(s.delayMS, 0.875, accuracy: 1e-9)
        XCTAssertTrue(s.reliable)
        XCTAssertTrue(s.label.hasPrefix("Align arrival times: delay left by 0.8"), s.label)
        XCTAssertTrue(s.label.hasSuffix("(30 cm nearer)"), s.label)
        // Applied on save: the nearer (left) speaker is delayed; a 0.875 ms delay renders as 42 samples at 48 kHz.
        let a = s.applied(to: .none)
        XCTAssertEqual(a.left.delayMS, 0.875, accuracy: 1e-9)
        XCTAssertEqual(a.right, .neutral)
        // Without the loopback (no arrival times) there is nothing to offer; a single speaker neither.
        var noRef = l; noRef.acousticDelaySamples = nil
        XCTAssertNil(WizardAlignmentPrefill.suggestion(takes: [PositionTake(spot: 1, left: noRef, right: r, sampleRate: rate)]))
        XCTAssertNil(WizardAlignmentPrefill.suggestion(takes: [PositionTake(spot: 1, left: l, sampleRate: rate)]))
        // A failed sweep makes it unreliable (offered, default off).
        var bad = r; bad.quality.verdict = .fail
        XCTAssertFalse(try XCTUnwrap(WizardAlignmentPrefill.suggestion(takes: [PositionTake(spot: 1, left: l, right: bad, sampleRate: rate)])).reliable)
        // The centre spot is preferred over others.
        let other = PositionTake(spot: 2, left: r, right: l, sampleRate: rate)
        XCTAssertEqual(WizardAlignmentPrefill.suggestion(takes: [other, PositionTake(spot: 1, left: l, right: r, sampleRate: rate)])?.channel, .left)
    }
}
