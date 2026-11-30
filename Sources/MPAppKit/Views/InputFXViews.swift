import MPHost
import SwiftUI

// MARK: - Input effects (More → Monitoring)

/// Per-input strips of one input device: grouping (with "all mono" / "stereo pairs"), and per strip its own effect
/// chain, trim, mute, pan/balance, meters, latency and routes.
struct InputStripsSection: View {
    @Bindable var model: InputFXModel

    var body: some View {
        GroupBox("Input effects — a separate effect path for each input") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Picker("Input device", selection: Binding(get: { model.deviceUID }, set: { model.selectDevice($0) })) {
                        if model.inputs.isEmpty { Text("No input devices").tag(String?.none) }
                        ForEach(model.inputs) { d in Text("\(d.name) — \(d.inputChannels) in").tag(Optional(d.uid)) }
                    }
                    .frame(maxWidth: 360)
                    Spacer()
                    Toggle("Run input effects", isOn: Binding(get: { model.isRunning }, set: { model.setEnabled($0) }))
                        .toggleStyle(.switch)
                        .disabled(model.strips.isEmpty)
                }
                Text("Group the device's inputs into mono channels or stereo pairs. Each strip has its own plug-ins, level and routes, independent of the output correction.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Text("Group:").font(.caption)
                    Button("All mono") { model.applyPreset(.allMono) }.controlSize(.small)
                    Button("Stereo pairs") { model.applyPreset(.stereoPairs) }.controlSize(.small)
                    Spacer()
                    Button { model.addStrip(stereo: false) } label: { Label("Mono strip", systemImage: "plus") }
                        .controlSize(.small).disabled(model.unusedChannels.isEmpty)
                    Button { model.addStrip(stereo: true) } label: { Label("Stereo strip", systemImage: "plus") }
                        .controlSize(.small).disabled(model.unusedChannels.count < 2)
                }
                .disabled(model.deviceUID == nil)
                messages
                if model.strips.isEmpty {
                    Text("No strips yet. Pick a grouping above, or add a strip.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(model.strips) { s in InputStripCard(model: model, strip: s) }
                if !model.strips.isEmpty, !model.unusedChannels.isEmpty {
                    Text("Not processed: " + model.unusedChannels.map { "In \($0 + 1)" }.joined(separator: ", "))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Text("Headphones only for anything you hear: MonitorPower refuses speakers and asks you to confirm each headphone output once (shared with the sidetone). Effects never start by themselves.")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(4)
        }
        .onAppear { if model.catalogue.isEmpty { model.loadCatalogue() } }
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
        ForEach(model.issues, id: \.self) { NoticeText(text: $0, systemImage: "exclamationmark.triangle") }
        if let p = model.loadProblem { NoticeText(text: p, systemImage: "exclamationmark.triangle") }
        if let n = model.notice { Text(n).font(.caption).foregroundStyle(.secondary) }
        if let e = model.error { ErrorBanner(error: e, onRecover: nil, onDismiss: { model.error = nil }) }
    }
}

/// One strip: header (name, channels, meters, FX on, mute), trim/pan, effect chain, routes.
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
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Name", text: $name).frame(width: 130).onSubmit { model.rename(strip.id, name) }
                Menu(strip.layout.displayName + (strip.layout.isStereo ? " · stereo" : " · mono")) {
                    ForEach(model.layoutChoices(for: strip.id), id: \.self) { l in
                        Button(l.displayName + (l.isStereo ? " (stereo)" : " (mono)")) { model.setLayout(strip.id, l) }
                            .disabled(l == strip.layout)
                    }
                }
                .frame(width: 130)
                meters.frame(width: 110)
                Spacer()
                Toggle("FX", isOn: Binding(get: { !strip.fxBypassed }, set: { model.setFXBypassed(strip.id, !$0) }))
                    .toggleStyle(.switch).controlSize(.mini).help(strip.fxBypassed ? "Effects bypassed" : "Effects on")
                Toggle("Mute", isOn: Binding(get: { strip.muted }, set: { model.setMuted(strip.id, $0) })).controlSize(.small)
                Button { model.removeStrip(strip.id) } label: { Image(systemName: "trash") }.buttonStyle(.plain).help("Remove strip").accessibilityLabel("Remove strip")
            }
            HStack(spacing: 8) {
                Text("Trim").font(.caption).foregroundStyle(.secondary)
                Slider(value: Binding(get: { strip.gainDB }, set: { model.setGain(strip.id, $0.rounded()) }), in: -60...24).frame(width: 130)
                    .accessibilityLabel("Trim").accessibilityValue("\(Int(strip.gainDB)) dB")
                Text("\(Int(strip.gainDB)) dB").font(.caption.monospacedDigit()).frame(width: 46, alignment: .trailing)
                Text(strip.layout.isStereo ? "Balance" : "Pan").font(.caption).foregroundStyle(.secondary)
                Slider(value: Binding(get: { strip.pan }, set: { model.setPan(strip.id, ($0 * 20).rounded() / 20) }), in: -1...1).frame(width: 100)
                    .accessibilityLabel(strip.layout.isStereo ? "Balance" : "Pan").accessibilityValue(Self.panLabel(strip.pan))
                Text(Self.panLabel(strip.pan)).font(.caption.monospacedDigit()).frame(width: 34, alignment: .leading)
                Spacer()
                if let l = model.latencyText(strip.id) { Text(l).font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1) }
            }
            let rows = model.effectRows(strip.id)
            ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                EffectRowView(row: row, isFirst: i == 0, isLast: i == rows.count - 1,
                              onBypass: { model.setEffectBypass(row.id, in: strip.id, $0) },
                              onMix: { model.setEffectMix(row.id, in: strip.id, $0) },
                              onMove: { model.moveEffect(row.id, in: strip.id, by: $0) },
                              onEdit: { Task { await openEditor(row) } },
                              onRemove: { PluginEditorPresenter.close(slotID: row.id); model.removeEffect(row.id, from: strip.id) })
            }
            ForEach(strip.routes) { r in InputRouteRow(model: model, stripID: strip.id, route: r) }
            HStack {
                Menu("Add effect") {
                    if model.catalogue.isEmpty { Text("No effect plug-ins found") }
                    ForEach(model.catalogueGroups, id: \.manufacturer) { g in
                        Section(g.manufacturer + (g.plugins.first?.identifier.isApple == true ? "" : " — runs isolated")) {
                            ForEach(g.plugins) { d in Button(d.name) { model.addEffect(d, to: strip.id) } }
                        }
                    }
                }
                .frame(width: 120)
                Menu("Add route") {
                    Button("Monitor output (headphones)") { model.addRoute(.monitor, to: strip.id) }
                    Button("Sidetone (hear yourself)") { model.addRoute(.sidetone, to: strip.id) }
                    if model.isProcessedMicAvailable {
                        Button("Processed microphone (MonitorPower Mic)") { model.addRoute(.processedMic, to: strip.id) }
                    }
                }
                .frame(width: 120)
                if strip.routes.isEmpty { Text("No route: this strip is not heard anywhere.").font(.caption2).foregroundStyle(.orange) }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
        .onChange(of: strip.name) { _, n in name = n }
    }

    private var meters: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            let m = model.meters(strip.id)
            VStack(spacing: 2) {
                ForEach(0..<strip.layout.width, id: \.self) { c in
                    DBMeterBar(peakDBFS: m.flatMap { c < $0.count ? $0[c].peakDB : nil }, rmsDBFS: m.flatMap { c < $0.count ? $0[c].rmsDB : nil }, height: 5)
                }
            }
        }
    }

    static func panLabel(_ p: Double) -> String {
        abs(p) < 0.025 ? "C" : String(format: "%@%.0f", p < 0 ? "L" : "R", abs(p) * 100)
    }

    @MainActor
    private func openEditor(_ row: EffectRow) async {
        guard let unit = await model.unitForEditing(stripID: strip.id, slotID: row.id) else { return }
        let m = model, sid = strip.id
        PluginEditorPresenter.present(slot: unit, title: "\(row.name) — \(strip.name)") { data in
            m.saveEffectSettings(row.id, in: sid, data: data)
        }
    }
}

