import MPHost
import SwiftUI

// MARK: - Inputs (More → Monitoring) — one section since T55

/// The one input section: pick the input device → its inputs (mono or stereo pairs) → per input its plug-ins, level
/// and where it goes ("Other apps (MonitorPower Mic)" and/or "My headphones"), with live input/output meters.
/// One On/Off for the device with a status line. Replaces the separate "Input effects" and "Processed microphone"
/// sections (T27/T22).
struct InputStripsSection: View {
    @Bindable var model: InputFXModel

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                header
                InputLevelsOverview(model: model)
                StatusLine(model: model)
                Text(model.isProcessedMicAvailable
                     ? "Each input gets its own effects and level. Send it to other apps (they pick “MonitorPower Mic” as their microphone) and/or to your headphones."
                     : "Each input gets its own effects and level, played to your headphones. Install the optional MonitorPower audio driver to also send inputs to other apps.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                grouping
                messages
                if model.strips.isEmpty {
                    Text("To add effects, send an input to other apps or hear it in your headphones, choose how to use this device's inputs: “All mono” for microphones, “Stereo pairs” for keyboards and other stereo sources, or add one input. (The menu's “Hear yourself” switch sets up input 1 for you.)")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(model.strips) { s in InputStripCard(model: model, strip: s) }
                if !model.strips.isEmpty, !model.unusedChannels.isEmpty {
                    Text("Not used: " + model.unusedChannels.map { "In \($0 + 1)" }.joined(separator: ", "))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                OtherAppsFooter(model: model)
                Text("“Hear yourself” in the menu turns every “My headphones” send on or off (inputs going to other apps keep running). Headphones only for anything you hear: MonitorPower never plays inputs on speakers and asks you to confirm each headphone output once. Inputs never turn on by themselves.")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !model.app.settings.settings.sidetoneConfirmations.isEmpty {
                    Button("Forget confirmed headphone outputs (\(model.app.settings.settings.sidetoneConfirmations.count))") { model.forgetConfirmations() }
                        .controlSize(.small)
                }
            }
            .padding(4)
        } label: {
            Label("Inputs — microphones and instruments, with effects", systemImage: "mic")
        }
        .onAppear { if model.catalogue.isEmpty { model.loadCatalogue() } }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Picker("Input device", selection: Binding(get: { model.deviceUID }, set: { model.selectDevice($0) })) {
                if model.inputs.isEmpty { Text("No input devices").tag(String?.none) }
                if let uid = model.deviceUID, !model.inputs.contains(where: { $0.uid == uid }) {
                    Text("\(model.config?.deviceName ?? uid) (not connected)").tag(Optional(uid))
                }
                ForEach(model.inputs) { d in
                    Text("\(d.name) — \(d.inputChannels) in" + (d.isDefaultInput ? " (default input)" : "")).tag(Optional(d.uid))
                }
            }
            .frame(maxWidth: 380)
            Spacer()
            Toggle(isOn: Binding(get: { model.isRunning || model.isStarting }, set: { model.setEnabled($0) })) {
                Text(model.isRunning ? "On" : model.isStarting ? "Starting…" : "Off").font(.callout.weight(.semibold))
            }
            .toggleStyle(.switch)
            .disabled(model.strips.isEmpty && !model.isRunning)
            .accessibilityLabel("Inputs on")
            .help("Turns this device's inputs on or off")
        }
    }

    private var grouping: some View {
        HStack(spacing: 8) {
            Text("Use inputs as:").font(.caption)
            Button("All mono") { model.applyPreset(.allMono) }.controlSize(.small)
            Button("Stereo pairs") { model.applyPreset(.stereoPairs) }.controlSize(.small)
            Spacer()
            Menu {
                Button("Mono input") { model.addStrip(stereo: false) }.disabled(model.unusedChannels.isEmpty)
                Button("Stereo pair") { model.addStrip(stereo: true) }.disabled(model.unusedChannels.count < 2)
            } label: { Label("Add input", systemImage: "plus") }
                .controlSize(.small).fixedSize()
                .disabled(model.unusedChannels.isEmpty)
        }
        .disabled(model.deviceUID == nil)
    }

    @ViewBuilder
    private var messages: some View {
        if let c = model.confirmation {
            VStack(alignment: .leading, spacing: 4) {
                Text("Are you listening on headphones on **\(c.outputName)**?").font(.caption).fixedSize(horizontal: false, vertical: true)
                Text(c.reason).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Cancel") { model.cancelConfirmation() }.controlSize(.small)
                    Button("I'm using headphones on this output") { model.confirmHeadphones() }.controlSize(.small)
                }
            }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.12)))
        }
        ForEach(model.groupingProblems, id: \.self) { NoticeText(text: $0, systemImage: "exclamationmark.triangle") }
        if let p = model.loadProblem { NoticeText(text: p, systemImage: "exclamationmark.triangle") }
        if let n = model.notice { Text(n).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        if let e = model.error {
            ErrorBanner(error: e, onRecover: { a in if let url = a.settingsURL { model.app.environment.urlOpener.open(url) } },
                        onDismiss: { model.error = nil })
        }
    }
}

