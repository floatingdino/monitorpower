import MPProfile
import SwiftUI

/// Per-channel level, delay and polarity (T43). Changes apply live (no refit) and are saved with the profile.
struct ChannelAlignmentControls: View {
    let alignment: ChannelAlignment
    var note: String?
    let onLevel: (AudioChannel, Double) -> Void
    let onDelayMS: (AudioChannel, Double) -> Void
    let onDelayCM: (AudioChannel, Double) -> Void
    let onInvert: (AudioChannel, Bool) -> Void
    let onReset: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Channels").font(.headline)
                Text("level, delay and polarity per speaker").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                if !alignment.isNeutral {
                    Button("Reset") { onReset() }
                        .buttonStyle(.link)
                        .font(.caption)
                        .help("No level trim, delay or polarity change on either channel")
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
                GridRow {
                    Text(""); Text("Level").bold(); Text(""); Text("Delay (ms)").bold(); Text("Distance (cm)").bold(); Text("Polarity").bold()
                }
                .font(.caption)
                row(.left)
                row(.right)
            }
            if let note {
                Text(note).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func row(_ ch: AudioChannel) -> some View {
        let t = alignment[ch]
        let name = ch == .left ? "Left" : "Right"
        return GridRow {
            Text(name).font(.callout).frame(width: 44, alignment: .leading)
            Slider(value: Binding(get: { t.levelDB }, set: { onLevel(ch, $0) }), in: ChannelTrim.levelRange,
                   step: AppModel.channelLevelStep)
                .controlSize(.small)
                .frame(width: 140)
                .accessibilityLabel("\(name) channel level")
                .accessibilityValue(ToneTrimControls.text(t.levelDB))
                .accessibilityHint("Level trim, plus or minus 6 decibels")
            Text(ToneTrimControls.text(t.levelDB))
                .font(.caption.monospacedDigit())
                .foregroundStyle(t.levelDB == 0 ? .secondary : .primary)
                .frame(width: 52, alignment: .trailing)
            TextField("", value: Binding(get: { t.delayMS }, set: { onDelayMS(ch, $0) }),
                      format: .number.precision(.fractionLength(0...2)))
                .frame(width: 64)
                .accessibilityLabel("\(name) channel delay, milliseconds")
                .accessibilityValue(Self.delayText(t.delayMS))
                .help("0 to 10 ms. Delay the speaker nearer to you so both arrive together.")
            TextField("", value: Binding(get: { ChannelAlignment.centimetres(forDelayMS: t.delayMS) }, set: { onDelayCM(ch, $0) }),
                      format: .number.precision(.fractionLength(0...1)))
                .frame(width: 64)
                .accessibilityLabel("\(name) channel delay as a distance, centimetres")
                .accessibilityValue(String(format: "%.1f centimetres", ChannelAlignment.centimetres(forDelayMS: t.delayMS)))
                .help("How much nearer this speaker is (sound travels 34.3 cm per ms).")
            Toggle("Invert", isOn: Binding(get: { t.inverted }, set: { onInvert(ch, $0) }))
                .toggleStyle(HitTargetCheckboxStyle())
                .accessibilityLabel("Invert \(name.lowercased()) channel polarity")
                .accessibilityValue(t.inverted ? "inverted" : "normal")
        }
        .controlSize(.large)
    }

    static func delayText(_ ms: Double) -> String {
        ms == 0 ? "no delay" : String(format: "%.2f milliseconds, %.1f centimetres", ms, ChannelAlignment.centimetres(forDelayMS: ms))
    }
}

/// Profile editor section: the selected profile's channel alignment.
struct ProfileChannelAlignmentSection: View {
    let manager: ProfileManagerModel

    var body: some View {
        ChannelAlignmentControls(alignment: manager.selectedAlignment, note: manager.alignmentNote,
                                 onLevel: { manager.setChannelLevel($1, for: $0) },
                                 onDelayMS: { manager.setChannelDelay(ms: $1, for: $0) },
                                 onDelayCM: { manager.setChannelDelay(centimetres: $1, for: $0) },
                                 onInvert: { manager.setChannelInverted($1, for: $0) },
                                 onReset: { manager.resetAlignment() })
            .frame(maxWidth: 520, alignment: .leading)
    }
}

/// Wizard (left/right): the "Align arrival times" option offered before saving (T43).
struct ArrivalAlignmentOption: View {
    @Bindable var wizard: MeasurementWizardModel

    var body: some View {
        if let s = wizard.arrivalAlignment {
            VStack(alignment: .leading, spacing: 2) {
                Toggle(s.label, isOn: $wizard.appliesArrivalAlignment)
                    .accessibilityLabel(s.label)
                    .accessibilityValue(wizard.appliesArrivalAlignment ? "on" : "off")
                    .help("Saved as the profile's channel delay; change it later in Profiles → Channels.")
                if let c = s.caveat {
                    Text("Off by default: \(c).").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }
}
