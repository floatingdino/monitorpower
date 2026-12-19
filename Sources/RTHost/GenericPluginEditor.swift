import AudioToolbox
import Foundation
import Observation

// T59: a generated editor for Audio Units that ship no view (e.g. Airwindows), built from `AUAudioUnit.parameterTree`.
// UI-framework neutral: the app draws it (SwiftUI); everything here runs on the main thread, never on the audio thread.

/// How one parameter is edited.
public enum GenericControlKind: Equatable, Sendable {
    /// Slider between `min` and `max`; `logarithmic` for frequencies and parameters flagged "display logarithmic".
    case slider(min: Float, max: Float, logarithmic: Bool)
    /// On/off switch (unit `boolean`).
    case toggle
    /// Picker with one entry per integer value from `min` (unit `indexed`, or any parameter with value strings).
    case picker(min: Int, names: [String])
    /// Shown as a value only (not writable).
    case readOnly

    /// The mapping rule (pure; unit-tested).
    public static func classify(unit: AudioUnitParameterUnit, min: Float, max: Float, valueStrings: [String]?,
                                writable: Bool, displayLogarithmic: Bool) -> GenericControlKind {
        guard writable else { return .readOnly }
        if unit == .boolean { return .toggle }
        if let names = valueStrings, !names.isEmpty { return .picker(min: Int(min.rounded()), names: names) }
        if unit == .indexed {
            let lo = Int(min.rounded()), hi = Int(max.rounded())
            if hi >= lo, hi - lo < 64 { return .picker(min: lo, names: (lo...hi).map(String.init)) }
        }
        let log = (displayLogarithmic || unit == .hertz || unit == .rate) && min > 0 && max / Swift.max(min, 1e-9) >= 10
        return .slider(min: min, max: max, logarithmic: log)
    }
}

/// One editable parameter.
public struct GenericEditorParameter: Identifiable, Equatable, Sendable {
    public var id: UInt64 { address }
    public var address: UInt64
    public var name: String
    public var kind: GenericControlKind
    public var unit: AudioUnitParameterUnit
    public var unitName: String?
    public var value: Float
    /// "3.0 dB", "Peaking", "On" — the unit's own string when it provides one.
    public var display: String

    /// Slider position 0…1 for `value` (log scale when the kind says so).
    public func position(of v: Float) -> Double {
        guard case let .slider(lo, hi, log) = kind, hi > lo else { return 0 }
        if log { return Double((Foundation.log(Swift.max(v, lo)) - Foundation.log(lo)) / (Foundation.log(hi) - Foundation.log(lo))) }
        return Double((v - lo) / (hi - lo))
    }

    /// Value for a slider position 0…1.
    public func value(at position: Double) -> Float {
        guard case let .slider(lo, hi, log) = kind, hi > lo else { return value }
        let p = Float(Swift.min(1, Swift.max(0, position)))
        if log { return exp(Foundation.log(lo) + p * (Foundation.log(hi) - Foundation.log(lo))) }
        return lo + p * (hi - lo)
    }
}

/// Parameters of one parameter group of the tree ("" = top level). Nested groups are flattened with "›".
public struct GenericEditorGroup: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public var name: String
    public var parameters: [GenericEditorParameter]
}

/// The generated editor's model for one ``PluginSlot``: groups of parameters with live two-way sync (the unit's
/// parameter observer → UI; UI → `AUParameter.setValue(_:originator:)` with our observer token, so our own edits are
/// not echoed back), factory presets and the slot's bypass. Values set here are part of the unit's `fullState`, so
/// they persist with the chain exactly like edits in a custom view (the app saves `stateData()` when the editor
/// closes).
@MainActor
@Observable
public final class GenericPluginEditorModel {
    public let slotName: String
    public let manufacturer: String
    public private(set) var groups: [GenericEditorGroup] = []
    public let factoryPresets: [PluginPresetInfo]
    public private(set) var selectedPreset: PluginPresetInfo?
    /// Bumped on every change (tests, and views that want a single dependency).
    public private(set) var revision = 0
    /// Called after the bypass switch changed (the app persists it with the chain).
    @ObservationIgnored public var onBypassChange: ((Bool) -> Void)?

