import AppKit
import SwiftUI

/// The first-run setup assistant window (T33): what → microphone → output → next step + readiness checklist.
///
/// Silent by construction: the model only reads state. Buttons here open windows or System Settings panes; none plays
/// sound, starts the engine or asks for a permission. "Skip setup" is on every step.
public struct SetupAssistantView: View {
    @Bindable var model: SetupAssistantModel
    /// Opens another window of the app (the window root passes `openWindow`).
    var openWindowID: (String) -> Void
    /// Closes the assistant window.
    var close: () -> Void

    public init(model: SetupAssistantModel, openWindowID: @escaping (String) -> Void = { _ in }, close: @escaping () -> Void = {}) {
        self.model = model; self.openWindowID = openWindowID; self.close = close
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            stepBar.padding([.horizontal, .top], 16).padding(.bottom, 8)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    content
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer.padding(12)
        }
        .frame(minWidth: 560, minHeight: 520)
    }

    private var stepBar: some View {
        HStack(spacing: 6) {
            ForEach(SetupAssistantModel.Step.allCases, id: \.self) { s in
                Text(s.title)
                    .font(.caption.weight(s == model.step ? .semibold : .regular))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(s == model.step ? Color.accentColor.opacity(0.2) : Color.clear))
                    .foregroundStyle(s <= model.step ? .primary : .secondary)
                if s != .summary { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(model.step.rawValue + 1) of \(SetupAssistantModel.Step.allCases.count): \(model.step.title)")
    }

    @ViewBuilder
    private var content: some View {
        switch model.step {
        case .subject: SetupSubjectStep(model: model, openWindowID: openWindowID, close: close)
        case .microphone: SetupMicrophoneStep(model: model)
        case .output: SetupOutputStep(model: model)
        case .summary: SetupSummaryStep(model: model)
        }
    }

    private var footer: some View {
        HStack {
            Button("Skip setup") { model.skip(); close() }
                .help("Close the assistant. Open it again from the menu (when an output has no profile) or Options → Profiles → Setup assistant…")
            Spacer()
            if model.step > .subject {
                Button("Back") { model.back() }
            }
            if model.step == .summary {
                Button(primaryTitle) {
                    let id = model.performPrimaryAction()
                    if let id { activateApp(); openWindowID(id) }
                    close()
                }
                .keyboardShortcut(.defaultAction)
            } else {
                Button("Next") { model.next() }
                    .disabled(!model.canAdvance)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var primaryTitle: String {
        switch model.destination {
        case .measure: return SetupAssistantModel.routeTitle(.speakers)
        case .headphoneLibrary, .noMicHeadphones: return SetupAssistantModel.routeTitle(.headphones)
        case .noMicSpeakers, nil: return "Done"
        }
    }
}

// MARK: - Questions

/// A selectable answer: icon, title, one-line explanation.
private struct ChoiceRow: View {
    let title: String
    let detail: String
    let systemImage: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: systemImage).font(.title3).frame(width: 26).foregroundStyle(selected ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.callout.weight(.medium))
                    Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color.accentColor.opacity(0.1) : Color.secondary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.accentColor.opacity(0.6) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SetupSubjectStep: View {
    @Bindable var model: SetupAssistantModel
    var openWindowID: (String) -> Void
    var close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Welcome to MonitorPower").font(.title2.weight(.semibold))
            Text("Three quick questions, then a checklist. Nothing plays and nothing is changed until you choose to.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("What do you want to correct?").font(.headline).padding(.top, 6)
            ChoiceRow(title: "Speakers", detail: "Studio monitors, desktop or hi-fi speakers in your room. Measured with a microphone at your listening position.",
                      systemImage: "hifispeaker.2", selected: model.subject == .speakers) { model.subject = .speakers }
            ChoiceRow(title: "Headphones", detail: "Corrected from published measurements (AutoEq). No microphone needed.",
                      systemImage: "headphones", selected: model.subject == .headphones) { model.subject = .headphones }
            routes
        }
    }

    /// T54: both routes one click away; "Next" walks through the questions and the readiness checklist instead.
    private var routes: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Know what you need? Go straight there:").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                route(.speakers, systemImage: "waveform.badge.mic")
                route(.headphones, systemImage: "headphones")
            }
            Text("Or click Next for a mic question, the output and a readiness checklist.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 8)
    }

    private func route(_ subject: SetupAssistantModel.Subject, systemImage: String) -> some View {
        Button {
            let id = model.takeShortcut(subject)
            activateApp()
            openWindowID(id)
            close()
        } label: {
            Label(SetupAssistantModel.routeTitle(subject) + "…", systemImage: systemImage).frame(maxWidth: .infinity)
        }
        .controlSize(.large)
    }
}

private struct SetupMicrophoneStep: View {
    @Bindable var model: SetupAssistantModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Do you have a measurement microphone?").font(.headline)
            Text("A USB measurement mic, or an XLR measurement mic plugged into an audio interface. A calibration file usually comes with the mic (often downloaded by serial number).")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.subject == .headphones {
                NoticeText(text: "Headphones are corrected from AutoEq's measurements either way, so this only changes the advice.")
            }
            ChoiceRow(title: "Yes, with its calibration file", detail: "The most accurate measurements.",
                      systemImage: "mic.fill", selected: model.micAnswer == .micWithCalibration) { model.micAnswer = .micWithCalibration }
            ChoiceRow(title: "Yes, but no calibration file", detail: "Fine for bass and mids; the top octave can be off by a few dB.",
                      systemImage: "mic", selected: model.micAnswer == .micWithoutCalibration) { model.micAnswer = .micWithoutCalibration }
            ChoiceRow(title: "Not yet", detail: "You'll get a short note on what to get, and what works without one.",
                      systemImage: "mic.slash", selected: model.micAnswer == .noMic) { model.micAnswer = .noMic }
            if model.micAnswer?.hasMic == true && model.subject != .headphones {
                Picker("The mic is connected to", selection: $model.inputUID) {
                    if model.inputs.isEmpty { Text("No input device found").tag(String?.none) }
                    ForEach(model.inputs) { d in Text(d.name).tag(Optional(d.uid)) }
                }
                .padding(.top, 4)
                .onChange(of: model.inputUID) { _, _ in model.refresh() }
            }
        }
    }
}

