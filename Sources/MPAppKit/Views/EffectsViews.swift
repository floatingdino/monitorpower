import AppKit
import MPHost
import SwiftUI

// MARK: - Effects tab (More window)

/// Output plug-in chain of one profile: before/after the correction EQ, add from the catalogue, reorder, bypass,
/// mix, edit (plug-in window or generic parameters), missing-plug-in state.
struct EffectsTab: View {
    @Bindable var effects: EffectsModel
    @State private var addPosition: InsertPosition = .postEQ

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let e = effects.error { ErrorBanner(error: e, onRecover: nil, onDismiss: { effects.error = nil }) }
            HStack {
                Picker("Profile", selection: $effects.profileID) {
                    Text("Choose…").tag(UUID?.none)
                    ForEach(effects.app.profiles) { p in Text(p.name).tag(Optional(p.id)) }
                }
                .frame(maxWidth: 320)
                if effects.isActiveProfile {
                    Label("Playing now", systemImage: "speaker.wave.2").font(.caption).foregroundStyle(.green)
                }
                Spacer()
            }
            Text("Audio Unit effects run on everything your Mac plays, together with this profile's correction. "
                 + "Effects before the EQ are corrected too (e.g. a creative EQ or compressor); effects after it see the corrected sound (e.g. a limiter).")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if effects.profile == nil {
                Text("Select a profile to add effects to it.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        chainSection("Before the correction EQ", .preEQ)
                        chainSection("After the correction EQ", .postEQ)
                        ForEach(effects.problems, id: \.self) { NoticeText(text: $0, systemImage: "exclamationmark.triangle") }
                    }
                }
                HStack {
                    Menu("Add effect") {
                        if effects.catalogue.isEmpty { Text("No effect plug-ins found") }
                        ForEach(effects.catalogueGroups, id: \.manufacturer) { g in
                            Section(g.manufacturer + (g.plugins.first?.identifier.isApple == true ? "" : " — runs isolated")) {
                                ForEach(g.plugins) { d in Button(d.name) { effects.add(d, position: addPosition) } }
                            }
                        }
                    }
                    .frame(width: 140)
                    Picker("", selection: $addPosition) {
                        Text("before EQ").tag(InsertPosition.preEQ)
                        Text("after EQ").tag(InsertPosition.postEQ)
                    }
                    .labelsHidden().frame(width: 120).accessibilityLabel("Insert position")
                    Spacer()
                    if let n = effects.notice { Text(n).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .padding(12)
        .onAppear { if effects.catalogue.isEmpty { effects.loadCatalogue() } else { effects.refresh() } }
    }

    private func chainSection(_ title: String, _ position: InsertPosition) -> some View {
        GroupBox(title) {
            let rows = effects.rows(position)
            VStack(alignment: .leading, spacing: 6) {
                if rows.isEmpty { Text("None").font(.caption).foregroundStyle(.secondary) }
                ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                    EffectRowView(row: row, isFirst: i == 0, isLast: i == rows.count - 1,
                                  onBypass: { effects.setBypass(row.id, $0) },
                                  onMix: { effects.setMix(row.id, $0) },
                                  onMove: { effects.move(row.id, by: $0) },
                                  onPosition: { effects.setPosition(row.id, $0) },
                                  onEdit: { Task { await openEditor(row) } },
                                  onRemove: { PluginEditorPresenter.close(slotID: row.id); effects.remove(row.id) })
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    @MainActor
    private func openEditor(_ row: EffectRow) async {
        guard let unit = await effects.unitForEditing(row.id) else { return }
        let fx = effects
        PluginEditorPresenter.present(slot: unit, title: "\(row.name) — \(effects.profile?.name ?? "")") { data in
            fx.saveSettings(row.id, data: data)
        }
    }
}

/// One chain row.
struct EffectRowView: View {
    let row: EffectRow
    var isFirst = false
    var isLast = false
    var onBypass: (Bool) -> Void = { _ in }
    var onMix: (Float) -> Void = { _ in }
    var onMove: (Int) -> Void = { _ in }
    var onPosition: ((InsertPosition) -> Void)?
    var onEdit: () -> Void = {}
    var onRemove: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            VStack(spacing: 0) {
                Button { onMove(-1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.plain).disabled(isFirst).accessibilityLabel("Move \(row.name) up")
                Button { onMove(1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.plain).disabled(isLast).accessibilityLabel("Move \(row.name) down")
            }
            .font(.caption2)
            Toggle("", isOn: Binding(get: { !row.bypassed }, set: { onBypass(!$0) }))
                .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                .help(row.bypassed ? "Bypassed" : "On").accessibilityLabel("\(row.name) on")
            VStack(alignment: .leading, spacing: 1) {
                Text(row.name).fontWeight(.medium).foregroundStyle(row.bypassed ? .secondary : .primary)
                Group {
                    if !row.isInstalled {
                        Label("Missing plug-in — settings kept", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    } else {
                        Text(row.manufacturer + (row.runsIsolated ? " · runs isolated" : ""))
                    }
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
            .frame(minWidth: 160, alignment: .leading)
            Spacer()
            Text("Mix").font(.caption).foregroundStyle(.secondary)
            Slider(value: Binding(get: { Double(row.mix) }, set: { onMix(Float($0)) }), in: 0...1)
                .frame(width: 90).disabled(!row.isInstalled)
                .accessibilityLabel("\(row.name) mix").accessibilityValue("\(Int((row.mix * 100).rounded())) percent")
            Text("\(Int((row.mix * 100).rounded())) %").font(.caption.monospacedDigit()).frame(width: 40, alignment: .trailing)
            if let onPosition, let pos = row.position {
                Menu {
                    Button("Before the EQ") { onPosition(.preEQ) }.disabled(pos == .preEQ)
                    Button("After the EQ") { onPosition(.postEQ) }.disabled(pos == .postEQ)
                } label: { Image(systemName: "arrow.left.arrow.right") }
                    .menuStyle(.borderlessButton).frame(width: 34).help("Move before/after the correction EQ")
                    .accessibilityLabel("Move \(row.name) before or after the EQ")
            }
            Button("Edit…", action: onEdit).controlSize(.small).disabled(!row.isInstalled)
            Button(action: onRemove) { Image(systemName: "trash") }.buttonStyle(.plain).help("Remove").accessibilityLabel("Remove \(row.name)")
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Plug-in editor window

/// Generic parameter list (plug-ins without their own editor).
struct GenericParameterList: View {
    let model: GenericParameterViewModel
    @State private var rows: [GenericParameterViewModel.Row] = []

    var body: some View {
        List(rows) { r in
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(r.info.displayName)
                    Spacer()
                    Text(r.display).monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.caption)
                if r.info.isWritable, r.info.maxValue > r.info.minValue {
                    Slider(value: Binding(get: { Double(r.info.value) },
                                          set: { model.set(Float($0), for: r.info.address); rows = model.rows }),
                           in: Double(r.info.minValue)...Double(r.info.maxValue))
                    .accessibilityLabel(r.info.displayName).accessibilityValue(r.display)
                }
            }
        }
        .frame(minWidth: 360, minHeight: 300)
        .onAppear { rows = model.rows }
    }
}

/// Presents a plug-in's editor in a panel (only on a user click). The unit's settings are handed back when the
/// panel closes so they can be saved with the profile.
@MainActor
enum PluginEditorPresenter {
    private final class Entry: NSObject, NSWindowDelegate {
        let panel: NSPanel
        let slot: PluginSlot
        let onClose: (Data?) -> Void
        init(panel: NSPanel, slot: PluginSlot, onClose: @escaping (Data?) -> Void) {
            self.panel = panel; self.slot = slot; self.onClose = onClose
        }
        func windowWillClose(_ notification: Notification) {
            onClose(try? slot.stateData())
            PluginEditorPresenter.open[slot.id] = nil
        }
    }

    private static var open: [UUID: Entry] = [:]

    static func present(slot: PluginSlot, title: String, onClose: @escaping (Data?) -> Void) {
        if let e = open[slot.id] { e.panel.makeKeyAndOrderFront(nil); return }
        slot.requestUserInterface { ui in
            let vc: NSViewController
            switch ui {
            case let .custom(c): vc = c
            case let .generic(model): vc = NSHostingController(rootView: GenericParameterList(model: model))
            case let .unavailable(reason):
                vc = NSHostingController(rootView: Text("Plug-in unavailable: \(reason)").padding())
            }
            let size = vc.preferredContentSize.width > 10 ? vc.preferredContentSize : NSSize(width: 420, height: 360)
            let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                                styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
            panel.title = title
            panel.contentViewController = vc
            panel.isReleasedWhenClosed = false
            let entry = Entry(panel: panel, slot: slot, onClose: onClose)
            panel.delegate = entry
            open[slot.id] = entry
            panel.center()
            activateApp()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    /// Closes a slot's editor (before the slot is removed).
    static func close(slotID: UUID) { open[slotID]?.panel.close() }
}

// MARK: - Monitoring tab: sidetone + processed microphone

struct MonitoringTab: View {
    let app: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SidetoneSection(model: app.sidetone, compact: false)
                InputStripsSection(model: app.inputFX)
                if app.processedMic.isAvailable {
                    ProcessedMicSection(model: app.processedMic)
                } else {
                    GroupBox("Processed microphone") {
                        Text("Install the optional MonitorPower audio driver to send your processed microphone to other apps (see the driver guide).")
                            .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(4)
                    }
                }
            }
            .padding(12)
        }
    }
}

/// Sidetone controls. `compact` = the menu's one-line toggle (+ prompt and auto-muted state).
struct SidetoneSection: View {
    @Bindable var model: SidetoneModel
    var compact: Bool

    var body: some View {
        if compact {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: Binding(get: { model.isOn }, set: { model.setEnabled($0) })) {
                    Label("Hear yourself (sidetone)", systemImage: "mic.and.signal.meter")
                }
                .toggleStyle(.switch).controlSize(.small).font(.callout)
                details(compactMode: true)
            }
        } else {
            GroupBox("Sidetone — hear your microphone in your headphones") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Sidetone", isOn: Binding(get: { model.isOn }, set: { model.setEnabled($0) })).toggleStyle(.switch)
                    LabeledContent("Level") {
                        Slider(value: Binding(get: { model.settings.gainDB }, set: { model.setGain($0.rounded()) }), in: -60...12)
                            .accessibilityLabel("Sidetone level").accessibilityValue("\(Int(model.settings.gainDB)) dB")
                        Text("\(Int(model.settings.gainDB)) dB").monospacedDigit().frame(width: 56, alignment: .trailing)
                    }
                    Picker("Low cut", selection: Binding(get: { model.settings.highPassHz ?? 0 }, set: { model.setHighPass($0 > 0 ? $0 : nil) })) {
                        Text("Off").tag(0.0); Text("80 Hz").tag(80.0); Text("100 Hz").tag(100.0); Text("150 Hz").tag(150.0)
                    }
                    .frame(maxWidth: 260)
                    Toggle("Mute", isOn: Binding(get: { model.isMuted }, set: { model.setMuted($0) })).disabled(!model.isOn)
                    details(compactMode: false)
                    Text("Headphones only. MonitorPower refuses speakers, mutes itself if the output changes to speakers, and asks you to confirm each headphone output once.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if !model.app.settings.settings.sidetoneConfirmations.isEmpty {
                        Button("Forget confirmed headphone outputs (\(model.app.settings.settings.sidetoneConfirmations.count))") { model.forgetConfirmations() }
                            .controlSize(.small)
                    }
                }
                .padding(4)
            }
        }
    }

    @ViewBuilder
    private func details(compactMode: Bool) -> some View {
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
        if let r = model.autoMutedReason {
            Label("Muted: \(r)", systemImage: "speaker.slash.fill").font(.caption.weight(.semibold)).foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        if model.isOn, let l = model.latency {
            VStack(alignment: .leading, spacing: 1) {
                Text(String(format: "Latency %.1f ms", l.milliseconds)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if let g = l.guidance { Text(g).font(.caption2).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            }
        }
        if let e = model.error {
            ErrorBanner(error: e, onRecover: nil, onDismiss: { model.error = nil })
        }
    }
}

/// Processed microphone controls (driver installed only).
struct ProcessedMicSection: View {
    @Bindable var model: ProcessedMicModel

    var body: some View {
        GroupBox("Processed microphone for other apps") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Microphone", selection: Binding(get: { model.settings.inputUID }, set: { model.setInput($0) })) {
                    Text("Choose…").tag(String?.none)
                    ForEach(model.microphones) { d in Text(d.name).tag(Optional(d.uid)) }
                }
                .frame(maxWidth: 360)
                if let uid = model.settings.inputUID, let d = model.microphones.first(where: { $0.uid == uid }), d.inputChannels > 1 {
                    Picker("Channel", selection: Binding(get: { model.settings.inputChannels.first ?? 0 }, set: { model.setChannel($0) })) {
                        ForEach(0..<d.inputChannels, id: \.self) { Text("Input \($0 + 1)").tag($0) }
                    }
                    .frame(maxWidth: 200)
                }
                Toggle("Send to “MonitorPower Mic”", isOn: Binding(get: { model.isRunning }, set: { model.setEnabled($0) })).toggleStyle(.switch)
                if let ms = model.latencyMilliseconds { Text(String(format: "Latency %.1f ms", ms)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                Text("Input effects").font(.caption.weight(.semibold))
                ForEach(Array(model.rows.enumerated()), id: \.element.id) { i, row in
                    EffectRowView(row: row, isFirst: i == 0, isLast: i == model.rows.count - 1,
                                  onBypass: { model.setBypass(row.id, $0) }, onMove: { model.move(row.id, by: $0) },
                                  onRemove: { model.remove(row.id) })
                }
                Menu("Add input effect") {
                    ForEach(model.catalogue) { d in Button(d.name) { model.add(d) } }
                }
                .frame(width: 160)
                Divider()
                if model.settings.madeDefault {
                    Label("“MonitorPower Mic” is your default input. Turning this off puts back your previous one.", systemImage: "checkmark.circle")
                        .font(.caption)
                    Button("Restore my previous default input") { model.restoreDefaultInput() }.controlSize(.small)
                } else {
                    Button("Use for all apps (make “MonitorPower Mic” the default input)") { model.makeDefaultInput() }
                        .disabled(!model.isRunning).controlSize(.small)
                }
                Text("Apps set to “System default” or to “MonitorPower Mic” get the processed signal. Apps set to your microphone directly still get the raw signal.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let n = model.notice { Text(n).font(.caption).foregroundStyle(.secondary) }
                if let e = model.error { ErrorBanner(error: e, onRecover: nil, onDismiss: { model.error = nil }) }
            }
            .padding(4)
        }
        .onAppear { if model.catalogue.isEmpty { model.loadCatalogue() } }
    }
}

/// Horizontal output/input meter bar, −60…0 dBFS, with an optional RMS mark.
struct DBMeterBar: View {
    let peakDBFS: Double?
    var rmsDBFS: Double?
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { g in
            let pf = frac(peakDBFS), rf = frac(rmsDBFS)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(Color.secondary.opacity(0.15))
                RoundedRectangle(cornerRadius: 2).fill(color.opacity(0.45)).frame(width: g.size.width * pf)
                RoundedRectangle(cornerRadius: 2).fill(color).frame(width: g.size.width * rf)
            }
        }
        .frame(height: height)
        .accessibilityLabel("Level \(peakDBFS.map { Fmt.dbfs($0) } ?? "silent")")
    }

    private func frac(_ v: Double?) -> Double { max(0, min(1, ((v ?? -200) + 60) / 60)) }
    private var color: Color {
        guard let p = peakDBFS else { return .gray }
        return p >= -1 ? .red : p >= -6 ? .orange : .green
    }
}
