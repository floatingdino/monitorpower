import AppKit
import AudioToolbox
import CoreAudioKit  // AUAudioUnit.requestViewController lives in CoreAudioKit
import Foundation

/// Plugin user interface support for the app. Nothing here opens a window; the app decides how to present the
/// returned view controller (a sheet, a panel, a popover).
extension PluginSlot {

    /// What ``requestUserInterface(completion:)`` produced.
    public enum UserInterface {
        /// The plugin's own editor (AUv3 `AUViewController` or a bridged AUv2 Cocoa view).
        case custom(NSViewController)
        /// The plugin has no custom view: a generic slider list built from the parameter tree.
        case generic(GenericParameterViewModel)
        /// The slot is unavailable (plugin missing).
        case unavailable(String)
    }

    /// Ask the unit for its editor. Falls back to the generic parameter editor when it has none (e.g. Airwindows),
    /// when `preferGeneric` is set (the user asked for generic controls), or when the unit does not answer within
    /// `timeout` seconds (a view that fails to load). The completion runs once, on the main queue.
    public func requestUserInterface(preferGeneric: Bool = false, timeout: TimeInterval = 5,
                                     completion: @escaping @MainActor (UserInterface) -> Void) {
        guard audioUnit != nil || vst3 != nil else {
            let reason: String
            if case let .unavailable(r) = availability { reason = r } else { reason = "unavailable" }
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(.unavailable(reason)) } }
            return
        }
        if let vst3 {
            // S04: the plug-in's own NSView editor; the slider list when it has none or `preferGeneric` is set.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if !preferGeneric, let view = try? vst3.openEditor() {
                        completion(.custom(VST3EditorViewController(instance: vst3, editor: view, title: self.name)))
                    } else {
                        completion(.custom(GenericParameterViewController(model: GenericParameterViewModel(slot: self))))
                    }
                }
            }
            return
        }
        guard let au = audioUnit else { return }
        let model = GenericParameterViewModel(slot: self)
        // T59: ask before requesting a view — once a view was requested out of process, the remote container
        // claims to provide one. Units without a view (e.g. Airwindows) report false here.
        if preferGeneric || !Self.offersCustomView(au) {
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(.generic(model)) } }
            return
        }
        let once = OnceFlag()
        au.requestViewController { vc in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard once.claim() else { return }
                    if let vc, !Self.isEmptyRemoteView(vc) { completion(.custom(vc)) } else { completion(.generic(model)) }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            MainActor.assumeIsolated { if once.claim() { completion(.generic(model)) } }
        }
    }

    /// Whether the unit says it has its own editor (checked before any view is requested).
    static func offersCustomView(_ au: AUAudioUnit) -> Bool { au.providesUserInterface }

    /// Out of process, a unit without a Cocoa view still yields a `RemoteAUv2ContainerViewController` with a 1×1
    /// preferred size (measured with Airwindows BassDrive; AUNBandEQ's is 550×453): an empty window. Treated as no view.
    static func isEmptyRemoteView(_ vc: NSViewController) -> Bool {
        String(describing: type(of: vc)).contains("Remote") && vc.preferredContentSize.width <= 1 && vc.preferredContentSize.height <= 1
    }

    /// True when the unit offers a usable custom editor (asks for one; generic fallback = false). Main-queue completion.
    public func hasCustomView(completion: @escaping @MainActor (Bool) -> Void) {
        requestUserInterface { ui in if case .custom = ui { completion(true) } else { completion(false) } }
    }

    /// Convenience: always returns a view controller (custom editor, or ``GenericParameterViewController``).
    public func requestViewController(completion: @escaping @MainActor (NSViewController?) -> Void) {
        requestUserInterface { ui in
            switch ui {
            case let .custom(vc): completion(vc)
            case let .generic(model): completion(GenericParameterViewController(model: model))
            case .unavailable: completion(nil)
            }
        }
    }
}

/// UI-framework-neutral model of a plugin's parameters (for a SwiftUI list in the app, or the AppKit fallback
/// below). Keeps values in sync with the unit through a parameter observer.
public final class GenericParameterViewModel: @unchecked Sendable {
    public struct Row: Identifiable, Sendable, Equatable {
        public var id: UInt64 { info.address }
        public var info: PluginParameterInfo
        /// Formatted value ("3.0 dB", "Parametric").
        public var display: String
    }

