import AppKit
import Foundation
import XCTest
@testable import MPAppKit

/// T60/T76: the analog menu-bar meter — scale (dBTP / LUFS), needle ballistics, LUFS-I tick, lamp, quantisation,
/// kinds, driver.
final class T60MenuBarIconTests: XCTestCase {

    // MARK: Scale (T76: dB across the arc; needle dBTP, tick LUFS-I)

    func testScaleAnchorsAndStops() {
        XCTAssertEqual(DialScale.position(db: -40), 0)
        XCTAssertEqual(DialScale.position(db: -20), 0.3, accuracy: 1e-12)
        XCTAssertEqual(DialScale.position(db: -10), 0.6, accuracy: 1e-12)
        XCTAssertEqual(DialScale.position(db: -3), 0.85, accuracy: 1e-12)
        XCTAssertEqual(DialScale.position(db: 0), 1)
        XCTAssertEqual(DialScale.position(db: 3), 1, "pinned over 0 dBTP")
        XCTAssertEqual(DialScale.position(db: -60), 0)
        XCTAssertEqual(DialScale.position(db: nil), 0)
        XCTAssertEqual(DialScale.position(db: -.infinity), 0)
        XCTAssertEqual(DialScale.position(db: -14), 0.48, accuracy: 1e-9, "−14 LUFS-I (streaming) near mid-scale")
        XCTAssertEqual(DialScale.redZoneStart, DialScale.position(db: -1), accuracy: 1e-12)
        XCTAssertEqual(DialScale.redZoneStart, 0.95, accuracy: 1e-9)
        XCTAssertEqual(DialScale.angle(position: 0), -45)
        XCTAssertEqual(DialScale.angle(position: 1), 45)
        XCTAssertEqual(DialScale.angle(position: 0.5), 0)
        XCTAssertEqual(DialScale.angle(position: 2), 45)
        // Monotonic.
        var last = -1.0
        for d in stride(from: -45.0, through: 2, by: 0.25) {
            let p = DialScale.position(db: d)
            XCTAssertGreaterThanOrEqual(p, last); last = p
        }
    }

    // MARK: Needle ballistics (peak-programme: instant rise, 20 dB/s fall)

    func testNeedleRisesAtOnceAndFallsAt20dBPerSecond() {
        var n = PeakNeedle()
        XCTAssertTrue(n.isAtRest)
        n.advance(toward: -6, dt: 1.0 / 30)
        XCTAssertEqual(n.levelDB, -6, "no integration on the way up")
        n.advance(toward: -30, dt: 0.5)
        XCTAssertEqual(n.levelDB, -16, accuracy: 1e-9)
        n.advance(toward: -30, dt: 0.5)
        XCTAssertEqual(n.levelDB, -26, accuracy: 1e-9)
        n.advance(toward: -30, dt: 0.5)
        XCTAssertEqual(n.levelDB, -30, "stops at the input")
        n.advance(toward: nil, dt: 0.4)
        XCTAssertEqual(n.levelDB, -38, accuracy: 1e-9)
        n.advance(toward: nil, dt: 0.2)
        XCTAssertTrue(n.isAtRest, "below −40 dBTP: on the stop")
    }

    func testBallisticsIndependentOfTickRate() {
        var a = PeakNeedle(), b = PeakNeedle()
        a.advance(toward: -3, dt: 0.01); b.advance(toward: -3, dt: 0.01)
        for _ in 0..<30 { a.advance(toward: -25, dt: 1.0 / 30) }
        for _ in 0..<10 { b.advance(toward: -25, dt: 0.1) }
        XCTAssertEqual(a.levelDB, b.levelDB, accuracy: 1e-9)
    }

    // MARK: LUFS-I tick, lamp, quantisation

    func testLoudnessTickFollowsLUFSIAndHidesWithoutIt() {
        var m = MenuBarMeterModel()
        m.advance(truePeakDB: -6, integratedLUFS: nil, limitedFrames: 0, dt: 0.1)
        XCTAssertNil(m.face.loudnessStep, "no integrated value yet")
        m.advance(truePeakDB: -6, integratedLUFS: -14, limitedFrames: 0, dt: 0.1)
        XCTAssertEqual(m.face.loudnessAngle!, DialScale.angle(position: DialScale.position(db: -14)),
                       accuracy: MenuBarMeterFace.loudnessStepDegrees / 2)
        XCTAssertEqual(m.face.loudnessStep, 14)
        // Same number, same angle as the needle would show for that dBTP.
        var n = MenuBarMeterModel()
        n.advance(truePeakDB: -14, integratedLUFS: nil, limitedFrames: 0, dt: 0.1)
        XCTAssertEqual(m.face.loudnessAngle!, n.face.needleAngle!, accuracy: MenuBarMeterFace.loudnessStepDegrees / 2)
        // Reset (no value) hides it again; a silent needle keeps it.
        m.advance(truePeakDB: nil, integratedLUFS: -14, limitedFrames: 0, dt: 3)
        XCTAssertEqual(m.face.loudnessStep, 14)
        m.advance(truePeakDB: nil, integratedLUFS: nil, limitedFrames: 0, dt: 0.1)
        XCTAssertNil(m.face.loudnessStep)
    }

