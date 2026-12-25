import AppKit
import SwiftUI

/// The menu-bar icon (T60, T76): a small analog meter while the correction runs (needle = true peak of the corrected
/// output in dBTP with peak-meter ballistics, tick outside the arc = integrated loudness LUFS-I, peak lamp), static
/// icons otherwise. Use as the `MenuBarExtra` label.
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
        // T72: one view type for every state (always an `Image(nsImage:)` of the same 22 × 16 pt size), and the face
        // always comes from the driver, which owns the state → face mapping (including the restart grace period).
        Image(nsImage: MenuBarMeterRenderer.image(for: driver.face))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Roomtone")
            .accessibilityValue(k.accessibilityValue)
            .onAppear { start(k) }
            .onChange(of: k) { _, new in start(new) }
            .onDisappear { driver.stop() }
    }

    private func start(_ k: MenuBarIconKind) {
        driver.run(k) { [model] in
            let s = model.liveEngineStatus()
            guard s.isRunning else { return nil }
            // T76: true peak (sample peak from engines without it) and LUFS-I.
            return MenuBarMeterDriver.Reading(truePeakDB: s.outputTruePeakDBTP ?? s.outputPeakDBFS,
                                              integratedLUFS: s.outputLoudness?.integratedLUFS, limitedFrames: s.limitedFrames)
        }
    }
}

/// Owns the displayed face for every state. While the kind is `.metering` it runs the meter: 30 fps while the needle
/// moves, a 10 Hz level probe while it rests (no redraws unless the LUFS-I tick steps), no timer in every other state.
///
/// A restart of the running engine (device or format change: phase `.starting` / `.waitingForDevice` for a moment)
/// keeps the meter on screen with the needle falling, for up to `restartGraceSeconds`, instead of swapping to the
/// needle-less "waiting" dial and back (T72: that read as the meter disappearing).
@MainActor @Observable
final class MenuBarMeterDriver {
    struct Reading: Equatable, Sendable {
        /// Needle: true peak, dBTP (or sample peak, dBFS).
        var truePeakDB: Double?
        /// Tick: LUFS-I (nil = none yet).
        var integratedLUFS: Double?
        var limitedFrames: Int?
    }

    /// How long a running meter stays up while the engine restarts.
    static let restartGraceSeconds = 3.0

    /// The face to draw; only assigned when it changes, so an unchanged face never re-renders the label.
    private(set) var face = MenuBarMeterFace.still(.waiting)

    @ObservationIgnored private var meter = MenuBarMeterModel()
    /// The kind on screen (nil = stopped).
    @ObservationIgnored private(set) var kind: MenuBarIconKind?
    /// A `.waiting` kind held back by the restart grace, and when it arrived.
    @ObservationIgnored private var pending: (kind: MenuBarIconKind, since: TimeInterval)?
    @ObservationIgnored private var read: (@MainActor () -> Reading?)?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var timerInterval: TimeInterval = 0
    @ObservationIgnored private var lastTick: TimeInterval = 0
    /// Ticks run and faces published (for tests / measurements).
    @ObservationIgnored private(set) var ticks = 0
    @ObservationIgnored private(set) var faceChanges = 0

    init() {}

    /// Switch to `kind`; `read` supplies the engine's levels (nil = not running).
    func run(_ kind: MenuBarIconKind, now: TimeInterval = ProcessInfo.processInfo.systemUptime,
             read: @escaping @MainActor () -> Reading?) {
        self.read = read
        if kind == self.kind { pending = nil; return }   // back to running within the grace: keep the needle's state
        if self.kind == .metering, kind == .waiting {
            if pending == nil { pending = (kind, now) }
            if timer == nil { schedule(1 / MenuBarMeterModel.framesPerSecond) }
            return
        }
        apply(kind)
    }

    func stop() {
        stopTimer()
        kind = nil
        pending = nil
    }

    var isTimerRunning: Bool { timer != nil }
    var isProbing: Bool { timer != nil && timerInterval > 1 / MenuBarMeterModel.framesPerSecond }
    var isInRestartGrace: Bool { pending != nil }

    /// One step (the timer calls this; tests call it with an explicit time).
    func tick(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard kind == .metering else { stopTimer(); return }
        if let p = pending, now - p.since >= Self.restartGraceSeconds { apply(p.kind); return }
        ticks += 1
        let dt = lastTick == 0 ? 1 / MenuBarMeterModel.framesPerSecond : now - lastTick
        lastTick = now
        // During the restart grace the needle falls and the LUFS-I tick stays where it was.
        let r = pending == nil ? (read?() ?? Reading()) : Reading(integratedLUFS: meter.integratedLUFS)
        meter.advance(truePeakDB: r.truePeakDB, integratedLUFS: r.integratedLUFS, limitedFrames: r.limitedFrames, dt: dt)
        set(meter.face)
        let resting = meter.isAtRest(truePeakDB: r.truePeakDB)
        let fast = 1 / MenuBarMeterModel.framesPerSecond, slow = 1 / MenuBarMeterModel.restProbePerSecond
        if resting, timerInterval != slow { schedule(slow) } else if !resting, timerInterval != fast { schedule(fast) }
    }