    public let slotName: String
    private weak var slot: PluginSlot?
    private let lock = NSLock()
    private var _rows: [Row]
    private var observation: ParameterObservation?
    /// Called (on an arbitrary thread) after a value changed.
    public var onChange: (@Sendable (Row) -> Void)?

    public init(slot: PluginSlot) {
        self.slot = slot
        slotName = slot.name
        _rows = slot.parameters().filter(\.isReadable).map { Row(info: $0, display: Self.format($0, $0.value)) }
        observation = slot.observeParameters { [weak self] address, value in self?.update(address, value) }
    }

    public var rows: [Row] { lock.withLock { _rows } }

    /// Set a parameter from the UI.
    public func set(_ value: Float, for address: UInt64) {
        try? slot?.setValue(value, for: address)
        update(address, value)
    }

    private func update(_ address: UInt64, _ value: Float) {
        let row: Row? = lock.withLock {
            guard let i = _rows.firstIndex(where: { $0.info.address == address }) else { return nil }
            _rows[i].info.value = value
            _rows[i].display = Self.format(_rows[i].info, value)
            return _rows[i]
        }
        if let row { onChange?(row) }
    }

    static func format(_ p: PluginParameterInfo, _ v: Float) -> String {
        if let names = p.valueStrings, !names.isEmpty {
            let i = Int(v.rounded()) - Int(p.minValue.rounded())
            if names.indices.contains(i) { return names[i] }
        }
        let unit: String
        switch AudioUnitParameterUnit(rawValue: p.unit) {
        case .decibels: unit = " dB"
        case .hertz: unit = " Hz"
        case .seconds: unit = " s"
        case .milliseconds: unit = " ms"
        case .percent, .equalPowerCrossfade: unit = " %"
        case .octaves: unit = " oct"
        case .boolean: return v >= 0.5 ? "On" : "Off"
        default: unit = p.unitName.map { " " + $0 } ?? ""
        }
        return String(format: "%.2f", v) + unit
    }
}

/// Minimal AppKit fallback editor: one labelled slider per writable parameter. Constructed on the main thread.
@MainActor
public final class GenericParameterViewController: NSViewController {
    public let model: GenericParameterViewModel
    private var sliders: [UInt64: (NSSlider, NSTextField)] = [:]

    public init(model: GenericParameterViewModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
        title = model.slotName
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func loadView() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        for row in model.rows where row.info.isWritable {
            let label = NSTextField(labelWithString: row.info.displayName)
            label.widthAnchor.constraint(equalToConstant: 160).isActive = true
            let slider = NSSlider(value: Double(row.info.value), minValue: Double(row.info.minValue),
                                  maxValue: Double(row.info.maxValue), target: self, action: #selector(changed(_:)))
            slider.tag = Int(truncatingIfNeeded: row.info.address)
            slider.widthAnchor.constraint(equalToConstant: 220).isActive = true
            let value = NSTextField(labelWithString: row.display)
            value.widthAnchor.constraint(equalToConstant: 100).isActive = true
            let line = NSStackView(views: [label, slider, value])
            line.orientation = .horizontal
            stack.addArrangedSubview(line)
            sliders[row.info.address] = (slider, value)
        }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = stack
        scroll.frame = NSRect(x: 0, y: 0, width: 520, height: min(600, CGFloat(max(1, sliders.count)) * 28 + 24))
        stack.frame = NSRect(x: 0, y: 0, width: 500, height: CGFloat(max(1, sliders.count)) * 28 + 24)
        view = scroll
        model.onChange = { [weak self] row in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh(row) } }
        }
    }

    private func refresh(_ row: GenericParameterViewModel.Row) {
        guard let (slider, label) = sliders[row.info.address] else { return }
        slider.doubleValue = Double(row.info.value)
        label.stringValue = row.display
    }

    @objc private func changed(_ sender: NSSlider) {
        let address = UInt64(truncatingIfNeeded: sender.tag)
        model.set(Float(sender.doubleValue), for: address)
    }

    /// Number of slider rows (tests).
    public var controlCount: Int { sliders.count }
}
