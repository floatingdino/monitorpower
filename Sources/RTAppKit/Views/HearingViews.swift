import RTCore
import RTProfile
import SwiftUI

// HL3: the hearing layer's UI, within the budget of docs/hearing-support.md ("UI budget"): one row in Options →
// Settings, one setup sheet, and the popover legend's "+ hearing" tag (in `ResponsePlotView`). No popover switch.

/// Links the hearing UI opens.
enum HearingLinks {
    /// System Settings → Accessibility → Audio (Mono Audio, balance, Background Sounds). The `Audio` anchor is the
    /// Accessibility extension's own section name; if macOS ignores it, the Accessibility pane opens.
    static let accessibilityAudio = URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?Audio")!
}

/// Options → Settings → "Hearing": one row with the switch (disabled until something is set up), the summary and a
/// "Set up…"/"Edit…" button that opens `HearingSetupSheet`.
struct HearingSettingsSection: View {
    @Bindable var hearing: HearingModel
    @State private var showingSetup = false

    var body: some View {
        Section {
            HearingSettingsRow(hearing: hearing, onSetUp: { showingSetup = true })
        } header: {
            Text("Hearing")
        }
        .sheet(isPresented: $showingSetup) {
            HearingSetupSheet(hearing: hearing, close: { showingSetup = false })
        }
    }
}

/// The row itself (separate so previews can render it without a sheet host).
struct HearingSettingsRow: View {
    @Bindable var hearing: HearingModel
    var onSetUp: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Hearing adjustment")
                Text(hearing.isSetUp ? hearing.summary : "Not set up")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            Button(hearing.isSetUp ? "Edit…" : "Set up…", action: onSetUp)
                .accessibilityLabel(hearing.isSetUp ? "Edit hearing adjustment" : "Set up hearing adjustment")
            Toggle("Hearing adjustment", isOn: Binding(get: { hearing.isEnabled }, set: { hearing.isEnabled = $0 }))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!hearing.isSetUp)
                .accessibilityLabel("Hearing adjustment")
                .accessibilityHint(hearing.isSetUp ? "" : "Set up an audiogram first")
        }
    }
}

/// The setup sheet: audiogram per ear, preview of the resulting gain, speakers toggle, the experimental tinnitus
/// notch, a link to macOS Accessibility → Audio. Edits a draft; Save writes `HearingModel.settings`.
struct HearingSetupSheet: View {
    let hearing: HearingModel
    var close: () -> Void
    @State private var draft: HearingSettings

    init(hearing: HearingModel, close: @escaping () -> Void) {
        self.hearing = hearing
        self.close = close
        _draft = State(initialValue: hearing.settings)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                HearingSetupForm(draft: $draft).padding(20)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
                Button("Save") {
                    hearing.settings = Self.saved(draft, wasSetUp: hearing.isSetUp)
                    close()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 600, idealWidth: 620, minHeight: 560, idealHeight: 640)
    }

    /// What Save stores: the draft, switched on when this is the first setup and there is something to apply
    /// (setting up and then hunting for the switch would be a second step for nothing).
    static func saved(_ draft: HearingSettings, wasSetUp: Bool) -> HearingSettings {
        var s = draft
        if !wasSetUp && s.hasContent { s.enabled = true }
        return s
    }
}

/// The sheet's content (without the buttons), editing `draft`.
struct HearingSetupForm: View {
    @Binding var draft: HearingSettings

    static let cellWidth: CGFloat = 50
    static let labelWidth: CGFloat = 52

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Hearing adjustment").font(.title3.weight(.semibold))
                Text("Adjusts the sound to the audiogram you enter. It isn't a hearing aid or a treatment.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            audiogramGrid
            preview
            speakers
            notch
            Link(destination: HearingLinks.accessibilityAudio) {
                Label("Mono Audio, balance and Background Sounds: System Settings → Accessibility → Audio",
                      systemImage: "arrow.up.forward.app")
            }
            .font(.callout)
            .accessibilityLabel("Open System Settings, Accessibility, Audio")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Audiogram

    private var audiogramGrid: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Audiogram (dB HL)").font(.headline)
            Grid(alignment: .center, horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    Color.clear.frame(width: Self.labelWidth, height: 1)
                    ForEach(Audiogram.standardFrequencies, id: \.self) { f in
                        Text(Self.frequencyText(f)).font(.caption).foregroundStyle(.secondary)
                            .frame(width: Self.cellWidth)
                    }
                }
                earRow(.left, title: draft.sameForBothEars ? "Both" : "Left")
                if !draft.sameForBothEars { earRow(.right, title: "Right") }
            }
            Toggle("Same for both ears", isOn: $draft.sameForBothEars)
                .toggleStyle(.checkbox)
            Text("Copy the values from your hearing test, e.g. iPhone Health → Hearing → Audiogram. Leave a frequency blank if it wasn't tested.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func earRow(_ ear: AudioChannel, title: String) -> some View {
        GridRow {
            Text(title).frame(width: Self.labelWidth, alignment: .leading)
            ForEach(Audiogram.standardFrequencies, id: \.self) { f in
                ThresholdField(value: threshold(ear, f),
                               accessibilityLabel: "\(draft.sameForBothEars ? "Both ears" : (ear == .left ? "Left ear" : "Right ear")), \(Self.frequencyText(f))Hz, dB HL")
                    .frame(width: Self.cellWidth)
            }
        }
    }