    func testLampFromTruePeakOrLimiterAndHold() {
        var m = MenuBarMeterModel()
        m.advance(truePeakDB: -1.5, integratedLUFS: -14, limitedFrames: 0, dt: 0.1)
        XCTAssertFalse(m.face.lamp)
        m.advance(truePeakDB: -1, integratedLUFS: -14, limitedFrames: 0, dt: 0.1)
        XCTAssertTrue(m.face.lamp, "−1 dBTP lights it")
        for _ in 0..<9 { m.advance(truePeakDB: -6, integratedLUFS: -14, limitedFrames: 0, dt: 0.1) }
        XCTAssertTrue(m.face.lamp, "held 1 s")
        m.advance(truePeakDB: -6, integratedLUFS: -14, limitedFrames: 0, dt: 0.15)
        XCTAssertFalse(m.face.lamp)
        m.advance(truePeakDB: -6, integratedLUFS: -14, limitedFrames: 40, dt: 0.1)
        XCTAssertTrue(m.face.lamp, "limiter counter moved")
        for _ in 0..<11 { m.advance(truePeakDB: -6, integratedLUFS: -14, limitedFrames: 40, dt: 0.1) }
        XCTAssertFalse(m.face.lamp, "counter steady: lamp goes out after the hold")
        m.advance(truePeakDB: -6, integratedLUFS: -14, limitedFrames: 0, dt: 0.1)
        XCTAssertFalse(m.face.lamp, "a counter reset (engine restart) is not a trigger")
    }

    func testQuantisedFaceIsStableForTinyChanges() {
        var a = MenuBarMeterModel(), b = MenuBarMeterModel()
        a.advance(truePeakDB: -8, integratedLUFS: -16, limitedFrames: 0, dt: 1.0 / 30)
        b.advance(truePeakDB: -8.02, integratedLUFS: -16.03, limitedFrames: 0, dt: 1.0 / 30)
        XCTAssertEqual(a.face, b.face)
        XCTAssertEqual(a.face.needleAngle!, DialScale.angle(position: DialScale.position(db: -8)),
                       accuracy: MenuBarMeterFace.needleStepDegrees / 2)
    }

    func testStepsCoverTheSweep() {
        XCTAssertEqual(MenuBarMeterFace.needleStep(position: 0), 0)
        XCTAssertEqual(MenuBarMeterFace.needleStep(position: 1), 60)
        XCTAssertEqual(MenuBarMeterFace(kind: .metering, needleStep: 60).needleAngle, 45)
        XCTAssertEqual(MenuBarMeterFace.loudnessStep(position: 1), 30)
    }

    func testRestAfterSilence() {
        var m = MenuBarMeterModel()
        for _ in 0..<12 { m.advance(truePeakDB: -3, integratedLUFS: -12, limitedFrames: 0, dt: 1.0 / 30) }
        XCTAssertFalse(m.isAtRest(truePeakDB: -3))
        var t = 0.0
        while !m.isAtRest(truePeakDB: nil), t < 5 {
            m.advance(truePeakDB: nil, integratedLUFS: -12, limitedFrames: 0, dt: 1.0 / 30); t += 1.0 / 30
        }
        XCTAssertTrue(m.isAtRest(truePeakDB: nil), "the LUFS-I tick does not keep it awake")
        XCTAssertEqual(t, 37.0 / 20, accuracy: 0.1, "−3 → −40 dBTP at 20 dB/s")
        XCTAssertNotNil(m.face.loudnessStep)
        XCTAssertFalse(m.isAtRest(truePeakDB: -25), "a signal wakes it")
        XCTAssertTrue(m.isAtRest(truePeakDB: -45), "below −40 dBTP is the stop")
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
        var reading: MenuBarMeterDriver.Reading? = .init(truePeakDB: -4, integratedLUFS: nil, limitedFrames: 0)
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
        XCTAssertFalse(d.isProbing, "needle still falling")
        for _ in 0..<20 { t += 1.0 / 12; d.tick(now: t) }
        XCTAssertEqual(d.face, MenuBarMeterFace(kind: .metering, needleStep: 0))
        XCTAssertTrue(d.isProbing)
        // Audio again: back to the animation rate.
        reading = .init(truePeakDB: -4, integratedLUFS: nil, limitedFrames: 0)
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
        let f = MenuBarMeterFace(kind: .metering, needleStep: 20, loudnessStep: 20, lamp: true)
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