/// T66: the selected device's input channels with live level meters, shown as soon as the tab is visible
/// (metering only — nothing is played), or why they can't be shown (no device, microphone access, safe mode).
struct InputLevelsOverview: View {
    let model: InputFXModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch model.levelState {
            case .idle:
                EmptyView()
            case .noDevice:
                Label("No input device: connect a microphone or audio interface (MonitorPower's own devices are not listed).", systemImage: "mic.slash")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            case .needsPermission:
                HStack(spacing: 8) {
                    Label("MonitorPower needs microphone access to show your input levels.", systemImage: "mic.badge.xmark")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Allow Microphone Access…") { model.requestMicrophoneAccess() }.controlSize(.small)
                }
            case .denied:
                HStack(spacing: 8) {
                    Label("Microphone access is off, so every input is silent. Allow MonitorPower in System Settings → Privacy & Security → Microphone.",
                          systemImage: "mic.slash.fill")
                        .font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Open Microphone Settings") {
                        if let u = RecoveryAction.openMicrophoneSettings.settingsURL { model.app.environment.urlOpener.open(u) }
                    }.controlSize(.small)
                    Button("Check Again") { model.restartLevelMeter() }.controlSize(.small)
                }
            case .starting:
                Text("Reading input levels…").font(.caption).foregroundStyle(.secondary)
            case let .unavailable(reason):
                HStack(spacing: 8) {
                    Label("Input levels unavailable: \(reason)", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Try Again") { model.restartLevelMeter() }.controlSize(.small)
                }
            case .running:
                levels
            }
        }
    }

    private var levels: some View {
        // Snapshot: rows carry their own reading. Indexing `model.channelLevels[c]` inside the ForEach traps when
        // the meter stops (array emptied) and SwiftUI re-evaluates a stale row before its parent.
        let readings = Array(model.channelLevels.enumerated())
        let n = readings.count
        let cols = n > 4 ? 2 : 1
        return VStack(alignment: .leading, spacing: 4) {
            Text("Input levels" + (model.channelCount > n ? " (first \(n) of \(model.channelCount))" : "") + " — live, nothing is played")
                .font(.caption.weight(.semibold))
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: cols), alignment: .leading, spacing: 3) {
                ForEach(readings, id: \.offset) { c, r in
                    HStack(spacing: 6) {
                        Text("In \(c + 1)").font(.caption2.monospacedDigit()).frame(width: 34, alignment: .leading)
                        DBMeterBar(peakDBFS: r.peakDB > -119 ? r.peakDB : nil, rmsDBFS: r.rmsDB > -119 ? r.rmsDB : nil, height: 6)
                        Text(r.peakDB > -119 ? String(format: "%.0f", r.peakDB) : "—").font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary).frame(width: 26, alignment: .trailing)
                        Text(model.stripName(forChannel: c) ?? "").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            .frame(width: 70, alignment: .leading)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Input \(c + 1)" + (model.stripName(forChannel: c).map { ", \($0)" } ?? ""))
                    .accessibilityValue(r.peakDB > -119 ? String(format: "%.0f dBFS", r.peakDB) : "silent")
                }
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.06)))
    }
}