    private func apply(_ kind: MenuBarIconKind) {
        self.kind = kind
        pending = nil
        meter = MenuBarMeterModel()
        set(.still(kind))
        if kind.animates { schedule(1 / MenuBarMeterModel.framesPerSecond) } else { stopTimer() }
    }

    private func set(_ f: MenuBarMeterFace) {
        if f != face { face = f; faceChanges += 1 }
    }

    private func schedule(_ interval: TimeInterval) {
        stopTimer()
        timerInterval = interval
        lastTick = ProcessInfo.processInfo.systemUptime
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Animation: 10 % (≤ 3.3 ms) so frames stay even; probe: 20 ms of coalescing slack (wake-up ≤ 120 ms).
        t.tolerance = interval < 0.05 ? interval * 0.1 : 0.02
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

/// Template images of the dial, 22 × 16 pt, cached per face (the quantised face is the render key, so an unchanged
/// face is never redrawn). Each image carries pre-rendered @1x and @2x bitmaps (T72: was a drawing-handler image,
/// whose handler runs in whatever context draws it and needs `NSGraphicsContext.current`; a bitmap is fixed pixels,
/// so what the tests check is what the menu bar shows). Every kind, `.failed` included, is the same size, so the
/// status item never changes width.
/// (A variant inside a thin rounded meter-face outline was tried and dropped: at 1x the outline dominated and the
/// dial had to shrink to fit the peak tick.)
@MainActor
enum MenuBarMeterRenderer {
    static let size = CGSize(width: 22, height: 16)

    private static var cache: [MenuBarMeterFace: NSImage] = [:]
    /// ≈ 7 KB per face, so at most ≈ 2 MB; programme material moves among a few dozen faces, and a redraw costs ≈ 40 µs.
    private static let cacheLimit = 256
    /// Images rendered (cache misses), for tests.
    private(set) static var renders = 0

    static func image(for face: MenuBarMeterFace) -> NSImage {
        if let img = cache[face] { return img }
        let img = NSImage(size: size)
        img.addRepresentation(bitmap(face, scale: 1))
        img.addRepresentation(bitmap(face, scale: 2))
        img.isTemplate = true
        img.accessibilityDescription = "Roomtone"
        if cache.count >= cacheLimit { cache.removeAll(keepingCapacity: true) }
        cache[face] = img
        renders += 1
        return img
    }

    /// `face` drawn into a bitmap at `scale` (1 or 2) pixels per point, black on clear.
    static func bitmap(_ face: MenuBarMeterFace, scale: Int) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale,
                                   pixelsHigh: Int(size.height) * scale, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                   bitsPerPixel: 0)!
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw(face)
        NSGraphicsContext.restoreGraphicsState()
        return rep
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
        if face.kind == .failed { drawWarning(ctx); return }
        let R = radius
        let dialAlpha: CGFloat = (face.kind == .bypassed || face.kind == .safeMode) ? 0.4 : 1
        let dial = NSColor.black.withAlphaComponent(dialAlpha).cgColor, ink = NSColor.black.cgColor
        let half = DialScale.halfSweepDegrees

        func arc(_ from: Double, _ to: Double, radius: CGFloat, width: CGFloat) {
            ctx.setLineWidth(width)
            // CG angles: radians from +x, counter-clockwise; needle angles: degrees from vertical, clockwise.
            ctx.addArc(center: pivot, radius: radius, startAngle: CGFloat((90 - from) * .pi / 180),
                       endAngle: CGFloat((90 - to) * .pi / 180), clockwise: true)
            ctx.strokePath()
        }

        // Dial: scale arc, heavy segment from −1 dBTP to the right stop (0 dBTP), ticks at −30, −20, −10 and −3 dB.
        ctx.setStrokeColor(dial)
        ctx.setFillColor(dial)
        ctx.setLineCap(.round)
        arc(-half, half, radius: R, width: 1)
        ctx.setLineCap(.butt)
        arc(DialScale.angle(position: DialScale.redZoneStart), half, radius: R - 0.75, width: 2.5)
        ctx.setLineCap(.round)
        ctx.setLineWidth(1)
        for db in DialScale.tickDBs {
            let a = DialScale.angle(position: DialScale.position(db: db))
            ctx.move(to: point(a, R - 2.25))
            ctx.addLine(to: point(a, R))
        }
        ctx.strokePath()

        // LUFS-I tick just outside the arc (T76).
        if let a = face.loudnessAngle {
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

    /// `.failed`: a warning triangle with an exclamation mark, drawn (not an SF Symbol) so it is the same size as
    /// the dial and cannot come back empty.
    static func drawWarning(_ ctx: CGContext) {
        ctx.setStrokeColor(NSColor.black.cgColor)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.setLineWidth(1.25)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: 11, y: 14.5))
        ctx.addLine(to: CGPoint(x: 18.5, y: 1.5))
        ctx.addLine(to: CGPoint(x: 3.5, y: 1.5))
        ctx.closePath()
        ctx.strokePath()
        ctx.setLineWidth(1.5)
        ctx.move(to: CGPoint(x: 11, y: 10))
        ctx.addLine(to: CGPoint(x: 11, y: 6))
        ctx.strokePath()
        ctx.fillEllipse(in: CGRect(x: 10.1, y: 3.2, width: 1.8, height: 1.8))
    }
}
