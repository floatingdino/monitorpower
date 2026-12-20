import AppKit
import RTHost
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
            Text("Audio Unit and VST3 effects run on everything your Mac plays, together with this profile's correction. "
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
                        ForEach(effects.vst3Quarantined) { q in
                            HStack(alignment: .firstTextBaseline) {
                                NoticeText(text: "VST3 switched off: \(q.reason).", systemImage: "exclamationmark.octagon")
                                Button("Allow again") { effects.allowVST3Again(q) }.controlSize(.small)
                                    .help("Roomtone checks \(q.name) in a separate process again the next time it is loaded")
                            }
                        }
                        ForEach(effects.vst3Skipped, id: \.self) { NoticeText(text: "VST3 skipped: \($0)", systemImage: "info.circle") }
                    }
                }
                HStack {
                    Menu("Add effect") {
                        if effects.catalogue.isEmpty { Text("No effect plug-ins found") }
                        ForEach(effects.catalogueGroups, id: \.manufacturer) { g in
                            Section(g.manufacturer + ChainStateEditing.sectionNote(g.plugins.first)) {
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
                    Button(effects.isScanningVST3 ? "Scanning…" : "Scan VST3") { effects.scanVST3() }
                        .disabled(effects.isScanningVST3)
                        .help("Look for VST3 effects in the Library/Audio/Plug-Ins/VST3 folders. Each plug-in is opened in a separate process, so one that crashes is skipped instead of taking Roomtone down.")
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
                                  onEditGeneric: { Task { await openEditor(row, generic: true) } },
                                  onRemove: { PluginEditorPresenter.close(slotID: row.id); effects.remove(row.id) })
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    @MainActor
    private func openEditor(_ row: EffectRow, generic: Bool = false) async {
        guard let unit = await effects.unitForEditing(row.id) else { return }
        let fx = effects
        PluginEditorPresenter.present(slot: unit, title: "\(row.name) — \(effects.profile?.name ?? "")", preferGeneric: generic,
                                      onBypass: { fx.setBypass(row.id, $0) }) { data in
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
    /// "Generic controls" (T59): the generated editor even when the plug-in has its own (or its own fails to load).
    var onEditGeneric: (() -> Void)?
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
                        Text(row.manufacturer + row.hostingNote)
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
            if let onEditGeneric {
                Menu {
                    Button("Plug-in's own editor", action: onEdit)
                    Button("Generic controls", action: onEditGeneric)
                } label: { Text("Edit…") } primaryAction: { onEdit() }
                    .controlSize(.small).fixedSize().disabled(!row.isInstalled)
                    .help("Open the plug-in's editor (or generic controls if it has none). The arrow offers generic controls.")
            } else {
                Button("Edit…", action: onEdit).controlSize(.small).disabled(!row.isInstalled)
            }
            Button(action: onRemove) { Image(systemName: "trash") }.buttonStyle(.plain).help("Remove").accessibilityLabel("Remove \(row.name)")
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Plug-in editor window

/// Generated editor for plug-ins without their own view (T59, e.g. Airwindows): the unit's parameter groups, a
/// slider with name and formatted value per continuous parameter (log scale for frequencies), a switch for on/off
/// parameters, a picker for indexed ones, read-only values, factory presets and the bypass switch. Live both ways.
struct GenericPluginEditorView: View {
    @Bindable var model: GenericPluginEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.slotName).font(.headline)
                    Text(model.manufacturer.isEmpty ? "Generic controls" : "\(model.manufacturer) · generic controls")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !model.factoryPresets.isEmpty {
                    Picker("Preset", selection: Binding(get: { model.selectedPreset }, set: { if let p = $0 { model.select(preset: p) } })) {
                        Text("—").tag(PluginPresetInfo?.none)
                        ForEach(model.factoryPresets, id: \.self) { p in Text(p.name).tag(Optional(p)) }
                    }
                    .frame(maxWidth: 220)
                }
                Toggle("Bypass", isOn: $model.isBypassed).toggleStyle(.switch).controlSize(.small)
            }
            .padding(12)
            Divider()
            if model.parameterCount == 0 {
                Text("This plug-in has no adjustable parameters.").foregroundStyle(.secondary).padding(16)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(model.groups) { g in
                            VStack(alignment: .leading, spacing: 6) {
                                if !g.name.isEmpty { Text(g.name).font(.subheadline.weight(.semibold)) }
                                ForEach(g.parameters) { p in GenericParameterRow(model: model, parameter: p) }
                            }
                        }
                    }
                    .padding(12)
                }
            }
        }
        .frame(minWidth: 460, minHeight: 200)
        .opacity(model.isBypassed ? 0.7 : 1)
    }
}

struct GenericParameterRow: View {
    let model: GenericPluginEditorModel
    let parameter: GenericEditorParameter

