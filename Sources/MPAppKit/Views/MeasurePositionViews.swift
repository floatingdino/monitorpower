import MPMeasure
import SwiftUI

// T34: the guided Measure step — position map, live overlay of each position with the running average,
// per-position consistency notes, redo / drop.

/// Top-down map of the listening area: the speaker(s) at the top, numbered mic spots around the listening position,
/// the next spot highlighted.
struct PositionMapView: View {
    let spots: [MeasurementSpot]
    let state: (Int) -> SpotState
    var stereo = true

    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            // 9-spot grid spans ±1 spacing; scale so ±1.6 spacing fits the lower part of the map.
            let span = max(spots.map { max(abs($0.x), abs($0.y)) }.max() ?? 0, 1)
            let unit = min(w, h * 0.62) / 3.6 / span
            let centre = CGPoint(x: w / 2, y: h * 0.64)
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06))
                // Speakers and their sound direction.
                ForEach(stereo ? [-1.0, 1.0] : [0.0], id: \.self) { side in
                    Image(systemName: "hifispeaker.fill")
                        .font(.system(size: 18)).foregroundStyle(.secondary)
                        .position(x: w / 2 + side * w * 0.28, y: h * 0.11)
                }
                Text(stereo ? "Speakers" : "Speaker").font(.caption2).foregroundStyle(.secondary).position(x: w / 2, y: h * 0.2)
                // Seat / listening area.
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .frame(width: unit * span * 3.2, height: unit * span * 3.2)
                    .position(centre)
                Text("Listening position").font(.caption2).foregroundStyle(.tertiary)
                    .position(x: centre.x, y: centre.y + unit * span * 1.6 + 9)
                ForEach(spots) { s in
                    SpotMarker(number: s.number, state: state(s.number))
                        .position(x: centre.x + s.x * unit, y: centre.y - s.y * unit)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        let next = spots.first { state($0.number) == .next }
        let done = spots.filter { [.measured, .flagged].contains(state($0.number)) }.count
        return "Position map: \(spots.count) spots, \(done) measured" + (next.map { ", next is position \($0.number), \($0.name)" } ?? "")
    }
}

private struct SpotMarker: View {
    let number: Int
    let state: SpotState

    var body: some View {
        ZStack {
            if state == .next {
                Circle().stroke(Color.accentColor.opacity(0.35), lineWidth: 6).frame(width: 34, height: 34)
            }
            Circle().fill(fill).frame(width: 24, height: 24)
            Circle().stroke(stroke, lineWidth: state == .next ? 2 : 1).frame(width: 24, height: 24)
            if state == .dropped {
                Image(systemName: "xmark").font(.caption.weight(.bold)).foregroundStyle(.secondary)
            } else {
                Text("\(number)").font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(textColor)
            }
        }
        .help(help)
    }

    private var fill: Color {
        switch state {
        case .next: return .accentColor
        case .measured: return .green.opacity(0.8)
        case .flagged: return .orange.opacity(0.85)
        case .pending, .dropped: return Color.secondary.opacity(0.12)
        }
    }
    private var stroke: Color { state == .next ? .accentColor : Color.secondary.opacity(0.5) }
    private var textColor: Color { [.next, .measured, .flagged].contains(state) ? .white : .primary }
    private var help: String {
        switch state {
        case .next: return "Position \(number): measure next"
        case .measured: return "Position \(number): measured"
        case .flagged: return "Position \(number): differs from the others above 1 kHz"
        case .pending: return "Position \(number): not measured yet"
        case .dropped: return "Position \(number): dropped"
        }
    }
}

/// The wizard's Measure step (T34).
struct GuidedMeasureStep: View {
    @Bindable var wizard: MeasurementWizardModel
    @State private var showRight = false

