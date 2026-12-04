import MPProfile
import SwiftUI

/// The Options window's Devices tab (T57; replaces the T14/T25 grid). Scales to Macs with many outputs: a scrolling
/// list of device cards, physical outputs first (current output marked), virtual / loopback / aggregate devices in a
/// collapsed "Other devices" group, MonitorPower's own devices never listed, and each multi-output device's channel
/// pairs behind a disclosure that shows the main pair and the pairs in use until "Show all" is pressed. Grouping and
/// filtering live in `DeviceList`.
struct DevicesTabView: View {
    @Bindable var manager: ProfileManagerModel
    @State private var showOther = false
    @State private var expandedPairs: Set<String> = []
    @State private var allPairs: Set<String> = []

    init(manager: ProfileManagerModel) { self.manager = manager }

    /// Previews: "Other devices" open and every pair of the devices in `showAllPairsOf` listed.
    init(manager: ProfileManagerModel, showOther: Bool, showAllPairsOf: Set<String>) {
        self.manager = manager
        _showOther = State(initialValue: showOther)
        _expandedPairs = State(initialValue: showAllPairsOf)
        _allPairs = State(initialValue: showAllPairsOf)
    }

    var body: some View {
        let app = manager.app
        let list = DeviceList(devices: app.outputs, assignments: app.assignments, currentOutputUID: app.currentOutput?.uid)
        VStack(spacing: 0) {
            defaults
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    sectionHeader("Outputs")
                    if list.main.isEmpty {
                        Text("No output devices").foregroundStyle(.secondary).padding(.vertical, 4)
                    }
                    ForEach(list.main) { card($0) }
                    if !list.other.isEmpty {
                        otherGroup(list.other).padding(.top, 6)
                    }
                    if !list.unattached.isEmpty {
                        sectionHeader("Rules for devices that aren't connected").padding(.top, 10)
                        ForEach(Array(list.unattached.enumerated()), id: \.offset) { _, a in unattachedRow(a) }
                    }
                    if list.hiddenCount > 0 {
                        Text("MonitorPower's own devices aren't listed: the correction never plays into them.")
                            .font(.caption).foregroundStyle(.secondary).padding(.top, 10)
                    }
                }
                .padding(12)
            }
        }
    }

    // MARK: Defaults

    private var defaults: some View {
        let table = manager.app.assignments
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { defaultPicker(table); Spacer(minLength: 8); bypassAll(table) }
            VStack(alignment: .leading, spacing: 6) { defaultPicker(table); bypassAll(table) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func defaultPicker(_ table: AssignmentTable) -> some View {
        Picker("Outputs without a rule use", selection: Binding<UUID?>(
            get: { table.defaultProfileID }, set: { manager.setDefaultProfile($0) })) {
            Text("No correction").tag(UUID?.none)
            ForEach(manager.app.profiles) { p in Text(p.name).tag(Optional(p.id)) }
        }
        .frame(maxWidth: 440)
        .help("The default profile for every output that has no rule of its own")
    }

    private func bypassAll(_ table: AssignmentTable) -> some View {
        Toggle("Bypass all outputs", isOn: Binding(get: { table.globalBypass }, set: { manager.setGlobalBypass($0) }))
            .fixedSize()
    }

    private func sectionHeader(_ s: String) -> some View {
        Text(s).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
    }

    // MARK: Other devices

    private func otherGroup(_ entries: [DeviceList.Entry]) -> some View {
        let withRules = entries.filter { !$0.rules.isEmpty || $0.activeExtraPairs > 0 }.count
        return DisclosureGroup(isExpanded: $showOther) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(entries) { card($0) }
            }
            .padding(.top, 6)
        } label: {
            HStack(spacing: 6) {
                Text("Other devices").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Text("\(entries.count) virtual, loopback or aggregate" + (withRules > 0 ? " · \(withRules) with rules" : ""))
                    .font(.caption).foregroundStyle(.tertiary).lineLimit(1)
            }
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.snappy(duration: 0.2)) { showOther.toggle() } }
        }
    }

    // MARK: Device card

    private func card(_ e: DeviceList.Entry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: Self.icon(e))
                    .font(.system(size: 15)).foregroundStyle(.secondary).frame(width: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(e.device.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            .help(e.device.name)
                        if e.isCurrent { CurrentBadge() }
                    }
                    Text(e.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                if e.isCorrectable || e.deviceRule != nil {
                    ruleTrailing(e.deviceRule, label: e.device.name) { mainRulePicker(e) }
                } else {
                    Text("Can't be corrected").font(.caption).foregroundStyle(.secondary)
                        .help("Aggregate and multi-output devices can't be corrected; pick one of their real outputs instead")
                }
            }
            ForEach(Array(e.dataSourceRules.enumerated()), id: \.offset) { _, r in
                let label = DeviceList.ruleLabel(r.match)
                HStack(spacing: 10) {
                    Text(label).font(.callout).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    ruleTrailing(r, label: "\(e.device.name), \(label)") {
                        profilePicker(selection: r.profileID, includeDefault: false, label: "Profile for \(e.device.name), \(label)") {
                            manager.setProfile($0.profileID, for: r.match)
                        }
                    }
                }
                .padding(.leading, 32)
            }
            if e.isCorrectable, e.canAddDataSourceRule, let ds = e.device.outputDataSource {
                Button("Add a rule for “\(ds)” only") { manager.addAssignment(for: e.device.outputIdentity, dataSourceOnly: true) }
                    .buttonStyle(.link).font(.caption).padding(.leading, 32)
                    .help("A different profile while this output plays through “\(ds)”")
            }
            if e.isCorrectable && e.hasPairs { pairsDisclosure(e).padding(.leading, 32) }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.background.secondary))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(e.isCurrent ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(e.device.name + (e.isCurrent ? ", current output" : ""))
    }

    /// The device-wide rule's picker; "Default" removes the rule, anything else creates or updates it.
    private func mainRulePicker(_ e: DeviceList.Entry) -> some View {
        let rule = e.deviceRule
        let choice: ProfileChoice = rule.map { .profile($0.profileID) } ?? .useDefault
        return profilePicker(choice: choice, includeDefault: true, label: "Profile for \(e.device.name)") { c in
            switch c {
            case .useDefault: if let rule { manager.removeAssignment(rule.match) }
            case .profile(let id): manager.setProfile(id, for: e.device.outputIdentity.match(dataSourceOnly: false))
            }
        }
    }

    /// Bypass, the picker and remove for a rule (bypass and remove only when the rule exists; a fixed-width gap
    /// keeps pickers aligned).
    private func ruleTrailing<P: View>(_ r: ProfileAssignment?, label: String, @ViewBuilder picker: () -> P) -> some View {
        HStack(spacing: 10) {
            if let r {
                Toggle("Bypass", isOn: Binding(get: { r.bypassed }, set: { manager.setBypass($0, for: r.match) }))
                    .toggleStyle(.checkbox).controlSize(.small).fixedSize()
                    .accessibilityLabel("Bypass \(label)")
            }
            picker()
            if let r {
                Button { manager.removeAssignment(r.match) } label: {
                    Image(systemName: "trash").minimumHitTarget()
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Remove this rule (the output then uses the default profile)")
                .accessibilityLabel("Remove rule for \(label)")
            } else {
                Color.clear.frame(width: HitTarget.minimum, height: 1).accessibilityHidden(true)
            }
        }
    }

    // MARK: Channel pairs

    private func pairsDisclosure(_ e: DeviceList.Entry) -> some View {
        let uid = e.device.uid
        let expanded = Binding(get: { expandedPairs.contains(uid) || (e.activeExtraPairs > 0 && !expandedPairs.contains("-" + uid)) },
                               set: { on in
                                   if on { expandedPairs.insert(uid); expandedPairs.remove("-" + uid) }
                                   else { expandedPairs.remove(uid); expandedPairs.insert("-" + uid) }
                               })
        return DisclosureGroup(isExpanded: expanded) {
            let rows = manager.pairRows(for: e.device)
            let showAll = allPairs.contains(uid)
            let visible = DeviceList.visiblePairs(rows, showAll: showAll)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(visible) { pairRow($0, device: e.device) }
                if rows.count > visible.count || showAll {
                    Button(showAll ? "Show fewer pairs" : "Show all \(rows.count) pairs") {
                        if showAll { allPairs.remove(uid) } else { allPairs.insert(uid) }
                    }
                    .buttonStyle(.link).font(.caption).padding(.top, 2)
                }
            }
            .padding(.top, 4)
        } label: {
            Text("Channel pairs · \(e.activeExtraPairs + 1) of \(e.pairCount) playing")
                .font(.callout).foregroundStyle(.secondary)
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.snappy(duration: 0.2)) { expanded.wrappedValue.toggle() } }
                .help("Send the corrected sound to more pairs of outputs, each with its own profile")
        }
    }

    private func pairRow(_ row: ProfileManagerModel.PairRow, device: DeviceSummary) -> some View {
        let name = "Outputs \(row.pair.displayName)"
        return HStack(spacing: 10) {
            if row.isDefault {
                Image(systemName: "checkmark.square.fill").font(.system(size: 15)).foregroundStyle(.tertiary)
                    .minimumHitTarget().accessibilityHidden(true)
            } else {
                Toggle(name, isOn: Binding(get: { row.enabled }, set: { manager.setPairEnabled($0, pair: row.pair, of: device) }))
                    .labelsHidden().toggleStyle(HitTargetCheckboxStyle())
                    .disabled(row.problem != nil)
                    .accessibilityLabel("\(name) on")
                    .help("Play the corrected sound on outputs \(row.pair.displayName)")
            }
            Text(name).monospacedDigit().lineLimit(1)
            if row.isDefault {
                Text("Main · uses the profile above").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if let p = row.problem {
                Text(p).font(.caption).foregroundStyle(.red).lineLimit(2)
            }
            Spacer(minLength: 8)
            if !row.isDefault {
                Toggle("Bypass", isOn: Binding(get: { row.bypassed }, set: { manager.setPairBypass($0, pair: row.pair, of: device) }))
                    .toggleStyle(.checkbox).controlSize(.small).fixedSize()
                    .accessibilityLabel("Bypass \(name)")
                profilePicker(selection: row.profileID, includeDefault: false, label: "Profile for \(name)") {
                    manager.setPairProfile($0.profileID, pair: row.pair, of: device)
                }
                Color.clear.frame(width: HitTarget.minimum, height: 1).accessibilityHidden(true)
            }
        }
        .frame(minHeight: 26)
    }

    // MARK: Rules without a listed device

    private func unattachedRow(_ a: ProfileAssignment) -> some View {
        let name = a.match.deviceName ?? a.match.deviceUID ?? "Unknown device"
        return HStack(spacing: 10) {
            Image(systemName: "powerplug").foregroundStyle(.tertiary).frame(width: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).lineLimit(1).truncationMode(.middle).help(name)
                Text(DeviceList.ruleLabel(a.match)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            ruleTrailing(a, label: name) {
                profilePicker(selection: a.profileID, includeDefault: false, label: "Profile for \(name)") {
                    manager.setProfile($0.profileID, for: a.match)
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
    }

    // MARK: Profile picker

    enum ProfileChoice: Hashable {
        case useDefault
        case profile(UUID?)
        var profileID: UUID? { if case .profile(let id) = self { id } else { nil } }
    }

    private func profilePicker(selection: UUID?, includeDefault: Bool, label: String,
                               set: @escaping (ProfileChoice) -> Void) -> some View {
        profilePicker(choice: .profile(selection), includeDefault: includeDefault, label: label, set: set)
    }

    private func profilePicker(choice: ProfileChoice, includeDefault: Bool, label: String,
                               set: @escaping (ProfileChoice) -> Void) -> some View {
        let app = manager.app
        let defaultName = app.profile(id: app.assignments.defaultProfileID)?.name ?? "no correction"
        return Picker(label, selection: Binding(get: { choice }, set: set)) {
            if includeDefault {
                Text("Default (\(defaultName))").tag(ProfileChoice.useDefault)
                Divider()
            }
            Text("No correction").tag(ProfileChoice.profile(nil))
            ForEach(app.profiles) { p in Text(p.name).tag(ProfileChoice.profile(p.id)) }
        }
        .labelsHidden()
        .frame(minWidth: 140, idealWidth: 220, maxWidth: 240)
        .accessibilityLabel(label)
    }

    static func icon(_ e: DeviceList.Entry) -> String {
        let d = e.device
        if d.outputDataSource?.localizedCaseInsensitiveContains("headphone") == true { return "headphones" }
        switch d.transport {
        case "builtIn": return "laptopcomputer"
        case "bluetooth", "bluetoothLE": return "headphones"
        case "hdmi", "displayPort": return "tv"
        case "airPlay": return "airplay.audio"
        case "virtual": return "waveform"
        case "aggregate", "autoAggregate": return "square.stack.3d.up"
        default: return e.kind == .virtual ? "waveform" : "hifispeaker"
        }
    }
}

/// "Current" tag next to the current output's name.
private struct CurrentBadge: View {
    var body: some View {
        Text("Current")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(Color.accentColor.opacity(0.14)))
            .accessibilityLabel("Current output")
    }
}