/// Coloured dot + "On — playing to Other apps and Scarlett 2i4", and what is wrong where (polled twice a second:
/// engine states are not observable).
struct StatusLine: View {
    let model: InputFXModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let s = model.status
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle().fill(Self.color(s.level)).frame(width: 8, height: 8)
                    Text(s.title).font(.caption.weight(.semibold))
                }
                ForEach(s.details, id: \.self) { d in
                    Text(d).font(.caption2).foregroundStyle(s.level == .problem ? .red : .orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    static func color(_ l: InputFXModel.RunStatus.Level) -> Color {
        switch l {
        case .off: return .gray
        case .starting: return .yellow
        case .running: return .green
        case .warning: return .orange
        case .problem: return .red
        }
    }
}

/// "Use MonitorPower Mic for all apps" (only with the driver, only once an input goes to other apps).
struct OtherAppsFooter: View {
    let model: InputFXModel

    var body: some View {
        let pm = model.app.processedMic
        if model.isProcessedMicAvailable, model.strips.contains(where: { model.sends($0.id, to: .otherApps) }) || pm.settings.madeDefault {
            VStack(alignment: .leading, spacing: 4) {
                Divider()
                if pm.settings.madeDefault {
                    Label("“MonitorPower Mic” is your default input. Turning the inputs off puts back your previous one.", systemImage: "checkmark.circle")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                    Button("Restore my previous default input") { pm.restoreDefaultInput() }.controlSize(.small)
                } else {
                    Button("Use for all apps (make “MonitorPower Mic” the default input)") { pm.makeDefaultInput() }
                        .disabled(!model.isProcessedMicRunning).controlSize(.small)
                }
                Text("In other apps (Zoom, FaceTime, QuickTime…) choose “MonitorPower Mic” as the microphone. Apps set to your interface directly still get the raw signal.")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let n = pm.notice { Text(n).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                if let e = pm.error { ErrorBanner(error: e, onRecover: nil, onDismiss: { pm.error = nil }) }
            }
        }
    }
}

/// One input: name, channels, live in/out meters, mute; where it goes; level; effects.
struct InputStripCard: View {
    let model: InputFXModel
    let strip: InputStrip
    @State private var name: String

    init(model: InputFXModel, strip: InputStrip) {
        self.model = model
        self.strip = strip
        _name = State(initialValue: strip.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("Name", text: $name).frame(width: 130).onSubmit { model.rename(strip.id, name) }
                    .accessibilityLabel("Input name")
                Menu(strip.layout.displayName + (strip.layout.isStereo ? " · stereo" : " · mono")) {
                    ForEach(model.layoutChoices(for: strip.id), id: \.self) { l in
                        Button(l.displayName + (l.isStereo ? " (stereo)" : " (mono)")) { model.setLayout(strip.id, l) }
                            .disabled(l == strip.layout)
                    }
                }
                .frame(width: 120)
                InputStripMeters(model: model, strip: strip)
                Spacer()
                Toggle("Mute", isOn: Binding(get: { strip.muted }, set: { model.setMuted(strip.id, $0) })).controlSize(.small)
                Button { model.removeStrip(strip.id) } label: { Image(systemName: "trash") }
                    .buttonStyle(.plain).help("Remove this input").accessibilityLabel("Remove input \(strip.name)")
            }
            destinations
            HStack(spacing: 8) {
                Text("Level").font(.caption).foregroundStyle(.secondary).frame(width: 48, alignment: .leading)
                Slider(value: Binding(get: { strip.gainDB }, set: { model.setGain(strip.id, $0.rounded()) }), in: -60...24).frame(width: 150)
                    .accessibilityLabel("Input level").accessibilityValue("\(Int(strip.gainDB)) dB")
                Text("\(Int(strip.gainDB)) dB").font(.caption.monospacedDigit()).frame(width: 46, alignment: .trailing)
                Spacer()
                if let l = model.latencyText(strip.id) { Text(l).font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1) }
            }
            effects
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
        .onChange(of: strip.name) { _, n in name = n }
    }

    // MARK: Where it goes

    /// One line per destination, like the effect rows: a switch and the name, then that destination's fields.
    /// Switched off, the kept choices stay visible but dimmed (as a bypassed effect).
    @ViewBuilder
    private var destinations: some View {
        let toApps = model.sends(strip.id, to: .otherApps)
        let toPhones = model.sends(strip.id, to: .headphones)
        let appsRoute = model.otherAppsRoute(strip.id)
        let phoneRoutes = model.headphoneRoutes(strip.id)
        VStack(alignment: .leading, spacing: 4) {
            Text("Goes to").font(.caption.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
                if model.isProcessedMicAvailable || appsRoute != nil {
                    GridRow {
                        destinationSwitch("Other apps", isOn: toApps) { model.setSends(strip.id, to: .otherApps, $0) }
                        destinationName("Other apps", detail: "MonitorPower Mic", isOn: toApps)
                        HStack(spacing: 8) {
                            if let r = appsRoute {
                                Spacer(minLength: 0)
                                routeLevel(r, label: "Other apps")
                            }
                        }
                        .disabled(!toApps).opacity(toApps ? 1 : 0.5)
                    }
                }
                let shown = toPhones ? phoneRoutes.filter(\.enabled) : phoneRoutes
                GridRow {
                    destinationSwitch("My headphones", isOn: toPhones) { model.setSends(strip.id, to: .headphones, $0) }
                    destinationName("My headphones", detail: "Never speakers", isOn: toPhones)
                    Group {
                        if let r = shown.first { HeadphoneRouteRow(model: model, stripID: strip.id, route: r) } else { Color.clear.frame(height: 1) }
                    }
                    .disabled(!toPhones).opacity(toPhones ? 1 : 0.5)
                }
                ForEach(shown.dropFirst()) { r in
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        HeadphoneRouteRow(model: model, stripID: strip.id, route: r).disabled(!toPhones).opacity(toPhones ? 1 : 0.5)
                    }
                }
                if !shown.isEmpty {
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        Text(strip.layout.isStereo ? "Balance" : "Pan").font(.caption).foregroundStyle(.secondary)
                            .gridColumnAlignment(.leading)
                        HStack(spacing: 8) {
                            Slider(value: Binding(get: { strip.pan }, set: { model.setPan(strip.id, ($0 * 20).rounded() / 20) }), in: -1...1).frame(width: 110)
                                .accessibilityLabel(strip.layout.isStereo ? "Balance" : "Pan").accessibilityValue(Self.panLabel(strip.pan))
                            Text(Self.panLabel(strip.pan)).font(.caption.monospacedDigit()).frame(width: 34, alignment: .leading)
                        }
                        .disabled(!toPhones).opacity(toPhones ? 1 : 0.5)
                    }
                }
            }
            if !toApps && !toPhones {
                Text("Not going anywhere yet: switch on where this input should go.").font(.caption2).foregroundStyle(.orange)
            }
            if toApps, appsRoute != nil, !model.isProcessedMicAvailable {
                Text("The MonitorPower audio driver is not installed, so this input can't reach other apps.").font(.caption2).foregroundStyle(.orange)
            }
        }
    }

    private func destinationSwitch(_ name: String, isOn: Bool, set: @escaping (Bool) -> Void) -> some View {
        Toggle("", isOn: Binding(get: { isOn }, set: set))
            .toggleStyle(.switch).controlSize(.mini).labelsHidden()
            .help(isOn ? "On" : "Off").accessibilityLabel("Goes to \(name)")
    }

    private func destinationName(_ name: String, detail: String, isOn: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(name).fontWeight(.medium).foregroundStyle(isOn ? .primary : .secondary)
            Text(detail).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(minWidth: 110, alignment: .leading)
    }

    private func routeLevel(_ r: InputStripRoute, label: String) -> some View {
        HStack(spacing: 8) {
            Slider(value: Binding(get: { r.levelDB }, set: { model.setRouteLevel(r.id, in: strip.id, $0.rounded()) }), in: -60...12)
                .frame(width: 90).accessibilityLabel("\(label) level").accessibilityValue("\(Int(r.levelDB)) dB")
            Text("\(Int(r.levelDB)) dB").font(.caption.monospacedDigit()).frame(width: 46, alignment: .trailing)
        }
    }

    // MARK: Effects

    @ViewBuilder
    private var effects: some View {
        let rows = model.effectRows(strip.id)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Effects").font(.caption.weight(.semibold))
                if !rows.isEmpty {
                    Toggle("On", isOn: Binding(get: { !strip.fxBypassed }, set: { model.setFXBypassed(strip.id, !$0) }))
                        .toggleStyle(.switch).controlSize(.mini).font(.caption)
                        .help(strip.fxBypassed ? "All effects of this input are bypassed" : "Effects on").accessibilityLabel("Effects on")
                }
                Spacer()
                Menu("Add effect") {
                    if model.catalogue.isEmpty { Text("No effect plug-ins found") }
                    ForEach(model.catalogueGroups, id: \.manufacturer) { g in
                        Section(g.manufacturer + (g.plugins.first?.identifier.isApple == true ? "" : " — runs isolated")) {
                            ForEach(g.plugins) { d in Button(d.name) { model.addEffect(d, to: strip.id) } }
                        }
                    }
                }
                .controlSize(.small).fixedSize()
            }
            if rows.isEmpty { Text("None — the input passes through unchanged.").font(.caption2).foregroundStyle(.secondary) }
            ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                EffectRowView(row: row, isFirst: i == 0, isLast: i == rows.count - 1,
                              onBypass: { model.setEffectBypass(row.id, in: strip.id, $0) },
                              onMix: { model.setEffectMix(row.id, in: strip.id, $0) },
                              onMove: { model.moveEffect(row.id, in: strip.id, by: $0) },
                              onEdit: { Task { await openEditor(row) } },
                              onEditGeneric: { Task { await openEditor(row, generic: true) } },
                              onRemove: { PluginEditorPresenter.close(slotID: row.id); model.removeEffect(row.id, from: strip.id) })
            }
        }
        .opacity(strip.fxBypassed && !rows.isEmpty ? 0.6 : 1)
    }

    static func panLabel(_ p: Double) -> String {
        abs(p) < 0.025 ? "C" : String(format: "%@%.0f", p < 0 ? "L" : "R", abs(p) * 100)
    }

    @MainActor
    private func openEditor(_ row: EffectRow, generic: Bool = false) async {
        guard let unit = await model.unitForEditing(stripID: strip.id, slotID: row.id) else { return }
        let m = model, sid = strip.id
        PluginEditorPresenter.present(slot: unit, title: "\(row.name) — \(strip.name)", preferGeneric: generic,
                                      onBypass: { m.setEffectBypass(row.id, in: sid, $0) }) { data in
            m.saveEffectSettings(row.id, in: sid, data: data)
        }
    }
}

