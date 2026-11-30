import SwiftUI
import MPProfile

/// Target picker of the profile editor (More window → Profiles), T28: switch the selected profile's target
/// without recalibrating. Instant (cached) targets are marked; others refit the stored measurement.
struct ProfileTargetSection: View {
    @Bindable var manager: ProfileManagerModel

    var body: some View {
        let choices = manager.targetChoices
        let active = choices.first(where: \.isActive)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Picker("Target", selection: Binding<String>(
                    get: { active?.id ?? "" },
                    set: { id in Task { await manager.retargetSelected(to: id) } })) {
                    if active == nil { Text("None").tag("") }
                    let instant = choices.filter(\.isInstant), others = choices.filter { !$0.isInstant }
                    if !instant.isEmpty {
                        Section("Instant — fitted before") {
                            ForEach(instant) { c in Text(label(c)).tag(c.id) }
                        }
                    }
                    if !others.isEmpty {
                        Section("Refit from the measurement") {
                            ForEach(others) { c in Text(c.name).tag(c.id).selectionDisabled(!c.isAvailable) }
                        }
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 380)
                .disabled(manager.retargetingTargetID != nil || choices.isEmpty)
                .help("Switch the target curve. No new sweep: the stored measurement is refitted, and targets fitted before switch instantly.")
                if manager.retargetingTargetID != nil {
                    ProgressView().controlSize(.small)
                    Text("Fitting…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let a = active, a.id != Profile.originalTargetFitID {
                    Button("Refit") { Task { await manager.retargetSelected(to: a.id, refit: true) } }
                        .controlSize(.small)
                        .disabled(manager.retargetingTargetID != nil || manager.app.targets.curve(id: a.id) == nil
                                  || manager.app.profile(id: manager.selectedProfileID)?.refitUnavailableReason != nil)
                        .help("Fit the active target again from the stored measurement (replaces its fit, including hand edits)")
                }
            }
            // T48: edit the active target (a custom one in place, any other as a new custom target) or start from flat;
            // "Save and use for this profile" in the editor refits the stored measurement.
            HStack(spacing: 8) {
                let activeID = active?.id
                let inLibrary = activeID.flatMap { manager.app.targets.curve(id: $0) } != nil
                TargetEditorButton(app: manager.app, title: "Edit target…", targetID: inLibrary ? activeID : nil,
                                   profileID: manager.selectedProfileID,
                                   help: "Edit this profile's target curve (built-in and imported targets are copied to a new custom target)")
                TargetEditorButton(app: manager.app, title: "New custom target…", targetID: nil, profileID: manager.selectedProfileID,
                                   help: "Draw a target from flat, with this profile's measurement behind it")
            }
            .controlSize(.small)
            .disabled(manager.retargetingTargetID != nil || manager.selectedProfileID == nil)
            let instantNames = choices.filter(\.isInstant).map(\.name)
            if instantNames.count > 1 {
                Text("Instant: " + instantNames.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
            }
            if let note = manager.retargetNote {
                Text(note).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.bottom, 8)   // the plot below draws its top axis label slightly above its frame
    }

    private func label(_ c: TargetChoice) -> String {
        c.name + (c.edited ? " (edited)" : "")
    }
}

/// The menu's quick "Target" submenu for the active profile (T28).
struct ActiveProfileTargetMenu: View {
    let model: AppModel
    let profile: Profile

    var body: some View {
        let choices = model.targetChoices(for: profile)
        let active = choices.first(where: \.isActive)
        Menu {
            let instant = choices.filter(\.isInstant), others = choices.filter { !$0.isInstant }
            if !instant.isEmpty {
                Section("Instant") {
                    ForEach(instant) { c in item(c) }
                }
            }
            if !others.isEmpty {
                Section(others.contains(where: \.isAvailable) ? "Refit from the measurement" : "Can't refit (no measurement)") {
                    ForEach(others) { c in item(c) }
                }
            }
        } label: {
            Text("Target: \(active?.name ?? "none")").lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .font(.callout)
        .help("Switch this profile's target without measuring again")
        .disabled(choices.isEmpty)
    }

    @ViewBuilder
    private func item(_ c: TargetChoice) -> some View {
        Button {
            Task { await model.retargetActiveProfile(to: c.id) }
        } label: {
            if c.isActive { Label(c.name, systemImage: "checkmark") }
            else if c.isInstant { Label(c.name + (c.edited ? " (edited)" : ""), systemImage: "bolt") }
            else { Text(c.name) }
        }
        .disabled(!c.isAvailable || c.isActive)
    }
}
