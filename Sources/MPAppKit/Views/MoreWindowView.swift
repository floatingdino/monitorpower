import MPCore
import MPCurves
import MPProfile
import SwiftUI
import UniformTypeIdentifiers

/// The "More" window: profiles, assignments, targets, mic calibration, effects, monitoring (sidetone,
/// processed microphone), settings.
public struct MoreWindowView: View {
    @Bindable var manager: ProfileManagerModel
    @State private var tab: String
    @State private var effects: EffectsModel?

    public init(manager: ProfileManagerModel, effects: EffectsModel? = nil, initialTab: String = "profiles") {
        self.manager = manager
        _effects = State(initialValue: effects)
        _tab = State(initialValue: initialTab)
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let e = manager.error {
                ErrorBanner(error: e, onRecover: nil, onDismiss: { manager.error = nil }).padding(8)
            }
            TabView(selection: $tab) {
                ProfilesTab(manager: manager).tabItem { Text("Profiles") }.tag("profiles")
                HistoryTab(manager: manager).tabItem { Text("History") }.tag("history")   // T37
                AssignmentsTab(manager: manager).tabItem { Text("Devices") }.tag("devices")
                TargetsTab(manager: manager).tabItem { Text("Targets") }.tag("targets")
                MicCalTab(manager: manager).tabItem { Text("Microphones") }.tag("mics")
                effectsTab.tabItem { Text("Effects") }.tag("effects")
                MonitoringTab(app: manager.app).tabItem { Text("Monitoring") }.tag("monitoring")
                SettingsTab(manager: manager).tabItem { Text("Settings") }.tag("settings")
            }
            .padding(8)
            if let n = manager.notice { NoticeText(text: n, systemImage: "checkmark.circle").padding(.bottom, 6) }
        }
        .frame(minWidth: 820, minHeight: 560)
    }

    @ViewBuilder
    private var effectsTab: some View {
        if let effects {
            EffectsTab(effects: effects)
        } else {
            ProgressView().onAppear { effects = manager.app.makeEffects() }
        }
    }
}

// MARK: - Profiles

private struct ProfilesTab: View {
    @Bindable var manager: ProfileManagerModel
    @State private var renaming: UUID?
    @State private var renameText = ""
    @State private var exportFormat: ExportFormat = .equalizerAPO

    var body: some View {
        HSplitView {
            VStack(alignment: .leading) {
                List(selection: $manager.selectedProfileID) {
                    ForEach(manager.app.profiles) { p in
                        VStack(alignment: .leading) {
                            Text(p.name)
                            Text("\(p.kind.rawValue) · \(p.source.rawValue) · \(p.filters.count) filters").font(.caption2).foregroundStyle(.secondary)
                        }
                        .tag(Optional(p.id))
                        .contextMenu {
                            Button("Rename…") { renaming = p.id; renameText = p.name }
                            Button("Duplicate") { manager.duplicate(p.id) }
                            Divider()
                            Button("Move to Trash", role: .destructive) { manager.delete(p.id) }
                        }
                    }
                }
                HStack {
                    Button { manager.newEmptyProfile() } label: { Image(systemName: "plus") }.help("New empty profile").accessibilityLabel("New empty profile")
                    Button("Import…") {
                        if let u = FilePanels.open() { manager.importProfile(from: u) }
                    }
                    Spacer()
                }
                .padding(6)
            }
            .frame(minWidth: 220, idealWidth: 250)
            editor.frame(minWidth: 520)
        }
        .sheet(item: Binding(get: { renaming.map(IdentifiedUUID.init) }, set: { renaming = $0?.id })) { item in
            VStack(alignment: .leading) {
                Text("Rename profile").font(.headline)
                TextField("Name", text: $renameText).frame(width: 280)
                HStack {
                    Spacer()
                    Button("Cancel") { renaming = nil }
                    Button("Rename") { manager.rename(item.id, to: renameText); renaming = nil }.keyboardShortcut(.defaultAction)
                }
            }
            .padding()
        }
    }

