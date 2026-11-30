import MPProfile
import SwiftUI

/// Bass and Treble sliders with a "Reset" link (T35). Changes apply live (no refit) and are saved with the profile.
struct ToneTrimControls: View {
    let trims: ToneTrims
    var note: String?
    var compact = false
    let onChange: (_ bass: Double?, _ treble: Double?) -> Void
    let onReset: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 2 : 6) {
            HStack {
                Text("Tone").font(compact ? .caption.weight(.medium) : .headline)
                Text("on top of the correction").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                if !trims.isZero {
                    Button("Reset") { onReset() }
                        .buttonStyle(.link)
                        .font(.caption)
                        .help("Back to the fitted correction (both trims 0 dB)")
                }
            }
            row("Bass", value: trims.bassDB, range: ToneTrims.bassRange,
                help: "Low shelf at 105 Hz, ±6 dB") { onChange($0, nil) }
            row("Treble", value: trims.trebleDB, range: ToneTrims.trebleRange,
                help: "High shelf at 2.5 kHz, ±3 dB") { onChange(nil, $0) }
            if let note {
                Text(note).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func row(_ title: String, value: Double, range: ClosedRange<Double>, help: String,
                     set: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 6) {
            Text(title).font(compact ? .caption : .callout).frame(width: compact ? 44 : 56, alignment: .leading)
            Slider(value: Binding(get: { value }, set: { set($0) }), in: range, step: AppModel.toneTrimStep)
                .controlSize(compact ? .mini : .small)
                .accessibilityLabel("\(title) trim")
                .accessibilityValue(Self.text(value))
                .accessibilityHint(help)
            Text(Self.text(value))
                .font(.caption.monospacedDigit())
                .foregroundStyle(value == 0 ? .secondary : .primary)
                .frame(width: 52, alignment: .trailing)
        }
        .help(help)
    }

    static func text(_ v: Double) -> String {
        v == 0 ? "0 dB" : String(format: "%+.1f dB", v).replacingOccurrences(of: "-", with: "−")
    }
}

/// Menu section: the trims of the profile active on the current output.
struct ActiveProfileToneTrims: View {
    let model: AppModel
    let profile: Profile

    var body: some View {
        ToneTrimControls(trims: profile.trims, note: profile.trimShelves.note, compact: true,
                         onChange: { b, t in model.setActiveTrim(bass: b, treble: t) },
                         onReset: { model.resetTrims(forProfile: profile.id) })
    }
}

/// Profile editor section: the selected profile's trims.
struct ProfileToneTrimSection: View {
    let manager: ProfileManagerModel

    var body: some View {
        ToneTrimControls(trims: manager.selectedTrims, note: manager.trimNote,
                         onChange: { b, t in manager.setTrim(bass: b, treble: t) },
                         onReset: { manager.resetTrims() })
            .frame(maxWidth: 420)
    }
}
