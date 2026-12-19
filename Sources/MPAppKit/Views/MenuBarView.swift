import SwiftUI
import MPProfile

/// The menu-bar popover (MenuBarExtra, window style): the correction switch (T53: on = corrected, off = bypassed —
/// there is no master off), current output, profile for this output, compact plot, limiter/load indicator, and
/// "Options…" / "Quit". An output without a profile shows a short empty state that opens the setup assistant (T54).
/// Targets, tone trims and the bypass loudness option live in the Options window (T52).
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
                if let notice = model.driverNotice {
                    NoticeText(text: notice, systemImage: "arrow.triangle.2.circlepath")
                }
                if let notice = model.virtualOutputNotice {
                    NoticeText(text: notice, systemImage: "exclamationmark.triangle")
                }
                if model.showsEmptyState { emptyState } else { outputSection }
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

    /// T73: the output's icon (headphones or speaker, tinted by the engine state) next to the title, and the output
    /// device directly under it — just the name while correcting, the name plus a short state otherwise.
    private var header: some View {
        let output = model.currentOutput ?? model.engineStatus.output
        let subtitle = Self.headerSubtitle(phase: model.engineStatus.phase, bypassed: model.engineStatus.bypassed,
                                           hasProfile: model.activeProfile?.profile != nil, safeMode: model.safeMode,
                                           introAcknowledged: model.settings.settings.introAcknowledged, output: output)
        return HStack {
            Image(systemName: Self.outputSymbol(output))
                .font(.system(size: 17)).foregroundStyle(statusColor)
                .frame(width: 22, alignment: .leading)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text("MonitorPower").font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help(subtitle)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if model.engineBusy { ProgressView().controlSize(.small) }
            // T53: the switch is the bypass. On = corrected; off = bypassed (uncorrected sound). Turning it on also
            // starts a stopped or failed engine (first time: the explanation below).
            Toggle("Correction", isOn: Binding(get: { model.isCorrecting },
                                               set: { on in Task { await model.setCorrected(on) } }))
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(model.engineBusy || model.safeMode)
                .accessibilityLabel("Correction")
                .accessibilityValue(model.isCorrecting ? "On" : "Bypassed")
                .help(switchHelp)
        }
    }

    /// Headphones when the output's data source says so, otherwise a speaker.
    static func outputSymbol(_ out: OutputIdentity?) -> String {
        guard let out else { return "speaker.slash" }
        return out.dataSource?.localizedCaseInsensitiveContains("headphone") == true ? "headphones" : "hifispeaker"
    }

    /// The line under the title (T73): the output ("Name · Data source") while correcting; with a short state
    /// appended ("… · Bypassed") otherwise; the state alone when there is no output.
    static func headerSubtitle(phase: EnginePhase, bypassed: Bool, hasProfile: Bool, safeMode: Bool,
                               introAcknowledged: Bool, output: OutputIdentity?) -> String {
        let state: String?
        switch phase {
        case .stopped:
            state = safeMode ? "Safe mode" : introAcknowledged ? "Not running" : "Not started yet"
        case .starting: state = "Starting…"
        case .running:
            state = bypassed ? "Bypassed" : hasProfile ? nil : "No profile"
        case .waitingForDevice: state = "Waiting for an output device"
        case .failed: state = "Stopped — see message"
        }
        let name = phase == .waitingForDevice ? nil : output.map { o in [o.name, o.dataSource].compactMap { $0 }.joined(separator: " · ") }
        return [name, state].compactMap { $0 }.joined(separator: " · ")
    }

    private var switchHelp: String {
        guard model.engineEnabled else { return "Start the correction" }
        return model.levelMatchedBypass
            ? "Off = bypass: the uncorrected sound at the correction's loudness, so the comparison is fair"
            : "Off = bypass: the uncorrected sound, bit for bit (usually louder than the correction)"
    }

    private var statusColor: Color {
        switch model.engineStatus.phase {
        case .running: return model.engineStatus.bypassed ? .orange : .green
        case .failed: return .red
        case .starting, .waitingForDevice: return .yellow
        case .stopped: return .secondary
        }
    }

    // MARK: Empty state (T54)

    /// The current output has no profile: one line and a button to the setup assistant (which leads to Measure or
    /// Headphones). Existing profiles can still be picked.
    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Nothing is corrected on this output yet. Measure your speakers or pick your headphones to set it up.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button {
                open(WindowID.setupAssistant)
            } label: {
                Label("Set up correction…", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            if !model.profiles.isEmpty, let out = model.currentOutput {
                profilePicker(for: out, title: "Or use a profile")
            }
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
                profilePicker(for: out)
                // T73: no "assigned to this device" commentary; only a problem with the profile is worth a line.
                if let problem = model.activeProfile?.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").font(.caption2).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !model.activePairs.isEmpty { pairsList }
                if model.levelMatchedBypass, model.engineStatus.bypassed, model.engineStatus.bypassGainDB < -0.05 {
                    Text("Bypass plays \(String(format: "%.1f", -model.engineStatus.bypassGainDB)) dB quieter to match the correction")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                // T56: the profile's plot with the live spectrum behind it, then the level meter; without a plot
                // (or a target to align to) the standalone compact spectrum + meter.
                if let plot = model.activePlot, plot.target != nil {
                    ResponsePlotView(model: plot, compact: true, liveSpectrum: LiveSpectrumFeed(model: model))
                        .legendTag(hearingTag, accessibility: "hearing adjustment on")
                        .frame(height: 160)
                    OutputMonitorView(model: model, compact: true, showsSpectrum: false)
                } else {
                    if let plot = model.activePlot {
                        ResponsePlotView(model: plot, compact: true)
                            .legendTag(hearingTag, accessibility: "hearing adjustment on")
                            .frame(height: 140)
                    }
                    OutputMonitorView(model: model, compact: true)
                }
            }
        } else {
            NoticeText(text: "No output device.", systemImage: "speaker.slash")
        }
    }

    /// HL3: "+ hearing" in the plot legend while the hearing layer changes the current output's sound.
    private var hearingTag: String? {
        model.hearing.isActive(for: model.activeProfile?.profile) ? "+ hearing" : nil
    }

    private func profilePicker(for out: OutputIdentity, title: String = "Profile") -> some View {
        Picker(title, selection: Binding<UUID?>(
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

    // MARK: Actions

    private var actions: some View {
        VStack(alignment: .leading, spacing: 2) {
            // T52/T54: Measure, Headphones and the setup assistant are reached from the empty state above or from
            // the Options window.
            menuButton("Options…", "gearshape") { open(WindowID.more) }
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