    static func word(_ m: PositionMeasurement) -> String {
        m.quality.verdict == .pass ? "good" : m.quality.verdict == .warn ? "usable" : "poor"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Measure").font(.title3.weight(.semibold))
                // T38: stepped sweep positions or one moving-mic capture.
                Picker("Method", selection: $wizard.measureMethod) {
                    ForEach(MeasureMethod.allCases) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().disabled(wizard.busy)
                .help("Positions: a sweep at each numbered spot. Moving mic: pink noise while you move the mic slowly around the listening area (magnitude only, no delay). Switching discards the measurement so far.")
                Spacer()
                if !wizard.isMovingMic {
                    Picker("Positions", selection: $wizard.positions) {
                        ForEach(positionChoices, id: \.self) { n in Text(n == 1 ? "Centre only" : "\(n) positions").tag(n) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize().disabled(wizard.busy)
                    .help("More positions around the listening spot give a steadier average; \"Centre only\" is the quick mode.")
                }
            }
            if wizard.isMovingMic {
                MovingMicMeasureView(wizard: wizard)
            } else {
                positionsContent
            }
        }
    }

    @ViewBuilder
    private var positionsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 16) {
                PositionMapView(spots: wizard.spots, state: { wizard.spotState($0) }, stereo: wizard.isLeftRight || wizard.outputChannels.count != 1)
                    .frame(width: 230, height: 210)
                VStack(alignment: .leading, spacing: 8) {
                    if let next = wizard.nextSpot {
                        Text(wizard.positions > 1 ? "Next: \(wizard.spotLabel(next)) of \(wizard.positions)" : "Centre only").font(.headline)
                        Text(wizard.spotInstruction(next)).fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(wizard.positions > 1 ? "All positions measured" : "Measured").font(.headline)
                        Text("Redo or drop any position below, then continue to the result.").fixedSize(horizontal: false, vertical: true)
                    }
                    Label(MeasurementWizardModel.earHeightHint, systemImage: "ruler").font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Label(wizard.micAimHint, systemImage: "mic").font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Keep quiet while the sweep plays\(wizard.isLeftRight ? " (left speaker, then right)" : "").")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if wizard.busy { ProgressView(value: wizard.progress) }
            if !wizard.takes.isEmpty { overlay }
            if !wizard.takes.isEmpty || !wizard.droppedSpots.isEmpty { positionList }
            Text("Level \(Fmt.dbfs(wizard.levelDBFS)), \(SweepSettings(duration: wizard.sweepDuration, repeats: wizard.sweepRepeats).label) sweep\(wizard.isLeftRight ? " per speaker" : "").")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var positionChoices: [Int] {
        let offered = MeasurementSpotLayout.offeredCounts
        return offered.contains(wizard.positions) ? offered : (offered + [wizard.positions]).sorted()
    }

    @ViewBuilder
    private var overlay: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(wizard.takes.count > 1 ? "Each position and the running average" : "First position").font(.subheadline.weight(.semibold))
                Spacer()
                if wizard.isLeftRight {
                    Picker("Speaker", selection: $showRight) { Text("Left").tag(false); Text("Right").tag(true) }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 140)
                }
            }
            if let plot = wizard.positionOverlayPlot(right: wizard.isLeftRight && showRight) {
                ResponsePlotView(model: plot).frame(minHeight: 220)
            }
        }
    }

    private var positionList: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(1...max(wizard.positions, 1), id: \.self) { spot in
                    if let t = wizard.take(spot: spot) {
                        row(spot: spot, take: t)
                    } else if wizard.droppedSpots.contains(spot) {
                        HStack {
                            Label("\(wizard.spotLabel(spot)): dropped", systemImage: "minus.circle").foregroundStyle(.secondary)
                            Spacer()
                            Button("Measure again") { Task { await wizard.redoPosition(spot) } }
                                .controlSize(.small).disabled(wizard.busy || !wizard.canStartMeasuring)
                        }
                    }
                }
                if wizard.takes.count > 1 {
                    Text("Bass always differs from spot to spot (room modes); only differences above 1 kHz are flagged.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(4)
        }
    }

    @ViewBuilder
    private func row(spot: Int, take t: PositionTake) -> some View {
        let flagged = wizard.spotState(spot) == .flagged
        let poor = t.left.quality.verdict == .fail || t.right?.quality.verdict == .fail
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Label(wizard.spotLabel(spot) + ": " + (wizard.isLeftRight ? "left \(Self.word(t.left)), right \(t.right.map(Self.word) ?? "–")" : Self.word(t.left)),
                      systemImage: flagged || poor ? "exclamationmark.triangle" : "checkmark.circle")
                    .foregroundStyle(flagged || poor ? Color.orange : Color.primary)
                Spacer()
                Button("Redo") { Task { await wizard.redoPosition(spot) } }
                    .controlSize(.small).disabled(wizard.busy || !wizard.canStartMeasuring)
                    .help("Measure this position again; the new sweep replaces it.")
                Button("Drop") { wizard.dropPosition(spot) }
                    .controlSize(.small).disabled(wizard.busy)
                    .help("Leave this position out of the average.")
            }
            ForEach(wizard.consistencyNotes(spot: spot), id: \.self) { note in
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 22)
            }
        }
    }
}

