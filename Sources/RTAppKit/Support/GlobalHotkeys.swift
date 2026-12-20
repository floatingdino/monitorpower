import AppKit
import Carbon.HIToolbox
import Foundation

/// A key plus modifiers, stored as Carbon virtual key code + Carbon modifier mask (what `RegisterEventHotKey` takes).
public struct KeyCombo: Codable, Hashable, Sendable {
    /// Carbon virtual key code (`kVK_*`), layout independent (a physical key position).
    public var keyCode: UInt32
    /// Carbon modifier mask: `cmdKey | optionKey | controlKey | shiftKey`.
    public var modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers & KeyCombo.modifierMask
    }

    public static let modifierMask = UInt32(cmdKey | optionKey | controlKey | shiftKey)

    /// Builds a combo from AppKit modifier flags (the recorder's `NSEvent`).
    public init(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        var m: UInt32 = 0
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        if flags.contains(.option) { m |= UInt32(optionKey) }
        if flags.contains(.control) { m |= UInt32(controlKey) }
        if flags.contains(.shift) { m |= UInt32(shiftKey) }
        self.init(keyCode: UInt32(keyCode), modifiers: m)
    }

    public var hasCommand: Bool { modifiers & UInt32(cmdKey) != 0 }
    public var hasOption: Bool { modifiers & UInt32(optionKey) != 0 }
    public var hasControl: Bool { modifiers & UInt32(controlKey) != 0 }
    public var hasShift: Bool { modifiers & UInt32(shiftKey) != 0 }

    /// Function keys may be used without a modifier; everything else needs ⌘, ⌥ or ⌃ (Shift alone would steal typing).
    public var isFunctionKey: Bool { KeyCombo.functionKeyCodes.contains(keyCode) }

    /// Why this combo can't be a global shortcut (nil = fine).
    public var validationProblem: String? {
        if KeyCombo.modifierKeyCodes.contains(keyCode) { return "Press a key together with the modifiers." }
        if !isFunctionKey && !(hasCommand || hasOption || hasControl) {
            return "Use at least one of ⌘, ⌥ or ⌃ (function keys F1–F20 work alone)."
        }
        return nil
    }

    /// "⌃⌥⌘M", modifiers in Apple's order (⌃ ⌥ ⇧ ⌘).
    public var displayString: String {
        var s = ""
        if hasControl { s += "⌃" }
        if hasOption { s += "⌥" }
        if hasShift { s += "⇧" }
        if hasCommand { s += "⌘" }
        return s + KeyCombo.keyName(for: keyCode)
    }

    /// Spoken form for VoiceOver ("Control Option Command M").
    public var accessibilityLabel: String {
        var parts: [String] = []
        if hasControl { parts.append("Control") }
        if hasOption { parts.append("Option") }
        if hasShift { parts.append("Shift") }
        if hasCommand { parts.append("Command") }
        parts.append(KeyCombo.spokenKeyNames[keyCode] ?? KeyCombo.keyName(for: keyCode))
        return parts.joined(separator: " ")
    }

    /// Name of the key at `keyCode` as printed on a US (ANSI) keyboard. Layout independent on purpose: the key code
    /// is a physical position, and this keeps display deterministic (on other layouts letters may differ).
    public static func keyName(for keyCode: UInt32) -> String {
        keyNames[keyCode] ?? "Key \(keyCode)"
    }

    static let functionKeyCodes: Set<UInt32> = Set([
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ].map(UInt32.init))

    static let modifierKeyCodes: Set<UInt32> = Set([
        kVK_Command, kVK_RightCommand, kVK_Shift, kVK_RightShift, kVK_Option, kVK_RightOption,
        kVK_Control, kVK_RightControl, kVK_CapsLock, kVK_Function,
    ].map(UInt32.init))

    static let keyNames: [UInt32: String] = {
        var m: [Int: String] = [
            kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E", kVK_ANSI_F: "F",
            kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
            kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R",
            kVK_ANSI_S: "S", kVK_ANSI_T: "T", kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
            kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z",
            kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4",
            kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
            kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=", kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]",
            kVK_ANSI_Backslash: "\\", kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'", kVK_ANSI_Comma: ",",
            kVK_ANSI_Period: ".", kVK_ANSI_Slash: "/", kVK_ANSI_Grave: "`",
            kVK_ANSI_Keypad0: "Keypad 0", kVK_ANSI_Keypad1: "Keypad 1", kVK_ANSI_Keypad2: "Keypad 2",
            kVK_ANSI_Keypad3: "Keypad 3", kVK_ANSI_Keypad4: "Keypad 4", kVK_ANSI_Keypad5: "Keypad 5",
            kVK_ANSI_Keypad6: "Keypad 6", kVK_ANSI_Keypad7: "Keypad 7", kVK_ANSI_Keypad8: "Keypad 8",
            kVK_ANSI_Keypad9: "Keypad 9", kVK_ANSI_KeypadDecimal: "Keypad .", kVK_ANSI_KeypadPlus: "Keypad +",
            kVK_ANSI_KeypadMinus: "Keypad -", kVK_ANSI_KeypadMultiply: "Keypad *", kVK_ANSI_KeypadDivide: "Keypad /",
            kVK_ANSI_KeypadEquals: "Keypad =", kVK_ANSI_KeypadEnter: "⌤", kVK_ANSI_KeypadClear: "⌧",
            kVK_Return: "↩", kVK_Tab: "⇥", kVK_Space: "Space", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
            kVK_Escape: "⎋", kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
            kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Help: "Help",
        ]
        let fkeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                     kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
        for (i, k) in fkeys.enumerated() { m[k] = "F\(i + 1)" }
        return Dictionary(uniqueKeysWithValues: m.map { (UInt32($0.key), $0.value) })
    }()

    static let spokenKeyNames: [UInt32: String] = [
        UInt32(kVK_Return): "Return", UInt32(kVK_Tab): "Tab", UInt32(kVK_Delete): "Delete",
        UInt32(kVK_ForwardDelete): "Forward Delete", UInt32(kVK_Escape): "Escape", UInt32(kVK_Home): "Home",
        UInt32(kVK_End): "End", UInt32(kVK_PageUp): "Page Up", UInt32(kVK_PageDown): "Page Down",
        UInt32(kVK_LeftArrow): "Left Arrow", UInt32(kVK_RightArrow): "Right Arrow", UInt32(kVK_UpArrow): "Up Arrow",
        UInt32(kVK_DownArrow): "Down Arrow", UInt32(kVK_ANSI_KeypadEnter): "Enter", UInt32(kVK_ANSI_KeypadClear): "Clear",
    ]
}

