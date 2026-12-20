import AppKit
import Charts
import RTFit
import SwiftUI

extension RGB {
    var color: Color { Color(red: r, green: g, blue: b) }
    var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }
}

extension SeriesStyle {
    /// The light or dark variant, resolved by the view's appearance.
    var color: Color {
        let l = light.nsColor, d = dark.nsColor
        return Color(nsColor: NSColor(name: nil) { ap in ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? d : l })
    }

    var stroke: StrokeStyle { StrokeStyle(lineWidth: lineWidth, lineCap: dash.isEmpty ? .butt : .round, dash: dash.map { CGFloat($0) }) }

    var symbol: BasicChartSymbolShape {
        switch marker {
        case .circle: return .circle
        case .square: return .square
        case .triangle: return .triangle
        case .diamond: return .diamond
        case .cross: return .cross
        case .pentagon: return .pentagon
        case .plus: return .plus
        case .asterisk: return .asterisk
        }
    }
}

extension TraceRole {
    /// Okabe–Ito based colour of the role's default style (colour-blind safe; light/dark variants).
    var color: Color { SeriesStyle.default(for: self).color }
    /// Dash pattern of the role's default style (every role has its own).
    var stroke: StrokeStyle { SeriesStyle.default(for: self).stroke }
}

/// Colours of chart chrome shared by the response plot, the live spectrum and the output meter (T56): a faint plot
/// "well", hairline grid lines (decades a little stronger) and quiet labels; stronger under Increase Contrast.
enum ChartChrome {
    static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { ap in ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light })
    }
    static func plotWell(_ highContrast: Bool) -> Color {
        dynamic(light: NSColor.black.withAlphaComponent(highContrast ? 0.05 : 0.028),
                dark: NSColor.white.withAlphaComponent(highContrast ? 0.07 : 0.04))
    }
    static func gridMinor(_ highContrast: Bool) -> Color {
        dynamic(light: NSColor.black.withAlphaComponent(highContrast ? 0.16 : 0.07),
                dark: NSColor.white.withAlphaComponent(highContrast ? 0.18 : 0.075))
    }
    /// T74: the 2–9 × 10ⁿ lines of the log-frequency axis (fainter than `gridMinor`, so the compact plot stays calm).
    static func gridFine(_ highContrast: Bool) -> Color {
        dynamic(light: NSColor.black.withAlphaComponent(highContrast ? 0.13 : 0.045),
                dark: NSColor.white.withAlphaComponent(highContrast ? 0.15 : 0.05))
    }
    static func gridMajor(_ highContrast: Bool) -> Color {
        dynamic(light: NSColor.black.withAlphaComponent(highContrast ? 0.3 : 0.14),
                dark: NSColor.white.withAlphaComponent(highContrast ? 0.32 : 0.15))
    }
    static func wellBorder(_ highContrast: Bool) -> Color {
        dynamic(light: NSColor.black.withAlphaComponent(highContrast ? 0.25 : 0.08),
                dark: NSColor.white.withAlphaComponent(highContrast ? 0.25 : 0.08))
    }
    /// Decades (100 Hz, 1 kHz, 10 kHz) get the stronger grid line.
    static func isDecade(_ f: Double) -> Bool { [100.0, 1000, 10_000].contains { abs($0 - f) < 0.5 } }
    static let axisFont = Font.system(size: 9.5, weight: .regular).monospacedDigit()
    static let axisNSFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)

    /// Width of an axis label in `axisFont`.
    static func axisLabelWidth(_ s: String) -> CGFloat {
        ceil((s as NSString).size(withAttributes: [.font: axisNSFont]).width)
    }

    /// Width of a frequency axis label ("20", "1k", "10k").
    static func frequencyLabelWidth(_ f: Double) -> CGFloat { axisLabelWidth(Fmt.axisHz(f)) }

    /// Grid line colour of a log-frequency axis line (decades stronger).
    static func color(of g: FrequencyAxis.Gridline, _ highContrast: Bool) -> Color {
        g.isMajor ? gridMajor(highContrast) : gridFine(highContrast)
    }
}

