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

/// The wizard's Sub setup step (SB11), for a subwoofer on the main speakers' outputs: sweep the mains alone and the
/// sub alone, read the advice for the sub's own controls, then check both together.
struct SubwooferHardwareStep: View {
    @Bindable var wizard: MeasurementWizardModel

    var body: some View {
        let text = MeasurementWizardModel.hardwareInstructions
        VStack(alignment: .leading, spacing: 12) {
            Text("Subwoofer setup").font(.title3.weight(.semibold))
            Text("The subwoofer plays from the same outputs as the main speakers, so its own knobs do the crossover. Three sweeps find where to set them so the two together sit closest to the target and the correction has the least to do. Each plays on the main outputs at the level you checked (\(Fmt.dbfs(wizard.levelDBFS))). You can skip this step.")
                .fixedSize(horizontal: false, vertical: true)
            if let p = wizard.hardwareProblem {
                Label(p, systemImage: "xmark.octagon").foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            stage(1, "Main speakers alone", text.mains, done: wizard.hardwareMains != nil,
                  button: wizard.hardwareMains == nil ? "Measure main speakers" : "Measure again") { await wizard.measureHardwareMains() }
            stage(2, "Subwoofer alone", text.subwoofer, done: wizard.hardwareSubwoofer != nil,
                  button: wizard.hardwareSubwoofer == nil ? "Measure subwoofer" : "Measure again") { await wizard.measureHardwareSubwoofer() }
            if wizard.hardwareAdvice != nil {
                GroupBox("Set the subwoofer to") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(wizard.hardwareAdviceLines, id: \.self) { Label($0, systemImage: "dial.medium").font(.body.weight(.medium)) }
                        if let s = wizard.hardwareAdviceSummary { Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    }
                    .padding(4).frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(wizard.hardwareAdvice?.warnings ?? [], id: \.self) { NoticeText(text: $0, systemImage: "exclamationmark.circle") }
                if let plot = wizard.hardwarePlot { ResponsePlotView(model: plot).frame(minHeight: 240) }
                stage(3, "Both together", text.check, done: wizard.hardwareCheck?.matches == true,
                      button: wizard.hardwareCheck == nil ? "Check" : "Check again") { await wizard.checkHardwareSettings() }
                if let c = wizard.hardwareCheck {
                    if c.matches {
                        Label(String(format: "The controls match the advice. Measured: within %.1f dB RMS of the target.", c.errorDB), systemImage: "checkmark.seal")
                            .foregroundStyle(.green).fixedSize(horizontal: false, vertical: true)
                    } else {
                        ForEach(c.instructions, id: \.self) { Label($0, systemImage: "arrow.triangle.2.circlepath").fixedSize(horizontal: false, vertical: true) }
                    }
                }
            }
            Form {
                Picker("Its low-pass slope", selection: $wizard.subwooferLowPassSlope) {
                    Text("12 dB/oct").tag(Crossover.Slope.bw2); Text("24 dB/oct").tag(Crossover.Slope.lr4)
                }
            }
            .formStyle(.grouped)
            NoticeText(text: "When the controls are set, leave everything on and continue: the measurement and the correction are made on the main speakers and the subwoofer together.")
        }
    }

    private func stage(_ number: Int, _ title: String, _ text: String, done: Bool, button: String, action: @escaping () async -> Void) -> some View {
        GroupBox {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: done ? "checkmark.circle.fill" : "\(number).circle").font(.title3).foregroundStyle(done ? Color.green : Color.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button(button) { Task { await action() } }.disabled(wizard.busy)
            }
            .padding(4)
        }
    }
}
