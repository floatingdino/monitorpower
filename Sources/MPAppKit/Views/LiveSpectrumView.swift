import AppKit
import MPEngine
import SwiftUI

/// Where the live views get their data: the engine's status and output spectrum (polled on a timeline) and whether the
/// engine runs (read in `body`, so an observed model re-renders when it starts or stops). `AppModel` in the app,
/// fixed data in previews.
@MainActor
struct LiveMonitorSource {
    /// Observed running state (read in `body`).
    var isRunning: () -> Bool
    /// Current engine status, polled per frame (not observed).
    var status: () -> EngineStatus
    /// Current output spectrum at the given bands per octave, polled per frame.
    var spectrum: (Int) -> SpectrumSnapshot?
    /// Target curve to overlay (level-aligned by the view), read in `body`.
    var reference: () -> PlotTrace?

    init(isRunning: @escaping () -> Bool, status: @escaping () -> EngineStatus,
         spectrum: @escaping (Int) -> SpectrumSnapshot?, reference: @escaping () -> PlotTrace? = { nil }) {
        self.isRunning = isRunning; self.status = status; self.spectrum = spectrum; self.reference = reference
    }

    init(model: AppModel, showsTarget: Bool) {
        self.init(isRunning: { model.engineStatus.isRunning },
                  status: { model.liveEngineStatus() },
                  spectrum: { model.liveOutputSpectrum(bandsPerOctave: $0) },
                  reference: { showsTarget ? model.activePlot?.target : nil })
    }
}

/// Live spectrum (RTA) of the corrected output — what is going to the speakers (T56).
///
/// Log frequency 20 Hz–20 kHz, 1/6-octave bands (1/12 when large) drawn as one smooth filled curve in the "corrected"
/// colour with fast-attack / slow-release ballistics and a faint peak-hold line (`SpectrumBallistics`); optionally the
/// active profile's target, level-aligned to the music over 200 Hz–2 kHz, as a faint dashed reference. Drawn with
/// `Canvas` on a `TimelineView(.animation)` at ≤ 30 fps that pauses while the view is off screen or the engine is not
/// running (then it shows an "Output idle" plot). With Reduce Motion it refreshes once a second without ballistics.
///
/// Drop-in: `LiveSpectrumView(model: appModel)` (Options window) or `LiveSpectrumView(model: appModel, compact: true)`
/// (menu-bar popover, about 340 × 90 pt). It polls `AppModel.liveOutputSpectrum` only while visible.
public struct LiveSpectrumView: View {
    let source: LiveMonitorSource
    public var compact: Bool

    @State private var ballistics: SpectrumBallistics
    @State private var visible = false
    @State private var alignment = SpectrumAlignment()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    /// - Parameters:
    ///   - compact: popover size (no dB labels, sparse grid, 1/6-octave bands).
    ///   - showsTarget: overlay the active profile's target curve (faint, dashed).
    public init(model: AppModel, compact: Bool = false, showsTarget: Bool = true) {
        self.init(source: LiveMonitorSource(model: model, showsTarget: showsTarget), compact: compact)
    }

    init(source: LiveMonitorSource, compact: Bool, ballistics: SpectrumBallistics? = nil) {
        self.source = source
        self.compact = compact
        _ballistics = State(initialValue: ballistics ?? SpectrumBallistics())
    }

    private var bandsPerOctave: Int { compact ? 6 : 12 }

    public var body: some View {
        let running = source.isRunning()
        let reference = source.reference()
        let highContrast = contrast == .increased
        TimelineView(.animation(minimumInterval: reduceMotion ? 1 : 1.0 / 30, paused: !visible || !running)) { tl in
            let snapshot = running ? source.spectrum(bandsPerOctave) : nil
            let b = ballistics.update(snapshot, at: tl.date, animated: !reduceMotion)
            let frame = SpectrumFrame(frequencies: b.frequencies, levels: b.levels, peaks: b.peaks, running: running)
            // Same eased alignment as the plot overlay, applied the other way round (target onto the music).
            let goal = reference.flatMap { SpectrumAlignment.levelOffset(frequencies: b.frequencies, levels: b.levels, reference: $0.points) }
            let offset = alignment.update(toward: goal, at: tl.date)
            Canvas { ctx, size in
                SpectrumDrawing(compact: compact, highContrast: highContrast, reference: reference,
                                referenceOffset: goal == nil ? nil : offset.map { -$0 })
                    .draw(frame, in: &ctx, size: size)
            }
            .accessibilityElement()
            .accessibilityLabel("Live spectrum of the corrected output")
            .accessibilityValue(frame.summary)
        }
        .frame(minHeight: compact ? 64 : 160)
        .onAppear { visible = true }
        .onDisappear { visible = false; ballistics.reset(); alignment.reset() }
        .help("Live spectrum of what is playing through the correction (1/\(bandsPerOctave)-octave bands)")
    }
}

