import RTCore
import RTFit
import RTProfile
import SwiftUI

/// Crossover frequency, slope and whether the mains are high-passed (Setup and the Subwoofer step, SB10).
struct SubwooferCrossoverControls: View {
    @Bindable var wizard: MeasurementWizardModel

    var body: some View {
        LabeledContent("Crossover") {
            Slider(value: $wizard.crossoverFrequency, in: Crossover.frequencyRange, step: 5)
                .accessibilityLabel("Crossover frequency").accessibilityValue(Fmt.hz(wizard.crossoverFrequency))
            Text(Fmt.hz(wizard.crossoverFrequency)).monospacedDigit().frame(width: 64, alignment: .trailing)
        }
        Picker("Slope", selection: $wizard.crossoverSlope) {
            ForEach(Crossover.Slope.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        Toggle("High-pass the main speakers", isOn: $wizard.highPassMains)
            .help("On: the main speakers play only above the crossover (the usual setup). Off: they stay full range and the subwoofer fills in below.")
    }
}

/// The wizard's Subwoofer step (SB10): measure the sub alone, then show its level, delay, polarity and EQ and the
/// predicted sum with the main speakers.
struct SubwooferStep: View {
    @Bindable var wizard: MeasurementWizardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Subwoofer").font(.title3.weight(.semibold))
            if let s = wizard.subwooferSetup {
                result(s)
            } else {
                Text(wizard.subwooferInstruction).fixedSize(horizontal: false, vertical: true)
                if let p = wizard.subwooferProblem {
                    Label(p, systemImage: "xmark.octagon").foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                if let n = wizard.subwooferTimingNote { NoticeText(text: n) }
                NoticeText(text: "The level check was made with the main speakers. If the subwoofer is much louder, turn it down first.",
                           systemImage: "speaker.wave.3")
            }
            Form {
                SubwooferCrossoverControls(wizard: wizard)
                Toggle("Correct the subwoofer's own response", isOn: $wizard.subwooferEQEnabled)
                    .help("Fits up to \(WizardSubwoofer.maxEQFilters) filters to the subwoofer's measurement below the crossover.")
            }
            .formStyle(.grouped)
        }
    }

    @ViewBuilder
    private func result(_ s: WizardSubwooferSetup) -> some View {
        Label(s.isLevelOnly ? "Subwoofer level set" : "Subwoofer aligned", systemImage: s.isLevelOnly ? "checkmark.circle" : "checkmark.seal")
            .font(.headline).foregroundStyle(s.isLevelOnly ? Color.orange : Color.green)
        if let plot = wizard.subwooferPlot { ResponsePlotView(model: plot).frame(minHeight: 240) }
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                InfoRow(label: "Level", value: Fmt.db(s.levelDB))
                InfoRow(label: "Delay", value: s.delayText)
                InfoRow(label: "Polarity", value: s.isLevelOnly ? "normal (not measured)" : (s.inverted ? "inverted" : "normal"))
                if let a = s.alignment {
                    InfoRow(label: "Lost around the crossover",
                            value: String(format: "%.1f dB on average, %.1f dB at %@", a.lossDB, a.worstLossDB, Fmt.hz(a.worstLossFrequency)))
                }
                InfoRow(label: "Subwoofer EQ", value: s.eqFit.map { "\($0.filters.count) filters, preamp \(Fmt.db($0.preampDB))" } ?? "none")
            }
            .padding(4)
        }
        if let r = s.levelOnlyReason { NoticeText(text: r) }
        ForEach(s.warnings, id: \.self) { NoticeText(text: $0, systemImage: "exclamationmark.circle") }
        HStack {
            Button("Measure subwoofer again") { Task { await wizard.measureSubwoofer() } }.disabled(wizard.busy)
            Text("Plays one sweep on output \((wizard.subwooferChannel ?? 0) + 1).").font(.caption).foregroundStyle(.secondary)
        }
    }
}