/// Log-frequency response plot (20 Hz–20 kHz).
///
/// Information design (T56): one *hero* curve (verified, else predicted — the corrected sound; `PlotModel.heroTrace`)
/// drawn strongest with the gap to the target filled; the target as a quiet dashed line inside a ±1 dB tolerance band;
/// other curves (measured, …) thinner and subdued. When the curves sit within a few dB of the target, the plot switches
/// (view mode Auto, or the "Level / vs Target" control) to a *difference* view: the target is the flat 0 dB line and
/// the y range tightens to ±3/6/10 dB, so a device that is already close to its target is still readable. Trusted
/// range and the regions left alone (T32/T51) are faint shading. Compact plots (menu bar) drop the controls and keep a
/// one-line legend.
///
/// Accessibility (T40): the chart is one VoiceOver element with a text summary (`PlotSummary`, of the level data) as
/// its value and an Audio Graph descriptor (`PlotAccessibility`). Each series keeps its own colour and dash pattern;
/// the hero is the only heavy solid line; with Differentiate Without Colour or Increase Contrast every series also
/// gets its sparse markers (staggered so overlapping curves stay apart) and the subdued curves are drawn at full
/// strength. Display smoothing and the view mode come from `PlotDisplayPreferences` in the environment (or local state).
public struct ResponsePlotView: View {
    public let model: PlotModel
    public var compact: Bool
    public var showLegend: Bool
    /// T56: live output spectrum drawn behind the curves (nil: none).
    public var liveSpectrum: LiveSpectrumFeed?
    /// Previews only: let the live overlay follow the view mode (to compare with the forced level view).
    var overlayAllowsDeviation = false
    /// Previews and tests (T74): draw the hover crosshair at this frequency and level, as if the pointer were there.
    var previewHover: (frequency: Double, db: Double)?
    /// HL3: a small tag at the end of the legend (the popover's "+ hearing"), with what VoiceOver appends to the
    /// chart's label. Set with `legendTag(_:accessibility:)`.
    var legendTag: (text: String, accessibility: String)?

    @Environment(PlotDisplayPreferences.self) private var preferences: PlotDisplayPreferences?
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var localSmoothing: DisplaySmoothing = .default
    @State private var localMode: PlotViewMode = .automatic
    /// Pointer position for the crosshair; only `PlotCrosshairLayer` reads it, so mouse moves don't re-lay-out the chart.
    @State private var hover = PlotHover()

    /// - Parameter liveSpectrum: draws the live output spectrum behind the curves, level-aligned to the target
    ///   (decorative; only on plots with a target). A plot with a live overlay stays in the level view
    ///   (`liveOverlayForcesLevel`).
    public init(model: PlotModel, compact: Bool = false, showLegend: Bool = true, liveSpectrum: LiveSpectrumFeed? = nil) {
        self.model = model; self.compact = compact; self.showLegend = showLegend; self.liveSpectrum = liveSpectrum
    }

    /// The live overlay keeps the plot in the level view: music only means something against the target's shape
    /// and level, and on a ±3 dB difference scale the music's own ±10 dB tonal balance clips everywhere.
    static let liveOverlayForcesLevel = true

    /// T74: width, in points, of the y-axis label gutter left of the plot area (the labels' fixed width plus their
    /// spacing). The plot area (the rounded "well") starts this far from the view's leading edge, in both sizes, so
    /// a view stacked under the plot can line up with it: `.padding(.leading, ResponsePlotView.leadingGutter(compact: true))`.
    public static func leadingGutter(compact: Bool) -> CGFloat { yLabelWidth + yLabelSpacing(compact: compact) }

    /// Fixed width of the y labels: the widest three-glyph label ("−30", "+10"; grid steps are whole dB).
    static let yLabelWidth: CGFloat = max(ChartChrome.axisLabelWidth("−88"), ChartChrome.axisLabelWidth("+88"))
    static func yLabelSpacing(compact: Bool) -> CGFloat { compact ? 3 : 4 }
    /// T74: extra space under the legend so it clears the top y label (which sits centred on the plot's top edge).
    static func legendGap(compact: Bool) -> CGFloat { compact ? 5 : 7 }

    /// The overlay is drawn (a feed, a target to align to).
    private var hasLiveOverlay: Bool { liveSpectrum != nil && model.target != nil }

    private var smoothing: DisplaySmoothing { preferences?.smoothing ?? localSmoothing }
    private var mode: PlotViewMode {
        if hasLiveOverlay && Self.liveOverlayForcesLevel && !overlayAllowsDeviation { return .level }
        return compact ? .automatic : (preferences?.viewMode ?? localMode)
    }
    private var highContrast: Bool { contrast == .increased }
    private var showMarkers: Bool { differentiateWithoutColor || highContrast }

