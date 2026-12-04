import AppKit
import Foundation
import XCTest
@testable import MPAppKit

/// T60: the analog VU menu-bar icon — scale, ballistics, peak hold, lamp, quantisation, kinds, driver.
final class T60MenuBarIconTests: XCTestCase {

    // MARK: Scale

    func testReferenceAnchors() {
        XCTAssertEqual(VUScale.referenceDBFS, -10)
        // Loudness-normalised streaming music ≈ −14 dBFS RMS reads ≈ −4 VU, a loud master ≈ −8 dBFS ≈ +2 VU.
        XCTAssertEqual(VUScale.vu(rmsDBFS: -14), -4, accuracy: 1e-9)
        XCTAssertEqual(VUScale.vu(rmsDBFS: -8), 2, accuracy: 1e-9)
        XCTAssertGreaterThan(VUScale.position(rmsDBFS: -8), VUScale.redZoneStart, "+2 VU is in the heavy zone")
        XCTAssertLessThan(VUScale.position(rmsDBFS: -14), VUScale.redZoneStart)
        XCTAssertEqual(VUScale.position(rmsDBFS: -14), 0.447, accuracy: 0.002, "−4 VU ≈ 45 % deflection")
        // Quiet material still moves the needle visibly (−24 dBFS ≈ −14 VU ≈ 14 %, ≈ 13° from the stop).
        XCTAssertGreaterThan(VUScale.angle(position: VUScale.position(rmsDBFS: -24)) + 45, 10)
    }

    func testAmplitudeProportionalScaleAndStops() {
        XCTAssertEqual(VUScale.position(vu: 0), pow(10, -3.0 / 20), accuracy: 1e-9)   // 0 VU ≈ 71 %
        XCTAssertEqual(VUScale.position(vu: 3), 1, accuracy: 1e-12)
        XCTAssertEqual(VUScale.position(vu: -20), pow(10, -23.0 / 20), accuracy: 1e-9)
        XCTAssertEqual(VUScale.position(vu: 12), 1, "pinned beyond +3 VU")
        XCTAssertEqual(VUScale.position(rmsDBFS: nil), 0)
        XCTAssertEqual(VUScale.position(rmsDBFS: -.infinity), 0)
        XCTAssertEqual(VUScale.angle(position: 0), -45)
        XCTAssertEqual(VUScale.angle(position: 1), 45)
        XCTAssertEqual(VUScale.angle(position: 0.5), 0)
        XCTAssertEqual(VUScale.angle(position: 2), 45)
        // Peak tick: 0 dBFS at the right stop, −3 dBFS at the start of the heavy zone.
        XCTAssertEqual(VUScale.position(peakDBFS: 0), 1)
        XCTAssertEqual(VUScale.position(peakDBFS: -3), VUScale.redZoneStart, accuracy: 1e-9)
    }

    // MARK: Ballistics

    /// Time for a step from rest to reach 99 % of `target`, and the overshoot, at a given update interval.
    private func stepResponse(target: Double, dt: Double) -> (rise: Double, overshoot: Double) {
        var n = VUNeedle()
        var t = 0.0, rise = -1.0, peak = 0.0
        while t < 2 {
            n.advance(toward: target, dt: dt); t += dt
            if rise < 0, n.position >= 0.99 * target { rise = t }
            peak = max(peak, n.position)
        }
        return (rise, peak / target - 1)
    }

    func testNeedleRisesInAbout300msWithSlightOvershoot() {
        let r = stepResponse(target: VUScale.position(vu: 0), dt: 0.001)
        XCTAssertEqual(r.rise, 0.30, accuracy: 0.02, "VU: 99 % of a step in ≈ 300 ms")
        XCTAssertGreaterThan(r.overshoot, 0.005)
        XCTAssertLessThan(r.overshoot, 0.02, "overshoot 1–1.5 %")
    }

    func testNeedleFallsWithTheSameTiming() {
        let start = VUScale.position(vu: 0)
        var n = VUNeedle(position: start)
        var t = 0.0, fall = -1.0
        while t < 2 {
            n.advance(toward: 0, dt: 0.001); t += 0.001
            if fall < 0, n.position <= 0.01 * start { fall = t }
        }
        XCTAssertEqual(fall, 0.30, accuracy: 0.03)
        XCTAssertTrue(n.isAtRest)
    }

