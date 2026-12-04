import AppKit
import Foundation
import XCTest
@testable import MPAppKit

/// T72: menu-bar meter update rate and "sometimes disappears" (T76: needle = true peak, tick = LUFS-I).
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

    // MARK: Update rate (T76: peak needle, no smoothing under it)

    /// The needle reads the engine's held true peak directly: a step reaches the needle within one frame (the T72
    /// double-smoothing problem cannot come back: nothing integrates on the way up).
    func testNeedleReachesAPeakWithinOneFrame() {
        var m = MenuBarMeterModel()
        m.advance(truePeakDB: nil, integratedLUFS: nil, limitedFrames: 0, dt: 1 / MenuBarMeterModel.framesPerSecond)
        m.advance(truePeakDB: -6, integratedLUFS: nil, limitedFrames: 0, dt: 1 / MenuBarMeterModel.framesPerSecond)
        XCTAssertEqual(m.face.needleAngle!, DialScale.angle(position: DialScale.position(db: -6)),
                       accuracy: MenuBarMeterFace.needleStepDegrees / 2)
    }

    /// Falling at 20 dB/s the needle moves at most 2 steps per frame at 30 fps (no visible jumps), and glides into the
    /// stop instead of popping off.
    func testNeedleFallsSmoothlyIntoTheStop() {
        var m = MenuBarMeterModel()
        m.advance(truePeakDB: 0, integratedLUFS: -10, limitedFrames: 0, dt: 0.1)
        var steps: [Int] = [m.face.needleStep ?? -1]
        for _ in 0..<90 {
            m.advance(truePeakDB: nil, integratedLUFS: -10, limitedFrames: 0, dt: 1 / 30)
            steps.append(m.face.needleStep ?? -1)
        }
        XCTAssertEqual(steps.first, 60)
        XCTAssertEqual(steps.last, 0)
        for (a, b) in zip(steps, steps.dropFirst()) {
            XCTAssertLessThanOrEqual(b, a)
            XCTAssertLessThanOrEqual(a - b, 2, "no jumps at 30 fps")
        }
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
        reading = .init(truePeakDB: -3, integratedLUFS: -14, limitedFrames: 0)
        t += 1 / MenuBarMeterModel.restProbePerSecond; d.tick(now: t)
        XCTAssertGreaterThan(d.face.needleStep ?? 0, 3, "needle visibly off the stop")
        XCTAssertNotNil(d.face.loudnessStep)
        XCTAssertFalse(d.isProbing, "back to the animation rate")
        d.stop()
    }

    func testNoRedrawsAtRestEvenWithAFaintSignal() {
        let d = MenuBarMeterDriver()
        var reading: MenuBarMeterDriver.Reading? = .init(truePeakDB: -8, integratedLUFS: -20, limitedFrames: 0)
        d.run(.metering, now: 100) { reading }
        var t = 100.0
        for _ in 0..<30 { t += 1 / MenuBarMeterModel.framesPerSecond; d.tick(now: t) }
        // A faint signal (too quiet to lift the needle off the stop), LUFS-I drifting inside one tick step.
        reading = .init(truePeakDB: -45, integratedLUFS: -20, limitedFrames: 0)
        for _ in 0..<150 { t += 1 / MenuBarMeterModel.framesPerSecond; d.tick(now: t) }
        XCTAssertTrue(d.isProbing, "a face at rest drops to the probe")
        let changes = d.faceChanges
        for i in 0..<100 {
            reading = .init(truePeakDB: -45, integratedLUFS: -20 + 0.002 * Double(i), limitedFrames: 0)
            t += 1 / MenuBarMeterModel.restProbePerSecond; d.tick(now: t)
        }
        XCTAssertEqual(d.faceChanges, changes, "no new faces (= no label re-renders) at rest")
        XCTAssertTrue(d.isProbing)
        // LUFS-I moving a whole step: one redraw, still probing.
        reading = .init(truePeakDB: -45, integratedLUFS: -17, limitedFrames: 0)
        t += 1 / MenuBarMeterModel.restProbePerSecond; d.tick(now: t)
        XCTAssertEqual(d.faceChanges, changes + 1)
        XCTAssertTrue(d.isProbing)
        d.stop()
    }

    func testUnchangedFacesAreNotReRendered() {
        let f = MenuBarMeterFace(kind: .metering, needleStep: 17, loudnessStep: 9, lamp: false)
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

    // MARK: LUFS-I tick

    /// The tick shows whenever an integrated value exists, wherever the needle is (it sits outside the arc).
    func testLoudnessTickVisibleWheneverThereIsAValue() {
        for peak in stride(from: -44.0, through: 0, by: 4) {
            for lufs in [-38.0, -23, -14, -9, -5] {
                var m = MenuBarMeterModel()
                for _ in 0..<30 { m.advance(truePeakDB: peak, integratedLUFS: lufs, limitedFrames: 0, dt: 1 / 30) }
                XCTAssertNotNil(m.face.loudnessStep, "peak \(peak), LUFS-I \(lufs)")
            }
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
                for lamp in [false, true] { assertInked(MenuBarMeterFace(kind: .metering, needleStep: n, loudnessStep: p, lamp: lamp)) }
            }
        }
    }

    func testFaceAcrossStateTransitionsAlwaysHasInk() {
        let d = MenuBarMeterDriver()
        var reading: MenuBarMeterDriver.Reading? = .init(truePeakDB: -2, integratedLUFS: -12, limitedFrames: 0)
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
        reading = .init(truePeakDB: 0.5, integratedLUFS: -6, limitedFrames: 10); step(.metering, ticks: 60)
        // Level floor crossings: loud → silence → faint → loud.
        reading = nil; step(.metering, ticks: 120)
        reading = .init(truePeakDB: -41, integratedLUFS: nil, limitedFrames: 10); step(.metering, ticks: 60)
        reading = .init(truePeakDB: -39, integratedLUFS: -45, limitedFrames: 10); step(.metering, ticks: 60)
        step(.safeMode)
        step(.meteringStill)
        d.stop()
        assertInked(d.face, "after stop")
    }

    /// An engine rebuild (device / format change) passes through `.starting`; the meter stays up with the needle
    /// falling instead of flashing the needle-less dial, and resumes without a reset if it is back in time.
    func testEngineRestartKeepsTheMeterOnScreen() {
        let d = MenuBarMeterDriver()
        var reading: MenuBarMeterDriver.Reading? = .init(truePeakDB: -3, integratedLUFS: -11, limitedFrames: 0)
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
        XCTAssertNotNil(d.face.loudnessStep, "LUFS-I tick kept through the restart")
        // Back to running: no reset (the needle continues from where it is).
        let mid = d.face.needleStep ?? 0
        reading = .init(truePeakDB: -3, integratedLUFS: -11, limitedFrames: 0)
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
