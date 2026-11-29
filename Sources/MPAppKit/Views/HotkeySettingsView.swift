import AppKit
import Carbon.HIToolbox
import SwiftUI

/// "Keyboard shortcuts" settings section (T36): one recorder per action.
public struct HotkeySettingsView: View {
    let model: HotkeyModel
    @State private var recording: HotkeyAction?
    @State private var messages: [HotkeyAction: String] = [:]

    public init(model: HotkeyModel) { self.model = model }

    public var body: some View {
        Section {
            ForEach(HotkeyAction.allCases) { action in
                VStack(alignment: .leading, spacing: 2) {
                    LabeledContent(action.title) {
                        HStack(spacing: 4) {
                            ShortcutRecorder(combo: model.combo(for: action),
                                             isRecording: recording == action,
                                             start: { begin(action) },
                                             cancel: { end() },
                                             record: { record($0, for: action) },
                                             clearRequested: { model.clear(action); end() })
                            if model.combo(for: action) != nil {
                                Button {
                                    model.clear(action)
                                    messages[action] = nil
                                } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(.secondary)
                                    .help("Clear this shortcut")
                                    .accessibilityLabel("Clear shortcut for \(action.title)")
                            }
                        }
                    }
                    if let m = messages[action] ?? model.problems[action] {
                        Text(m).font(.caption).foregroundStyle(.orange)
                    }
                }
            }
        } header: {
            Text("Keyboard shortcuts")
        } footer: {
            Text("Work in any app. Click a field, then press the keys (Esc cancels, ⌫ clears). Use ⌘, ⌥ or ⌃ with a key, or a function key alone. No special permission is needed.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onDisappear { end() }
    }

    private func begin(_ action: HotkeyAction) {
        messages[action] = nil
        recording = action
        model.suspend()
    }

    private func end() {
        recording = nil
        model.resume()
    }

    private func record(_ combo: KeyCombo, for action: HotkeyAction) {
        // Resume first so `assign` registers live: a combo macOS refuses (another app owns it) is then not saved.
        end()
        let r = model.assign(combo, to: action)
        messages[action] = HotkeyModel.message(for: r)
    }
}

/// A click-to-record shortcut field. Captures the next key press in this window with a *local* event monitor
/// (no Accessibility permission): Esc cancels, Delete/⌫ alone clears, anything else is reported via `record`.
struct ShortcutRecorder: View {
    var combo: KeyCombo?
    var isRecording: Bool
    var start: () -> Void
    var cancel: () -> Void
    var record: (KeyCombo) -> Void
    var clearRequested: () -> Void

    @State private var monitor: Any?

    var body: some View {
        Button(action: { isRecording ? cancel() : start() }) {
            Text(label)
                .font(.body.monospacedDigit())
                .frame(minWidth: 110)
                .foregroundStyle(combo == nil && !isRecording ? .secondary : .primary)
        }
        .buttonStyle(.bordered)
        .tint(isRecording ? .accentColor : nil)
        .accessibilityLabel(combo.map { "Shortcut \($0.accessibilityLabel)" } ?? "No shortcut")
        .accessibilityHint(isRecording ? "Press the new shortcut, or Escape to cancel" : "Click to record a shortcut")
        .onChange(of: isRecording) { _, now in now ? install() : remove() }
        .onDisappear { remove() }
    }

    private var label: String {
        if isRecording { return "Type shortcut…" }
        return combo?.displayString ?? "Record Shortcut"
    }

    private func install() {
        remove()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if flags.isEmpty && event.keyCode == UInt16(kVK_Escape) { cancel(); return nil }
            if flags.isEmpty && (event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete)) {
                clearRequested(); return nil
            }
            record(KeyCombo(keyCode: event.keyCode, flags: flags))
            return nil
        }
    }

    private func remove() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
    }
}