    func testBallisticsIndependentOfTickRate() {
        var a = VUNeedle(), b = VUNeedle()
        for _ in 0..<3 { a.advance(toward: 0.6, dt: 1.0 / 12) }       // 12 fps
        for _ in 0..<250 { b.advance(toward: 0.6, dt: 0.001) }       // 1 kHz
        XCTAssertEqual(a.position, b.position, accuracy: 0.003)
    }

    func testNeedlePinsAtTheStops() {
        var n = VUNeedle()
        n.advance(toward: 1, dt: 1)
        XCTAssertEqual(n.position, 1)
        n.advance(toward: 5, dt: 0.5)
        XCTAssertLessThanOrEqual(n.position, 1)
        n.advance(toward: 0, dt: 1)
        XCTAssertGreaterThanOrEqual(n.position, 0)
        XCTAssertTrue(n.isAtRest)
    }

    // MARK: Peak hold and lamp

    func testPeakHoldAttackHoldAndFall() {
        var p = PeakHold()
        XCTAssertFalse(p.isVisible)
        p.advance(peakDBFS: -6, dt: 0.1)
        XCTAssertEqual(p.levelDBFS, -6, "instant attack")
        p.advance(peakDBFS: -30, dt: PeakHold.holdSeconds - 0.1)
        XCTAssertEqual(p.levelDBFS, -6, "held")
        p.advance(peakDBFS: -30, dt: 0.1)
        XCTAssertEqual(p.levelDBFS, -6, accuracy: 1e-9)
        p.advance(peakDBFS: -50, dt: 0.5)
        XCTAssertEqual(p.levelDBFS, -6 - PeakHold.fallDBPerSecond * 0.5, accuracy: 1e-9)
        // From 0 dBFS the drawn tick reaches the left stop ≈ 1.8 s after the 1 s hold (T72).
        var m = MenuBarMeterModel()
        m.advance(rmsDBFS: nil, peakDBFS: 0, limitedFrames: 0, dt: 0.1)
        var t = 0.0
        while m.face.peakStep != nil { m.advance(rmsDBFS: nil, peakDBFS: nil, limitedFrames: 0, dt: 1.0 / 30); t += 1.0 / 30 }
        XCTAssertEqual(t - PeakHold.holdSeconds, 1.8, accuracy: 0.1)
    }

    func testLampFromPeakOrLimiterAndHold() {
        var m = MenuBarMeterModel()
        m.advance(rmsDBFS: -20, peakDBFS: -1.5, limitedFrames: 0, dt: 0.1)
        XCTAssertFalse(m.face.lamp)
        m.advance(rmsDBFS: -20, peakDBFS: -1, limitedFrames: 0, dt: 0.1)
        XCTAssertTrue(m.face.lamp, "peak at −1 dBFS lights the lamp")
        for _ in 0..<9 { m.advance(rmsDBFS: -20, peakDBFS: -6, limitedFrames: 0, dt: 0.1) }
        XCTAssertTrue(m.face.lamp, "held for 1 s")
        m.advance(rmsDBFS: -20, peakDBFS: -6, limitedFrames: 0, dt: 0.15)
        XCTAssertFalse(m.face.lamp)
        m.advance(rmsDBFS: -20, peakDBFS: -6, limitedFrames: 40, dt: 0.1)
        XCTAssertTrue(m.face.lamp, "limiter counter increased")
        for _ in 0..<11 { m.advance(rmsDBFS: -20, peakDBFS: -6, limitedFrames: 40, dt: 0.1) }
        XCTAssertFalse(m.face.lamp)
        m.advance(rmsDBFS: -20, peakDBFS: -6, limitedFrames: 0, dt: 0.1)
        XCTAssertFalse(m.face.lamp, "counter reset by an engine restart is not limiting")
    }

    // MARK: Quantisation and rest

