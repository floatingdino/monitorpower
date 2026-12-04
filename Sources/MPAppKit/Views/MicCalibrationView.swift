import MPCurves
import SwiftUI
import UniformTypeIdentifiers

/// The "Calibrate a microphone" window (T26): method → setup → level → measure → result → save.
public struct MicCalibrationView: View {
    @Bindable var model: MicTransferCalibrationModel

    public init(model: MicTransferCalibrationModel) { self.model = model }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            stepBar.padding([.horizontal, .top], 16).padding(.bottom, 8)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let e = model.error {
                        ErrorBanner(error: e, onRecover: { a in
                            if a == .measureAgain { model.measureAgain() }
                            else if let u = a.settingsURL { model.app.environment.urlOpener.open(u) }
                        }, onDismiss: { model.error = nil })
                    }
                    content
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer.padding(12)
        }
        .frame(minWidth: 620, minHeight: 560)
    }

    private var stepBar: some View {
        HStack(spacing: 6) {
            ForEach(MicTransferCalibrationModel.Step.allCases, id: \.self) { s in
                Text(s.title)
                    .font(.caption.weight(s == model.step ? .semibold : .regular))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(s == model.step ? Color.accentColor.opacity(0.2) : Color.clear))
                    .foregroundStyle(s <= model.step ? .primary : .secondary)
                if s != .save { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.step {
        case .method: MicCalMethodStep(model: model)
        case .setup: MicCalSetupStep(model: model)
        case .level: MicCalLevelStep(model: model)
        case .measure: MicCalMeasureStep(model: model)
        case .result: MicCalResultStep(model: model)
        case .save: MicCalSaveStep(model: model)
        }
    }

    private var footer: some View {
        HStack {
            if model.step > .method {
                Button("Back") { model.back() }.disabled(model.busy)
            }
            if model.busy {
                ProgressView(value: model.progress).frame(width: 160)
                Text(model.statusText ?? "").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            nextButton
        }
    }

    @ViewBuilder
    private var nextButton: some View {
        switch model.step {
        case .method:
            Button("Next: Setup") { model.goTo(.setup) }.keyboardShortcut(.defaultAction)
        case .setup:
            Button("Next: Level check") { model.goTo(.level) }
                .disabled(!model.canLeaveSetup).keyboardShortcut(.defaultAction)
        case .level:
            Button(model.nextMeasurementTitle) { Task { await model.measureNext() } }
                .disabled(model.busy || model.levelRefusal != nil).keyboardShortcut(.defaultAction)
        case .measure:
            if model.method == .substitution && model.substitutionStage == .swap {
                Button("I've swapped the mics") { model.confirmSwap() }.disabled(model.busy).keyboardShortcut(.defaultAction)
            } else if model.result != nil || model.resultProblem != nil {
                Button("Next: Result") { model.goTo(.result) }.keyboardShortcut(.defaultAction)
            } else {
                Button(model.nextMeasurementTitle) { Task { await model.measureNext() } }
                    .disabled(model.busy || model.levelRefusal != nil).keyboardShortcut(.defaultAction)
            }
        case .result:
            if model.result != nil {
                Button("Next: Save") { model.goTo(.save) }.keyboardShortcut(.defaultAction)
            } else {
                Button("Measure again") { model.measureAgain() }.keyboardShortcut(.defaultAction)
            }
        case .save:
            if model.savedEntry == nil {
                Button("Save to calibration library") { model.saveToLibrary() }
                    .disabled(model.result == nil || model.fileName == nil).keyboardShortcut(.defaultAction)
            }
        }
    }
}

// MARK: - Steps

private struct MicCalMethodStep: View {
    @Bindable var model: MicTransferCalibrationModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Calibrate a microphone").font(.title3.weight(.semibold))
            Text("No calibration file for a mic or an input? Make one by comparing it with something already known. Choose how:")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(MicTransferCalibrationModel.methods, id: \.self) { m in
                    Button { model.method = m } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: model.method == m ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(model.method == m ? Color.accentColor : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(MicTransferCalibrationModel.title(m)).font(.body.weight(.medium))
                                Text(MicTransferCalibrationModel.explanation(m)).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(model.method == m ? Color.accentColor.opacity(0.1) : Color.secondary.opacity(0.06)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(model.method == m ? .isSelected : [])
                }
            }
            NoticeText(text: "The result is a standard calibration file (REW or miniDSP layout) that MonitorPower and other apps can load. It can never be better than the reference it was made from.")
        }
    }
}

private struct MicCalSetupStep: View {
    @Bindable var model: MicTransferCalibrationModel

    var body: some View {
        Form {
            Section("Output (what plays the sweep)") {
                Picker("Device", selection: $model.outputUID) {
                    Text("Choose…").tag(String?.none)
                    ForEach(model.outputs) { d in Text(d.name + (d.isVirtual ? " (virtual)" : "")).tag(Optional(d.uid)) }
                }
                if let o = model.outputDevice {
                    LabeledContent(model.method == .loopback ? "Channels (cabled)" : "Channels (speaker)") {
                        HStack {
                            ForEach(0..<min(max(o.outputChannels, 1), 8), id: \.self) { c in
                                Toggle("\(c + 1)", isOn: Binding(
                                    get: { model.outputChannels.contains(c) },
                                    set: { on in if on { model.outputChannels.insert(c) } else { model.outputChannels.remove(c) } }))
                                    .toggleStyle(.button)
                            }
                        }
                    }
                    Text("\(Int(o.sampleRate)) Hz · \(o.transport)").font(.caption).foregroundStyle(.secondary)
                    if !o.isVirtual {
                        Toggle(isOn: $model.physicalOutputConfirmed) {
                            Text("I understand sound will play through **\(o.name)**. My volume is turned down to a comfortable level.")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            Section("Input") {
                Picker("Device", selection: $model.inputUID) {
                    Text("Choose…").tag(String?.none)
                    ForEach(model.inputs) { d in Text(d.name).tag(Optional(d.uid)) }
                }
                if let i = model.inputDevice {
                    Picker(model.method == .loopback ? "Input to calibrate" : (model.method == .substitution ? "Mic channel (both mics)" : "New mic"),
                           selection: $model.dutChannel) {
                        ForEach(0..<max(i.inputChannels, 1), id: \.self) { Text("Input \($0 + 1)").tag($0) }
                    }
                    if model.method == .sideBySide {
                        Picker("Reference mic", selection: $model.referenceChannel) {
                            ForEach(0..<max(i.inputChannels, 1), id: \.self) { Text("Input \($0 + 1)").tag($0) }
                        }
                    }
                }
            }
            if model.method.usesReferenceMic {
                Section("Reference mic calibration") {
                    HStack {
                        Picker("Calibration file", selection: $model.referenceCalID) {
                            Text("None").tag(String?.none)
                            ForEach(model.app.micCals.entries) { e in Text(e.displayName).tag(Optional(e.id)) }
                        }
                        Button("Import…") {
                            if let u = FilePanels.open(types: [.plainText, .commaSeparatedText, .data]) { model.importReferenceCal(from: u) }
                        }
                    }
                    if model.referenceCalID != nil {
                        Toggle("Invert (file stores the correction, not the mic's response)", isOn: $model.referenceCalInverted)
                            .help("Most files (miniDSP, Dayton, REW) list the mic's own response, which is subtracted. Turn this on only for a file that lists the correction to add.")
                    }
                }
            }
            if model.method == .knownResponse {
                Section("Known speaker response") {
                    HStack {
                        Picker("Saved measurement", selection: $model.knownSourceID) {
                            Text("Choose…").tag(String?.none)
                            ForEach(model.knownSources) { k in Text(k.label).tag(Optional(k.id)) }
                        }
                        Button("Import…") {
                            if let u = FilePanels.open(types: [.json, .plainText, .commaSeparatedText, .data]) { model.importKnownResponse(from: u) }
                        }
                    }
                    Text("A measurement saved with a profile (made with a calibrated mic), an `mpcal` measurement JSON, or a REW / CSV response export.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let k = model.knownSource {
                        Text(k.usableRange.map { "Trustworthy from \(Fmt.range($0))." } ?? "No quality data in this file: only the new mic's measurement limits the trustworthy range.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Sweep") {
                Picker("Length", selection: $model.sweepDuration) {
                    ForEach(WizardAnalysis.sweepDurations, id: \.self) { Text("\(Int($0)) s").tag($0) }
                }
                Stepper("Repeats per sweep: \(model.sweepRepeats)", value: $model.sweepRepeats, in: WizardAnalysis.sweepRepeatRange)
                    .help("Back-to-back sweeps averaged together: each doubling adds about 3 dB of signal-to-noise.")
                Stepper("Sweeps per mic: \(model.takes)", value: $model.takes, in: MicTransferCalibrationModel.takeRange)
                    .help("Separate sweeps compared with each other: a warning appears when they disagree (something moved or it was noisy).")
                Label(model.estimatedTimeText, systemImage: "clock").font(.caption)
            }
            Section("Placement") {
                ForEach(model.placementGuidance, id: \.self) { NoticeText(text: $0, systemImage: "scope") }
            }
            if !model.setupProblems.isEmpty || !model.setupWarnings.isEmpty {
                Section {
                    ForEach(Array(model.setupProblems.enumerated()), id: \.offset) { _, p in
                        NoticeText(text: p.message, systemImage: "exclamationmark.circle")
                    }
                    ForEach(model.setupWarnings, id: \.self) { NoticeText(text: $0, systemImage: "exclamationmark.triangle") }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshDevices() }
    }
}

private struct MicCalLevelStep: View {
    @Bindable var model: MicTransferCalibrationModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.weight(.semibold))
            Text(intro).fixedSize(horizontal: false, vertical: true)
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Output level").frame(width: 110, alignment: .leading)
                        Button { model.lowerLevel() } label: { Image(systemName: "minus") }.disabled(model.levelLocked).accessibilityLabel("Lower output level")
                        Text(Fmt.dbfs(model.levelDBFS)).font(.title3.monospacedDigit()).frame(width: 110)
                        Button { model.raiseLevel() } label: { Image(systemName: "plus") }.disabled(!model.canRaiseLevel).accessibilityLabel("Raise output level")
                        Picker("Step", selection: $model.fineLevelSteps) {
                            Text("3 dB").tag(false); Text("1 dB").tag(true)
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 100).disabled(model.levelLocked)
                        Spacer()
                        Button("Play test signal") { Task { await model.playLevelCheck() } }
                            .disabled(model.busy || !model.canLeaveSetup)
                    }
                    HStack {
                        Text("Safety ceiling").frame(width: 110, alignment: .leading)
                        Text(Fmt.dbfs(model.ceilingDBFS)).monospacedDigit()
                        Button("Allow 6 dB louder") { model.raiseCeiling() }.disabled(!model.canRaiseCeiling).controlSize(.small)
                        Text("max \(Fmt.dbfs(AudioSafety.hardMaxDBFS))").font(.caption).foregroundStyle(.secondary)
                    }
                    if model.levelLocked {
                        NoticeText(text: "Level locked: the new mic must hear the speaker exactly as loud as the reference mic did. Don't touch the speaker volume or the interface gain.",
                                   systemImage: "lock")
                    }
                }
                .padding(4)
            }
            if !model.readings.isEmpty {
                GroupBox("Input") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(model.readings, id: \.channel) { r in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("\(r.label) (input \(r.channel + 1))").font(.caption).frame(width: 170, alignment: .leading)
                                    LevelMeter(peakDBFS: r.reading.peakDBFS, verdict: r.reading.verdict)
                                    Text(Fmt.dbfs(r.reading.peakDBFS)).font(.caption.monospacedDigit()).frame(width: 80, alignment: .trailing)
                                }
                                Label(r.reading.message, systemImage: r.reading.allowsProceed ? "checkmark.circle" : "xmark.octagon")
                                    .font(.caption)
                                    .foregroundStyle(r.reading.allowsProceed ? (r.reading.verdict == .good ? .green : .orange) : .red)
                            }
                        }
                        if !model.readingIsCurrent {
                            NoticeText(text: "The level changed since this reading: play the test signal again.")
                        }
                    }
                    .padding(4)
                }
            }
            if model.method == .sideBySide {
                NoticeText(text: "Both mics are checked: the sweep starts only when neither clips and both hear the signal. Different readings are normal (different sensitivities).")
            }
            Label("Next: \(model.estimatedTimeText).", systemImage: "clock").font(.caption).foregroundStyle(.secondary)
            NoticeText(text: "MonitorPower never changes your device volume or sample rate. If it's still too quiet at the ceiling, raise the speaker/amp volume or the mic preamp gain instead.")
        }
    }

    private var title: String {
        switch (model.method, model.substitutionStage) {
        case (.substitution, .reference): return "Level check — reference mic"
        case (.substitution, _): return "Level check — new mic"
        default: return "Level check"
        }
    }

    private var intro: String {
        if model.method == .substitution && model.substitutionStage == .dut {
            return "The new mic is in place. Click **Play test signal** to check it at the same level as the reference."
        }
        return "Click **Play test signal** to play a 1-second sweep at the level shown and see what the input receives. Start quiet; raise the level in small steps until it reads “Good”."
    }
}