    @ObservationIgnored private let slot: PluginSlot
    @ObservationIgnored private var observation: ParameterObservation?
    @ObservationIgnored private weak var tree: AUParameterTree?
    @ObservationIgnored private var index: [UInt64: (group: Int, row: Int)] = [:]
    @ObservationIgnored private var treeKVO: NSKeyValueObservation?

    public init(slot: PluginSlot) {
        self.slot = slot
        slotName = slot.name
        manufacturer = slot.manufacturerName
        factoryPresets = slot.factoryPresets
        selectedPreset = slot.currentPreset
        isBypassed = slot.isBypassed
        // A unit may publish (or replace) its tree later; rebuild when it does.
        treeKVO = slot.audioUnit?.observe(\.parameterTree, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.attachTree() } }
        }
        attachTree()
    }

    private func attachTree() {
        guard let tree = slot.audioUnit?.parameterTree, tree !== self.tree else { return }
        observation?.cancel()
        self.tree = tree
        groups = Self.groups(of: tree)
        reindex()
        revision += 1
        let token = tree.token(byAddingParameterObserver: { [weak self] address, value in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.apply(address, value) } }
        })
        observation = ParameterObservation(tree: tree, token: token)   // unregisters on close() or deinit
    }

    /// Unregisters the observer (also done when the model goes away).
    public func close() { observation?.cancel(); observation = nil; treeKVO?.invalidate(); treeKVO = nil }

    public var parameterCount: Int { groups.reduce(0) { $0 + $1.parameters.count } }

    /// The slot's host bypass (the same switch as in the chain list).
    public var isBypassed: Bool {
        didSet {
            guard oldValue != isBypassed else { return }
            slot.isBypassed = isBypassed
            onBypassChange?(isBypassed)
        }
    }

    // MARK: Building

    /// Groups as the unit groups them; parameters directly under the root come first under "".
    static func groups(of tree: AUParameterTree) -> [GenericEditorGroup] {
        var out: [GenericEditorGroup] = []
        func walk(_ node: AUParameterNode, path: [String]) {
            if let g = node as? AUParameterGroup {
                let name = path.joined(separator: " › ")
                let params = g.children.compactMap { $0 as? AUParameter }.filter { $0.flags.contains(.flag_IsReadable) }.map(Self.parameter)
                if !params.isEmpty {
                    if let i = out.firstIndex(where: { $0.name == name }) { out[i].parameters += params }
                    else { out.append(GenericEditorGroup(name: name, parameters: params)) }
                }
                for case let child as AUParameterGroup in g.children { walk(child, path: path + [pretty(child.displayName)]) }
            }
        }
        // A lone wrapper group under the root (AUNBandEQ's and Airwindows' "global") adds nothing: start inside it.
        let rootGroups = tree.children.compactMap { $0 as? AUParameterGroup }
        if rootGroups.count == 1, !tree.children.contains(where: { $0 is AUParameter }) { walk(rootGroups[0], path: []) }
        else { walk(tree, path: []) }
        // One group only (e.g. Airwindows' "global"): no heading.
        if out.count == 1 { out[0].name = "" }
        return out
    }

    /// "clump_1" → "Clump 1".
    static func pretty(_ s: String) -> String {
        let t = s.replacingOccurrences(of: "_", with: " ")
        return t.prefix(1).uppercased() + t.dropFirst()
    }

    static func parameter(_ p: AUParameter) -> GenericEditorParameter {
        let kind = GenericControlKind.classify(unit: p.unit, min: p.minValue, max: p.maxValue, valueStrings: p.valueStrings,
                                               writable: p.flags.contains(.flag_IsWritable),
                                               displayLogarithmic: p.flags.contains(.flag_DisplayLogarithmic))
        var e = GenericEditorParameter(address: p.address, name: p.displayName, kind: kind, unit: p.unit, unitName: p.unitName,
                                       value: p.value, display: "")
        e.display = display(p, e, p.value)
        return e
    }

    /// The unit's own value string when it has one (`string(fromValue:)`), else value + unit.
    static func display(_ p: AUParameter?, _ e: GenericEditorParameter, _ v: Float) -> String {
        switch e.kind {
        case .toggle: return v >= 0.5 ? "On" : "Off"
        case let .picker(lo, names):
            let i = Int(v.rounded()) - lo
            return names.indices.contains(i) ? names[i] : String(format: "%.0f", v)
        default: break
        }
        var x = v
        if let p, p.flags.contains(.flag_ValuesHaveStrings) {
            let s = p.string(fromValue: &x)
            if !s.isEmpty { return s + unitSuffix(e) }
        }
        return format(v, e)
    }

    static func unitSuffix(_ e: GenericEditorParameter) -> String {
        switch e.unit {
        case .decibels: return " dB"
        case .hertz: return " Hz"
        case .seconds: return " s"
        case .milliseconds: return " ms"
        case .percent, .equalPowerCrossfade: return " %"
        case .cents: return " ct"
        case .octaves: return " oct"
        case .BPM: return " BPM"
        case .degrees: return "°"
        case .customUnit: return e.unitName.map { " " + $0 } ?? ""
        default: return ""
        }
    }

    static func format(_ v: Float, _ e: GenericEditorParameter) -> String {
        let num: String
        if e.unit == .hertz, v >= 1000 { return String(format: v >= 10_000 ? "%.1f kHz" : "%.2f kHz", v / 1000) }
        let a = abs(v)
        if a >= 100 { num = String(format: "%.0f", v) } else if a >= 10 { num = String(format: "%.1f", v) } else { num = String(format: "%.2f", v) }
        return num + unitSuffix(e)
    }

    private func reindex() {
        index = [:]
        for (g, grp) in groups.enumerated() { for (r, p) in grp.parameters.enumerated() { index[p.address] = (g, r) } }
    }

    // MARK: Editing (main thread)

    public func parameter(_ address: UInt64) -> GenericEditorParameter? {
        index[address].map { groups[$0.group].parameters[$0.row] }
    }

    /// Set from the UI (clamped). Our observer token is the originator, so the change is not echoed back.
    public func set(_ value: Float, for address: UInt64) {
        guard let p = tree?.parameter(withAddress: address), p.flags.contains(.flag_IsWritable) else { return }
        let v = min(p.maxValue, max(p.minValue, value))
        p.setValue(v, originator: observation?.originatorToken)
        selectedPreset = nil
        apply(address, v)
    }

    /// Slider position 0…1 → value (log scale where appropriate).
    public func setPosition(_ position: Double, for address: UInt64) {
        guard let e = parameter(address) else { return }
        set(e.value(at: position), for: address)
    }

    public func select(preset: PluginPresetInfo) {
        guard (try? slot.select(preset: preset)) != nil else { return }
        selectedPreset = preset
        refreshAll()
    }

    /// Re-reads every value (after a preset, or a state restore elsewhere).
    public func refreshAll() {
        guard let tree else { return }
        for (g, grp) in groups.enumerated() {
            for (r, e) in grp.parameters.enumerated() {
                guard let p = tree.parameter(withAddress: e.address) else { continue }
                groups[g].parameters[r].value = p.value
                groups[g].parameters[r].display = Self.display(p, e, p.value)
            }
        }
        revision += 1
    }

    private func apply(_ address: UInt64, _ value: Float) {
        guard let (g, r) = index[address] else { return }
        let e = groups[g].parameters[r]
        guard e.value != value || e.display.isEmpty else { return }
        groups[g].parameters[r].value = value
        groups[g].parameters[r].display = Self.display(tree?.parameter(withAddress: address), e, value)
        revision += 1
    }
}
