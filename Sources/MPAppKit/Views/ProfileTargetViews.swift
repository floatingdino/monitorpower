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