    private var smoothingBinding: Binding<DisplaySmoothing> {
        Binding(get: { smoothing }, set: { v in
            if let preferences { preferences.smoothing = v } else { localSmoothing = v }
        })
    }

    public var body: some View {
        let shown = model.displayed(with: smoothing)
        let deviation = shown.showsDeviation(mode)
        let drawn = deviation ? (shown.deviation() ?? shown) : shown
        let styles = shown.seriesStyles
        VStack(alignment: .leading, spacing: compact ? 3 : 5) {
            if showLegend {
                legend(drawn, styles)
                    .padding(.bottom, Self.legendGap(compact: compact))
                    .accessibilityHidden(true)   // the chart element's summary already says all of this
            }
            chart(drawn, styles)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Self.accessibilityLabel(shown) + (deviation ? ", shown as difference from target" : "")
                                    + (legendTag.map { ", " + $0.accessibility } ?? ""))
                .accessibilityValue(PlotSummary.text(for: shown))
                .accessibilityChartDescriptor(ResponsePlotChartDescriptor(model: shown))
            if !compact, showLegend, !shown.regions.isEmpty {
                regionCaptions(shown).accessibilityHidden(true)
            }
            if !compact && (shown.canShowDeviation || model.hasSmoothableTraces) {
                HStack(spacing: 10) {
                    if shown.canShowDeviation && !(hasLiveOverlay && Self.liveOverlayForcesLevel) {
                        modePicker(effectiveDeviation: deviation)
                    }
                    Spacer(minLength: 0)
                    if model.hasSmoothableTraces { smoothingPicker }
                }
            }
        }
    }

    /// HL3: this plot with a small tag at the end of its legend (nil: none). `accessibility` is appended to the chart's
    /// VoiceOver label (the legend itself is hidden from VoiceOver).
    func legendTag(_ text: String?, accessibility: String) -> ResponsePlotView {
        var v = self
        v.legendTag = text.map { ($0, accessibility) }
        return v
    }

    static func accessibilityLabel(_ m: PlotModel) -> String {
        let names = m.traces.map(\.label)
        return names.isEmpty ? "Frequency response plot" : "Frequency response plot: " + names.joined(separator: ", ")
    }

    // MARK: Controls

    private var smoothingPicker: some View {
        Picker("Smoothing", selection: smoothingBinding) {
            ForEach(DisplaySmoothing.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu)
        .controlSize(.small)
        .font(.caption2)
        .fixedSize()
        .help("Smoothing of the measured curves on this plot (display only; the fit and saved data don't change)")
        .accessibilityLabel("Plot smoothing")
        .accessibilityHint("Display only. Does not change the fit or saved data.")
    }

    private func modePicker(effectiveDeviation: Bool) -> some View {
        let binding = Binding<PlotViewMode>(
            get: { effectiveDeviation ? .difference : .level },
            set: { v in if let preferences { preferences.viewMode = v } else { localMode = v } })
        return Picker("View", selection: binding) {
            Text(PlotViewMode.level.title).tag(PlotViewMode.level)
            Text(PlotViewMode.difference.title).tag(PlotViewMode.difference)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .help("Level: the curves as measured. vs Target: each curve's difference from the target, on a zoomed scale.")
        .accessibilityLabel("Plot view")
    }

    // MARK: Chart

    private func chart(_ drawn: PlotModel, _ styles: [SeriesStyle]) -> some View {
        // The width decides which frequency labels fit (T74).
        GeometryReader { geo in
            chart(drawn, styles, ticks: FrequencyAxis.ticks(width: max(1, geo.size.width - Self.leadingGutter(compact: compact)),
                                                            labelWidth: ChartChrome.frequencyLabelWidth))
        }
        .frame(minHeight: compact ? 110 : 220)
    }

    private func chart(_ drawn: PlotModel, _ styles: [SeriesStyle], ticks: FrequencyAxis.Ticks) -> some View {
        let hero = drawn.heroTrace
        let pairs = Array(zip(drawn.traces, styles).enumerated())
        let others = pairs.filter { $0.element.0.role != .target && $0.element.0.id != hero?.id }
        let heroStyle = pairs.first { $0.element.0.id == hero?.id }?.element.1
        let targetStyle = SeriesStyle.default(for: .target)
        let range = drawn.dbRange
        let step = PlotModel.gridStep(for: range, compact: compact)
        return Chart {
            shading(drawn)
            // Target: soft tolerance band, then the gap between the hero and the target.
            if drawn.target != nil {
                ForEach(drawn.targetBand()) { b in
                    AreaMark(x: .value("Frequency", b.frequency),
                             yStart: .value("Low", clamp(b.low, range)), yEnd: .value("High", clamp(b.high, range)),
                             series: .value("Band", "target-band"))
                        .foregroundStyle(Self.toleranceColor.opacity(highContrast ? 0.13 : 0.075))
                        .interpolationMethod(.monotone)
                }
            }
            if let hero, let heroStyle, drawn.target != nil {
                ForEach(drawn.fillToTarget(hero)) { b in
                    AreaMark(x: .value("Frequency", b.frequency),
                             yStart: .value("Low", clamp(b.low, range)), yEnd: .value("High", clamp(b.high, range)),
                             series: .value("Band", "hero-gap"))
                        .foregroundStyle(heroStyle.color.opacity(0.16))
                        .interpolationMethod(.monotone)
                }
            }
            if drawn.isDeviation {
                RuleMark(y: .value("Target", 0))
                    .foregroundStyle(targetStyle.color.opacity(0.9))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 3]))
            } else if let t = drawn.target {
                ForEach(t.points) { p in
                    LineMark(x: .value("Frequency", p.frequency), y: .value("Level", p.db),
                             series: .value("Trace", t.label))
                        .foregroundStyle(targetStyle.color.opacity(0.9))
                        .lineStyle(StrokeStyle(lineWidth: 1.1, lineCap: .round, dash: [5, 3]))
                        .interpolationMethod(.monotone)
                }
            }
            // Supporting curves, subdued.
            ForEach(others, id: \.element.0.id) { _, pair in
                let (trace, style) = pair
                ForEach(trace.points) { p in
                    LineMark(x: .value("Frequency", p.frequency), y: .value("Level", p.db),
                             series: .value("Trace", trace.label))
                        .foregroundStyle(style.color.opacity(hero == nil || showMarkers ? 1 : 0.62))
                        .lineStyle(supportingStroke(style, hasHero: hero != nil))
                        .interpolationMethod(.monotone)
                }
            }
            // The hero, on top.
            if let hero, let heroStyle {
                ForEach(hero.points) { p in
                    LineMark(x: .value("Frequency", p.frequency), y: .value("Level", p.db),
                             series: .value("Trace", hero.label))
                        .foregroundStyle(heroStyle.color)
                        .lineStyle(Self.heroStroke(compact: compact))
                        .interpolationMethod(.monotone)
                }
            }
            if showMarkers {
                ForEach(pairs, id: \.element.0.id) { index, pair in
                    let (trace, style) = pair
                    ForEach(Self.markerPoints(trace.points, series: index, of: pairs.count, compact: compact)) { p in
                        PointMark(x: .value("Frequency", p.frequency), y: .value("Level", clamp(p.db, range)))
                            .symbol(style.symbol)
                            .symbolSize(compact ? 10 : 22)
                            .foregroundStyle(style.color)
                    }
                }
            }
        }
        .chartXScale(domain: PlotModel.frequencyDomain, type: .log)
        .chartYScale(domain: range)
        .chartXAxis { Self.frequencyAxis(ticks, highContrast: highContrast) }
        .chartYAxis {
            AxisMarks(position: .leading, values: .stride(by: step)) { v in
                let d = v.as(Double.self) ?? 0
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(abs(d) < 1e-9 ? ChartChrome.gridMajor(highContrast) : ChartChrome.gridMinor(highContrast))
                // Fixed width, so the gutter is `leadingGutter(compact:)` whatever the labels.
                AxisValueLabel(horizontalSpacing: Self.yLabelSpacing(compact: compact)) {
                    Text(drawn.isDeviation && d > 0.05 ? "+" + Self.axisDB(d) : Self.axisDB(d)).font(ChartChrome.axisFont)
                        .fixedSize()
                        .frame(width: Self.yLabelWidth, alignment: .trailing)
                }
            }
        }
        .chartPlotStyle { plot in
            plot
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(ChartChrome.plotWell(highContrast)))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(ChartChrome.wellBorder(highContrast), lineWidth: 0.5))
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .chartBackground { proxy in
            if let feed = liveSpectrum, drawn.target != nil {
                GeometryReader { geo in
                    if let pf = proxy.plotFrame {
                        let rect = geo[pf]
                        LiveSpectrumOverlay(source: feed.source, plot: drawn, compact: compact)
                            .frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY)
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                if let pf = proxy.plotFrame {
                    let mapping = PlotMapping(rect: geo[pf], dbRange: range)
                    PlotCrosshairLayer(hover: hover,
                                       fixed: previewHover.map { mapping.point(frequency: $0.frequency, db: $0.db) },
                                       mapping: mapping,
                                       series: crosshairSeries(drawn, hero: hero, heroStyle: heroStyle),
                                       compact: compact)
                }
            }
        }
        .onContinuousHover(coordinateSpace: .local) { hover.update($0) }
        .overlay(alignment: .topTrailing) {
            if drawn.isDeviation && !compact {
                Text("dB from target")
                    .font(.system(size: 9.5, weight: .medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .accessibilityHidden(true)
            }
        }
    }

    /// Log-frequency axis marks (T74): fine grid lines at 2–9 × 10ⁿ, stronger decades, the labels that fit
    /// (`FrequencyAxis`), the edge labels kept inside the plot.
    @AxisContentBuilder
    static func frequencyAxis(_ ticks: FrequencyAxis.Ticks, highContrast: Bool) -> some AxisContent {
        AxisMarks(values: ticks.gridlines.map(\.frequency)) { v in
            let f = v.as(Double.self) ?? 0
            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                .foregroundStyle(ChartChrome.isDecade(f) ? ChartChrome.gridMajor(highContrast) : ChartChrome.gridFine(highContrast))
        }
        AxisMarks(values: ticks.labels.filter { FrequencyAxis.alignment(of: $0) == .center }) { v in
            AxisValueLabel(anchor: .top, collisionResolution: .disabled) { Text(Fmt.axisHz(v.as(Double.self) ?? 0)).font(ChartChrome.axisFont) }
        }
        AxisMarks(values: ticks.labels.filter { FrequencyAxis.alignment(of: $0) == .leading }) { v in
            AxisValueLabel(anchor: .topLeading, collisionResolution: .disabled) { Text(Fmt.axisHz(v.as(Double.self) ?? 0)).font(ChartChrome.axisFont) }
        }
        AxisMarks(values: ticks.labels.filter { FrequencyAxis.alignment(of: $0) == .trailing }) { v in
            AxisValueLabel(anchor: .topTrailing, collisionResolution: .disabled) { Text(Fmt.axisHz(v.as(Double.self) ?? 0)).font(ChartChrome.axisFont) }
        }
    }

    /// What the crosshair reads out: the hero curve (with a dot) and, in the level view, the target.
    private func crosshairSeries(_ drawn: PlotModel, hero: PlotTrace?, heroStyle: SeriesStyle?) -> [CrosshairSeries] {
        var out: [CrosshairSeries] = []
        if let hero, let heroStyle { out.append(CrosshairSeries(label: hero.label, color: heroStyle.color, points: hero.points, showsDot: true)) }
        if !drawn.isDeviation, let t = drawn.target {
            out.append(CrosshairSeries(label: t.label, color: SeriesStyle.default(for: .target).color, points: t.points, dashed: true))
        }
        return out
    }

    /// "−6", "0", "1.5".
    static func axisDB(_ d: Double) -> String {
        let s = abs(d - d.rounded()) < 1e-9 ? String(format: "%.0f", abs(d)) : String(format: "%.1f", abs(d))
        return d < -1e-9 ? "−" + s : s
    }

    /// The hero curve: the only heavy solid line on the plot.
    static func heroStroke(compact: Bool) -> StrokeStyle {
        StrokeStyle(lineWidth: compact ? 1.8 : 2.2, lineCap: .round, lineJoin: .round)
    }

    /// Supporting curves keep their own dash pattern (T40) but are thinner than the hero.
    private func supportingStroke(_ s: SeriesStyle, hasHero: Bool) -> StrokeStyle {
        var st = s.stroke
        st.lineWidth = hasHero ? min(s.lineWidth, compact ? 1.0 : 1.3) : max(s.lineWidth, compact ? 1.4 : 1.6)
        st.lineJoin = .round
        return st
    }

    @ChartContentBuilder
    private func shading(_ shown: PlotModel) -> some ChartContent {
        let range = shown.dbRange
        if let r = shown.usableRange {
            ForEach(Self.untrustedSpans(r), id: \.lowerBound) { span in
                RectangleMark(xStart: .value("From", span.lowerBound), xEnd: .value("To", span.upperBound),
                              yStart: .value("Low", range.lowerBound), yEnd: .value("High", range.upperBound))
                    .foregroundStyle(Self.untrustedColor.opacity(highContrast ? 0.16 : 0.09))
            }
        }
        ForEach(shown.regions) { region in
            RectangleMark(xStart: .value("From", max(region.lowHz, PlotModel.frequencyDomain.lowerBound)),
                          xEnd: .value("To", min(region.highHz, PlotModel.frequencyDomain.upperBound)),
                          yStart: .value("Low", range.lowerBound), yEnd: .value("High", range.upperBound))
                .foregroundStyle(Self.regionColor.opacity((region.reason == .null ? 0.07 : 0.11) * (highContrast ? 1.8 : 1)))
        }
    }

    private func clamp(_ db: Double, _ r: ClosedRange<Double>) -> Double { min(max(db, r.lowerBound), r.upperBound) }

    /// A few points per curve to carry its marker, staggered between series so markers of curves lying on top of
    /// each other don't coincide (about 8 per curve, 5 when compact).
    static func markerPoints(_ points: [PlotPoint], series: Int, of count: Int, compact: Bool) -> [PlotPoint] {
        guard points.count >= 4 else { return points }
        let perCurve = compact ? 5 : 8
        let step = max(points.count / perCurve, 2)
        let offset = (step * series / max(count, 1) + step / (2 * max(count, 1))) % step
        return stride(from: offset, to: points.count, by: step).map { points[$0] }
    }

    // MARK: Legend

    private func legend(_ drawn: PlotModel, _ styles: [SeriesStyle]) -> some View {
        let hero = drawn.heroTrace
        let items = Array(zip(drawn.traces, styles)).filter { !$0.0.points.isEmpty }
        // Hero first, then the target, then the rest in plot order.
        let ordered = items.filter { $0.0.id == hero?.id } + items.filter { $0.0.role == .target }
            + items.filter { $0.0.id != hero?.id && $0.0.role != .target }
        return HStack(spacing: compact ? 9 : 14) {
            ForEach(ordered, id: \.0.id) { t, style in
                HStack(spacing: 4) {
                    swatch(t, style, hero: t.id == hero?.id, hasHero: hero != nil)
                    Text(legendText(t, deviation: drawn.isDeviation))
                        .font(compact ? .system(size: 10) : .caption)
                        .foregroundStyle(t.id == hero?.id ? .primary : .secondary)
                        .lineLimit(1)
                }
            }
            if hasLiveOverlay {
                HStack(spacing: 4) {
                    ZStack(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(LinearGradient(colors: [LiveSpectrumStyle.color.opacity(0.35), LiveSpectrumStyle.color.opacity(0.05)],
                                                 startPoint: .top, endPoint: .bottom))
                    }
                    .frame(width: compact ? 14 : 16, height: 8)
                    Text("Live").font(compact ? .system(size: 10) : .caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if !compact, let _ = drawn.usableRange, drawn.usableRange != PlotModel.frequencyDomain {
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 1.5).fill(Self.untrustedColor.opacity(0.28)).frame(width: 12, height: 8)
                    Text(drawn.shadeUntrusted ? "Not trustworthy" : "Outside trusted range").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let tag = legendTag {
                Text(tag.text)
                    .font(compact ? .system(size: 10, weight: .medium) : .caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.secondary.opacity(0.14)))
                    .fixedSize()
            }
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// "Target ±1 dB"; compact: "Target" or, in the difference view, "Target = 0 dB".
    private func legendText(_ t: PlotTrace, deviation: Bool) -> String {
        guard t.role == .target else { return t.label }
        if compact { return deviation ? "\(t.label) = 0 dB" : t.label }
        return "\(t.label) ±\(Int(PlotModel.targetToleranceDB)) dB"
    }

    private func swatch(_ t: PlotTrace, _ style: SeriesStyle, hero: Bool, hasHero: Bool) -> some View {
        let w: CGFloat = compact ? 16 : 20
        return ZStack {
            if t.role == .target {
                RoundedRectangle(cornerRadius: 1.5).fill(Self.toleranceColor.opacity(0.16)).frame(width: w, height: 8)
                Path { p in p.move(to: CGPoint(x: 0, y: 4)); p.addLine(to: CGPoint(x: w, y: 4)) }
                    .stroke(style.color, style: StrokeStyle(lineWidth: 1.1, lineCap: .round, dash: [5, 3]))
                    .frame(width: w, height: 8)
            } else {
                Path { p in p.move(to: CGPoint(x: 0, y: 4)); p.addLine(to: CGPoint(x: w, y: 4)) }
                    .stroke(style.color.opacity(hero || !hasHero || showMarkers ? 1 : 0.62),
                            style: hero ? Self.heroStroke(compact: compact) : supportingStroke(style, hasHero: hasHero))
                    .frame(width: w, height: 8)
            }
            if showMarkers { style.symbol.fill(style.color).frame(width: 6, height: 6) }
        }
        .frame(width: w, height: 8)
    }

    /// Shade of regions left alone by design (T32): neutral grey-blue.
    static let regionColor = Color(red: 0.35, green: 0.40, blue: 0.55)
    /// Tint of the target's ±1 dB tolerance band (neutral, so the hero's fill stays the only colour).
    static let toleranceColor = Color.primary
    /// Shade of frequencies outside the trusted range.
    static let untrustedColor = Color(white: 0.5)

    /// Caption lines for the regions left alone: narrow dips (room nulls) share one line listing their frequencies,
    /// and so do spans the boost limits left short (T51); every other region gets its own. Kept short so the plot
    /// never grows a long list under it.
    static func regionCaptionLines(_ regions: [PlotRegion]) -> [String] {
        let nulls = regions.filter { $0.reason == .null }
        let limited = regions.filter { $0.reason == .boostLimited }
        var lines = regions.filter { $0.reason != .null && $0.reason != .boostLimited }.map(\.caption)
        if limited.count == 1 {
            lines.append(limited[0].caption)
        } else if limited.count > 1 {
            let shown = limited.prefix(6).map { FitRegion.hz($0.frequencyHz ?? ($0.lowHz * $0.highHz).squareRoot()) }.joined(separator: ", ")
            let more = limited.count > 6 ? " and \(limited.count - 6) more" : ""
            lines.append("\(limited.count) spans short of the target (\(shown)\(more)): they need more boost than the fit's limits allow")
        }
        if nulls.count == 1 {
            lines.append(nulls[0].caption)
        } else if nulls.count > 1 {
            let shown = nulls.prefix(6).map { FitRegion.hz(($0.lowHz * $0.highHz).squareRoot()) }.joined(separator: ", ")
            let more = nulls.count > 6 ? " and \(nulls.count - 6) more" : ""
            lines.append("\(nulls.count) narrow dips (\(shown)\(more)): room nulls — EQ can't fill them; try moving the speaker or mic")
        }
        return lines
    }

    /// The caption lines of the regions left alone, with the swatch used on the chart.
    private func regionCaptions(_ shown: PlotModel) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Self.regionCaptionLines(shown.regions), id: \.self) { line in
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    RoundedRectangle(cornerRadius: 1.5).fill(Self.regionColor.opacity(0.3)).frame(width: 12, height: 8)
                    Text("Left alone — \(line)").font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// The parts of the plotted 20 Hz–20 kHz span outside `trusted`.
    static func untrustedSpans(_ trusted: ClosedRange<Double>) -> [ClosedRange<Double>] {
        let d = PlotModel.frequencyDomain
        var out: [ClosedRange<Double>] = []
        if trusted.lowerBound > d.lowerBound * 1.001 { out.append(d.lowerBound...trusted.lowerBound) }
        if trusted.upperBound < d.upperBound * 0.999 { out.append(trusted.upperBound...d.upperBound) }
        return out
    }
}

/// Audio Graph support: hands VoiceOver the chart descriptor of the plot (level data, whatever the view mode).
struct ResponsePlotChartDescriptor: AXChartDescriptorRepresentable {
    let model: PlotModel
    func makeChartDescriptor() -> AXChartDescriptor { PlotAccessibility.chartDescriptor(for: model) }
}