    private func threshold(_ ear: AudioChannel, _ f: Double) -> Binding<Double?> {
        Binding(get: { ear == .left ? draft.left[f] : draft.right[f] },
                set: { v in if ear == .left { draft.left[f] = v } else { draft.right[f] = v } })
    }

    /// "250", "1k", "8k" (column headers; the unit is in the accessibility label).
    static func frequencyText(_ f: Double) -> String {
        f >= 1000 ? "\(Int(f / 1000))k" : "\(Int(f))"
    }

    // MARK: Preview

    private var preview: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Resulting gain").font(.headline)
            ResponsePlotView(model: Self.plot(for: draft), compact: true)
                .frame(height: 150)
        }
    }

    /// The gain per ear (one curve when both ears are the same) for the setup sheet's plot, ±20 dB or wider.
    static func plot(for s: HearingSettings) -> PlotModel {
        let p = HearingModel.preview(for: s)
        func r(_ db: [Double]) -> FrequencyResponse { FrequencyResponse(frequencies: p.frequencies, magnitudeDB: db) }
        var traces: [PlotTrace] = []
        if s.sameForBothEars {
            traces.append(PlotTrace(label: "Both ears", role: .measurement, response: r(p.left)))
        } else {
            traces.append(PlotTrace(label: "Left", role: .measurement, response: r(p.left)))
            traces.append(PlotTrace(label: "Right", role: .reference, response: r(p.right)))
        }
        let values = (p.left + (s.sameForBothEars ? [] : p.right)).filter(\.isFinite)
        let lo = min(-20, ((values.min() ?? 0) / 5).rounded(.down) * 5)
        let hi = max(20, ((values.max() ?? 0) / 5).rounded(.up) * 5)
        return PlotModel(traces: traces, dbRange: lo...hi)
    }

    // MARK: Speakers

    private var speakers: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle("Also apply on speakers", isOn: $draft.applyToSpeakers)
            Text("On speakers both ears hear both channels, so the two audiograms are averaged.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Notch

    private var notchEnabled: Binding<Bool> {
        Binding(get: { draft.notch?.enabled ?? false },
                set: { on in
                    var n = draft.notch ?? TinnitusNotch()
                    n.enabled = on
                    draft.notch = n
                })
    }

    /// Notch frequency in kHz.
    private var notchKHz: Binding<Double> {
        Binding(get: { (draft.notch?.frequencyHz ?? TinnitusNotch.defaultFrequencyHz) / 1000 },
                set: { k in
                    var n = draft.notch ?? TinnitusNotch()
                    n.frequencyHz = k * 1000
                    draft.notch = n
                })
    }

    private var notch: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Toggle("Tinnitus notch (experimental)", isOn: notchEnabled)
                Spacer(minLength: 8)
                TextField("Frequency", value: notchKHz, format: .number.precision(.fractionLength(0...2)))
                    .multilineTextAlignment(.trailing)
                    .frame(width: 56)
                    .disabled(!(draft.notch?.enabled ?? false))
                    .accessibilityLabel("Tinnitus notch frequency, kilohertz")
                Stepper("Notch frequency", value: notchKHz,
                        in: (TinnitusNotch.frequencyRange.lowerBound / 1000)...(TinnitusNotch.frequencyRange.upperBound / 1000),
                        step: 0.25)
                    .labelsHidden()
                    .disabled(!(draft.notch?.enabled ?? false))
                    .accessibilityLabel("Tinnitus notch frequency")
                Text("kHz").foregroundStyle(.secondary)
            }
            Text("Removes one octave around your tinnitus pitch (1–12 kHz). The evidence that this helps is mixed.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// One audiogram cell: a number in dB HL, blank for "not tested". Typing updates the value as you go; leaving the
/// field shows the stored (clamped) value.
struct ThresholdField: View {
    @Binding var value: Double?
    let accessibilityLabel: String
    @State private var text: String
    @FocusState private var focused: Bool

    init(value: Binding<Double?>, accessibilityLabel: String) {
        _value = value
        self.accessibilityLabel = accessibilityLabel
        _text = State(initialValue: Self.text(value.wrappedValue))
    }

    var body: some View {
        TextField("–", text: $text)
            .multilineTextAlignment(.center)
            .monospacedDigit()
            .focused($focused)
            .accessibilityLabel(accessibilityLabel)
            .onChange(of: text) { _, t in
                let parsed = Self.parse(t)
                if parsed.valid, parsed.value != value { value = parsed.value }
            }
            .onChange(of: focused) { _, f in if !f { text = Self.text(value) } }
            .onChange(of: value) { _, v in if !focused { text = Self.text(v) } }
            .onSubmit { text = Self.text(value) }
    }

    /// "" for nil, whole numbers without a decimal point.
    static func text(_ v: Double?) -> String {
        guard let v else { return "" }
        return v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
    }

    /// Blank → nil; a number (comma or point) → that number; anything else is not valid (the value is kept).
    static func parse(_ t: String) -> (valid: Bool, value: Double?) {
        let s = t.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        if s.isEmpty { return (true, nil) }
        guard let d = Double(s), d.isFinite else { return (false, nil) }
        return (true, d)
    }
}
