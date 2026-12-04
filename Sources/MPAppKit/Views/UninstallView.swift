import AppKit
import SwiftUI

/// Options → Settings section (T62): one button that opens the uninstall sheet. Place it inside the Settings `Form`.
public struct UninstallSection: View {
    @State private var model: UninstallModel
    @State private var showSheet = false

    public init(app: AppModel) {
        _model = State(initialValue: UninstallModel(system: LiveUninstallSystem(app: app), dryRun: app.safeMode))
    }

    /// Previews and tests: an explicit model.
    init(model: UninstallModel) { _model = State(initialValue: model) }

    public var body: some View {
        Section {
            HStack(alignment: .firstTextBaseline) {
                Text("Removes the MonitorPower audio driver (if installed), settings and caches. Your profiles and measurements stay unless you choose otherwise.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Uninstall MonitorPower…") { model.refresh(); showSheet = true }
            }
        } header: {
            Text("Uninstall")
        }
        .sheet(isPresented: $showSheet) { UninstallSheet(model: model, close: { showSheet = false }) }
    }
}

/// The confirmation sheet: what is on this Mac, what to remove, then the per-step results and the manual steps.
struct UninstallSheet: View {
    @Bindable var model: UninstallModel
    var close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Uninstall MonitorPower").font(.title2.bold())
                    if model.dryRun {
                        NoticeText(text: "Safe mode: this is a dry run. Nothing will be removed or changed.", systemImage: "checkmark.shield")
                    }
                    if model.finished { ResultsView(model: model) } else if let inv = model.inventory { ChoicesView(model: model, inventory: inv) }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                if model.isRunning { ProgressView().controlSize(.small); Text("Working…").foregroundStyle(.secondary) }
                Spacer()
                if model.finished {
                    if model.halted { Button("Start over") { model.refresh() } }
                    Button("Close") { close() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { close() }.keyboardShortcut(.cancelAction).disabled(model.isRunning)
                    Button(model.dryRun ? "Uninstall (dry run)" : "Uninstall", role: .destructive) { Task { await model.run() } }
                        .disabled(!model.canRun)
                }
            }
            .padding(14)
        }
        .frame(minWidth: 560, idealWidth: 600, minHeight: 480, idealHeight: 640)
    }
}

private struct ChoicesView: View {
    @Bindable var model: UninstallModel
    let inventory: UninstallInventory