/// "In" (raw input, before level and effects) and "Out" (after the effects) meters, plus the "no signal" hint.
struct InputStripMeters: View {
    let model: InputFXModel
    let strip: InputStrip

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            let inM = model.inputMeters(strip.id) ?? model.overviewInputMeters(strip.id)
            let outM = model.meters(strip.id)
            let hint = model.noSignalHint(strip.id)
            HStack(alignment: .center, spacing: 6) {
                VStack(alignment: .trailing, spacing: 2) {
                    Text("In").font(.system(size: 9)).foregroundStyle(.secondary)
                    Text("Out").font(.system(size: 9)).foregroundStyle(.secondary)
                }
                VStack(spacing: 3) {
                    bars(inM)
                    bars(outM)
                }
                .frame(width: 110)
                if hint != nil {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).help(hint ?? "")
                        .accessibilityLabel(hint ?? "")
                }
            }
        }
    }

    private func bars(_ m: [StripMeterReading]?) -> some View {
        VStack(spacing: 1) {
            ForEach(0..<strip.layout.width, id: \.self) { c in
                DBMeterBar(peakDBFS: m.flatMap { c < $0.count ? $0[c].peakDB : nil }, rmsDBFS: m.flatMap { c < $0.count ? $0[c].rmsDB : nil },
                           height: strip.layout.isStereo ? 3 : 5)
            }
        }
    }
}

