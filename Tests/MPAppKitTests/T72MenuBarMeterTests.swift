import AppKit
import Foundation
import XCTest
@testable import MPAppKit

/// T72: menu-bar VU meter update rate and "sometimes disappears".
@MainActor
final class T72MenuBarMeterTests: XCTestCase {

    // MARK: Helpers

    /// Pixels with visible ink (alpha > 25 %; the bypassed and safe-mode dials are drawn at 40 %).
    private func inked(_ rep: NSBitmapImageRep) -> Int {
        guard let data = rep.bitmapData else { return 0 }
        var n = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide where data[y * rep.bytesPerRow + x * 4 + 3] > 64 { n += 1 }
        }
        return n
    }

    private func assertInked(_ face: MenuBarMeterFace, _ msg: String = "", file: StaticString = #filePath, line: UInt = #line) {
        for scale in [1, 2] {
            let rep = MenuBarMeterRenderer.bitmap(face, scale: scale)
            XCTAssertEqual(rep.pixelsWide, 22 * scale, file: file, line: line)
            XCTAssertEqual(rep.pixelsHigh, 16 * scale, file: file, line: line)
            XCTAssertGreaterThan(inked(rep), 12 * scale * scale, "\(face) @\(scale)x \(msg)", file: file, line: line)
        }
    }

    /// Time for the needle to reach 99 % of a step's target when the RMS it reads is first-order smoothed with time
    /// constant `tau` in the power domain (as the engine's meter does), updated every 10 ms, read at 30 fps.
    private func needleRise(rmsTau tau: Double) -> Double {
        let level = -14.0, p = pow(10, level / 10)
        let target = MenuBarMeterModel.target(rmsDBFS: level)
        var ms = 0.0, needle = VUNeedle(), t = 0.0, sinceFrame = 0.0
        while t < 4 {
            ms = ms * exp(-0.01 / tau) + p * (1 - exp(-0.01 / tau)); t += 0.01; sinceFrame += 0.01
            if sinceFrame >= 1 / MenuBarMeterModel.framesPerSecond - 1e-9 {
                needle.advance(toward: MenuBarMeterModel.target(rmsDBFS: 10 * log10(max(ms, 1e-12))), dt: sinceFrame)
                sinceFrame = 0
                if needle.position >= 0.99 * target { return t }
            }
        }
        return .infinity
    }

    // MARK: Update rate (cause: double smoothing, 12 fps, 2 Hz probe)

    func testThe300msRMSUnderTheNeedleWasTheMainSlowness() {
        let slow = needleRise(rmsTau: 0.3), fast = needleRise(rmsTau: 0.05)
        XCTAssertGreaterThan(slow, 1.0, "engine's 300 ms RMS + VU ballistics: needle settles in > 1 s")
        XCTAssertLessThan(fast, 0.45, "50 ms RMS: close to the VU's 300 ms")
    }

    func testRates() {
        XCTAssertGreaterThanOrEqual(MenuBarMeterModel.framesPerSecond, 30)
        XCTAssertLessThanOrEqual(1 / MenuBarMeterModel.restProbePerSecond, 0.1)
    }

    func testWakesFromRestWithinOneProbe() {
        let d = MenuBarMeterDriver()
        var reading: MenuBarMeterDriver.Reading? = nil
        d.run(.metering, now: 100) { reading }
        var t = 100.0
        for _ in 0..<10 { t += 1 / MenuBarMeterModel.framesPerSecond; d.tick(now: t) }
        XCTAssertTrue(d.isProbing)
        XCTAssertEqual(d.face, .still(.metering))
        // Audio starts just after a probe: the next probe (≤ 100 ms later) already moves the needle.
        reading = .init(rmsDBFS: -14, peakDBFS: -3, limitedFrames: 0)
        t += 1 / MenuBarMeterModel.restProbePerSecond; d.tick(now: t)
        XCTAssertGreaterThan(d.face.needleStep ?? 0, 3, "needle visibly off the stop")
        XCTAssertNotNil(d.face.peakStep)
        XCTAssertFalse(d.isProbing, "back to the animation rate")
        d.stop()
    }

    func testNoRedrawsAtRestEvenWithAFaintSignal() {
        let d = MenuBarMeterDriver()
        var reading: MenuBarMeterDriver.Reading? = .init(rmsDBFS: -20, peakDBFS: -8, limitedFrames: 0)
        d.run(.metering, now: 100) { reading }
        var t = 100.0
        for _ in 0..<30 { t += 1 / MenuBarMeterModel.framesPerSecond; d.tick(now: t) }
        // A faint signal (above the −60 dBFS silence threshold, too quiet to lift the needle off the stop).
        reading = .init(rmsDBFS: -55, peakDBFS: -45, limitedFrames: 0)
        for _ in 0..<150 { t += 1 / MenuBarMeterModel.framesPerSecond; d.tick(now: t) }
        XCTAssertTrue(d.isProbing, "a face at rest drops to the probe")
        let changes = d.faceChanges
        for _ in 0..<100 { t += 1 / MenuBarMeterModel.restProbePerSecond; d.tick(now: t) }
        XCTAssertEqual(d.faceChanges, changes, "no new faces (= no label re-renders) at rest")
        XCTAssertTrue(d.isProbing)
        d.stop()
    }

    func testUnchangedFacesAreNotReRendered() {
        let f = MenuBarMeterFace(kind: .metering, needleStep: 17, peakStep: 9, lamp: false)
        _ = MenuBarMeterRenderer.image(for: f)
        let before = MenuBarMeterRenderer.renders
        for _ in 0..<50 { _ = MenuBarMeterRenderer.image(for: f) }
        XCTAssertEqual(MenuBarMeterRenderer.renders, before)
    }

    /// The face is the render key, so it must not be finer than the pixels: adjacent needle steps differ at @2x.
    func testAdjacentNeedleStepsDifferInPixels() {
        var prev: Data?
        for s in 0...60 {
            let rep = MenuBarMeterRenderer.bitmap(MenuBarMeterFace(kind: .metering, needleStep: s), scale: 2)
            let d = Data(bytes: rep.bitmapData!, count: rep.bytesPerRow * rep.pixelsHigh)
            if let p = prev { XCTAssertNotEqual(d, p, "step \(s)") }
            prev = d
        }
    }

    // MARK: Peak marker ("disappears")

    /// Before T72 the tick was hidden unless ≥ 4.5° right of the needle. The two scales differ by 7 dB (needle: right
    /// stop = −7 dBFS RMS; tick: right stop = 0 dBFS peak), so with a crest factor under ≈ 7.5 dB (compressed
    /// masters, e.g. −14 dBFS RMS with −7 dBFS peaks) the tick sat under or left of the needle and was hidden, and at
    /// low playback levels the gap shrank below 4.5° too. Now it shows whenever audio plays.
    func testPeakTickVisibleWhileMusicPlays() {
        for rms in stride(from: -34.0, through: -4, by: 2) {
            for crest in [4.0, 8, 12, 16] {
                let peak = min(0, rms + crest)
                var m = MenuBarMeterModel()
                for _ in 0..<60 { m.advance(rmsDBFS: rms, peakDBFS: peak, limitedFrames: 0, dt: 1 / 30) }
                if VUScale.position(peakDBFS: peak) >= 1.5 / 90 {
                    XCTAssertNotNil(m.face.peakStep, "rms \(rms), peak \(peak)")
                }
            }
        }
    }

    func testPeakTickGlidesIntoTheStopInsteadOfPopping() {
        var m = MenuBarMeterModel()
        m.advance(rmsDBFS: -20, peakDBFS: -2, limitedFrames: 0, dt: 0.1)
        var steps: [Int] = []
        for _ in 0..<150 {
            m.advance(rmsDBFS: nil, peakDBFS: nil, limitedFrames: 0, dt: 1 / 30)
            guard let s = m.face.peakStep else { break }
            steps.append(s)
        }
        XCTAssertEqual(steps.last, 1, "last drawn at the step next to the stop")
        XCTAssertNil(m.face.peakStep)
        for (a, b) in zip(steps, steps.dropFirst()) {
            XCTAssertLessThanOrEqual(b, a)
            XCTAssertLessThanOrEqual(a - b, 2, "no jumps at 30 fps")
        }
    }

    // MARK: Whole icon ("disappears")

    func testEveryFaceHasInkAtBothScales() {
        for k in [MenuBarIconKind.metering, .meteringStill, .bypassed, .waiting, .failed, .safeMode] {
            assertInked(.still(k))
            let img = MenuBarMeterRenderer.image(for: .still(k))
            XCTAssertTrue(img.isTemplate)
            XCTAssertEqual(img.size, MenuBarMeterRenderer.size, "\(k): every kind is the same size")
            XCTAssertEqual(Set(img.representations.map(\.pixelsWide)), [22, 44])
        }
        for n in 0...60 {
            for p in [nil, 1, 8, 15, 22, 30] as [Int?] {
                for lamp in [false, true] { assertInked(MenuBarMeterFace(kind: .metering, needleStep: n, peakStep: p, lamp: lamp)) }
            }
        }
    }

    func testFaceAcrossStateTransitionsAlwaysHasInk() {
        let d = MenuBarMeterDriver()
        var reading: MenuBarMeterDriver.Reading? = .init(rmsDBFS: -12, peakDBFS: -2, limitedFrames: 0)
        var t = 100.0
        func step(_ k: MenuBarIconKind, ticks: Int = 20) {
            d.run(k, now: t) { reading }
            assertInked(d.face, "after switching to \(k)")
            for _ in 0..<ticks {
                t += 1 / 30; d.tick(now: t)
                assertInked(d.face, "\(k) at \(t)")
            }
        }
        step(.metering)
        step(.bypassed)
        step(.metering)
        reading = nil; step(.waiting)
        step(.failed)
        reading = .init(rmsDBFS: -6, peakDBFS: 0, limitedFrames: 10); step(.metering, ticks: 60)
        // Level floor crossings: loud → silence → faint → loud.
        reading = nil; step(.metering, ticks: 120)
        reading = .init(rmsDBFS: -61, peakDBFS: -41, limitedFrames: 10); step(.metering, ticks: 60)
        reading = .init(rmsDBFS: -59, peakDBFS: -39, limitedFrames: 10); step(.metering, ticks: 60)
        step(.safeMode)
        step(.meteringStill)
        d.stop()
        assertInked(d.face, "after stop")
    }

    /// An engine rebuild (device / format change) passes through `.starting`; the meter stays up with the needle
    /// falling instead of flashing the needle-less dial, and resumes without a reset if it is back in time.
    func testEngineRestartKeepsTheMeterOnScreen() {
        let d = MenuBarMeterDriver()
        var reading: MenuBarMeterDriver.Reading? = .init(rmsDBFS: -10, peakDBFS: -3, limitedFrames: 0)
        var t = 100.0
        d.run(.metering, now: t) { reading }
        for _ in 0..<30 { t += 1 / 30; d.tick(now: t) }
        let loud = d.face.needleStep ?? 0
        XCTAssertGreaterThan(loud, 30)
        // Restart begins.
        reading = nil
        d.run(.waiting, now: t) { reading }
        XCTAssertEqual(d.kind, .metering)
        XCTAssertTrue(d.isInRestartGrace)
        XCTAssertEqual(d.face.kind, .metering)
        for _ in 0..<6 { t += 1 / 30; d.tick(now: t) }
        XCTAssertEqual(d.face.kind, .metering, "still the meter")
        XCTAssertLessThan(d.face.needleStep ?? 0, loud, "needle falling")
        // Back to running: no reset (the needle continues from where it is).
        let mid = d.face.needleStep ?? 0
        reading = .init(rmsDBFS: -10, peakDBFS: -3, limitedFrames: 0)
        d.run(.metering, now: t) { reading }
        XCTAssertFalse(d.isInRestartGrace)
        t += 1 / 30; d.tick(now: t)
        XCTAssertGreaterThanOrEqual(d.face.needleStep ?? 0, mid - 2)
        // A restart that takes longer than the grace shows the waiting dial.
        reading = nil
        d.run(.waiting, now: t) { reading }
        let began = t
        while t < began + MenuBarMeterDriver.restartGraceSeconds + 0.2 { t += 1 / 30; d.tick(now: t) }
        XCTAssertEqual(d.kind, .waiting)
        XCTAssertEqual(d.face, .still(.waiting))
        XCTAssertFalse(d.isTimerRunning)
        // Failure during the grace shows at once.
        d.run(.metering, now: t) { reading }
        d.run(.waiting, now: t) { reading }
        d.run(.failed, now: t) { reading }
        XCTAssertEqual(d.face, .still(.failed))
        d.stop()
    }
}