/// The actions a global shortcut can trigger.
public enum HotkeyAction: String, CaseIterable, Codable, Sendable, Identifiable {
    case toggleCorrection
    case toggleBypass
    case nextProfile
    case toggleHearing

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .toggleCorrection: return "Correction on/off (bypass)"
        case .toggleBypass: return "Bypass (A/B)"
        case .nextProfile: return "Next profile"
        case .toggleHearing: return "Hearing adjustment on/off"
        }
    }

    /// Stable Carbon hot-key id (never 0).
    var hotKeyID: UInt32 {
        switch self {
        case .toggleCorrection: return 1
        case .toggleBypass: return 2
        case .nextProfile: return 3
        case .toggleHearing: return 4
        }
    }
}

/// Why a shortcut could not be registered.
public enum HotkeyRegistrationError: Error, Equatable, Sendable {
    /// Another app (or the system) already owns this combination.
    case alreadyInUse
    case failed(status: Int32)

    public var message: String {
        switch self {
        case .alreadyInUse: return "Another app already uses this shortcut."
        case .failed(let s): return "macOS refused the shortcut (error \(s))."
        }
    }
}

/// Registers system-wide shortcuts. The live implementation is `CarbonHotkeyRegistrar`; tests use a fake.
@MainActor
public protocol HotkeyRegistering: AnyObject {
    /// Registers `combo` under `id`; `handler` runs on the main actor each time it is pressed. Re-registering an
    /// id replaces the previous combo.
    func register(_ combo: KeyCombo, id: UInt32, handler: @escaping @MainActor () -> Void) throws(HotkeyRegistrationError)
    func unregister(id: UInt32)
    func unregisterAll()
}

/// Carbon `RegisterEventHotKey` registrar: needs no Accessibility / Input Monitoring permission and installs no
/// event tap. The pressed event is consumed (the frontmost app doesn't see it). Main thread only.
@MainActor
public final class CarbonHotkeyRegistrar: HotkeyRegistering {
    /// 'MPwr'
    private static let signature: OSType = 0x4D50_7772

    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var handlers: [UInt32: @MainActor () -> Void] = [:]
    private var eventHandler: EventHandlerRef?

    public init() {}

    public func register(_ combo: KeyCombo, id: UInt32, handler: @escaping @MainActor () -> Void) throws(HotkeyRegistrationError) {
        try installEventHandlerIfNeeded()
        unregister(id: id)
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(combo.keyCode, combo.modifiers, hkID, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            throw status == OSStatus(eventHotKeyExistsErr) ? .alreadyInUse : .failed(status: status)
        }
        refs[id] = ref
        handlers[id] = handler
    }

    public func unregister(id: UInt32) {
        if let r = refs.removeValue(forKey: id) { UnregisterEventHotKey(r) }
        handlers[id] = nil
    }

    public func unregisterAll() {
        for id in Array(refs.keys) { unregister(id: id) }
    }

    fileprivate func fire(id: UInt32) { handlers[id]?() }

    private func installEventHandlerIfNeeded() throws(HotkeyRegistrationError) {
        guard eventHandler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData -> OSStatus in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hk = EventHotKeyID()
            let s = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                      nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            guard s == noErr, hk.signature == CarbonHotkeyRegistrar.signature else { return OSStatus(eventNotHandledErr) }
            let id = hk.id
            // Carbon delivers application-target events on the main thread.
            MainActor.assumeIsolated {
                Unmanaged<CarbonHotkeyRegistrar>.fromOpaque(userData).takeUnretainedValue().fire(id: id)
            }
            return noErr
        }, 1, &spec, me, &eventHandler)
        guard status == noErr else { throw .failed(status: status) }
    }
}
