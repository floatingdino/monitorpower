import SwiftUI

/// T80: the ⓘ button shown next to every target picker. Opens ``TargetPrimerView`` in a popover.
struct TargetPrimerButton: View {
    var topic: TargetPrimer.Topic = .all
    @State private var shown = false

    var body: some View {
        Button { shown.toggle() } label: { Image(systemName: "info.circle") }
            .buttonStyle(.borderless)
            .help("About targets: why speakers in a room and headphones don't measure flat")
            .accessibilityLabel(TargetPrimer.title)
            .accessibilityHint("Explains what a target is, ear gain and the diffuse field")
            .popover(isPresented: $shown, arrowEdge: .trailing) {
                ScrollView { TargetPrimerView(topic: topic).padding(16) }
                    .frame(width: 440, height: 560)
            }
    }
}

/// The explainer itself: titled sections, with the ear-gain chart in the headphone section.
struct TargetPrimerView: View {
    var topic: TargetPrimer.Topic = .all

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(TargetPrimer.title).font(.title3.weight(.semibold))
            ForEach(TargetPrimer.sections(for: topic)) { section in
                VStack(alignment: .leading, spacing: 6) {
                    Text(section.title).font(.headline)
                    ForEach(section.paragraphs, id: \.self) { p in
                        Text(p).fixedSize(horizontal: false, vertical: true)
                    }
                    if section.showsEarGainChart { EarGainChart().padding(.top, 4) }
                }
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }
}

/// How diffuse sound builds up on the way to the eardrum (head → outer ear → ear canal), on a log-frequency axis.
struct EarGainChart: View {
    private let series = TargetPrimer.earGainSeries
    private let range = TargetPrimer.earGainRange
    private let colours: [TargetPrimer.Series.ID: Color] = [
        .head: .secondary, .outerEar: Color(red: 0.34, green: 0.71, blue: 0.91), .eardrum: Color(red: 0.90, green: 0.62, blue: 0),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Canvas { ctx, size in
                let plot = CGRect(x: 30, y: 4, width: max(1, size.width - 34), height: max(1, size.height - 20))
                let x = { (f: Double) in plot.minX + plot.width * TargetCurveSampler.position(ofFrequency: f) }
                let y = { (db: Double) in
                    plot.minY + plot.height * (1 - (min(max(db, range.lowerBound), range.upperBound) - range.lowerBound)
                                               / (range.upperBound - range.lowerBound))
                }
                for db in stride(from: range.lowerBound, through: range.upperBound, by: 5) {
                    var grid = Path(); grid.move(to: CGPoint(x: plot.minX, y: y(db))); grid.addLine(to: CGPoint(x: plot.maxX, y: y(db)))
                    ctx.stroke(grid, with: .color(.secondary.opacity(db == 0 ? 0.5 : 0.18)), lineWidth: 0.5)
                    ctx.draw(Text(db > 0 ? "+\(Int(db))" : "\(Int(db))").font(.system(size: 9)).foregroundStyle(.secondary),
                             at: CGPoint(x: plot.minX - 4, y: y(db)), anchor: .trailing)
                }
                for (f, label) in [(100.0, "100"), (1_000, "1k"), (3_000, "3k"), (10_000, "10k")] {
                    var grid = Path(); grid.move(to: CGPoint(x: x(f), y: plot.minY)); grid.addLine(to: CGPoint(x: x(f), y: plot.maxY))
                    ctx.stroke(grid, with: .color(.secondary.opacity(0.18)), lineWidth: 0.5)
                    ctx.draw(Text(label).font(.system(size: 9)).foregroundStyle(.secondary),
                             at: CGPoint(x: x(f), y: plot.maxY + 3), anchor: .top)
                }
                for s in series {
                    var path = Path()
                    for (i, p) in s.points.enumerated() {
                        let pt = CGPoint(x: x(p.frequency), y: y(p.db))
                        if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                    }
                    ctx.stroke(path, with: .color(colours[s.id] ?? .primary), lineWidth: s.id == .eardrum ? 2.2 : 1.5)
                }
            }
            .frame(height: 150)
            .accessibilityElement()
            .accessibilityLabel("Ear gain chart")
            .accessibilityValue(TargetPrimer.earGainSummary)
            HStack(spacing: 12) {
                ForEach(series) { s in
                    HStack(spacing: 4) {
                        Capsule().fill(colours[s.id] ?? .primary).frame(width: 14, height: 3)
                        Text(s.name)
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
            Text("Sound arriving from all directions, dB relative to the same sound with no listener present.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