private struct SetupOutputStep: View {
    @Bindable var model: SetupAssistantModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.subject == .headphones ? "Which output are your headphones on?" : "Which output are your speakers on?")
                .font(.headline)
            if model.outputs.isEmpty {
                NoticeText(text: "No output device found. Connect one and it appears here.", systemImage: "speaker.slash")
            } else {
                Picker("Output", selection: $model.outputUID) {
                    ForEach(model.outputs) { d in
                        Text(d.outputIdentity.displayName + (d.uid == model.defaultOutput?.uid ? " (current output)" : "")).tag(Optional(d.uid))
                    }
                }
                .onChange(of: model.outputUID) { _, _ in model.refresh() }
                Text("Correction always follows the Mac's current output; MonitorPower picks the profile for whichever output is playing.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Summary

private struct SetupSummaryStep: View {
    @Bindable var model: SetupAssistantModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            destinationCard
            HStack {
                Text("Readiness").font(.headline)
                Spacer()
                Button("Check again") { model.refresh() }.controlSize(.small)
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.readiness) { item in
                    ReadinessRow(item: item) { model.perform($0) }
                }
            }
            Text("This checklist only reads the current state: it never asks for a permission or plays a sound.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refresh() }
    }

    @ViewBuilder
    private var destinationCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch model.destination {
            case .measure:
                Label("Measure your speakers", systemImage: "waveform.badge.mic").font(.headline)
                Text("The Measure window guides you through mic placement, a quiet level check (starting at −40 dBFS) and the sweeps, then fits the correction to a target. Sound only plays when you click a play button.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                if model.micAnswer == .micWithoutCalibration {
                    NoticeText(text: "Without a calibration file the result is still useful; import the file later and measure again for the top octave.")
                }
            case .headphoneLibrary:
                Label("Find your headphones", systemImage: "headphones").font(.headline)
                Text("Search AutoEq's measurements for your model, preview the correction and assign it to this output. It downloads the list once; nothing plays.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            case .noMicHeadphones:
                Label("No mic needed for headphones", systemImage: "headphones").font(.headline)
                Text("Headphones can't be measured with a room microphone anyway. AutoEq publishes corrections for thousands of models; pick yours and assign it to this output.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            case .noMicSpeakers:
                Label("Correction stays off until you measure", systemImage: "mic.slash").font(.headline)
                Text("Speakers are corrected for your room, so MonitorPower needs one measurement first. Until then the correction switch changes nothing you can hear.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                Text("What to get: an omnidirectional measurement mic with an individual calibration file — a USB model (no interface needed), or an XLR model plus an audio interface with phantom power. Then open this assistant again from the menu or Options.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            case nil:
                Label("No answers yet", systemImage: "questionmark.circle").font(.headline)
                Text("Go back to choose speakers or headphones, or close this window: the checklist below still applies.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if let out = model.outputDevice {
                Text("Output: \(out.outputIdentity.displayName)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.08)))
    }
}

/// One checklist row: state icon, title, current state and, when it needs attention, the fix and a settings button.
struct ReadinessRow: View {
    let item: SetupAssistantModel.ReadinessItem
    var onAction: (RecoveryAction) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 18)
                .accessibilityLabel(stateLabel)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.callout.weight(.medium))
                Text(item.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if item.state.needsAttention, let fix = item.fix {
                    Text(fix).font(.caption).fixedSize(horizontal: false, vertical: true)
                }
                if item.state.needsAttention, let a = item.action {
                    Button(a.label) { onAction(a) }.controlSize(.small).padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }
        .opacity(item.state == .notNeeded ? 0.6 : 1)
        .accessibilityElement(children: .contain)
    }

    private var icon: String {
        switch item.state {
        case .ok: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .problem: return "xmark.octagon.fill"
        case .unknown: return "questionmark.circle.fill"
        case .notNeeded: return "minus.circle"
        }
    }

    private var color: Color {
        switch item.state {
        case .ok: return .green
        case .warning: return .orange
        case .problem: return .red
        case .unknown: return .yellow
        case .notNeeded: return .secondary
        }
    }

    private var stateLabel: String {
        switch item.state {
        case .ok: return "Ready"
        case .warning: return "Warning"
        case .problem: return "Problem"
        case .unknown: return "Unknown"
        case .notNeeded: return "Not needed"
        }
    }
}

// MARK: - Window plumbing

/// Root of the "Setup Assistant" window: creates the model, marks it seen on appear, keeps the checklist live.
struct SetupAssistantWindowRoot: View {
    let app: AppModel
    @State private var model: SetupAssistantModel?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Group {
            if let model {
                SetupAssistantView(model: model, openWindowID: { openWindow(id: $0) },
                                   close: { dismissWindow(id: WindowID.setupAssistant) })
                    .task { await model.observeChanges() }
            } else {
                ProgressView()
            }
        }
        .onAppear {
            if model == nil { model = app.makeSetupAssistant() }
            model?.markShown()
        }
    }
}

/// Opens the setup assistant once on first launch (attach to a view that exists at launch, e.g. the menu-bar label).
/// Does nothing after the assistant was shown once (`AppSettings.setupAssistantSeen`).
struct SetupAssistantAutoOpen: ViewModifier {
    let app: AppModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.task {
            guard app.setupAssistantShouldAutoShow else { return }
            activateApp()
            openWindow(id: WindowID.setupAssistant)
        }
    }
}

extension View {
    /// First-launch trigger for the setup assistant (T33).
    func opensSetupAssistantOnFirstLaunch(_ app: AppModel) -> some View { modifier(SetupAssistantAutoOpen(app: app)) }
}
