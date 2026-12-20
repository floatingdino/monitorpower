import MPProfile
import SwiftUI

/// AutoEq headphone search → preview → import (with attribution) → assign.
public struct HeadphoneLibraryView: View {
    @Bindable var library: HeadphoneLibraryModel

    public init(library: HeadphoneLibraryModel) { self.library = library }

    public var body: some View {
        HSplitView {
            searchPane.frame(minWidth: 260, idealWidth: 300)
            detailPane.frame(minWidth: 420)
        }
        .frame(minWidth: 760, minHeight: 520)
        .task { if library.indexState == .idle { await library.loadIndex() } }
    }

    private var searchPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search headphones (e.g. HD 600)", text: $library.query)
                .textFieldStyle(.roundedBorder)
                .onChange(of: library.query) { library.queryChanged() }
                .onSubmit { Task { await library.selectBestMatch() } }
            Picker("Type", selection: $library.formFactor) {
                Text("All").tag(AutoEqFormFactor?.none)
                ForEach(AutoEqFormFactor.allCases, id: \.self) { f in Text(f.rawValue.capitalized).tag(Optional(f)) }
            }
            .pickerStyle(.menu)
            .onChange(of: library.formFactor) { Task { await library.search() } }
            indexStatus
            List(library.results, id: \.model.id) { r in
                Button { Task { await library.select(r.model) } } label: {
                    VStack(alignment: .leading) {
                        Text(r.model.name)
                        Text(r.model.sources.joined(separator: ", ")).font(.caption2).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(library.selectedModel?.id == r.model.id ? Color.accentColor.opacity(0.15) : Color.clear)
            }
        }
        .padding(10)
    }

    @ViewBuilder
    private var indexStatus: some View {
        switch library.indexState {
        case .idle: EmptyView()
        case .loading: HStack { ProgressView().controlSize(.small); Text("Loading the AutoEq list…").font(.caption) }
        case .ready(let note, let stale):
            HStack {
                NoticeText(text: note, systemImage: stale ? "wifi.slash" : "checkmark.circle")
                if stale { Button("Retry") { Task { await library.loadIndex(forceReload: true) } }.controlSize(.small) }
            }
        case .failed(let msg):
            VStack(alignment: .leading) {
                NoticeText(text: msg, systemImage: "wifi.slash")
                Button("Retry") { Task { await library.loadIndex(forceReload: true) } }.controlSize(.small)
            }
        }
    }

    private var detailPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let e = library.error {
                    ErrorBanner(error: e, onRecover: { _ in Task { await library.loadIndex(forceReload: true) } },
                                onDismiss: { library.error = nil })
                }
                if let model = library.selectedModel {
                    Text(model.name).font(.title2.weight(.semibold))
                    if model.entries.count > 1 {
                        Picker("Measured by", selection: Binding(
                            get: { library.selectedEntry?.id ?? model.preferred.id },
                            set: { id in if let e = model.entries.first(where: { $0.id == id }) { Task { await library.select(entry: e) } } })) {
                            ForEach(model.entries) { e in Text(e.sourceDescription).tag(e.id) }
                        }
                    }
                    if library.fetching { ProgressView("Downloading…") }
                    if let plot = library.previewPlot { ResponsePlotView(model: plot).frame(minHeight: 240) }
                    if let a = library.attributionText {
                        GroupBox("Source") { Text(a).font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    }
                    if let r = library.preview {
                        HStack {
                            Picker("Correction", selection: $library.refitTargetID) {
                                Text("AutoEq's own filters").tag(String?.none)
                                ForEach(library.refitTargets) { t in Text("Refit to \(t.displayName)").tag(Optional(t.id)) }
                            }
                            .disabled(r.curves == nil)
                            .help("Refit uses AutoEq's raw measurement and MonitorPower's headphone fitter against the chosen target.")
                            TargetPrimerButton(topic: .headphones)   // T80
                        }
                        if let f = library.refitResult {
                            Text("Refitted: \(f.filters.count) filters, preamp \(Fmt.db(f.preampDB)), error \(Fmt.db(f.before.rmsDB, decimals: 2, unit: "")) → \(Fmt.db(f.after.rmsDB, decimals: 2, unit: " dB RMS"))".replacingOccurrences(of: "+", with: ""))
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("\(r.imported.eq.left.filters.count) filters, preamp \(Fmt.db(r.imported.eq.left.preampDB))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(r.warnings, id: \.self) { NoticeText(text: $0, systemImage: "exclamationmark.circle") }
                        importForm
                    }
                } else {
                    Text("Search for your headphones on the left. Results come from the AutoEq project and are downloaded on demand.")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var importForm: some View {
        Form {
            TextField("Profile name", text: $library.profileName)
            Picker("Use for", selection: $library.assignOutputUID) {
                Text("Don't assign yet").tag(String?.none)
                ForEach(library.app.outputs) { d in
                    Text(d.name + (d.outputDataSource.map { " — \($0)" } ?? "")).tag(Optional(d.uid))
                }
            }
            if let uid = library.assignOutputUID, let ds = library.app.outputs.first(where: { $0.uid == uid })?.outputDataSource {
                Toggle("Only when “\(ds)” is selected", isOn: $library.assignDataSourceOnly)
            }
            HStack {
                Button("Import as profile") { library.importSelected() }.keyboardShortcut(.defaultAction)
                if let p = library.importedProfile {
                    Label("Imported “\(p.name)”", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }
        }
        .formStyle(.grouped)
    }
}
