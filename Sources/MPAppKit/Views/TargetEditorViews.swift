import Charts
import MPCore
import MPCurves
import SwiftUI
import UniformTypeIdentifiers

// T48: the target curve editor sheet and its entry points. The plot is a dedicated Swift Charts view with the same
// axes, grid and series colours as `ResponsePlotView` (log 20 Hz–20 kHz, the standard axis frequencies, 5 dB grid), plus
// draggable nodes; `ResponsePlotView` itself has no interaction hooks and is left unchanged.

extension TargetEditorModel: Identifiable {}

/// Opens the target editor in a sheet. `targetID` nil starts from flat; a user target is edited in place, any other
/// target becomes the source of a new custom target (`newTarget` forces that for user targets too).
struct TargetEditorButton: View {
    let app: AppModel
    let title: String
    var targetID: String?
    var profileID: UUID?
    var newTarget = false
    var help = "Edit the target curve: drag nodes, type values, limit the corrected range"
    var onSaved: ((TargetCurve) -> Void)?

    @State private var model: TargetEditorModel?

    var body: some View {
        Button(title) { model = TargetEditorModel(app: app, targetID: targetID, profileID: profileID, newTarget: newTarget) }
            .help(help)
            .sheet(item: $model) { m in
                TargetEditorView(model: m, onSaved: onSaved, onClose: { model = nil })
            }
    }
}