private struct MicCalMeasureStep: View {
    @Bindable var model: MicTransferCalibrationModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Measure").font(.title3.weight(.semibold))
            if model.method == .substitution {
                stage(1, "Reference mic", done: !model.referenceTakes.isEmpty, active: model.substitutionStage == .reference)
                stage(2, "Swap: new mic at exactly the same spot", done: model.substitutionStage == .dut || model.substitutionStage == .done,
                      active: model.substitutionStage == .swap)
                stage(3, "New mic", done: !model.dutTakes.isEmpty, active: model.substitutionStage == .dut)
                if model.substitutionStage == .swap {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Reference measured. Now swap the mics:").font(.headline)
                            Text("Take the reference mic out and put the new mic's capsule exactly where it was, pointing the same way. Plug it into the same input (input \(model.dutChannel + 1)) with the same gain. Don't move the speaker or the stand.")
                                .fixedSize(horizontal: false, vertical: true)
                            Text("Then click **I've swapped the mics**: you'll check the new mic's level (the output level stays locked) and measure it.")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(4)
                    }
                }
            } else {
                Text("Keep quiet and don't move anything while the sweep plays.")
            }
            if model.busy { ProgressView(value: model.progress) }
            Text("Level \(Fmt.dbfs(model.levelDBFS)), \(model.takes) × \(SweepSettings(duration: model.sweepDuration, repeats: model.sweepRepeats).label) sweep\(model.takes > 1 ? "s" : "") per mic.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func stage(_ n: Int, _ text: String, done: Bool, active: Bool) -> some View {
        Label("\(n). \(text)", systemImage: done ? "checkmark.circle.fill" : (active ? "arrow.right.circle" : "circle"))
            .foregroundStyle(done ? Color.green : (active ? Color.primary : Color.secondary))
            .font(active ? .body.weight(.semibold) : .body)
    }
}

