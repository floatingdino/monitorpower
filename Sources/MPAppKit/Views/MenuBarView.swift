import SwiftUI
import MPProfile

/// The menu-bar popover (MenuBarExtra, window style): on/off, current output, profile for this
/// output, A/B bypass, compact plot, limiter/load indicator, and the entry points.
public struct MenuBarView: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    public init(model: AppModel) { self.model = model }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if model.safeMode {
                NoticeText(text: "Safe mode: correction, playback and permission requests are disabled.", systemImage: "lock.shield")
            }
            if model.showFirstRunIntro {
                FirstRunIntroView(model: model)
            } else {
                if let e = model.error {
                    ErrorBanner(error: e, onRecover: { a in Task { await model.performRecovery(a) } },
                                onDismiss: { model.error = nil })
                }
                if let notice = model.virtualOutputNotice {
                    NoticeText(text: notice, systemImage: "exclamationmark.triangle")
                }
                outputSection
                CoverageMenuSection(app: model)   // T42: "All audio corrected" / "2 apps not corrected"
                TapFallbackMenuSection(app: model)   // T50: "Level may be reduced (compatibility tap)"
                Divider()
                SidetoneSection(model: model.sidetone, compact: true)
                Divider()
                actions
            }
        }
        .padding(12)
        .frame(width: 340)
        .opensSetupAssistantOnFirstLaunch(model)   // T33 fallback if the menu-bar label's trigger didn't run
    }

    // MARK: Header

    private var header: some View {
        HStack {
            Image(systemName: "slider.horizontal.3").foregroundStyle(statusColor)
            VStack(alignment: .leading, spacing: 0) {
                Text("MonitorPower").font(.headline)
                Text(statusText).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if model.engineBusy { ProgressView().controlSize(.small) }
            Toggle("Correction", isOn: Binding(
                get: { model.engineEnabled || model.engineBusy && model.engineStatus.phase == .starting },
                set: { on in Task { await model.setEngineEnabled(on) } }))
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(model.engineBusy || model.safeMode)
                .accessibilityLabel("Correction on or off")
        }
    }

    private var statusText: String {
        switch model.engineStatus.phase {
        case .stopped: return "Correction off"
        case .starting: return "Starting…"
        case .running: return model.engineStatus.bypassed ? "Running — bypassed" : "Correcting \(model.engineStatus.output?.name ?? "this output")"
        case .waitingForDevice: return "Waiting for an output device"
        case .failed: return "Stopped — see message"
        }
    }

    private var statusColor: Color {
        switch model.engineStatus.phase {
        case .running: return model.engineStatus.bypassed ? .orange : .green
        case .failed: return .red
        case .starting, .waitingForDevice: return .yellow
        case .stopped: return .secondary
        }
    }

    // MARK: Output / profile

    /// Additional pairs that are on (T25): outputs, profile, bypass.
    private var pairsList: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Also playing on").font(.caption).foregroundStyle(.secondary)
            ForEach(model.activePairs) { p in
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.split.2x1").foregroundStyle(.secondary)
                    Text("Outputs \(p.pair.displayName)").monospacedDigit()
                    Text(p.bypassed ? "bypassed" : (p.profile?.name ?? "no correction"))
                        .foregroundStyle(.secondary).lineLimit(1)
                    if let problem = p.problem {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help(problem)
                    }
                }
                .font(.caption)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var outputSection: some View {
        if let out = model.currentOutput {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: out.dataSource?.localizedCaseInsensitiveContains("headphone") == true ? "headphones" : "hifispeaker")
                    VStack(alignment: .leading, spacing: 0) {
                        Text(out.name).font(.callout.weight(.medium)).lineLimit(1)
                        if let ds = out.dataSource { Text(ds).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                profilePicker(for: out)
                if let p = model.activeProfile?.profile { ActiveProfileTargetMenu(model: model, profile: p) }
                if let p = model.activeProfile?.profile { ActiveProfileToneTrims(model: model, profile: p) }   // T35
                if let info = model.activeProfile {
                    Text(info.reason + (info.problem.map { " — \($0)" } ?? "")).font(.caption2).foregroundStyle(.secondary)
                }
                if !model.activePairs.isEmpty { pairsList }
                Toggle(model.bypassLabel, isOn: Binding(get: { model.bypass }, set: { model.bypass = $0 }))
                    .disabled(!model.engineStatus.isRunning)
                    .font(.callout)
                    .help(model.levelMatchedBypass
                          ? "Uncorrected sound at the correction's loudness, so the comparison is fair"
                          : "Uncorrected sound, bit for bit (usually louder than the correction)")
                Toggle("Match loudness when bypassed", isOn: Binding(get: { model.levelMatchedBypass },
                                                                    set: { model.setLevelMatchedBypass($0) }))
                    .font(.caption)
                    .controlSize(.small)
                if model.levelMatchedBypass, model.engineStatus.bypassed, model.engineStatus.bypassGainDB < -0.05 {
                    Text("Bypass plays \(String(format: "%.1f", -model.engineStatus.bypassGainDB)) dB quieter to match the correction")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if let plot = model.activePlot {
                    ResponsePlotView(model: plot, compact: true)
                        .frame(height: 140)
                }
                if model.engineStatus.isRunning { outputMeter }
                indicators
            }
        } else {
            NoticeText(text: "No output device.", systemImage: "speaker.slash")
        }
    }

    private func profilePicker(for out: OutputIdentity) -> some View {
        Picker("Profile", selection: Binding<UUID?>(
            get: { model.activeProfile?.profile?.id },
            set: { model.assignToCurrentOutput($0) })) {
            Text("None (flat)").tag(UUID?.none)
            if !model.profiles.isEmpty { Divider() }
            ForEach(model.profiles) { p in
                Text(p.name).tag(Optional(p.id))
            }
        }
        .pickerStyle(.menu)
        .help(out.dataSource == nil ? "Profile used whenever this device is the output"
                                    : "Profile used for \(out.dataSource!) on this device")
    }

    /// Output level after correction + effects, refreshed 10× a second from the engine while the menu is open.
    private var outputMeter: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            let s = model.liveEngineStatus()
            HStack(spacing: 6) {
                Text("Out").font(.caption2).foregroundStyle(.secondary)
                DBMeterBar(peakDBFS: s.outputPeakDBFS, rmsDBFS: s.outputRMSDBFS)
                Text(s.outputPeakDBFS.map { $0 > -100 ? String(format: "%.0f dB", $0) : "—" } ?? "—")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
            }
        }
        .help("Output level after the correction and effects (peak, with the RMS level as the solid bar)")
    }

    private var indicators: some View {
        let s = model.engineStatus
        return HStack(spacing: 12) {
            Label(s.limitedFrames > 0 ? "Limiter engaged" : "Limiter idle",
                  systemImage: s.limitedFrames > 0 ? "exclamationmark.circle.fill" : "checkmark.circle")
                .foregroundStyle(s.limitedFrames > 0 ? .orange : .secondary)
            if s.isRunning {
                Text(String(format: "DSP %.1f%%", s.callbackLoad * 100)).foregroundStyle(.secondary)
                if let ms = s.addedLatencyMilliseconds { Text(String(format: "+%.1f ms", ms)).foregroundStyle(.secondary) }
                if s.effectsActive { Label("Effects", systemImage: "puzzlepiece.extension").foregroundStyle(.secondary) }
            }
        }
        .font(.caption2)
        .help("The safety limiter catches peaks above −0.3 dBFS after the correction. Engaged often = lower the preamp.")
    }

    // MARK: Actions

    private var actions: some View {
        VStack(alignment: .leading, spacing: 2) {
            menuButton("Measure…", "waveform.badge.mic") { open(WindowID.wizard) }
            menuButton("Headphones…", "headphones") { open(WindowID.headphones) }
            menuButton("More…", "ellipsis.circle") { open(WindowID.more) }
            menuButton("Setup assistant…", "checklist") { open(WindowID.setupAssistant) }   // T33
            Divider()
            menuButton("Quit MonitorPower", "power") {
                model.shutdown()
                NSApp.terminate(nil)
            }
        }
    }

    private func open(_ id: String) {
        activateApp()
        openWindow(id: id)
    }

    private func menuButton(_ title: String, _ image: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: image).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 3)
    }
}

/// First-run explanation shown before the System Audio Recording prompt.
struct FirstRunIntroView: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Before correction starts").font(.headline)
            Text("MonitorPower corrects everything your Mac plays, while you keep using your normal output devices. To do that it needs to hear what apps play: macOS will ask you to allow **System Audio Recording** for MonitorPower.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Text("Audio never leaves your Mac and nothing is recorded to disk. If MonitorPower stops or quits, your Mac goes straight back to normal playback.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("If you click “Don't Allow”, you can turn it on later in System Settings → Privacy & Security → Screen & System Audio Recording.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Not now") { model.dismissIntro() }
                Spacer()
                Button("Continue") { Task { await model.acknowledgeIntroAndStart() } }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}
