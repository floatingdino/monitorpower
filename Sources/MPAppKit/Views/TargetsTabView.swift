import MPCurves
import SwiftUI

/// The Options window's Targets tab (T58; replaces the list with descriptions): every target as a row with a small
/// drawing of its curve on a scale shared by all rows (so shapes compare), short factual tags, and a larger preview of
/// the selected target with its actions (edit / new from it, duplicate, rename, export, remove). Import and "New custom
/// target" stay at the bottom.
struct TargetsTabView: View {
    @Bindable var manager: ProfileManagerModel
    @State private var selection: String?

    init(manager: ProfileManagerModel) { self.manager = manager }

    /// Opens with `selection` selected (previews).
    init(manager: ProfileManagerModel, selection: String?) {
        self.manager = manager
        _selection = State(initialValue: selection)
    }

    var body: some View {
        let app = manager.app
        // The library isn't observable; reading the store revision re-renders when it changes.
        let targets = app.storeRevision >= 0 ? app.targets.all : []
        let range = TargetCurveSampler.sharedRange(for: targets)
        let selected = targets.first { $0.id == selection } ?? targets.first
        VStack(spacing: 0) {
            HSplitView {
                List(selection: $selection) {
                    ForEach(targets) { t in
                        TargetRow(target: t, tags: tags(t), range: range)
                            .tag(Optional(t.id))
                            .contextMenu {
                                if !app.targets.isBuiltIn(id: t.id) {
                                    Button("Remove Target", role: .destructive) { manager.removeTarget(t.id) }
                                }
                            }
                    }
                }
                .frame(minWidth: 280, idealWidth: 330, maxWidth: 420)
                Group {
                    if let selected {
                        TargetDetail(manager: manager, target: selected, tags: tags(selected), range: range)
                    } else {
                        Text("No targets").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack(spacing: 10) {
                Button("Import Target…") { if let u = FilePanels.open() { manager.importTarget(from: u) } }
                    .help("CSV, REW text export or AutoEq CSV (frequency, dB)")
                TargetEditorButton(app: app, title: "New Custom Target…", targetID: nil)   // T48
                Spacer()
                TargetPrimerButton(topic: .init(category: selected?.category))   // T80
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .onAppear { if selection == nil { selection = targets.first?.id } }
    }

    private func tags(_ t: TargetCurve) -> [String] {
        TargetCurveSampler.tags(for: t, isBuiltIn: manager.app.targets.isBuiltIn(id: t.id),
                                isEditorTarget: manager.app.targets.isEditorTarget(id: t.id),
                                usedBy: manager.app.profilesUsingTarget(t.id).count)
    }
}

// MARK: - Rows and detail

private struct TargetRow: View {
    let target: TargetCurve
    let tags: [String]
    let range: ClosedRange<Double>

    var body: some View {
        HStack(spacing: 10) {
            TargetCurveGraph(target: target, range: range, style: .thumbnail)
                .frame(width: 96, height: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(target.displayName).lineLimit(1).truncationMode(.middle)
                if !tags.isEmpty {
                    Text(tags.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(target.displayName)
        .accessibilityValue(([TargetCurveSampler.summary(of: target)] + tags).joined(separator: ", "))
    }
}

private struct TargetDetail: View {
    @Bindable var manager: ProfileManagerModel
    let target: TargetCurve
    let tags: [String]
    let range: ClosedRange<Double>

    var body: some View {
        let lib = manager.app.targets
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(target.displayName).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    if !tags.isEmpty {
                        Text(tags.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                TargetEditorButton(app: manager.app, title: lib.isEditorTarget(id: target.id) ? "Edit…" : "Edit as New…",
                                   targetID: target.id)
                TargetRowActions(manager: manager, target: target)   // T48: edit / duplicate / rename / export
                if !lib.isBuiltIn(id: target.id) {
                    Button { manager.removeTarget(target.id) } label: { Image(systemName: "trash").minimumHitTarget() }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("Remove target").accessibilityLabel("Remove target \(target.displayName)")
                }
            }
            TargetCurveGraph(target: target, range: range, style: .detail)
                .frame(minHeight: 200, maxHeight: 320)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Curve of \(target.displayName)")
                .accessibilityValue(TargetCurveSampler.summary(of: target))
            if let l = target.correctionLimit {
                Text("Corrects \(Fmt.range(l.lowHz...l.highHz)) only").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
    }
}

// MARK: - Curve drawing

/// A target curve drawn on log frequency (20 Hz–20 kHz) and a given dB range: a 0 dB hairline, a soft accent-coloured
/// fill between the curve and 0 dB, the curve as an accent line. `.detail` adds light frequency / level labels and grid
/// lines and shades the frequencies outside a correction limit. Respects Increase Contrast (stronger line and fill).
struct TargetCurveGraph: View {
    enum Style { case thumbnail, detail }
    let target: TargetCurve
    let range: ClosedRange<Double>
    var style: Style = .thumbnail

    @Environment(\.colorSchemeContrast) private var contrast
    /// T74: hover crosshair (detail style only).
    @State private var hover = PlotHover()

    /// The plot area inside a graph of `size`.
    private func plotRect(_ size: CGSize) -> CGRect {
        let inset = style == .detail ? EdgeInsets(top: 8, leading: 46, bottom: 18, trailing: 10) : EdgeInsets(top: 2, leading: 1, bottom: 2, trailing: 1)
        return CGRect(x: inset.leading, y: inset.top, width: max(1, size.width - inset.leading - inset.trailing),
                      height: max(1, size.height - inset.top - inset.bottom))
    }

    var body: some View {
        let levels = TargetCurveSampler.levels(of: target, count: style == .thumbnail ? 72 : 240)
        let high = contrast == .increased
        Canvas { ctx, size in
            let plot = plotRect(size)
            let x = { (f: Double) -> CGFloat in plot.minX + plot.width * TargetCurveSampler.position(ofFrequency: f) }
            let y = { (db: Double) -> CGFloat in
                plot.minY + plot.height * (1 - (min(max(db, range.lowerBound), range.upperBound) - range.lowerBound)
                                           / (range.upperBound - range.lowerBound))
            }
            let accent = Color.accentColor
            let line = Color.primary

            if style == .detail { drawGrid(ctx, plot: plot, x: x, y: y, high: high) }
            if style == .detail, let l = target.correctionLimit {
                let shade = line.opacity(high ? 0.12 : 0.06)
                ctx.fill(Path(CGRect(x: plot.minX, y: plot.minY, width: max(0, x(l.lowHz) - plot.minX), height: plot.height)), with: .color(shade))
                ctx.fill(Path(CGRect(x: x(l.highHz), y: plot.minY, width: max(0, plot.maxX - x(l.highHz)), height: plot.height)), with: .color(shade))
            }

            let y0 = y(0)
            var zero = Path()
            zero.move(to: CGPoint(x: plot.minX, y: y0)); zero.addLine(to: CGPoint(x: plot.maxX, y: y0))
            ctx.stroke(zero, with: .color(line.opacity(high ? 0.45 : 0.22)), lineWidth: style == .detail ? 1 : 0.75)

            var curve = Path()
            for (i, p) in levels.enumerated() {
                let pt = CGPoint(x: x(p.frequency), y: y(p.db))
                if i == 0 { curve.move(to: pt) } else { curve.addLine(to: pt) }
            }
            var area = curve
            if let last = levels.last, let first = levels.first {
                area.addLine(to: CGPoint(x: x(last.frequency), y: y0))
                area.addLine(to: CGPoint(x: x(first.frequency), y: y0))
                area.closeSubpath()
            }
            let strong = high ? 0.42 : 0.26, faint = high ? 0.1 : 0.03
            var above = ctx
            above.clip(to: Path(CGRect(x: plot.minX, y: plot.minY, width: plot.width, height: max(0, y0 - plot.minY))))
            above.fill(area, with: .linearGradient(Gradient(colors: [accent.opacity(strong), accent.opacity(faint)]),
                                                   startPoint: CGPoint(x: 0, y: plot.minY), endPoint: CGPoint(x: 0, y: y0)))
            var below = ctx
            below.clip(to: Path(CGRect(x: plot.minX, y: y0, width: plot.width, height: max(0, plot.maxY - y0))))
            below.fill(area, with: .linearGradient(Gradient(colors: [accent.opacity(faint), accent.opacity(strong)]),
                                                   startPoint: CGPoint(x: 0, y: y0), endPoint: CGPoint(x: 0, y: plot.maxY)))
            let width: CGFloat = style == .detail ? (high ? 2.5 : 2) : (high ? 2 : 1.5)
            ctx.stroke(curve, with: .color(accent), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
        }
        .overlay {
            if style == .detail {
                GeometryReader { geo in
                    let points = levels.enumerated().map { PlotPoint(id: $0, frequency: $1.frequency, db: $1.db) }
                    PlotCrosshairLayer(hover: hover, mapping: PlotMapping(rect: plotRect(geo.size), dbRange: range),
                                       series: [CrosshairSeries(label: target.displayName, color: .accentColor, points: points, showsDot: true)],
                                       compact: false)
                }
            }
        }
        .onContinuousHover(coordinateSpace: .local) { if style == .detail { hover.update($0) } }
        .accessibilityHidden(style == .thumbnail)
    }

    private func drawGrid(_ ctx: GraphicsContext, plot: CGRect, x: (Double) -> CGFloat, y: (Double) -> CGFloat, high: Bool) {
        let grid = Color.primary.opacity(high ? 0.16 : 0.07)
        let label = Color.secondary
        // T74: the shared log-frequency axis — fine lines at 2–9 × 10ⁿ, stronger decades, the labels that fit.
        for g in FrequencyAxis.gridlines() {
            var p = Path()
            p.move(to: CGPoint(x: x(g.frequency), y: plot.minY)); p.addLine(to: CGPoint(x: x(g.frequency), y: plot.maxY))
            ctx.stroke(p, with: .color(ChartChrome.color(of: g, high)), lineWidth: 0.5)
        }
        for f in FrequencyAxis.labels(width: plot.width, labelWidth: { ChartChrome.axisLabelWidth(Fmt.axisHz($0)) + 2 }) {
            let anchor: UnitPoint
            switch FrequencyAxis.alignment(of: f) {
            case .leading: anchor = .topLeading
            case .trailing: anchor = .topTrailing
            case .center: anchor = .top
            }
            ctx.draw(Text(Fmt.axisHz(f)).font(.caption2).foregroundStyle(label), at: CGPoint(x: x(f), y: plot.maxY + 3), anchor: anchor)
        }
        for db in TargetCurveSampler.levelTicks(range) where db != 0 {
            var p = Path()
            p.move(to: CGPoint(x: plot.minX, y: y(db))); p.addLine(to: CGPoint(x: plot.maxX, y: y(db)))
            ctx.stroke(p, with: .color(grid), lineWidth: 0.5)
        }
        let ticks = TargetCurveSampler.levelTicks(range)
        for db in ticks {
            let n = db > 0 ? "+\(Int(db))" : "\(Int(db))".replacingOccurrences(of: "-", with: "−")
            ctx.draw(Text(db == ticks.last ? n + " dB" : n).font(.caption2.monospacedDigit())
                .foregroundStyle(label), at: CGPoint(x: plot.minX - 5, y: y(db)), anchor: .trailing)
        }
    }
}

// MARK: - Sampling, scale, tags and descriptions

/// Value logic of the Targets tab (tested in `T58TargetsTabTests`).
enum TargetCurveSampler {
    static let minHz = 20.0, maxHz = 20_000.0

    /// 0…1 across the log-frequency axis.
    static func position(ofFrequency f: Double) -> Double {
        (log10(min(max(f, minHz), maxHz)) - log10(minHz)) / (log10(maxHz) - log10(minHz))
    }

    /// `count` log-spaced frequencies from 20 Hz to 20 kHz.
    static func frequencies(count: Int) -> [Double] {
        let n = max(count, 2)
        return (0..<n).map { minHz * pow(maxHz / minHz, Double($0) / Double(n - 1)) }
    }

    /// The target's level at `count` log-spaced frequencies (non-finite values dropped).
    static func levels(of t: TargetCurve, count: Int) -> [(frequency: Double, db: Double)] {
        frequencies(count: count).map { ($0, t.level(at: $0)) }.filter { $0.1.isFinite }
    }

    /// One dB range for every row: covers all curves, rounded out to 6 dB, at least ±6 dB, at most −30…+24 dB, always
    /// containing 0 dB.
    static func sharedRange(for targets: [TargetCurve]) -> ClosedRange<Double> {
        var lo = 0.0, hi = 0.0
        for t in targets {
            for p in levels(of: t, count: 96) { lo = min(lo, p.db); hi = max(hi, p.db) }
        }
        let low = max(-30, min(-6, (lo / 6).rounded(.down) * 6))
        let high = min(24, max(6, (hi / 6).rounded(.up) * 6))
        return low...high
    }

    /// Level labels for the detail plot: every 6 dB, or 12 dB when the range is wider than 36 dB.
    static func levelTicks(_ r: ClosedRange<Double>) -> [Double] {
        let step = r.upperBound - r.lowerBound > 36 ? 12.0 : 6.0
        return stride(from: (r.lowerBound / step).rounded(.up) * step, through: r.upperBound, by: step).map { $0 }
    }

    /// Short factual tags: what it's for, custom/imported, approximation, in use.
    static func tags(for t: TargetCurve, isBuiltIn: Bool, isEditorTarget: Bool, usedBy: Int) -> [String] {
        var tags: [String] = []
        switch t.category {
        case .room: tags.append("Speakers")
        case .headphoneOverEar: tags.append("Headphones")
        case .headphoneInEar: tags.append("In-ear")
        case .cinema: tags.append("Cinema")
        case .custom: break
        }
        if !isBuiltIn { tags.append(isEditorTarget ? "Custom" : "Imported") }
        if t.isApproximation { tags.append("Approximation") }
        if usedBy > 0 { tags.append(usedBy == 1 ? "Used by 1 profile" : "Used by \(usedBy) profiles") }
        return tags
    }

    /// A brief spoken description computed from the curve, relative to its 1 kHz level, e.g.
    /// "+8 dB at 20 Hz, flat from 100 Hz to 1 kHz, −4 dB at 20 kHz" or "+8 dB peak near 3 kHz".
    static func summary(of t: TargetCurve) -> String {
        let pts = levels(of: t, count: 241)
        guard !pts.isEmpty else { return "No data" }
        let ref = t.level(at: 1_000).isFinite ? t.level(at: 1_000) : 0
        let rel = pts.map { (f: $0.frequency, d: $0.db - ref) }
        if rel.allSatisfy({ abs($0.d) < 0.75 }) { return "Flat" }
        var parts: [String] = []
        let bass = rel.first!.d
        if abs(bass) >= 1 { parts.append("\(PlotSummary.db(bass)) at 20 Hz") }
        // The biggest bump or dip between 1.5 and 8 kHz, if it stands out from both neighbours of the band.
        let mid = rel.filter { $0.f >= 1_500 && $0.f <= 8_000 }
        if let peak = mid.max(by: { $0.d < $1.d }), peak.d >= 2 {
            parts.append("\(PlotSummary.db(peak.d)) peak near \(PlotSummary.hz(peak.f))")
        } else if let dip = mid.min(by: { $0.d < $1.d }), dip.d <= -2, let tail = rel.last, dip.d < tail.d - 1 {
            parts.append("\(PlotSummary.db(dip.d)) dip near \(PlotSummary.hz(dip.f))")
        }
        // Above 1 kHz: a steady slope (per octave) or the level at 20 kHz.
        let treble = rel.last!.d
        let hi = rel.filter { $0.f >= 1_000 }
        if abs(treble) >= 1 {
            let octaves = log2(20_000.0 / 1_000)
            let slope = treble / octaves
            let straight = hi.allSatisfy { abs($0.d - slope * log2($0.f / 1_000)) < 1.5 }
            parts.append(straight ? "\(Fmt.db(slope, decimals: 1)) per octave above 1 kHz" : "\(PlotSummary.db(treble)) at 20 kHz")
        }
        return parts.isEmpty ? "Nearly flat" : parts.joined(separator: ", ") + ", relative to 1 kHz"
    }
}