/// One frame of a live spectrum as drawn.
struct SpectrumFrame {
    var frequencies: [Double]
    var levels: [Double]
    var peaks: [Double]
    var running: Bool

    /// VoiceOver value: running state and the loudest region.
    var summary: String {
        guard running else { return "Output idle" }
        guard let i = levels.indices.max(by: { levels[$0] < levels[$1] }), levels[i] > -95 else { return "Silent" }
        return "Loudest around \(PlotSummary.hz(frequencies[i])), \(Fmt.db(levels[i], decimals: 0, unit: " dBFS"))"
    }
}

/// Draws a spectrum frame into a `Canvas` (shared by the RTA and the output monitor).
struct SpectrumDrawing {
    var compact: Bool
    var highContrast: Bool
    var reference: PlotTrace?
    /// dB added to the reference to put it on the music (`-SpectrumAlignment.offset`); nil: not drawn.
    var referenceOffset: Double? = nil

    /// dB shown, top to bottom.
    var range: ClosedRange<Double> { compact ? -78 ... 0 : -90 ... 0 }

    static let fMin = 20.0, fMax = 20_000.0
    /// The live spectrum's colour (shared with the plot overlay, `LiveSpectrumStyle`).
    static var accent: Color { LiveSpectrumStyle.color }
    static var fill: Color { LiveSpectrumStyle.color }

    func draw(_ frame: SpectrumFrame, in ctx: inout GraphicsContext, size: CGSize) {
        let labelRight: CGFloat = compact ? 0 : 30
        let labelBottom: CGFloat = compact ? 0 : 15
        let well = CGRect(x: 0, y: 0, width: max(1, size.width - labelRight), height: max(1, size.height - labelBottom))
        let shape = Path(roundedRect: well, cornerRadius: compact ? 6 : 7, style: .continuous)
        ctx.fill(shape, with: .color(ChartChrome.plotWell(highContrast)))

        var plot = ctx
        plot.clip(to: shape)
        drawGrid(in: &plot, rect: well)
        if frame.running, frame.levels.count > 1 {
            drawReference(frame, in: &plot, rect: well)
            drawCurve(frame, in: &plot, rect: well)
        } else {
            let t = Text(frame.running ? "Silence" : "Output idle")
                .font(.system(size: compact ? 10 : 12, weight: .medium)).foregroundStyle(.tertiary)
            plot.draw(t, at: CGPoint(x: well.midX, y: well.midY), anchor: .center)
        }
        ctx.stroke(shape, with: .color(ChartChrome.wellBorder(highContrast)), lineWidth: 0.5)
        drawLabels(in: &ctx, rect: well, size: size)
    }

    func x(_ f: Double, _ r: CGRect) -> CGFloat {
        r.minX + FrequencyAxis.position(of: f, domain: Self.fMin...Self.fMax) * r.width
    }

    func y(_ db: Double, _ r: CGRect) -> CGFloat {
        let t = (min(max(db, range.lowerBound - 6), range.upperBound) - range.lowerBound) / (range.upperBound - range.lowerBound)
        return r.maxY - CGFloat(t) * r.height
    }

    private var gridLevels: [Double] {
        let step = compact ? 24.0 : 12.0
        return stride(from: range.upperBound - step, to: range.lowerBound + 1, by: -step).map { $0 }
    }

    private func drawGrid(in ctx: inout GraphicsContext, rect r: CGRect) {
        // T74: the shared log-frequency grid (fine lines at 2–9 × 10ⁿ, stronger decades).
        for g in FrequencyAxis.gridlines(domain: Self.fMin...Self.fMax) {
            var p = Path()
            let gx = x(g.frequency, r).rounded() + 0.25
            p.move(to: CGPoint(x: gx, y: r.minY)); p.addLine(to: CGPoint(x: gx, y: r.maxY))
            ctx.stroke(p, with: .color(ChartChrome.color(of: g, highContrast)), lineWidth: 0.5)
        }
        for d in gridLevels {
            var p = Path()
            let gy = y(d, r).rounded() + 0.25
            p.move(to: CGPoint(x: r.minX, y: gy)); p.addLine(to: CGPoint(x: r.maxX, y: gy))
            ctx.stroke(p, with: .color(ChartChrome.gridMinor(highContrast)), lineWidth: 0.5)
        }
    }

