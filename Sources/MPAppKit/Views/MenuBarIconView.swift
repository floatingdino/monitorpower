import AppKit
import SwiftUI

/// The menu-bar icon (T60): a small analog VU meter while the correction runs (needle = output RMS with VU
/// ballistics, peak-hold tick, peak lamp), static icons otherwise. Use as the `MenuBarExtra` label.
///
/// Mechanism: the label is an `Image(nsImage:)` of a cached template image per quantised `MenuBarMeterFace`; the face
/// lives in an `@Observable` driver updated by a main-run-loop `Timer` (`.common` modes, so it keeps running while a
/// menu tracks). On macOS 26 a SwiftUI `MenuBarExtra` label re-renders into the status item when that observed value
/// changes; setting `NSStatusBarButton.image` directly does not show (the visible item is a replicant SwiftUI updates).
public struct MenuBarIconView: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var driver = MenuBarMeterDriver()

    public init(model: AppModel) { self.model = model }

    private var kind: MenuBarIconKind {
        MenuBarIconKind.make(phase: model.engineStatus.phase, bypassed: model.engineStatus.bypassed,
                             safeMode: model.safeMode,
                             reduceMotion: reduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    public var body: some View {
        let k = kind
        MenuBarMeterIcon(face: k.animates ? driver.face : .still(k))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("MonitorPower")
            .accessibilityValue(k.accessibilityValue)
            .onAppear { start(k) }
            .onChange(of: k) { _, new in start(new) }
            .onDisappear { driver.stop() }
    }

    private func start(_ k: MenuBarIconKind) {
        driver.run(k) { [model] in
            let s = model.liveEngineStatus()
            guard s.isRunning else { return nil }
            return MenuBarMeterDriver.Reading(rmsDBFS: s.outputRMSDBFS, peakDBFS: s.outputPeakDBFS,
                                              limitedFrames: s.limitedFrames)
        }
    }
}

/// Draws one face: the warning symbol for `.failed`, the cached VU template image otherwise.
struct MenuBarMeterIcon: View {
    let face: MenuBarMeterFace

    var body: some View {
        if face.kind == .failed {
            Image(systemName: "exclamationmark.triangle")
        } else {
            Image(nsImage: MenuBarMeterRenderer.image(for: face))
        }
    }
}

/// Runs the meter while the kind is `.metering`: 12 fps while the needle moves, a 2 Hz level probe (no redraws)
/// while it rests at the left stop with silent output, no timer at all in every other state.
@MainActor @Observable
final class MenuBarMeterDriver {
    struct Reading: Equatable, Sendable {
        var rmsDBFS: Double?
        var peakDBFS: Double?
        var limitedFrames: Int?
    }

    /// The face to draw; only assigned when it changes, so an unchanged face never re-renders the label.
    private(set) var face = MenuBarMeterFace.still(.metering)

    @ObservationIgnored private var meter = MenuBarMeterModel()
    @ObservationIgnored private var kind: MenuBarIconKind?
    @ObservationIgnored private var read: (@MainActor () -> Reading?)?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var timerInterval: TimeInterval = 0
    @ObservationIgnored private var lastTick: TimeInterval = 0
    /// Ticks run (for tests / measurements).
    @ObservationIgnored private(set) var ticks = 0

    init() {}

    /// Switch to `kind`; `read` supplies the engine's levels (nil = not running).
    func run(_ kind: MenuBarIconKind, read: @escaping @MainActor () -> Reading?) {
        guard kind != self.kind else { return }
        self.kind = kind
        self.read = read
        meter = MenuBarMeterModel()
        set(.still(kind))
        if kind.animates { schedule(1 / MenuBarMeterModel.framesPerSecond) } else { stopTimer() }
    }

    func stop() {
        stopTimer()
        kind = nil
    }

    var isTimerRunning: Bool { timer != nil }
    var isProbing: Bool { timer != nil && timerInterval > 1 / MenuBarMeterModel.framesPerSecond }

    /// One step (the timer calls this; tests call it with an explicit time).
    func tick(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard kind == .metering else { stopTimer(); return }
        ticks += 1
        let dt = lastTick == 0 ? 1 / MenuBarMeterModel.framesPerSecond : now - lastTick
        lastTick = now
        let r = read?() ?? Reading()
        meter.advance(rmsDBFS: r.rmsDBFS, peakDBFS: r.peakDBFS, limitedFrames: r.limitedFrames, dt: dt)
        set(meter.face)
        let resting = meter.isAtRest(rmsDBFS: r.rmsDBFS)
        let fast = 1 / MenuBarMeterModel.framesPerSecond, slow = 1 / MenuBarMeterModel.restProbePerSecond
        if resting, timerInterval != slow { schedule(slow) } else if !resting, timerInterval != fast { schedule(fast) }
    }

    private func set(_ f: MenuBarMeterFace) { if f != face { face = f } }

    private func schedule(_ interval: TimeInterval) {
        stopTimer()
        timerInterval = interval
        lastTick = ProcessInfo.processInfo.systemUptime
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = interval * 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        timerInterval = 0
        lastTick = 0
    }
}

/// Template images of the dial, 22 × 16 pt, drawn by handler (crisp at any backing scale) and cached per face.
/// (A variant inside a thin rounded meter-face outline was tried and dropped: at 1x the outline dominated and the
/// dial had to shrink to fit the peak tick.)
@MainActor
enum MenuBarMeterRenderer {
    static let size = CGSize(width: 22, height: 16)

    private static var cache: [MenuBarMeterFace: NSImage] = [:]
    private static let cacheLimit = 512

    static func image(for face: MenuBarMeterFace) -> NSImage {
        if let img = cache[face] { return img }
        let img = NSImage(size: size, flipped: false) { _ in
            draw(face)
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "MonitorPower"
        if cache.count >= cacheLimit { cache.removeAll(keepingCapacity: true) }
        cache[face] = img
        return img
    }

    /// Dial geometry (points, origin bottom-left): pivot at the bottom centre, scale arc of radius `radius`.
    static let pivot = CGPoint(x: 11, y: 1.5)
    static let radius: CGFloat = 10.5

    /// Point at `r` from the pivot along the needle angle `deg` (degrees from vertical, + = right).
    static func point(_ deg: Double, _ r: CGFloat) -> CGPoint {
        let a = deg * .pi / 180
        return CGPoint(x: pivot.x + r * CGFloat(sin(a)), y: pivot.y + r * CGFloat(cos(a)))
    }

    /// Draws `face` into the current graphics context (black; the image is a template).
    static func draw(_ face: MenuBarMeterFace) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let R = radius
        let dialAlpha: CGFloat = (face.kind == .bypassed || face.kind == .safeMode) ? 0.4 : 1
        let dial = NSColor.black.withAlphaComponent(dialAlpha).cgColor, ink = NSColor.black.cgColor
        let half = VUScale.halfSweepDegrees

        func arc(_ from: Double, _ to: Double, radius: CGFloat, width: CGFloat) {
            ctx.setLineWidth(width)
            // CG angles: radians from +x, counter-clockwise; needle angles: degrees from vertical, clockwise.
            ctx.addArc(center: pivot, radius: radius, startAngle: CGFloat((90 - from) * .pi / 180),
                       endAngle: CGFloat((90 - to) * .pi / 180), clockwise: true)
            ctx.strokePath()
        }

        // Dial: scale arc, heavy "red zone" from 0 VU to the right stop, ticks at −10, −5, 0 and +3 VU.
        ctx.setStrokeColor(dial)
        ctx.setFillColor(dial)
        ctx.setLineCap(.round)
        arc(-half, half, radius: R, width: 1)
        ctx.setLineCap(.butt)
        arc(VUScale.angle(position: VUScale.redZoneStart), half, radius: R - 0.75, width: 2.5)
        ctx.setLineCap(.round)
        ctx.setLineWidth(1)
        for vu in VUScale.tickVUs {
            let a = VUScale.angle(position: VUScale.position(vu: vu))
            ctx.move(to: point(a, R - 2.25))
            ctx.addLine(to: point(a, R))
        }
        ctx.strokePath()

        // Peak-hold tick just outside the arc.
        if let a = face.peakAngle {
            ctx.setStrokeColor(ink)
            ctx.setLineWidth(1.5)
            ctx.move(to: point(a, R + 1.1))
            ctx.addLine(to: point(a, R + 2.6))
            ctx.strokePath()
        }

        // Needle and pivot.
        if let a = face.needleAngle {
            ctx.setStrokeColor(dial)
            ctx.setLineWidth(1.25)
            ctx.move(to: pivot)
            ctx.addLine(to: point(a, R + 0.5))
            ctx.strokePath()
        }
        ctx.fillEllipse(in: CGRect(x: pivot.x - 1.5, y: pivot.y - 1.5, width: 3, height: 3))

        // Peak lamp, top-right corner.
        if face.lamp {
            ctx.setFillColor(ink)
            ctx.fillEllipse(in: CGRect(x: 18.75, y: 12.75, width: 3, height: 3))
        }

        // Bypassed: struck through, with a clear gap either side of the stroke.
        if face.kind == .bypassed {
            let a = CGPoint(x: 3, y: 1), b = CGPoint(x: 19, y: 15)
            ctx.setBlendMode(.clear)
            ctx.setLineWidth(3.25)
            ctx.move(to: a); ctx.addLine(to: b); ctx.strokePath()
            ctx.setBlendMode(.normal)
            ctx.setStrokeColor(ink)
            ctx.setLineWidth(1.25)
            ctx.move(to: a); ctx.addLine(to: b); ctx.strokePath()
        }
    }
}
