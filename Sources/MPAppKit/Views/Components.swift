import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Window identifiers used with `openWindow(id:)`.
public enum WindowID {
    public static let wizard = "measure"
    public static let headphones = "headphones"
    public static let more = "more"
    /// "Calibrate a microphone" (T26).
    public static let micCalibration = "mic-calibration"
}

/// Error card with an optional recovery button.
struct ErrorBanner: View {
    let error: UserFacingError
    var onRecover: ((RecoveryAction) -> Void)?
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(error.title).font(.callout.weight(.semibold))
                Text(error.message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let r = error.recovery, let onRecover {
                    Button(r.label) { onRecover(r) }.controlSize(.small)
                }
            }
            Spacer(minLength: 0)
            if let onDismiss {
                Button { onDismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Dismiss")
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
    }
}

/// A one-line notice.
struct NoticeText: View {
    let text: String
    var systemImage = "info.circle"
    var body: some View {
        Label(text, systemImage: systemImage).font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Bring the (accessory) app forward so new windows get focus.
@MainActor
func activateApp() {
    NSApp.activate(ignoringOtherApps: true)
}

/// Open/save panels (thin wrappers; view models take URLs so they stay testable).
@MainActor
enum FilePanels {
    static func open(types: [UTType] = [], prompt: String = "Import") -> URL? {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.allowsMultipleSelection = false
        p.prompt = prompt
        if !types.isEmpty { p.allowedContentTypes = types }
        activateApp()
        return p.runModal() == .OK ? p.url : nil
    }

    static func save(suggestedName: String, type: UTType? = nil) -> URL? {
        let p = NSSavePanel()
        p.nameFieldStringValue = suggestedName
        if let type { p.allowedContentTypes = [type] }
        p.canCreateDirectories = true
        activateApp()
        return p.runModal() == .OK ? p.url : nil
    }
}

/// Minimum hit target of small table controls (T40: at least 24 × 24 pt).
enum HitTarget { static let minimum: CGFloat = 24 }

extension View {
    /// Pads the view's clickable area to at least 24 × 24 pt (for plain-style icon buttons).
    func minimumHitTarget() -> some View {
        frame(minWidth: HitTarget.minimum, minHeight: HitTarget.minimum).contentShape(Rectangle())
    }
}

/// A checkbox whose whole 24 × 24 pt cell toggles it (T40: PEQ table hit targets); reads as a toggle to VoiceOver.
struct HitTargetCheckboxStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                .font(.system(size: 15))
                .foregroundStyle(configuration.isOn ? Color.accentColor : Color.secondary)
                .minimumHitTarget()
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(configuration.isOn ? "On" : "Off")
    }
}

/// Labeled value row.
struct InfoRow: View {
    let label: String
    let value: String
    var body: some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }
        .font(.caption)
    }
}