    var body: some View {
        let inv = inventory
        VStack(alignment: .leading, spacing: 14) {
            Text("MonitorPower can install an audio driver. This removes it and what MonitorPower keeps on this Mac. Nothing is deleted outright: files go to the Trash.")
                .fixedSize(horizontal: false, vertical: true)

            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: $model.options.removeDriver) {
                        Text("Remove the audio driver").bold()
                    }
                    .disabled(!inv.driverInstalled)
                    Text(driverState(inv)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if model.options.removeDriver {
                        Text("macOS asks for an administrator password. Core Audio restarts: all sound on the Mac stops for a few seconds.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if inv.monitorPowerIsDefault {
                            NoticeText(text: defaultsNote(inv), systemImage: "arrow.triangle.swap")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: $model.options.removeSettings) { Text("Remove settings and caches").bold() }
                        .disabled(!inv.hasSettings)
                    Text(settingsState(inv)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: $model.options.trashUserData) { Text("Move profiles and measurements to the Trash").bold() }
                        .disabled(!inv.hasUserData)
                    Text(userDataState(inv)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            let steps = model.plannedSteps
            if !steps.isEmpty {
                Text("What happens, in order").font(.headline)
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { i, s in
                        Text("\(i + 1). \(s.title)").font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                NoticeText(text: "Nothing selected to remove.")
            }
            Text("Afterwards: quit MonitorPower and drag it to the Trash. Privacy permissions can be reset with the commands shown at the end.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func driverState(_ inv: UninstallInventory) -> String {
        guard inv.driverInstalled else { return "Not installed." }
        var parts = ["Installed: \(UninstallConstants.driverURL.path)"]
        if let b = inv.driverBytes { parts[0] += " (\(FileSizes.format(b)))" }
        parts[0] += "."
        parts.append(inv.driverLoaded ? "Loaded (MonitorPower Mic and MonitorPower Output are available)." : "Not loaded by Core Audio right now.")
        if !inv.driverOnDisk { parts.append("The bundle is not in the HAL folder; a restart of Core Audio or the Mac clears it.") }
        return parts.joined(separator: " ")
    }

    private func defaultsNote(_ inv: UninstallInventory) -> String {
        "A MonitorPower device is a system default right now. It is switched back to your previous (or a built-in) device before the driver is removed."
    }

    private func settingsState(_ inv: UninstallInventory) -> String {
        guard inv.hasSettings else { return "Nothing found." }
        var names = (inv.settings + inv.caches).map { UninstallStep.shortName($0.url) }
        if inv.preferences != nil { names.append("preferences") }
        if inv.loginItemEnabled { names.append("login item") }
        return "\(names.joined(separator: ", ")) · \(FileSizes.format(inv.settingsBytes))"
    }

    private func userDataState(_ inv: UninstallInventory) -> String {
        guard inv.hasUserData else { return "Nothing found." }
        let names = (inv.profiles + inv.measurements).map { UninstallStep.shortName($0.url) }.joined(separator: ", ")
        return "\(names) · \(FileSizes.format(inv.userDataBytes)). Off by default: this is your calibration work. Kept files stay in \(model.system.locations.support.path)."
    }
}

private struct ResultsView: View {
    let model: UninstallModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.summary).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.results) { r in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        icon(r.status)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(r.step.title).font(.callout)
                            if let d = detail(r.status) {
                                Text(d).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
            Divider()
            if model.halted {
                Text("Nothing after the driver step was changed. Choose Start over to try again, or use the terminal route in the README (Uninstalling).")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                finishByHand
            }
        }
    }

    private var finishByHand: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Finish by hand").font(.headline)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("1. Quit MonitorPower.")
                    Spacer()
                    Button("Quit MonitorPower") { NSApp.terminate(nil) }.disabled(model.dryRun)
                }
                HStack {
                    Text("2. Drag MonitorPower.app to the Trash.")
                    Spacer()
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                }
                Text("3. Optional: reset its Microphone and System Audio Recording permissions in Terminal (or remove MonitorPower in System Settings → Privacy & Security → Microphone and → Screen & System Audio Recording):")
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(model.permissionResetCommands.prefix(1), id: \.self) { CopyableCommand(command: $0) }
                Text("Or per permission:").font(.caption).foregroundStyle(.secondary)
                ForEach(model.permissionResetCommands.dropFirst(), id: \.self) { CopyableCommand(command: $0) }
                Text("Check the driver is gone (no output means gone; Audio MIDI Setup no longer lists MonitorPower Mic or MonitorPower Output):")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                CopyableCommand(command: UninstallConstants.verifyCommand)
            }
        }
    }

    @ViewBuilder private func icon(_ s: UninstallStepStatus) -> some View {
        switch s {
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .wouldDo: Image(systemName: "circle.dashed").foregroundStyle(.secondary)
        case .skipped: Image(systemName: "minus.circle").foregroundStyle(.secondary)
        case .cancelled: Image(systemName: "xmark.circle").foregroundStyle(.orange)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
    }

    private func detail(_ s: UninstallStepStatus) -> String? {
        switch s {
        case .done(let m), .skipped(let m), .cancelled(let m), .failed(let m): m
        case .wouldDo: "Would run (dry run)."
        }
    }
}

private struct CopyableCommand: View {
    let command: String
    var body: some View {
        HStack {
            Text(command).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.12)))
            Spacer()
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            }
            .controlSize(.small)
        }
    }
}