private struct MicCalResultStep: View {
    @Bindable var model: MicTransferCalibrationModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let h = model.resultHeadline {
                Label(h, systemImage: model.result == nil ? "xmark.octagon" : (model.result!.warnings.isEmpty ? "checkmark.seal" : "checkmark.circle"))
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(model.result == nil ? Color.red : (model.result!.warnings.isEmpty ? Color.green : Color.orange))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let plot = model.resultPlot { ResponsePlotView(model: plot).frame(minHeight: 260) }
            if let r = model.result {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                    ForEach(model.resultFacts, id: \.label) { f in
                        GridRow { Text(f.label).foregroundStyle(.secondary); Text(f.value).monospacedDigit() }
                    }
                }
                .font(.caption)
                ForEach(r.warnings, id: \.message) { w in NoticeText(text: w.message, systemImage: "exclamationmark.triangle") }
                ForEach(model.setupWarnings, id: \.self) { NoticeText(text: $0, systemImage: "exclamationmark.triangle") }
                ForEach(r.notes, id: \.self) { NoticeText(text: $0, systemImage: "info.circle") }
                Text("Outside the trustworthy range the file holds the edge value flat (the dotted line is what was measured there, too unreliable to use). The level figure goes in the file header; like every sensitivity header it is not applied.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Measure again") { model.measureAgain() }.disabled(model.busy)
            }
        }
    }
}

