import MPCore
import MPProfile
import SwiftUI

/// The History tab of the More window (T37): outputs on the left, their measurements (newest first) with a checkbox
/// to pick up to two for the overlay, the overlay plot with a difference summary, the drift note, delete and "use as
/// this profile's measurement and refit".
public struct HistoryView: View {
    @Bindable var model: MeasurementHistoryModel

    public init(model: MeasurementHistoryModel) { self.model = model }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let e = model.error {
                ErrorBanner(error: e, onRecover: nil, onDismiss: { model.error = nil }).padding(.bottom, 6)
            }
            if model.isEmpty {
                VStack(spacing: 8) {
                    Text("No measurements yet").font(.headline)
                    Text("Every measurement you save from Measure… (or `mpcal fit --save-profile`) is kept here per output, so you can compare today with last month or before and after moving a speaker.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    outputList.frame(minWidth: 200, idealWidth: 230)
                    detail.frame(minWidth: 520)
                }
            }
        }
    }

    private var outputList: some View {
        List(selection: $model.selectedOutputKey) {
            ForEach(model.groups) { g in
                VStack(alignment: .leading, spacing: 2) {
                    Text(g.output.displayName).lineLimit(2)
                    Text("\(g.entries.count) measurement\(g.entries.count == 1 ? "" : "s")" + (g.assignedProfile.map { " · \($0.name)" } ?? ""))
                        .font(.caption2).foregroundStyle(.secondary)
                    if g.driftNote != nil {
                        Label("Changed since the profile's measurement", systemImage: "exclamationmark.triangle")
                            .font(.caption2).foregroundStyle(.orange)
                    }
                }
                .tag(Optional(g.id))
                .accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let g = model.selectedGroup {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(g.output.displayName).font(.title3.weight(.semibold))
                    if let n = g.driftNote { NoticeText(text: n, systemImage: "exclamationmark.triangle") }
                    Text("Tick one measurement to look at it, or two to overlay them (A = first ticked, B = second).")
                        .font(.caption).foregroundStyle(.secondary)
                    if let plot = model.overlayPlot {
                        ResponsePlotView(model: plot).frame(minHeight: 300)
                    }
                    if let s = model.differenceSummary {
                        NoticeText(text: s, systemImage: model.difference?.exceedsThreshold == true ? "exclamationmark.triangle" : "equal.circle")
                    }
                    entryTable(g)
                    if let n = model.notice { NoticeText(text: n, systemImage: "checkmark.circle") }
                    ForEach(model.issues, id: \.self) { NoticeText(text: $0, systemImage: "exclamationmark.triangle") }
                }
                .padding(12)
            }
        } else {
            Text("No output selected").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func entryTable(_ g: MeasurementHistoryModel.OutputGroup) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(g.entries) { e in
                HStack(alignment: .top, spacing: 8) {
                    Toggle("", isOn: Binding(get: { model.selectionLetter(e.id) != nil }, set: { _ in model.toggleSelection(e.id) }))
                        .labelsHidden().toggleStyle(HitTargetCheckboxStyle())
                        .accessibilityLabel("Overlay measurement of \(MeasurementHistoryModel.title(e))")
                    Text(model.selectionLetter(e.id) ?? " ").font(.caption.weight(.bold)).monospaced().frame(width: 12)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(MeasurementHistoryModel.title(e))
                        Text(MeasurementHistoryModel.details(e)).font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    let candidates = model.useCandidates(for: e.id)
                    if !candidates.isEmpty {
                        Menu("Use") {
                            ForEach(candidates) { p in
                                Button("As “\(p.name)”'s measurement and refit") { Task { await model.useAsMeasurement(e.id, profileID: p.id) } }
                            }
                        }
                        .menuStyle(.borderlessButton).fixedSize().disabled(model.busy)
                        .help("Make this the profile's stored measurement and refit it to its current target (no new sweep)")
                    }
                    Button { model.delete(e.id) } label: { Image(systemName: "trash").minimumHitTarget() }
                        .buttonStyle(.plain).help("Move this measurement to the Trash")
                        .accessibilityLabel("Delete measurement of \(MeasurementHistoryModel.title(e))")
                }
                .padding(.vertical, 2)
                Divider()
            }
        }
    }
}