/// One route of a strip: on/off, kind, device + channels (not for the processed mic), send level, remove.
struct InputRouteRow: View {
    let model: InputFXModel
    let stripID: UUID
    let route: InputStripRoute

    var body: some View {
        HStack(spacing: 8) {
            Toggle("", isOn: Binding(get: { route.enabled }, set: { model.setRouteEnabled(route.id, in: stripID, $0) }))
                .toggleStyle(.switch).controlSize(.mini).labelsHidden().accessibilityLabel("Route enabled")
            Label(Self.kindLabel(route.destination.kind), systemImage: Self.icon(route.destination.kind))
                .font(.caption).frame(width: 110, alignment: .leading)
            if route.destination.kind == .processedMic {
                Text("MonitorPower Mic").font(.caption).frame(width: 290, alignment: .leading)
            } else {
                Picker("", selection: Binding(get: { route.destination.deviceUID }, set: { model.setRouteDevice(route.id, in: stripID, $0) })) {
                    if !model.outputs.contains(where: { $0.uid == route.destination.deviceUID }) {
                        Text("\(route.destination.deviceUID) (not connected)").tag(route.destination.deviceUID)
                    }
                    ForEach(model.outputs) { d in Text(d.name).tag(d.uid) }
                }
                .labelsHidden().frame(width: 180).accessibilityLabel("Route output")
                Picker("", selection: Binding(get: { route.destination.channels }, set: { model.setRouteChannels(route.id, in: stripID, $0) })) {
                    ForEach(model.channelChoices(forOutput: route.destination.deviceUID), id: \.self) { c in
                        Text(InputFXModel.channelLabel(c)).tag(c)
                    }
                }
                .labelsHidden().frame(width: 100).accessibilityLabel("Route channels")
            }
            Slider(value: Binding(get: { route.levelDB }, set: { model.setRouteLevel(route.id, in: stripID, $0.rounded()) }), in: -60...12)
                .frame(width: 90).accessibilityLabel("Route level").accessibilityValue("\(Int(route.levelDB)) dB")
            Text("\(Int(route.levelDB)) dB").font(.caption.monospacedDigit()).frame(width: 46, alignment: .trailing)
            Button { model.removeRoute(route.id, from: stripID) } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain).help("Remove route").accessibilityLabel("Remove route")
        }
        .opacity(route.enabled ? 1 : 0.6)
    }

    static func kindLabel(_ k: InputStripDestination.Kind) -> String {
        switch k { case .monitor: return "Monitor"; case .sidetone: return "Sidetone"; case .processedMic: return "Processed mic" }
    }

    static func icon(_ k: InputStripDestination.Kind) -> String {
        switch k { case .monitor: return "headphones"; case .sidetone: return "mic.and.signal.meter"; case .processedMic: return "mic.badge.plus" }
    }
}