private struct MicCalSaveStep: View {
    @Bindable var model: MicTransferCalibrationModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Save the calibration").font(.title3.weight(.semibold))
            Form {
                TextField("Name", text: $model.calibrationName)
                TextField("Serial number (optional)", text: $model.serialNumber)
                Picker("File layout", selection: $model.fileStyle) {
                    Text("REW / Dayton text (*1000Hz header)").tag(MicCalibrationFileStyle.rew)
                    Text("miniDSP (Sens Factor header)").tag(MicCalibrationFileStyle.miniDSP)
                }
                if let n = model.fileName { Text("File: \(n)").font(.caption).foregroundStyle(.secondary) }
                HStack {
                    Button("Save to calibration library") { model.saveToLibrary() }.disabled(model.result == nil || model.fileName == nil)
                    Button("Save a copy…") {
                        if let u = FilePanels.save(suggestedName: model.fileName ?? "calibration.txt", type: .plainText) { model.exportCopy(to: u) }
                    }
                    .disabled(model.result == nil)
                }
            }
            .formStyle(.grouped)
            if let e = model.savedEntry {
                Label("Saved “\(e.displayName)” to the calibration library; the Measure window lists it.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                if model.assignedToInput {
                    Label("\(model.inputDevice?.name ?? "The input") now uses this calibration: the Measure wizard selects it for that input.",
                          systemImage: "checkmark.circle.fill").foregroundStyle(.green).fixedSize(horizontal: false, vertical: true)
                } else {
                    Button(model.useNowTitle) { model.useForInputNow() }
                }
            }
            if let u = model.exportedURL {
                NoticeText(text: "Copy written to \(u.path).", systemImage: "doc")
            }
            NoticeText(text: "The file stores the mic's own response (subtracted when used), like vendor files: load it with Invert off.")
        }
    }
}
