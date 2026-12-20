import Foundation
import Observation

/// User-configurable global shortcuts (T36): correction on/off (= corrected/bypassed since T53), bypass (A/B), next profile.
///
/// - No defaults: every action starts unset until the user records a shortcut.
/// - Persisted in `AppSettings.hotkeys` (keyed by `HotkeyAction.rawValue`).
/// - A combo already used by another of the three actions is rejected (`.conflict`); one another app owns is
///   rejected too (`.unavailable`) and nothing is saved.
/// - Registration goes through `HotkeyRegistering` (Carbon in the app, a fake in tests).
@MainActor
@Observable
public final class HotkeyModel {
    public enum AssignResult: Equatable, Sendable {
        case assigned
        /// Not a usable global shortcut (no modifier, modifier key alone…).
        case invalid(String)
        /// Already assigned to another action.
        case conflict(HotkeyAction)
        /// macOS refused it (usually: another app owns it).
        case unavailable(String)
    }

    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let registrar: HotkeyRegistering
    @ObservationIgnored private let action: @MainActor (HotkeyAction) -> Void

    /// Saved shortcuts.
    public private(set) var combos: [HotkeyAction: KeyCombo] = [:]
    /// A saved shortcut that could not be registered at start (e.g. another app took it meanwhile).
    public private(set) var problems: [HotkeyAction: String] = [:]
    /// True while shortcuts are registered with the system.
    public private(set) var isActive = false
    /// True while the recorder has them temporarily unregistered (so the pressed combo reaches the recorder).
    public private(set) var isSuspended = false

    public init(settings: SettingsStore, registrar: HotkeyRegistering, perform action: @escaping @MainActor (HotkeyAction) -> Void) {
        self.settings = settings
        self.registrar = registrar
        self.action = action
        combos = Self.decode(settings.settings.hotkeys)
    }

    /// Shortcuts that act on `app` (the production wiring).
    public convenience init(app: AppModel, registrar: HotkeyRegistering) {
        self.init(settings: app.settings, registrar: registrar) { [weak app] a in
            guard let app else { return }
            Task { await app.perform(a) }
        }
    }

    public func combo(for a: HotkeyAction) -> KeyCombo? { combos[a] }

    /// Registers every saved shortcut. Call once after launch.
    public func start() {
        isActive = true
        isSuspended = false
        registerAll()
    }

    /// Unregisters everything (quit).
    public func stop() {
        registrar.unregisterAll()
        isActive = false
    }

    /// The recorder is listening: unregister so the pressed keys reach it instead of firing an action.
    public func suspend() {
        guard isActive, !isSuspended else { return }
        isSuspended = true
        registrar.unregisterAll()
    }

    public func resume() {
        guard isActive, isSuspended else { return }
        isSuspended = false
        registerAll()
    }

    /// The other action already using `combo`, if any.
    public func conflict(for combo: KeyCombo, excluding a: HotkeyAction) -> HotkeyAction? {
        HotkeyAction.allCases.first { $0 != a && combos[$0] == combo }
    }

    @discardableResult
    public func assign(_ combo: KeyCombo, to a: HotkeyAction) -> AssignResult {
        if let p = combo.validationProblem { return .invalid(p) }
        if let other = conflict(for: combo, excluding: a) { return .conflict(other) }
        if isActive && !isSuspended {
            do {
                try registrar.register(combo, id: a.hotKeyID, handler: handler(for: a))
            } catch {
                // Put the previous shortcut back.
                if let old = combos[a] { try? registrar.register(old, id: a.hotKeyID, handler: handler(for: a)) }
                return .unavailable(error.message)
            }
        }
        combos[a] = combo
        problems[a] = nil
        persist()
        return .assigned
    }

    public func clear(_ a: HotkeyAction) {
        registrar.unregister(id: a.hotKeyID)
        combos[a] = nil
        problems[a] = nil
        persist()
    }

    /// Text for an `AssignResult` (nil for success).
    public static func message(for r: AssignResult) -> String? {
        switch r {
        case .assigned: return nil
        case .invalid(let m), .unavailable(let m): return m
        case .conflict(let other): return "Already used for “\(other.title)”. Clear it there first."
        }
    }

    // MARK: Private

    private func registerAll() {
        problems = [:]
        for a in HotkeyAction.allCases {
            guard let c = combos[a] else { continue }
            do {
                try registrar.register(c, id: a.hotKeyID, handler: handler(for: a))
            } catch {
                problems[a] = error.message
            }
        }
    }

    private func handler(for a: HotkeyAction) -> @MainActor () -> Void {
        { [weak self] in self?.action(a) }
    }

    private func persist() {
        let encoded = Dictionary(uniqueKeysWithValues: combos.map { ($0.key.rawValue, $0.value) })
        settings.update { $0.hotkeys = encoded }
    }

    static func decode(_ raw: [String: KeyCombo]) -> [HotkeyAction: KeyCombo] {
        // Unknown keys and invalid combos are dropped; a hand-edited file with duplicates keeps the first action in
        // declaration order (deterministic regardless of dictionary order).
        var result: [HotkeyAction: KeyCombo] = [:]
        for a in HotkeyAction.allCases {
            if let v = raw[a.rawValue], v.validationProblem == nil, !result.values.contains(v) { result[a] = v }
        }
        return result
    }
}