    var body: some View {
        HStack(spacing: 10) {
            Text(parameter.name).font(.callout).lineLimit(1).frame(width: 150, alignment: .leading).help(parameter.name)
            control
            Text(showsValue ? parameter.display : "").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                .lineLimit(1).frame(width: 100, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }

    /// Switches and pickers show their value themselves.
    private var showsValue: Bool {
        switch parameter.kind { case .slider, .readOnly: return true; case .toggle, .picker: return false }
    }

    @ViewBuilder
    private var control: some View {
        switch parameter.kind {
        case .slider:
            Slider(value: Binding(get: { parameter.position(of: parameter.value) },
                                  set: { model.setPosition($0, for: parameter.address) }), in: 0...1)
                .frame(minWidth: 180)
                .accessibilityLabel(parameter.name).accessibilityValue(parameter.display)
        case .toggle:
            Toggle("", isOn: Binding(get: { parameter.value >= 0.5 }, set: { model.set($0 ? 1 : 0, for: parameter.address) }))
                .toggleStyle(.switch).controlSize(.small).labelsHidden().frame(minWidth: 180, alignment: .leading)
                .accessibilityLabel(parameter.name)
        case let .picker(lo, names):
            Picker("", selection: Binding(get: { Int(parameter.value.rounded()) }, set: { model.set(Float($0), for: parameter.address) })) {
                ForEach(Array(names.enumerated()), id: \.offset) { i, n in Text(n).tag(lo + i) }
            }
            .labelsHidden().frame(minWidth: 180).accessibilityLabel(parameter.name)
        case .readOnly:
            Text("read-only").font(.caption).foregroundStyle(.tertiary).frame(minWidth: 180, alignment: .leading)
        }
    }
}

/// Presents a plug-in's editor in a panel (only on a user click): the plug-in's own view, or the generated one
/// when it has none, did not load within 5 s, or the user chose "Generic controls". The unit's settings are handed
/// back when the panel closes so they can be saved with the chain; the generic editor's bypass switch reports
/// through `onBypass`.
@MainActor
enum PluginEditorPresenter {
    private final class Entry: NSObject, NSWindowDelegate {
        let panel: NSPanel
        let slot: PluginSlot
        let generic: GenericPluginEditorModel?
        let onClose: (Data?) -> Void
        init(panel: NSPanel, slot: PluginSlot, generic: GenericPluginEditorModel?, onClose: @escaping (Data?) -> Void) {
            self.panel = panel; self.slot = slot; self.generic = generic; self.onClose = onClose
        }
        func windowWillClose(_ notification: Notification) {
            MainActor.assumeIsolated { generic?.close() }
            onClose(try? slot.stateData())
            MainActor.assumeIsolated { PluginEditorPresenter.open[slot.id] = nil }
        }
    }

    private static var open: [UUID: Entry] = [:]

    static func present(slot: PluginSlot, title: String, preferGeneric: Bool = false, onBypass: ((Bool) -> Void)? = nil,
                        onClose: @escaping (Data?) -> Void) {
        if let e = open[slot.id] {
            // Switching an open custom editor to generic controls: close it (its settings are saved) and reopen.
            if preferGeneric, e.generic == nil { e.panel.close() } else { e.panel.makeKeyAndOrderFront(nil); return }
        }
        slot.requestUserInterface(preferGeneric: preferGeneric) { ui in
            let vc: NSViewController
            var generic: GenericPluginEditorModel?
            switch ui {
            case let .custom(c): vc = c
            case .generic:
                let m = GenericPluginEditorModel(slot: slot)
                m.onBypassChange = onBypass
                generic = m
                vc = NSHostingController(rootView: GenericPluginEditorView(model: m))
            case let .unavailable(reason):
                vc = NSHostingController(rootView: Text("Plug-in unavailable: \(reason)").padding())
            }
            let fallback = NSSize(width: 520, height: min(640, CGFloat(160 + 34 * (generic?.parameterCount ?? 8))))
            let size = vc.preferredContentSize.width > 10 ? vc.preferredContentSize : fallback
            let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                                styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
            panel.title = title
            panel.contentViewController = vc
            panel.isReleasedWhenClosed = false
            let entry = Entry(panel: panel, slot: slot, generic: generic, onClose: onClose)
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

// MARK: - Microphones tab (tag "monitoring"): the inputs, with live levels, effects and where they go

/// The Options window's Microphones tab: the input section (T66: live levels of the selected device's channels as
/// soon as the tab is visible). Hearing yourself is an input sent to "My headphones" (T68); the menu's
/// "Hear yourself" switch turns those sends on and off.
struct MonitoringTab: View {
    let app: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                InputStripsSection(model: app.inputFX)
            }
            .padding(12)
        }
        .onAppear { app.inputFX.beginLevelMetering() }
        .onDisappear { app.inputFX.endLevelMetering() }
    }
}

/// The menu's "Hear yourself" row (T68): one switch over the inputs' "My headphones" sends, plus the headphone
/// confirmation, the auto-muted state, problems and the latency.
struct SidetoneSection: View {
    let model: SidetoneModel
    /// Kept for call sites; the row is always the compact menu row (the standalone sidetone box is gone, T68).
    var compact: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // T73: label on the left, switch flush with the popover's right edge (like the Correction switch).
            HStack {
                Label("Hear yourself", systemImage: "mic.and.signal.meter").font(.callout)
                Spacer(minLength: 8)
                Toggle("Hear yourself", isOn: Binding(get: { model.isOn }, set: { model.setEnabled($0) }))
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
            .help("Plays your inputs (after their effects) to your headphones. Set them up in Options → Microphones.")
            details
        }
    }

    @ViewBuilder
    private var details: some View {
        if let c = model.confirmation {
            VStack(alignment: .leading, spacing: 4) {
                Text("Are you listening on headphones on **\(c.outputName)**?").font(.caption).fixedSize(horizontal: false, vertical: true)
                Text(c.reason).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Cancel") { model.cancelConfirmation() }.controlSize(.small)
                    Button("I'm using headphones on this output") { model.confirmHeadphones() }.controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)   // T73: the box spans the menu's full width
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.12)))
        }
        if let r = model.autoMutedReason {
            Label("Muted: \(r)", systemImage: "speaker.slash.fill").font(.caption.weight(.semibold)).foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        ForEach(model.problems, id: \.self) { p in
            Text(p).font(.caption2).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        if model.isOn, let l = model.latencyText {
            Text("Latency \(l) · effects and level in Options → Microphones").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let e = model.error {
            ErrorBanner(error: e, onRecover: { a in if let url = a.settingsURL { model.app.environment.urlOpener.open(url) } },
                        onDismiss: { model.error = nil })
        }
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