    func testQuantisedFaceIsStableForTinyChanges() {
        var a = MenuBarMeterModel(), b = MenuBarMeterModel()
        for _ in 0..<36 {
            a.advance(rmsDBFS: -14, peakDBFS: -20, limitedFrames: 0, dt: 1.0 / 12)
            b.advance(rmsDBFS: -14.02, peakDBFS: -20, limitedFrames: 0, dt: 1.0 / 12)
        }
        XCTAssertEqual(a.face, b.face)
        XCTAssertEqual(a.face.needleAngle!, VUScale.angle(position: VUScale.position(rmsDBFS: -14)),
                       accuracy: MenuBarMeterFace.needleStepDegrees / 2 + 0.3)
        // Steady signal: the face stops changing once the needle settles (no redraws).
        let settled = a.face
        a.advance(rmsDBFS: -14, peakDBFS: -20, limitedFrames: 0, dt: 1.0 / 12)
        XCTAssertEqual(a.face, settled)
    }

    func testNeedleStepsCoverTheSweep() {
        XCTAssertEqual(MenuBarMeterFace.needleStep(position: 0), 0)
        XCTAssertEqual(MenuBarMeterFace.needleStep(position: 1), 60)
        XCTAssertEqual(MenuBarMeterFace(kind: .metering, needleStep: 60).needleAngle, 45)
        XCTAssertEqual(MenuBarMeterFace(kind: .metering, needleStep: 0).needleAngle, -45)
        XCTAssertEqual(MenuBarMeterFace.peakStep(position: 1), 30)
    }

    func testPeakTickShownEvenAtTheNeedle() {
        var m = MenuBarMeterModel()
        for _ in 0..<24 { m.advance(rmsDBFS: 0, peakDBFS: -0.1, limitedFrames: 0, dt: 1.0 / 12) }
        XCTAssertEqual(m.face.needleStep, 60)
        XCTAssertEqual(m.face.peakStep, 30, "T72: drawn outside the arc, even with the needle pinned under it")
        var q = MenuBarMeterModel()
        for _ in 0..<24 { q.advance(rmsDBFS: -24, peakDBFS: -6, limitedFrames: 0, dt: 1.0 / 12) }
        XCTAssertNotNil(q.face.peakStep)
    }

    func testRestAfterSilence() {
        var m = MenuBarMeterModel()
        for _ in 0..<12 { m.advance(rmsDBFS: -10, peakDBFS: -3, limitedFrames: 0, dt: 1.0 / 12) }
        XCTAssertFalse(m.isAtRest(rmsDBFS: -10))
        var t = 0.0
        while !m.isAtRest(rmsDBFS: nil), t < 5 {
            m.advance(rmsDBFS: nil, peakDBFS: nil, limitedFrames: 0, dt: 1.0 / 12); t += 1.0 / 12
        }
        XCTAssertTrue(m.isAtRest(rmsDBFS: nil))
        XCTAssertLessThan(t, 3.0, "parks within the peak tick's hold and fall")
        XCTAssertEqual(m.face, MenuBarMeterFace(kind: .metering, needleStep: 0))
        XCTAssertFalse(m.isAtRest(rmsDBFS: -25), "a signal wakes it")
        XCTAssertTrue(m.isAtRest(rmsDBFS: -80), "below −60 dBFS is silence")
    }

    // MARK: Kinds

    func testKindForEngineState() {
        func k(_ p: EnginePhase, bypassed: Bool = false, safe: Bool = false, rm: Bool = false) -> MenuBarIconKind {
            .make(phase: p, bypassed: bypassed, safeMode: safe, reduceMotion: rm)
        }
        XCTAssertEqual(k(.running), .metering)
        XCTAssertEqual(k(.running, rm: true), .meteringStill)
        XCTAssertEqual(k(.running, bypassed: true), .bypassed)
        XCTAssertEqual(k(.running, bypassed: true, rm: true), .bypassed)
        XCTAssertEqual(k(.starting), .waiting)
        XCTAssertEqual(k(.waitingForDevice), .waiting)
        XCTAssertEqual(k(.stopped), .waiting)
        XCTAssertEqual(k(.failed(.noOutputDevice)), .failed)
        XCTAssertEqual(k(.failed(.safeMode)), .safeMode)
        XCTAssertEqual(k(.stopped, safe: true), .safeMode)
        XCTAssertTrue(MenuBarIconKind.metering.animates)
        XCTAssertFalse(MenuBarIconKind.meteringStill.animates)
        XCTAssertEqual(MenuBarIconKind.metering.accessibilityValue, "correcting")
        XCTAssertEqual(MenuBarIconKind.meteringStill.accessibilityValue, "correcting")
        XCTAssertEqual(MenuBarIconKind.bypassed.accessibilityValue, "bypassed")
        XCTAssertEqual(MenuBarIconKind.failed.accessibilityValue, "failed")
    }