    @ViewBuilder
    private var editor: some View {
        if let d = manager.draft {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(d.name).font(.title3.weight(.semibold))
                        Spacer()
                        Toggle("Live audition", isOn: Binding(get: { manager.auditioning }, set: { manager.setAudition($0) }))
                            .disabled(!manager.canAudition)
                            .help(manager.canAudition ? "Play your edits through the running correction" : "Turn correction on to audition")
                    }
                    ProfileTargetSection(manager: manager)
                    ProfileToneTrimSection(manager: manager)   // T35
                    ProfileChannelAlignmentSection(manager: manager)   // T43
                    if let plot = manager.draftPlot { ResponsePlotView(model: plot).frame(minHeight: 200) }
                    if let c = manager.draftCorrectionPlot, !d.measurements.isEmpty {
                        ResponsePlotView(model: c, compact: true).frame(height: 110)
                    }
                    if let a = d.attribution {
                        NoticeText(text: "AutoEq: \(a.model), measured by \(a.source). \(AutoEqAttribution.notice)", systemImage: "quote.bubble")
                    }
                    if !d.isStereoLinked {
                        NoticeText(text: "This profile has separate left/right EQ; the editor shows and edits the left channel. The right channel's EQ is kept as it is.",
                                   systemImage: "exclamationmark.triangle")
                    }
                    filterTable(d)
                    HStack {
                        Text("Preamp")
                        TextField("dB", value: Binding(get: { d.preampDB }, set: { manager.setPreamp($0) }), format: .number.precision(.fractionLength(1)))
                            .frame(width: 70)
                        Text("dB")
                        if let h = manager.draftHeadroomDB, h > 0.05 {
                            NoticeText(text: "Peaks reach \(Fmt.db(h)) — lower the preamp to avoid limiting.", systemImage: "exclamationmark.triangle")
                        }
                        Spacer()
                        Button("Revert") { manager.revertDraft() }.disabled(!manager.isDirty)
                        Button("Save") { manager.saveDraft() }.disabled(!manager.isDirty).keyboardShortcut("s")
                    }
                    Divider()
                    HStack {
                        Picker("Export as", selection: $exportFormat) {
                            ForEach(ExportFormat.allCases) { Text($0.displayName).tag($0) }
                        }
                        .frame(maxWidth: 360)
                        Button("Export…") {
                            if let u = FilePanels.save(suggestedName: exportFormat.suggestedFileName(for: d)) {
                                manager.export(d.id, as: exportFormat, to: u)
                            }
                        }
                    }
                    if !d.notes.isEmpty { Text(d.notes).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                }
                .padding(12)
            }
        } else {
            Text("No profile selected").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func filterTable(_ d: Profile) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
                GridRow {
                    Text("On").bold(); Text("Type").bold(); Text("Frequency (Hz)").bold(); Text("Gain (dB)").bold(); Text("Q").bold(); Text("")
                }
                .font(.caption)
                ForEach(Array(d.filters.enumerated()), id: \.offset) { i, f in
                    GridRow {
                        Toggle("", isOn: Binding(get: { f.enabled }, set: { var g = f; g.enabled = $0; manager.setFilter(i, g) })).labelsHidden()
                            .toggleStyle(HitTargetCheckboxStyle()).accessibilityLabel("Filter \(i + 1) enabled")   // T40
                        Picker("", selection: Binding(get: { f.kind }, set: { var g = f; g.kind = $0; manager.setFilter(i, g) })) {
                            Text("Peak").tag(PEQFilter.Kind.peaking); Text("Low shelf").tag(PEQFilter.Kind.lowShelf)
                            Text("High shelf").tag(PEQFilter.Kind.highShelf); Text("Low pass").tag(PEQFilter.Kind.lowPass)
                            Text("High pass").tag(PEQFilter.Kind.highPass)
                        }
                        .labelsHidden().frame(width: 110).accessibilityLabel("Filter \(i + 1) type")
                        TextField("", value: Binding(get: { f.frequency }, set: { var g = f; g.frequency = $0; manager.setFilter(i, g) }),
                                  format: .number.precision(.fractionLength(0...1))).frame(width: 90).accessibilityLabel("Filter \(i + 1) frequency, hertz")
                        TextField("", value: Binding(get: { f.gainDB }, set: { var g = f; g.gainDB = $0; manager.setFilter(i, g) }),
                                  format: .number.precision(.fractionLength(1))).frame(width: 70).accessibilityLabel("Filter \(i + 1) gain, decibels")
                            .disabled(f.kind == .lowPass || f.kind == .highPass)
                        TextField("", value: Binding(get: { f.q }, set: { var g = f; g.q = $0; manager.setFilter(i, g) }),
                                  format: .number.precision(.fractionLength(2))).frame(width: 60).accessibilityLabel("Filter \(i + 1) Q")
                        Button { manager.removeFilter(i) } label: { Image(systemName: "minus.circle").minimumHitTarget() }.buttonStyle(.plain)
                            .help("Remove filter").accessibilityLabel("Remove filter \(i + 1)")
                    }
                    .controlSize(.large)   // T40: ≥ 24 pt rows
                }
            }
            Button { manager.addFilter() } label: { Label("Add filter", systemImage: "plus") }.controlSize(.small)
        }
    }
}

private struct IdentifiedUUID: Identifiable { let id: UUID }

// MARK: - History (T37)

/// Measurement history per output. The model is made on first show and reloaded when the profile store changes
/// (a new measurement saved, a profile refitted or reassigned).
private struct HistoryTab: View {
    @Bindable var manager: ProfileManagerModel
    @State private var model: MeasurementHistoryModel?