// MARK: - Moving mic (T38)

/// Progress ring with the seconds left in the middle.
struct CaptureProgressRing: View {
    let progress: Double
    let remainingSeconds: Double
    let running: Bool
    let finished: Bool

    var body: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.18), lineWidth: 8)
            Circle().trim(from: 0, to: max(0, min(1, progress)))
                .stroke(finished ? Color.green : Color.accentColor, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.1), value: progress)
            VStack(spacing: 0) {
                if running {
                    Text("\(Int(remainingSeconds.rounded(.up)))").font(.title2.weight(.semibold).monospacedDigit())
                    Text("s left").font(.caption2).foregroundStyle(.secondary)
                } else if finished {
                    Image(systemName: "checkmark").font(.title2.weight(.semibold)).foregroundStyle(.green)
                } else {
                    Image(systemName: "mic").font(.title2).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 84, height: 84)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Capture progress")
        .accessibilityValue(running ? "\(Int(remainingSeconds.rounded(.up))) seconds left" : (finished ? "Finished" : "Not started"))
    }
}

/// The Measure step in moving-mic mode: instructions, Start / Stop / Redo, the progress ring and the live average.
struct MovingMicMeasureView: View {
    @Bindable var wizard: MeasurementWizardModel
    var finished: Bool { !wizard.movingMicRunning && !wizard.movingMicResults.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 16) {
                CaptureProgressRing(progress: wizard.movingMicProgress, remainingSeconds: wizard.movingMicRemainingSeconds,
                                    running: wizard.movingMicRunning, finished: finished)
                VStack(alignment: .leading, spacing: 8) {
                    Text(wizard.movingMicRunning ? "Keep moving the mic slowly…" : finished ? "Captured" : "Moving-mic measurement").font(.headline)
                    Text(wizard.movingMicInstruction).fixedSize(horizontal: false, vertical: true)
                    Label(wizard.micAimHint, systemImage: "mic").font(.callout).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if wizard.movingMicRunning {
                            Button("Stop") { wizard.stopMovingMic() }
                                .help("Stop after the current second of noise; what was captured is used if it's enough.")
                        } else if finished {
                            Button("Redo") { Task { await wizard.redoMovingMic() } }
                                .disabled(wizard.busy || !wizard.canStartMeasuring)
                                .help("Discard this capture and measure again.")
                        } else {
                            Button("Start") { Task { await wizard.startMovingMic() } }
                                .buttonStyle(.borderedProminent)
                                .disabled(wizard.busy || !wizard.canStartMeasuring)
                        }
                        Picker("Length", selection: $wizard.movingMicSeconds) {
                            ForEach(MovingMicPlan.offeredSeconds, id: \.self) { Text("\(Int($0)) s").tag($0) }
                        }
                        .fixedSize().disabled(wizard.busy)
                        .help(wizard.isLeftRight ? "Noise per speaker; the speakers alternate." : "How long the noise plays.")
                    }
                }
            }
            if let plot = wizard.movingMicPlot {
                VStack(alignment: .leading, spacing: 6) {
                    Text(wizard.movingMicRunning ? "Live average (updates about once a second)" : "Moving-mic average")
                        .font(.subheadline.weight(.semibold))
                    ResponsePlotView(model: plot).frame(minHeight: 220)
                }
            }
            if finished, let o = wizard.outcome {
                Label((wizard.isLeftRight ? "Left: " : "") + o.headline, systemImage: o.isUsable ? "checkmark.circle" : "xmark.octagon")
                    .foregroundStyle(o.isUsable ? (o.verdict == .pass ? Color.green : Color.orange) : Color.red)
                if let r = wizard.rightOutcome {
                    Label("Right: " + r.headline, systemImage: r.isUsable ? "checkmark.circle" : "xmark.octagon")
                        .foregroundStyle(r.isUsable ? (r.verdict == .pass ? Color.green : Color.orange) : Color.red)
                }
            }
            Text("Level \(Fmt.dbfs(wizard.levelDBFS)) peak (the level you checked). Magnitude only: this method measures no delay or impulse response.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