    func testStillFaces() {
        XCTAssertEqual(MenuBarMeterFace.still(.bypassed).needleAngle, -45, "parked at the left stop")
        XCTAssertEqual(MenuBarMeterFace.still(.meteringStill).needleAngle, 0, "mid-scale")
        XCTAssertNil(MenuBarMeterFace.still(.waiting).needleStep)
        XCTAssertNil(MenuBarMeterFace.still(.safeMode).needleStep)
        XCTAssertFalse(MenuBarMeterFace.still(.metering).lamp)
    }

    // MARK: Driver and renderer

    @MainActor
    func testDriverTimerLifecycle() {
        let d = MenuBarMeterDriver()
        var reading: MenuBarMeterDriver.Reading? = .init(rmsDBFS: -12, peakDBFS: -4, limitedFrames: 0)
        d.run(.metering) { reading }
        XCTAssertTrue(d.isTimerRunning)
        XCTAssertFalse(d.isProbing)
        var t = 100.0
        for _ in 0..<12 { t += 1.0 / 12; d.tick(now: t) }
        XCTAssertGreaterThan(d.face.needleStep ?? 0, 30)
        XCTAssertFalse(d.isProbing)
        // Silence: the needle parks, then the timer drops to the slow probe.
        reading = nil
        for _ in 0..<20 { t += 1.0 / 12; d.tick(now: t) }
        XCTAssertFalse(d.isProbing, "peak tick still falling")
        for _ in 0..<40 { t += 1.0 / 12; d.tick(now: t) }
        XCTAssertEqual(d.face, MenuBarMeterFace(kind: .metering, needleStep: 0))
        XCTAssertTrue(d.isProbing)
        // Audio again: back to the animation rate.
        reading = .init(rmsDBFS: -12, peakDBFS: -4, limitedFrames: 0)
        t += 0.5; d.tick(now: t)
        XCTAssertFalse(d.isProbing)
        XCTAssertTrue(d.isTimerRunning)
        // Static states: no timer at all.
        d.run(.bypassed) { reading }
        XCTAssertFalse(d.isTimerRunning)
        d.run(.meteringStill) { reading }
        XCTAssertFalse(d.isTimerRunning)
        d.run(.metering) { reading }
        XCTAssertTrue(d.isTimerRunning)
        d.stop()
        XCTAssertFalse(d.isTimerRunning)
    }

    @MainActor
    func testRendererMakesCachedTemplateImages() {
        let f = MenuBarMeterFace(kind: .metering, needleStep: 20, peakStep: 20, lamp: true)
        let a = MenuBarMeterRenderer.image(for: f)
        XCTAssertTrue(a.isTemplate)
        XCTAssertEqual(a.size, CGSize(width: 22, height: 16))
        XCTAssertTrue(a === MenuBarMeterRenderer.image(for: f), "cached per face")
        XCTAssertFalse(a === MenuBarMeterRenderer.image(for: .still(.bypassed)))
        // Draws something at @2x (non-empty alpha).
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 44, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = a.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        a.draw(in: CGRect(origin: .zero, size: a.size))
        NSGraphicsContext.restoreGraphicsState()
        var inked = 0
        for x in 0..<44 { for y in 0..<32 where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 { inked += 1 } }
        XCTAssertGreaterThan(inked, 60)
        XCTAssertLessThan(inked, 44 * 32 / 2)
    }
}