    private func drawLabels(in ctx: inout GraphicsContext, rect r: CGRect, size: CGSize) {
        let font = Font.system(size: compact ? 8.5 : 9.5).monospacedDigit()
        // T74: the labels that fit the width (`FrequencyAxis`), the edge ones inside the plot. Compact: the decades
        // only, inside the plot's bottom edge (there is no label row).
        let domain = Self.fMin...Self.fMax
        if compact {
            for f in [100.0, 1000, 10_000] {
                let t = Text(Fmt.axisHz(f)).font(font).foregroundStyle(.tertiary)
                ctx.draw(t, at: CGPoint(x: x(f, r) + 3, y: r.maxY - 3), anchor: .bottomLeading)
            }
            return
        }
        for f in FrequencyAxis.labels(domain: domain, width: r.width, labelWidth: ChartChrome.frequencyLabelWidth) {
            let t = Text(Fmt.axisHz(f)).font(font).foregroundStyle(.secondary)
            let anchor: UnitPoint
            switch FrequencyAxis.alignment(of: f, domain: domain) {
            case .leading: anchor = .topLeading
            case .trailing: anchor = .topTrailing
            case .center: anchor = .top
            }
            ctx.draw(t, at: CGPoint(x: x(f, r), y: r.maxY + 3), anchor: anchor)
        }
        for d in gridLevels + [range.upperBound] {
            let t = Text(ResponsePlotView.axisDB(d)).font(font).foregroundStyle(.secondary)
            ctx.draw(t, at: CGPoint(x: size.width - 2, y: min(max(y(d, r), r.minY + 6), r.maxY - 6)), anchor: .trailing)
        }
        let unit = Text("dBFS").font(.system(size: 8.5)).foregroundStyle(.tertiary)
        ctx.draw(unit, at: CGPoint(x: size.width - 2, y: r.maxY + 3), anchor: .topTrailing)
    }

    /// Catmull–Rom spline through the points, as cubic Béziers (continues `path`).
    static func addSmoothCurve(_ pts: [CGPoint], to path: inout Path, moveToFirst: Bool) {
        guard let first = pts.first else { return }
        if moveToFirst { path.move(to: first) } else { path.addLine(to: first) }
        guard pts.count > 1 else { return }
        for i in 0..<(pts.count - 1) {
            let p0 = pts[max(0, i - 1)], p1 = pts[i], p2 = pts[i + 1], p3 = pts[min(pts.count - 1, i + 2)]
            let c1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
            let c2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
            path.addCurve(to: p2, control1: c1, control2: c2)
        }
    }

    private func points(_ f: [Double], _ v: [Double], _ r: CGRect) -> [CGPoint] {
        var pts = zip(f, v).map { CGPoint(x: x($0, r), y: y($1, r)) }
        // Hold the end bands out to the plot's edges.
        if let a = pts.first, a.x > r.minX { pts.insert(CGPoint(x: r.minX - 1, y: a.y), at: 0) }
        if let z = pts.last, z.x < r.maxX { pts.append(CGPoint(x: r.maxX + 1, y: z.y)) }
        return pts
    }

    private func drawCurve(_ frame: SpectrumFrame, in ctx: inout GraphicsContext, rect r: CGRect) {
        let accent = Self.accent
        let pts = points(frame.frequencies, frame.levels, r)
        var line = Path()
        Self.addSmoothCurve(pts, to: &line, moveToFirst: true)
        var fill = line
        fill.addLine(to: CGPoint(x: r.maxX + 1, y: r.maxY + 1))
        fill.addLine(to: CGPoint(x: r.minX - 1, y: r.maxY + 1))
        fill.closeSubpath()
        let top = pts.map(\.y).min() ?? r.minY
        let glow = Self.fill
        ctx.fill(fill, with: .linearGradient(
            Gradient(stops: [.init(color: glow.opacity(highContrast ? 0.5 : 0.34), location: 0),
                             .init(color: glow.opacity(0.12), location: 0.45),
                             .init(color: glow.opacity(0.02), location: 1)]),
            startPoint: CGPoint(x: r.midX, y: top), endPoint: CGPoint(x: r.midX, y: r.maxY)))
        // Peak hold: a hairline above the curve.
        if frame.peaks.count == frame.levels.count {
            var peak = Path()
            Self.addSmoothCurve(points(frame.frequencies, frame.peaks, r), to: &peak, moveToFirst: true)
            ctx.stroke(peak, with: .color(Color.primary.opacity(highContrast ? 0.5 : 0.26)),
                       style: StrokeStyle(lineWidth: compact ? 0.8 : 1, lineCap: .round, lineJoin: .round))
        }
        ctx.stroke(line, with: .color(accent), style: StrokeStyle(lineWidth: compact ? 1.3 : 1.6, lineCap: .round, lineJoin: .round))
    }

    /// The target curve shifted so its 200 Hz–2 kHz mean matches the spectrum's there (eased, `SpectrumAlignment`).
    private func drawReference(_ frame: SpectrumFrame, in ctx: inout GraphicsContext, rect r: CGRect) {
        guard let ref = reference, ref.points.count > 1, let offset = referenceOffset else { return }
        var p = Path()
        let pts = ref.points.map { CGPoint(x: x($0.frequency, r), y: y($0.db + offset, r)) }
        Self.addSmoothCurve(pts, to: &p, moveToFirst: true)
        ctx.stroke(p, with: .color(SeriesStyle.default(for: .target).color.opacity(highContrast ? 0.9 : 0.6)),
                   style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [4, 3]))
    }
}
