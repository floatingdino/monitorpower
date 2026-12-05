import Observation
import SwiftUI

/// The pointer position over a frequency plot (T74). A reference type held in `@State` so only the crosshair layer,
/// which reads `location`, re-renders as the mouse moves — the chart and its curves are not laid out again.
@Observable @MainActor
final class PlotHover {
    /// In the plot view's local coordinates; nil when the pointer is outside.
    var location: CGPoint?

    nonisolated init() {}

    func update(_ phase: HoverPhase) {
        switch phase {
        case .active(let p): location = p
        case .ended: location = nil
        }
    }
}

/// A curve whose value the crosshair reads out (and optionally marks with a dot).
struct CrosshairSeries {
    var label: String
    var color: Color
    var points: [PlotPoint]
    /// Snap a dot onto this curve under the cursor.
    var showsDot: Bool = false
    /// Drawn dashed on the plot (the readout's swatch follows).
    var dashed: Bool = false
}

/// Hover crosshair of a frequency plot (T74): a vertical and a horizontal hairline through the pointer, a dot on the
/// hero curve, and a small readout (frequency, the level under the pointer, the hero's and target's values there) that
/// stays inside the plot, flipping sides near the edges. Drawn as its own layer over the chart; never hit-testable,
/// hidden from VoiceOver (the chart's summary and Audio Graph already carry the data).
struct PlotCrosshairLayer: View {
    let hover: PlotHover
    /// Previews: a fixed pointer position used while the real pointer is outside.
    var fixed: CGPoint? = nil
    let mapping: PlotMapping
    let series: [CrosshairSeries]
    var compact: Bool

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if let p = hover.location ?? fixed, mapping.contains(p) {
            let f = mapping.frequency(atX: p.x)
            let values = series.compactMap { s in PlotCrosshair.value(of: s.points, at: f).map { (series: s, db: $0) } }
            let hc = contrast == .increased
            ZStack(alignment: .topLeading) {
                Canvas { ctx, _ in
                    let r = mapping.rect
                    let line = Color.primary.opacity(hc ? 0.6 : 0.38)
                    var v = Path(), h = Path()
                    let x = p.x.rounded() + 0.25, y = p.y.rounded() + 0.25
                    v.move(to: CGPoint(x: x, y: r.minY)); v.addLine(to: CGPoint(x: x, y: r.maxY))
                    h.move(to: CGPoint(x: r.minX, y: y)); h.addLine(to: CGPoint(x: r.maxX, y: y))
                    ctx.stroke(v, with: .color(line), lineWidth: 0.5)
                    ctx.stroke(h, with: .color(line.opacity(0.75)), style: StrokeStyle(lineWidth: 0.5, dash: [2, 2]))
                    for item in values where item.series.showsDot {
                        let d = min(max(item.db, mapping.dbRange.lowerBound), mapping.dbRange.upperBound)
                        let c = CGPoint(x: p.x, y: mapping.y(d))
                        let rad: CGFloat = compact ? 3 : 3.5
                        ctx.fill(Path(ellipseIn: CGRect(x: c.x - rad - 1.2, y: c.y - rad - 1.2, width: 2 * rad + 2.4, height: 2 * rad + 2.4)),
                                 with: .color(Color(nsColor: .windowBackgroundColor)))
                        ctx.fill(Path(ellipseIn: CGRect(x: c.x - rad, y: c.y - rad, width: 2 * rad, height: 2 * rad)), with: .color(item.series.color))
                    }
                }
                ReadoutPlacement(cursor: p, bounds: mapping.rect) {
                    readout(frequency: f, cursorDB: mapping.db(atY: p.y), values: values, highContrast: hc)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func readout(frequency f: Double, cursorDB: Double, values: [(series: CrosshairSeries, db: Double)],
                         highContrast: Bool) -> some View {
        let size: CGFloat = compact ? 9.5 : 10.5
        return VStack(alignment: .leading, spacing: compact ? 1 : 2) {
            HStack(spacing: 6) {
                Text(PlotCrosshair.frequencyText(f)).fontWeight(.semibold)
                Text(PlotCrosshair.levelText(cursorDB)).foregroundStyle(.secondary)
            }
            ForEach(Array(values.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 4) {
                    Path { p in p.move(to: CGPoint(x: 0, y: 3)); p.addLine(to: CGPoint(x: 10, y: 3)) }
                        .stroke(item.series.color, style: StrokeStyle(lineWidth: item.series.dashed ? 1.1 : 2, lineCap: .round,
                                                                      dash: item.series.dashed ? [3, 2] : []))
                        .frame(width: 10, height: 6)
                    Text(item.series.label).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(PlotCrosshair.levelText(item.db))
                }
            }
        }
        .font(.system(size: size).monospacedDigit())
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, compact ? 5 : 6).padding(.vertical, compact ? 3 : 4)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color(nsColor: .windowBackgroundColor).opacity(0.94)))
        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.primary.opacity(highContrast ? 0.35 : 0.14), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
    }
}

/// Places its one subview at `PlotCrosshair.readoutOrigin` for the subview's own size (synchronously, so previews
/// rendered with `ImageRenderer` place it too).
struct ReadoutPlacement: Layout {
    var cursor: CGPoint
    var bounds: CGRect

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in rect: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let v = subviews.first else { return }
        let s = v.sizeThatFits(.unspecified)
        let o = PlotCrosshair.readoutOrigin(cursor: cursor, size: s, in: bounds)
        v.place(at: CGPoint(x: rect.minX + o.x, y: rect.minY + o.y), anchor: .topLeading, proposal: ProposedViewSize(s))
    }
}