/// One headphone destination of an input: device, channels, level (remove when there are several).
struct HeadphoneRouteRow: View {
    let model: InputFXModel
    let stripID: UUID
    let route: InputStripRoute

    var body: some View {
        HStack(spacing: 8) {
            Picker("", selection: Binding(get: { route.destination.deviceUID }, set: { model.setRouteDevice(route.id, in: stripID, $0) })) {
                if !model.outputs.contains(where: { $0.uid == route.destination.deviceUID }) {
                    Text("\(route.destination.deviceUID) (not connected)").tag(route.destination.deviceUID)
                }
                ForEach(model.outputs) { d in Text(d.name).tag(d.uid) }
            }
            .labelsHidden().frame(width: 186).accessibilityLabel("Headphone output")
            Picker("", selection: Binding(get: { route.destination.channels }, set: { model.setRouteChannels(route.id, in: stripID, $0) })) {
                ForEach(model.channelChoices(forOutput: route.destination.deviceUID), id: \.self) { c in
                    Text(InputFXModel.channelLabel(c)).tag(c)
                }
            }
            .labelsHidden().frame(width: 96).accessibilityLabel("Headphone channels")
            Spacer(minLength: 0)
            Slider(value: Binding(get: { route.levelDB }, set: { model.setRouteLevel(route.id, in: stripID, $0.rounded()) }), in: -60...12)
                .frame(width: 90).accessibilityLabel("Headphone level").accessibilityValue("\(Int(route.levelDB)) dB")
            Text("\(Int(route.levelDB)) dB").font(.caption.monospacedDigit()).frame(width: 46, alignment: .trailing)
            if model.headphoneRoutes(stripID).count > 1 {
                Button { model.removeRoute(route.id, from: stripID) } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.plain).help("Remove this output").accessibilityLabel("Remove headphone output")
            }
        }
    }
}
