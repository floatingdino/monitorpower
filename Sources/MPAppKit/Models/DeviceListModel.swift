import Foundation
import MPAudio
import MPProfile

/// What the Devices tab (T57) lists, built from the device snapshot and the assignment table. Pure value logic so it
/// can be tested with a device list as large as a real studio Mac's (interfaces with 48 outputs, console simulators,
/// MonitorPower's own driver devices, aggregates).
///
/// - `main`: physical outputs (built-in, USB, Bluetooth, HDMI, …) plus the current output whatever it is; the current
///   output first, then devices that have rules, then by name.
/// - `other`: third-party virtual / loopback devices and aggregates, shown collapsed. Aggregates are listed but can't be
///   corrected (the engine can't nest them in its tap aggregate).
/// - hidden: MonitorPower's own driver devices (`MonitorPowerVirtualDevice`) and the app's private aggregates
///   (`com.monitorpower.*` UIDs). Correction never plays into them, so they are never offered as targets.
/// - `unattached`: rules whose device isn't listed (unplugged, or one of the hidden devices), so they can still be
///   seen and removed.
struct DeviceList: Equatable {
    enum Kind: Equatable, Sendable {
        case physical, virtual, aggregate
    }

    struct Entry: Identifiable, Equatable {
        var device: DeviceSummary
        var kind: Kind
        var isCurrent: Bool
        /// Rules for the device's main pair: the device-wide rule (no data source) first, then data-source rules.
        var rules: [ProfileAssignment]
        /// Additional pairs (not the main pair) whose rule is enabled.
        var activeExtraPairs: Int
        var id: String { device.uid }

        /// The device-wide rule (any data source, main pair), if any.
        var deviceRule: ProfileAssignment? { rules.first { $0.match.dataSource == nil } }
        /// Rules limited to one data source.
        var dataSourceRules: [ProfileAssignment] { rules.filter { $0.match.dataSource != nil } }
        /// Whether a "only for <current data source>" rule can still be added.
        var canAddDataSourceRule: Bool {
            guard let ds = device.outputDataSource else { return false }
            return !dataSourceRules.contains { DeviceList.norm($0.match.dataSource ?? "") == DeviceList.norm(ds) }
        }
        var isCorrectable: Bool { kind != .aggregate }
        var hasPairs: Bool { device.hasMultiplePairs }
        var pairCount: Int { device.stereoPairs.count }
        /// "USB · 4 outputs · Headphones".
        var subtitle: String {
            var parts = [DeviceList.transportName(device.transport)]
            parts.append(device.outputChannels == 1 ? "1 output" : "\(device.outputChannels) outputs")
            if let ds = device.outputDataSource { parts.append(ds) }
            return parts.joined(separator: " · ")
        }
    }

    var main: [Entry] = []
    var other: [Entry] = []
    var unattached: [ProfileAssignment] = []
    /// MonitorPower's own devices left out.
    var hiddenCount = 0

    var allEntries: [Entry] { main + other }

    init(devices: [DeviceSummary], assignments: AssignmentTable, currentOutputUID: String?) {
        var listed: [DeviceSummary] = []
        for d in devices where d.outputChannels > 0 {
            if Self.isOwnDevice(uid: d.uid) { hiddenCount += 1 } else { listed.append(d) }
        }
        var claimed = Set<Int>()
        func entry(_ d: DeviceSummary) -> Entry {
            var mainRules: [ProfileAssignment] = []
            var extra = 0
            for (i, a) in assignments.assignments.enumerated() where Self.rule(a.match, belongsTo: d) {
                claimed.insert(i)
                if let p = a.match.pair, p != d.defaultPair {
                    if a.enabled && p.fits(outputChannels: d.outputChannels) { extra += 1 }
                } else {
                    mainRules.append(a)
                }
            }
            mainRules.sort { ($0.match.dataSource == nil ? 0 : 1) < ($1.match.dataSource == nil ? 0 : 1) }
            return Entry(device: d, kind: Self.kind(of: d), isCurrent: d.uid == currentOutputUID,
                         rules: mainRules, activeExtraPairs: extra)
        }
        let entries = listed.map(entry)
        main = entries.filter { $0.kind == .physical || $0.isCurrent }.sorted(by: Self.order)
        other = entries.filter { $0.kind != .physical && !$0.isCurrent }.sorted(by: Self.order)
        unattached = assignments.assignments.enumerated().filter { !claimed.contains($0.offset) }.map(\.element)
    }

    /// Current output first, then devices with rules, then by name (Finder order).
    static func order(_ a: Entry, _ b: Entry) -> Bool {
        if a.isCurrent != b.isCurrent { return a.isCurrent }
        let ra = !a.rules.isEmpty || a.activeExtraPairs > 0, rb = !b.rules.isEmpty || b.activeExtraPairs > 0
        if ra != rb { return ra }
        return a.device.name.localizedStandardCompare(b.device.name) == .orderedAscending
    }

    /// MonitorPower's own devices: the driver's (visible or hidden) and the app's private aggregates.
    static func isOwnDevice(uid: String) -> Bool {
        MonitorPowerVirtualDevice.isVirtualDeviceUID(uid) || uid.hasPrefix("com.monitorpower.")
    }

    static func kind(of d: DeviceSummary) -> Kind {
        switch d.transport {
        case "aggregate", "autoAggregate": return .aggregate
        case "virtual": return .virtual
        default: return d.isVirtual ? .virtual : .physical
        }
    }

    /// Whether `match` addresses `device` (by UID, or by name for a rule without UID), whatever its data source/pair.
    static func rule(_ match: DeviceMatch, belongsTo device: DeviceSummary) -> Bool {
        if let u = match.deviceUID { return u == device.uid }
        if let n = match.deviceName { return norm(n) == norm(device.name) }
        return false
    }

    static func norm(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    static func transportName(_ t: String) -> String {
        switch t {
        case "builtIn": return "Built-in"
        case "usb": return "USB"
        case "firewire": return "FireWire"
        case "bluetooth", "bluetoothLE": return "Bluetooth"
        case "hdmi": return "HDMI"
        case "displayPort": return "DisplayPort"
        case "airPlay": return "AirPlay"
        case "avb": return "AVB"
        case "thunderbolt": return "Thunderbolt"
        case "pci": return "PCI"
        case "virtual": return "Virtual"
        case "aggregate", "autoAggregate": return "Aggregate"
        default: return "Other"
        }
    }

    /// A rule's label in the list: "All outputs", "Only “Headphones”", "Outputs 3–4".
    static func ruleLabel(_ m: DeviceMatch) -> String {
        var s = m.dataSource.map { "Only “\($0)”" } ?? "All outputs"
        if let p = m.pair { s = (m.dataSource == nil ? "" : s + ", ") + "Outputs \(p.displayName)" }
        return s
    }

    /// Pair rows shown while collapsed to the interesting ones: the main pair, pairs that are on, pairs with a
    /// profile or bypass set, and pairs with a problem. `showAll` returns every row.
    static func visiblePairs(_ rows: [ProfileManagerModel.PairRow], showAll: Bool) -> [ProfileManagerModel.PairRow] {
        showAll ? rows : rows.filter { $0.isDefault || $0.enabled || $0.profileID != nil || $0.bypassed || $0.problem != nil }
    }
}