    var body: some View {
        Group {
            if let model {
                HistoryView(model: model)
            } else {
                ProgressView().onAppear { model = MeasurementHistoryModel(app: manager.app) }
            }
        }
        .padding(12)
        .onChange(of: manager.app.storeRevision) { _, _ in model?.reload() }
    }
}

// MARK: - Assignments

private struct AssignmentsTab: View {
    @Bindable var manager: ProfileManagerModel

    var body: some View {
        let table = manager.app.assignments
        VStack(alignment: .leading, spacing: 10) {
            Text("Which profile each output uses. MonitorPower switches automatically when you change the output or plug in headphones.")
                .font(.callout).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow { Text("Output").bold(); Text("Only for").bold(); Text("Profile").bold(); Text("Bypass").bold(); Text("") }
                ForEach(Array(table.assignments.enumerated()), id: \.offset) { _, a in
                    GridRow {
                        Text(a.match.deviceName ?? a.match.deviceUID ?? "?").lineLimit(1)
                        Text(a.match.dataSource ?? "any").foregroundStyle(.secondary)
                        Picker("", selection: Binding<UUID?>(get: { a.profileID }, set: { manager.setProfile($0, for: a.match) })) {
                            Text("No correction").tag(UUID?.none)
                            ForEach(manager.app.profiles) { p in Text(p.name).tag(Optional(p.id)) }
                        }
                        .labelsHidden().frame(width: 220).accessibilityLabel("Profile")
                        Toggle("", isOn: Binding(get: { a.bypassed }, set: { manager.setBypass($0, for: a.match) })).labelsHidden().accessibilityLabel("Bypass")
                        Button { manager.removeAssignment(a.match) } label: { Image(systemName: "trash").minimumHitTarget() }.buttonStyle(.plain).help("Remove assignment").accessibilityLabel("Remove assignment")
                    }
                }
            }
            HStack {
                Menu("Add output") {
                    ForEach(manager.app.outputs) { d in
                        Button(d.name) { manager.addAssignment(for: d.outputIdentity, dataSourceOnly: false) }
                        if let ds = d.outputDataSource {
                            Button("\(d.name) — only \(ds)") { manager.addAssignment(for: d.outputIdentity, dataSourceOnly: true) }
                        }
                    }
                }
                .frame(width: 160)
                Spacer()
            }
            let multi = manager.app.outputs.filter(\.hasMultiplePairs)
            if !multi.isEmpty {
                Divider()
                ChannelPairsSection(manager: manager, devices: multi)
            }
            Divider()
            Picker("Default profile (outputs without a rule)", selection: Binding<UUID?>(
                get: { table.defaultProfileID }, set: { manager.setDefaultProfile($0) })) {
                Text("No correction").tag(UUID?.none)
                ForEach(manager.app.profiles) { p in Text(p.name).tag(Optional(p.id)) }
            }
            .frame(maxWidth: 480)
            Toggle("Bypass all outputs", isOn: Binding(get: { table.globalBypass }, set: { manager.setGlobalBypass($0) }))
            Spacer()
        }
        .padding(12)
    }
}

