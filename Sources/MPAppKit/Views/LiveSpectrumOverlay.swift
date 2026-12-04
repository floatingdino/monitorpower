import MPEngine
import SwiftUI

/// The live output spectrum as an optional layer of a `ResponsePlotView` (T56): pass
/// `ResponsePlotView(model:compact:liveSpectrum: LiveSpectrumFeed(model: appModel))`.
public struct LiveSpectrumFeed {
    let source: LiveMonitorSource

    /// Polls `model.liveOutputSpectrum` while the plot is visible and the engine runs.
    @MainActor
    public init(model: AppModel) { source = LiveMonitorSource(model: model, showsTarget: false) }

    init(source: LiveMonitorSource) { self.source = source }
}

/// Colours of the live spectrum, shared by the plot overlay and the standalone RTA so both read the same.
enum LiveSpectrumStyle {
    /// A neutral grey (no hue), so neither the corrected (hero) green nor the measured blue is confused with it.
    static var color: Color {
        ChartChrome.dynamic(light: NSColor(srgbRed: 0.42, green: 0.43, blue: 0.46, alpha: 1),
                            dark: NSColor(srgbRed: 0.78, green: 0.79, blue: 0.82, alpha: 1))
    }
}

/// The animated spectrum layer drawn behind a response plot's curves (its own `TimelineView` + `Canvas`, so the chart
/// itself is not redrawn per frame). Level view: the spectrum shifted onto the plot's dB scale so its 200 Hz–2 kHz
/// mean sits on the target's (`SpectrumAlignment`, eased over 2.5 s). Hidden from VoiceOver; absent while the engine
/// is stopped, the output is silent, or Reduce Motion is on.
struct LiveSpectrumOverlay: View {
    let source: LiveMonitorSource
    /// The plot as drawn (dB range, target or 0 dB line in a difference view).
    let plot: PlotModel
    let compact: Bool

    @State private var ballistics = SpectrumBallistics()
    @State private var alignment = SpectrumAlignment()
    @State private var visible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let running = source.isRunning()
        let active = running && !reduceMotion
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !visible || !active)) { tl in
            let snap = active ? source.spectrum(6) : nil
            let b = ballistics.update(snap, at: tl.date)
            let layer = active ? Self.layer(frequencies: b.frequencies, levels: b.levels, peaks: b.peaks, plot: plot,
                                             alignment: alignment, at: tl.date) : nil
            Canvas { ctx, size in
                guard let layer else { return }
                draw(layer, in: &ctx, rect: CGRect(origin: .zero, size: size))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { visible = true }
        .onDisappear { visible = false; ballistics.reset(); alignment.reset() }
    }

    /// Curve and peak-hold values on the plot's dB scale, or nil (silent / no target).
    struct Layer: Equatable {
        var frequencies: [Double]
        var levels: [Double]
        var peaks: [Double]
    }

    /// Maps a spectrum frame onto `plot`: level view → shifted by the eased offset onto the target; difference view
    /// → music minus target (smoothed), centred on 0 over 200 Hz–2 kHz.
    static func layer(frequencies: [Double], levels: [Double], peaks: [Double], plot: PlotModel,
                      alignment: SpectrumAlignment, at date: Date) -> Layer? {
        guard let target = plot.target, frequencies.count > 1 else { return nil }
        if plot.isDeviation {
            // The drawn target is the 0 line; compare with the level target the deviation was taken from.
            guard let ref = plot.deviationReference else { return nil }
            let rel = SpectrumAlignment.relativeToTarget(frequencies: frequencies, levels: levels, reference: ref)
            let relPeak = SpectrumAlignment.relativeToTarget(frequencies: frequencies, levels: peaks, reference: ref)
            let zero = target.points
            let goal = SpectrumAlignment.levelOffset(frequencies: frequencies, levels: levels, reference: ref)
                .flatMap { _ in SpectrumAlignment.levelOffset(frequencies: rel.frequencies, levels: rel.levels, reference: zero) }
            guard let o = alignment.update(toward: goal, at: date), goal != nil else { return nil }
            return Layer(frequencies: rel.frequencies, levels: rel.levels.map { $0 + o }, peaks: relPeak.levels.map { $0 + o })
        }
        let goal = SpectrumAlignment.levelOffset(frequencies: frequencies, levels: levels, reference: target.points)
        guard let o = alignment.update(toward: goal, at: date), goal != nil else { return nil }
        return Layer(frequencies: frequencies, levels: levels.map { $0 + o }, peaks: peaks.map { $0 + o })
    }

    private func draw(_ l: Layer, in ctx: inout GraphicsContext, rect r: CGRect) {
        let range = plot.dbRange
        let hc = contrast == .increased
        let mapping = PlotMapping(rect: r, dbRange: range)
        func x(_ f: Double) -> CGFloat { mapping.x(f) }
        func y(_ d: Double) -> CGFloat {
            let t = (min(max(d, range.lowerBound - 30), range.upperBound + 30) - range.lowerBound) / (range.upperBound - range.lowerBound)
            return r.maxY - CGFloat(t) * r.height
        }
        func pts(_ v: [Double]) -> [CGPoint] {
            var p = zip(l.frequencies, v).map { CGPoint(x: x($0), y: y($1)) }
            if let a = p.first, a.x > r.minX { p.insert(CGPoint(x: r.minX - 1, y: a.y), at: 0) }
            if let z = p.last, z.x < r.maxX { p.append(CGPoint(x: r.maxX + 1, y: z.y)) }
            return p
        }
        var c = ctx
        c.clip(to: Path(roundedRect: r, cornerRadius: 5, style: .continuous))
        let color = LiveSpectrumStyle.color
        var line = Path()
        let curve = pts(l.levels)
        SpectrumDrawing.addSmoothCurve(curve, to: &line, moveToFirst: true)
        var fill = line
        fill.addLine(to: CGPoint(x: r.maxX + 1, y: r.maxY + 1))
        fill.addLine(to: CGPoint(x: r.minX - 1, y: r.maxY + 1))
        fill.closeSubpath()
        let top = max(r.minY, curve.map(\.y).min() ?? r.minY)
        c.fill(fill, with: .linearGradient(
            Gradient(stops: [.init(color: color.opacity(hc ? 0.32 : 0.22), location: 0),
                             .init(color: color.opacity(0.06), location: 0.6),
                             .init(color: color.opacity(0.02), location: 1)]),
            startPoint: CGPoint(x: r.midX, y: top), endPoint: CGPoint(x: r.midX, y: r.maxY)))
        var peak = Path()
        SpectrumDrawing.addSmoothCurve(pts(l.peaks), to: &peak, moveToFirst: true)
        c.stroke(peak, with: .color(color.opacity(hc ? 0.45 : 0.22)), style: StrokeStyle(lineWidth: 0.7, lineCap: .round, dash: [1.5, 2]))
        c.stroke(line, with: .color(color.opacity(hc ? 0.7 : 0.38)), style: StrokeStyle(lineWidth: compact ? 0.8 : 1, lineCap: .round, lineJoin: .round))
    }
}