/// The editor: name, plot with nodes, selected-node fields, correction limit, undo/redo/reset, CSV import/export and
/// Save / Save and use for this profile.
struct TargetEditorView: View {
    @Bindable var model: TargetEditorModel
    var onSaved: ((TargetCurve) -> Void)?
    var onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                TextField("Name", text: $model.name).textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                    .accessibilityLabel("Target name")
                Text(model.editingID == nil ? "New, based on \(model.sourceName)" : "Based on \(model.sourceName)")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { model.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                    .keyboardShortcut("z", modifiers: .command).disabled(!model.canUndo)
                Button { model.redo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }
                    .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!model.canRedo)
            }
            .labelStyle(.iconOnly)
            TargetEditorPlot(model: model)
                .frame(minHeight: 300)
                .task(id: model.revision) {
                    guard model.canUseForProfile else { return }
                    try? await Task.sleep(nanoseconds: 400_000_000)   // debounce: refit only once edits pause
                    if !Task.isCancelled { await model.updatePrediction() }
                }
            Text("Drag a node to move it · click the curve to add a node · Delete removes the selected node · ↑↓ 0.5 dB (⌥ 0.1, ⇧ 2) · ←→ select · ⌘←→ frequency")
                .font(.caption2).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 24) {
                NodeInspector(model: model)
                CorrectionLimitControls(model: model)
            }
            status
            Divider()
            HStack {
                Button("Reset to source") { model.resetToSource() }.disabled(!model.isModified)
                    .help("Back to \(model.sourceName) as it was when the editor opened (undoable)")
                Button("Import…") {
                    if let u = FilePanels.open(types: [.plainText, .commaSeparatedText, .data]) { model.importCSV(from: u) }
                }
                .help("Load a target file (CSV, REW text, AutoEq CSV) into the editor")
                Button("Export…") {
                    if let u = FilePanels.save(suggestedName: model.name + ".csv", type: .commaSeparatedText) {
                        do { try model.exportCSV().write(to: u, atomically: true, encoding: .utf8) } catch {
                            model.error = UserFacingError(title: "Couldn't export the target", message: error.localizedDescription)
                        }
                    }
                }
                .help("Save as CSV (frequency, dB) — readable by the target import here and by other programs")
                Spacer()
                Button("Cancel", role: .cancel) { onClose() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    do { let c = try model.save(); onSaved?(c); onClose() } catch {
                        model.error = UserFacingError(title: "Couldn't save the target", message: (error as? LocalizedError)?.errorDescription ?? "\(error)")
                    }
                }
                .disabled(!model.canSave)
                .keyboardShortcut(model.canUseForProfile ? nil : .defaultAction)
                if model.canUseForProfile {
                    Button("Save and use for this profile") {
                        Task {
                            if await model.saveAndUseForProfile() {
                                if let id = model.editingID, let c = model.app.targets.curve(id: id) { onSaved?(c) }
                                onClose()
                            }
                        }
                    }
                    .disabled(!model.canSave)
                    .keyboardShortcut(.defaultAction)
                    .help("Save, then refit this profile's stored measurement to the curve — no new sweep. Tone trims stay as they are.")
                }
            }
        }
        .padding(16)
        .frame(minWidth: 760, minHeight: 640)
    }

    @ViewBuilder private var status: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(model.problems.enumerated()), id: \.offset) { _, p in
                Label(p.errorDescription ?? "\(p)", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red)
            }
            if let e = model.error {
                HStack {
                    Label("\(e.title): \(e.message)", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
                    Button("Dismiss") { model.error = nil }.controlSize(.small)
                }
            }
            if model.canUseForProfile {
                if model.busy {
                    HStack { ProgressView().controlSize(.small); Text("Refitting the stored measurement…").font(.caption) }
                } else if let p = model.predictionProblem {
                    Text("Prediction: \(p)").font(.caption).foregroundStyle(.secondary)
                } else if model.prediction != nil {
                    Text(model.predictionRevision == model.revision ? "Predicted: the stored measurement refitted to this curve (not saved)."
                         : "Updating the prediction…").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let n = model.notice { Text(n).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

/// Numeric fields of the selected node.
private struct NodeInspector: View {
    @Bindable var model: TargetEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Selected node").font(.headline)
            if let i = model.selection, let n = model.selectedNode {
                HStack {
                    Button { model.selectAdjacent(forward: false) } label: { Image(systemName: "chevron.left").minimumHitTarget() }
                        .buttonStyle(.plain).accessibilityLabel("Previous node")
                    Text("Node \(i + 1) of \(model.nodes.count)").monospacedDigit()
                    Button { model.selectAdjacent(forward: true) } label: { Image(systemName: "chevron.right").minimumHitTarget() }
                        .buttonStyle(.plain).accessibilityLabel("Next node")
                }
                LabeledContent("Frequency (Hz)") {
                    TextField("Hz", value: Binding(get: { n.frequency }, set: { model.setNode(i, frequency: $0, levelDB: n.levelDB) }),
                              format: .number.precision(.significantDigits(1...5)))
                        .frame(width: 90).multilineTextAlignment(.trailing)
                        .accessibilityLabel("Node \(i + 1) frequency in hertz")
                }
                LabeledContent("Level (dB)") {
                    HStack(spacing: 4) {
                        TextField("dB", value: Binding(get: { n.levelDB }, set: { model.setNode(i, frequency: n.frequency, levelDB: $0) }),
                                  format: .number.precision(.fractionLength(0...2)))
                            .frame(width: 70).multilineTextAlignment(.trailing)
                            .accessibilityLabel("Node \(i + 1) level in decibels")
                        Stepper("", onIncrement: { model.nudgeLevel(up: true) }, onDecrement: { model.nudgeLevel(up: false) })
                            .labelsHidden().accessibilityLabel("Node \(i + 1) level")
                    }
                }
                Button("Delete node", role: .destructive) { model.deleteNode() }
                    .disabled(model.nodes.count <= EditableTarget.minimumNodeCount)
                    .controlSize(.small)
            } else {
                Text("None — click a node or press → to select one.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(width: 260, alignment: .leading)
    }
}

/// "Limit correction to" toggle and range fields.
private struct CorrectionLimitControls: View {
    @Bindable var model: TargetEditorModel

    var body: some View {
        let limit = model.target.correctionLimit
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Limit correction to", isOn: Binding(get: { limit != nil }, set: { model.setLimit(enabled: $0) }))
                .toggleStyle(.checkbox)
                .help("Fits to this target only correct inside this range; the measurement is left alone outside it")
            if let l = limit {
                HStack {
                    TextField("From", value: Binding(get: { l.lowHz }, set: { model.setLimit(enabled: true, lowHz: $0) }),
                              format: .number.precision(.significantDigits(1...5)))
                        .frame(width: 80).multilineTextAlignment(.trailing).accessibilityLabel("Correct from, hertz")
                    Text("Hz to")
                    TextField("To", value: Binding(get: { l.highHz }, set: { model.setLimit(enabled: true, highHz: $0) }),
                              format: .number.precision(.significantDigits(1...5)))
                        .frame(width: 80).multilineTextAlignment(.trailing).accessibilityLabel("Correct up to, hertz")
                    Text("Hz")
                }
                Text("Narrows the fit band of every fit to this target (it never widens it).")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Off: the fit's usual band (and the measurement's usable range) applies.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Plot

/// The editable curve on the standard log-frequency axes, with the stored measurement and the predicted refit behind
/// it when opened from a measured profile. Mouse: drag a node; press on the curve to add a node (and keep dragging it).
/// Keyboard (when focused): ↑↓ level (⌥ fine, ⇧ coarse), ←→ select, ⌘←→ frequency, Delete. VoiceOver: one adjustable
/// element per node ("Node 3, 105 Hz, +4.5 dB"), with actions to change the frequency or delete it.
struct TargetEditorPlot: View {
    @Bindable var model: TargetEditorModel
    @FocusState private var focused: Bool
    @State private var drag: DragState = .idle
    @State private var hover = PlotHover()
    @Environment(\.colorSchemeContrast) private var contrast

    enum DragState: Equatable {
        case idle
        case none                                  // the press hit nothing
        case node(index: Int, offset: CGSize)      // node centre − pointer
    }

    static let hitRadius: CGFloat = 10

    var dbRange: ClosedRange<Double> {
        let m = model.nodes.map { abs($0.levelDB) }.max() ?? 0
        return m > 13 ? -21...21 : -15...15
    }

    var body: some View {
        // T74: the width decides which frequency labels fit (minus the y-label gutter, about 28 pt).
        GeometryReader { geo in
            plot(xTicks: FrequencyAxis.ticks(width: max(1, geo.size.width - 28), labelWidth: ChartChrome.frequencyLabelWidth))
        }
    }

    private func plot(xTicks: FrequencyAxis.Ticks) -> some View {
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        let curve = model.target.response(on: grid)
        let bg = model.backgroundCurves()
        let range = dbRange
        let curveStyle = SeriesStyle.default(for: .target)
        let curvePoints = zip(curve.frequencies, curve.magnitudeDB).enumerated().map { PlotPoint(id: $0, frequency: $1.0, db: $1.1) }
        return Chart {
            if let l = model.target.correctionLimit {
                ForEach(outsideSpans(l), id: \.lowerBound) { s in
                    RectangleMark(xStart: .value("From", s.lowerBound), xEnd: .value("To", s.upperBound),
                                  yStart: .value("Low", range.lowerBound), yEnd: .value("High", range.upperBound))
                        .foregroundStyle(ResponsePlotView.regionColor.opacity(0.16))
                }
            }
            if let m = bg.measured { line(m, "Measured", .measurement, range) }
            if let p = bg.predicted { line(p, "Predicted after refit", .predicted, range) }
            ForEach(Array(zip(curve.frequencies, curve.magnitudeDB).enumerated()), id: \.offset) { _, p in
                LineMark(x: .value("Frequency", p.0), y: .value("Level", clamp(p.1, range)), series: .value("Trace", "Target"))
                    .foregroundStyle(curveStyle.color)
                    .lineStyle(StrokeStyle(lineWidth: 2.2))
            }
            ForEach(Array(model.nodes.enumerated()), id: \.offset) { i, n in
                PointMark(x: .value("Frequency", n.frequency), y: .value("Level", clamp(n.levelDB, range)))
                    .symbol(.circle)
                    .symbolSize(i == model.selection ? 150 : 70)
                    .foregroundStyle(i == model.selection ? Color.accentColor : curveStyle.color)
            }
        }
        .chartXScale(domain: PlotModel.frequencyDomain, type: .log)
        .chartYScale(domain: range)
        .chartXAxis { ResponsePlotView.frequencyAxis(xTicks, highContrast: contrast == .increased) }
        .chartYAxis {
            AxisMarks(position: .leading, values: .stride(by: 5)) { v in
                AxisGridLine()
                AxisValueLabel { if let d = v.as(Double.self) { Text(String(format: "%.0f", d)) } }
            }
        }
        .chartPlotStyle { $0.clipped() }
        .chartOverlay { proxy in
            GeometryReader { geo in
                let frame = proxy.plotFrame.map { geo[$0] } ?? .zero
                ZStack(alignment: .topLeading) {
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { v in dragChanged(v, proxy: proxy, frame: frame) }
                            .onEnded { _ in dragEnded() })
                    ForEach(Array(model.nodes.indices), id: \.self) { i in
                        nodeElement(i, at: position(of: model.nodes[i], proxy: proxy, frame: frame, range: range))
                    }
                    // T74: hover crosshair with the target's level under the pointer.
                    PlotCrosshairLayer(hover: hover, mapping: PlotMapping(rect: frame, dbRange: range),
                                       series: [CrosshairSeries(label: "Target", color: curveStyle.color, points: curvePoints, showsDot: true)],
                                       compact: false)
                }
                .onContinuousHover(coordinateSpace: .local) { hover.update($0) }
            }
        }
        .focusable()
        .focused($focused)
        .onKeyPress(phases: [.down, .repeat]) { press in handleKey(press) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Target curve editor")
        .accessibilityValue(PlotSummary.describe(PlotTrace(label: "Target", role: .target, response: curve), target: nil, band: nil)
                            + ". \(model.nodes.count) nodes.")
        .overlay(alignment: .topTrailing) { legend(bg) }
    }

    @ChartContentBuilder
    private func line(_ r: FrequencyResponse, _ label: String, _ role: TraceRole, _ range: ClosedRange<Double>) -> some ChartContent {
        let style = SeriesStyle.default(for: role)
        let pts = PlotModel.decimate(r, maxPoints: 240)
        ForEach(pts) { p in
            LineMark(x: .value("Frequency", p.frequency), y: .value("Level", clamp(p.db, range)), series: .value("Trace", label))
                .foregroundStyle(style.color.opacity(0.8))
                .lineStyle(style.stroke)
        }
    }

    private func legend(_ bg: (measured: FrequencyResponse?, predicted: FrequencyResponse?)) -> some View {
        HStack(spacing: 10) {
            swatch("Target", SeriesStyle.default(for: .target), solid: true)
            if bg.measured != nil { swatch("Measured", SeriesStyle.default(for: .measurement)) }
            if bg.predicted != nil { swatch("Predicted after refit", SeriesStyle.default(for: .predicted)) }
            if model.target.correctionLimit != nil {
                Rectangle().fill(ResponsePlotView.regionColor.opacity(0.35)).frame(width: 12, height: 8)
                Text("Not corrected").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(4)
        .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
        .padding(6)
        .accessibilityHidden(true)
    }

    private func swatch(_ label: String, _ style: SeriesStyle, solid: Bool = false) -> some View {
        HStack(spacing: 4) {
            Path { p in p.move(to: CGPoint(x: 0, y: 5)); p.addLine(to: CGPoint(x: 18, y: 5)) }
                .stroke(style.color, style: solid ? StrokeStyle(lineWidth: 2.2) : style.stroke)
                .frame(width: 18, height: 10)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func nodeElement(_ i: Int, at p: CGPoint) -> some View {
        Color.clear
            .frame(width: 24, height: 24)
            .position(p)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityLabel(model.accessibilityLabel(forNode: i))
            .accessibilityAddTraits(model.selection == i ? [.isSelected] : [])
            .accessibilityHint("Swipe up or down to change the level by 0.5 dB")
            .accessibilityAdjustableAction { dir in
                model.selection = i
                model.nudgeLevel(up: dir == .increment)
            }
            .accessibilityAction { model.selection = i }
            .accessibilityAction(named: "Raise frequency") { model.selection = i; model.nudgeFrequency(up: true) }
            .accessibilityAction(named: "Lower frequency") { model.selection = i; model.nudgeFrequency(up: false) }
            .accessibilityAction(named: "Delete node") { _ = model.deleteNode(i) }
    }

    private func clamp(_ v: Double, _ r: ClosedRange<Double>) -> Double { min(max(v, r.lowerBound), r.upperBound) }

    private func outsideSpans(_ l: TargetCorrectionLimit) -> [ClosedRange<Double>] {
        var out: [ClosedRange<Double>] = []
        if l.lowHz > 20.01 { out.append(20...l.lowHz) }
        if l.highHz < 19_999 { out.append(l.highHz...20_000) }
        return out
    }

    private func position(of n: TargetNode, proxy: ChartProxy, frame: CGRect, range: ClosedRange<Double>) -> CGPoint {
        let x = proxy.position(forX: n.frequency) ?? 0
        let y = proxy.position(forY: clamp(n.levelDB, range)) ?? 0
        return CGPoint(x: frame.minX + x, y: frame.minY + y)
    }

    private func value(at p: CGPoint, proxy: ChartProxy, frame: CGRect) -> (hz: Double, db: Double)? {
        guard let f = proxy.value(atX: p.x - frame.minX, as: Double.self),
              let d = proxy.value(atY: p.y - frame.minY, as: Double.self) else { return nil }
        return (f, d)
    }

    private func dragChanged(_ v: DragGesture.Value, proxy: ChartProxy, frame: CGRect) {
        let range = dbRange
        if drag == .idle {
            focused = true
            let start = v.startLocation
            let hits = model.nodes.indices.map { i -> (Int, CGFloat) in
                let p = position(of: model.nodes[i], proxy: proxy, frame: frame, range: range)
                return (i, hypot(p.x - start.x, p.y - start.y))
            }.filter { $0.1 <= Self.hitRadius }
            if let (i, _) = hits.min(by: { $0.1 < $1.1 }) {
                let p = position(of: model.nodes[i], proxy: proxy, frame: frame, range: range)
                model.beginDrag(i)
                drag = .node(index: i, offset: CGSize(width: p.x - start.x, height: p.y - start.y))
            } else if let (f, _) = value(at: start, proxy: proxy, frame: frame),
                      let curveY = proxy.position(forY: clamp(model.target.level(at: f), range)),
                      abs(frame.minY + curveY - start.y) <= Self.hitRadius,
                      let i = model.addNode(frequency: f) {
                model.beginDrag(i)
                drag = .node(index: i, offset: .zero)
            } else {
                model.selection = nil
                drag = .none
            }
            return
        }
        guard case .node(let i, let off) = drag else { return }
        let p = CGPoint(x: v.location.x + off.width, y: v.location.y + off.height)
        guard let (f, d) = value(at: p, proxy: proxy, frame: frame) else { return }
        model.moveNode(i, frequency: f, levelDB: (d * 10).rounded() / 10)   // 0.1 dB grid while dragging
    }

    private func dragEnded() {
        if case .node = drag { model.endDrag() }
        drag = .idle
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        let step: TargetEditorModel.Step = press.modifiers.contains(.option) ? .fine : (press.modifiers.contains(.shift) ? .coarse : .normal)
        switch press.key {
        case .upArrow, .downArrow:
            if model.selection == nil { model.selectAdjacent(forward: true) }
            model.nudgeLevel(up: press.key == .upArrow, step: step)
        case .leftArrow, .rightArrow:
            if press.modifiers.contains(.command) { model.nudgeFrequency(up: press.key == .rightArrow, step: step) }
            else { model.selectAdjacent(forward: press.key == .rightArrow) }
        case .delete, .deleteForward:
            guard model.selection != nil else { return .ignored }
            model.deleteNode()
        case .escape:
            guard model.selection != nil else { return .ignored }
            model.selection = nil
        default:
            return .ignored
        }
        return .handled
    }
}

// MARK: - Targets list actions

/// Per-row actions of the More window's Targets list (T48): edit, duplicate, rename, export.
struct TargetRowActions: View {
    @Bindable var manager: ProfileManagerModel
    let target: TargetCurve
    @State private var editor: TargetEditorModel?
    @State private var renaming = false
    @State private var newName = ""

    var body: some View {
        let lib = manager.app.targets
        let editable = lib.isEditorTarget(id: target.id)
        Menu {
            Button(editable ? "Edit…" : "Edit as new custom target…") {
                editor = TargetEditorModel(app: manager.app, targetID: target.id)
            }
            Button("Duplicate") {
                do { try manager.app.duplicateTarget(id: target.id) } catch { report(error) }
            }
            if !lib.isBuiltIn(id: target.id) {
                Button("Rename…") { newName = target.displayName; renaming = true }
            }
            Button("Export CSV…") {
                guard let u = FilePanels.save(suggestedName: target.displayName + ".csv", type: .commaSeparatedText) else { return }
                do { try lib.exportCSV(id: target.id).write(to: u, atomically: true, encoding: .utf8) } catch { report(error) }
            }
        } label: {
            Image(systemName: "ellipsis.circle").minimumHitTarget()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Edit, duplicate, rename or export this target")
        .accessibilityLabel("Actions for target \(target.displayName)")
        .sheet(item: $editor) { m in TargetEditorView(model: m, onClose: { editor = nil }) }
        .alert("Rename target", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Rename") {
                do { try manager.app.renameTarget(id: target.id, to: newName) } catch { report(error) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func report(_ error: Error) {
        manager.error = UserFacingError(title: "Target", message: (error as? LocalizedError)?.errorDescription ?? "\(error)")
    }
}