/// Stereo pairs of devices with more than two outputs (T25): the default pair plus every other pair with an on/off
/// toggle, a profile picker and bypass. System audio is duplicated to every pair that is on.
private struct ChannelPairsSection: View {
    @Bindable var manager: ProfileManagerModel
    let devices: [DeviceSummary]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Channel pairs").font(.headline)
            Text("Send the corrected sound to more than one pair of outputs, each with its own profile — e.g. monitors on outputs 1–2 and headphones on 3–4.")
                .font(.callout).foregroundStyle(.secondary)
            ForEach(devices) { d in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(d.name) — \(d.outputChannels) outputs").font(.callout.weight(.medium))
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                        GridRow { Text("Outputs").bold(); Text("On").bold(); Text("Profile").bold(); Text("Bypass").bold(); Text("") }
                            .font(.caption)
                        ForEach(manager.pairRows(for: d)) { row in
                            GridRow {
                                Text(row.pair.displayName + (row.isDefault ? " (main)" : "")).monospacedDigit()
                                Toggle("", isOn: Binding(get: { row.enabled },
                                                         set: { manager.setPairEnabled($0, pair: row.pair, of: d) }))
                                    .labelsHidden().accessibilityLabel("Outputs \(row.pair.displayName) on")
                                    .disabled(row.isDefault || row.problem != nil)
                                    .help(row.isDefault ? "The main pair always plays" : "Play the corrected sound on outputs \(row.pair.displayName)")
                                Picker("", selection: Binding<UUID?>(get: { row.profileID },
                                                                     set: { manager.setPairProfile($0, pair: row.pair, of: d) })) {
                                    Text("No correction").tag(UUID?.none)
                                    ForEach(manager.app.profiles) { p in Text(p.name).tag(Optional(p.id)) }
                                }
                                .labelsHidden().frame(width: 220).accessibilityLabel("Profile for outputs \(row.pair.displayName)")
                                Toggle("", isOn: Binding(get: { row.bypassed },
                                                         set: { manager.setPairBypass($0, pair: row.pair, of: d) }))
                                    .labelsHidden().accessibilityLabel("Bypass outputs \(row.pair.displayName)")
                                Text(row.problem ?? row.reason).font(.caption2)
                                    .foregroundStyle(row.problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Targets

private struct TargetsTab: View {
    @Bindable var manager: ProfileManagerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            List {
                ForEach(manager.app.targets.all) { t in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(t.displayName + (t.isApproximation ? " (approximation)" : ""))
                            Text(t.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer()
                        Text(manager.app.targets.isBuiltIn(id: t.id) ? "Built-in" : (manager.app.targets.isEditorTarget(id: t.id) ? "Custom" : "Imported")).font(.caption).foregroundStyle(.secondary)
                        TargetRowActions(manager: manager, target: t)   // T48: edit / duplicate / rename / export
                        if !manager.app.targets.isBuiltIn(id: t.id) {
                            Button { manager.removeTarget(t.id) } label: { Image(systemName: "trash").minimumHitTarget() }.buttonStyle(.plain).help("Remove target").accessibilityLabel("Remove target \(t.displayName)")
                        }
                    }
                }
            }
            HStack {
                Button("Import target…") { if let u = FilePanels.open() { manager.importTarget(from: u) } }
                TargetEditorButton(app: manager.app, title: "New custom target…", targetID: nil)   // T48
                Text("CSV, REW text export or AutoEq CSV (frequency, dB).").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
    }
}

// MARK: - Mic calibration

private struct MicCalTab: View {
    @Bindable var manager: ProfileManagerModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            List {
                ForEach(manager.app.micCals.entries) { e in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(e.displayName)
                            Text(e.summary).font(.caption).foregroundStyle(.secondary)
                            let used = manager.inputs(using: e.id)
                            if !used.isEmpty { Text("Used for: " + used.joined(separator: ", ")).font(.caption2).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        Button { manager.removeMicCal(e.id) } label: { Image(systemName: "trash").minimumHitTarget() }.buttonStyle(.plain).help("Remove calibration").accessibilityLabel("Remove calibration")
                    }
                }
            }
            HStack {
                Button("Import calibration file…") { if let u = FilePanels.open() { manager.importMicCal(from: u) } }
                Text("miniDSP UMIK, REW .cal/.txt, Dayton EMM-6/UMM-6, CSV.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Calibrate a microphone…") { activateApp(); openWindow(id: WindowID.micCalibration) }
                Text("No file for a mic or input? Make one from a calibrated reference mic, a loopback cable or a speaker you measured before.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
    }
}

// MARK: - Settings

private struct SettingsTab: View {
    @Bindable var manager: ProfileManagerModel

    var body: some View {
        let s = manager.app.engineStatus
        Form {
            Section("General") {
                Toggle("Open MonitorPower at login", isOn: Binding(get: { manager.launchAtLogin }, set: { manager.setLaunchAtLogin($0) }))
                if let m = manager.loginItemMessage { Text(m).font(.caption).foregroundStyle(.secondary) }
            }
            if let hotkeys = manager.app.hotkeys { HotkeySettingsView(model: hotkeys) }
            Section("Audio") {
                InfoRow(label: "Output", value: s.output?.displayName ?? "—")
                InfoRow(label: "Sample rate", value: s.sampleRate > 0 ? "\(Int(s.sampleRate)) Hz" : "—")
                InfoRow(label: "Buffer", value: s.bufferFrames.map { "\($0) frames" } ?? "—")
                InfoRow(label: "Added latency", value: s.addedLatencyMilliseconds.map { String(format: "%.1f ms", $0) } ?? "—")
                InfoRow(label: "Effects", value: s.effectsActive ? "\(s.effectsLatencyFrames) frames latency" : "none")
                InfoRow(label: "DSP load", value: s.isRunning ? String(format: "%.1f %%", s.callbackLoad * 100) : "—")
                InfoRow(label: "Restarts", value: "\(s.restarts)")
                Text("MonitorPower follows your output's sample rate; it never changes device rates or volumes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Diagnostics") {
                Button("Export diagnostics…") {
                    if let u = FilePanels.save(suggestedName: "MonitorPower diagnostics.json", type: .json) { manager.exportDiagnostics(to: u) }
                }
                ForEach(manager.app.profileIssues, id: \.self) { NoticeText(text: $0, systemImage: "exclamationmark.triangle") }
            }
        }
        .formStyle(.grouped)
    }
}
