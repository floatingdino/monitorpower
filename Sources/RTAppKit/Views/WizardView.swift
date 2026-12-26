import RTCore
import RTCurves
import RTFit
import RTMeasure
import RTProfile
import SwiftUI
import UniformTypeIdentifiers

/// The measurement wizard window.
public struct WizardView: View {
    @Bindable var wizard: MeasurementWizardModel

    public init(wizard: MeasurementWizardModel) { self.wizard = wizard }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            stepBar.padding([.horizontal, .top], 16).padding(.bottom, 8)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let e = wizard.error {
                        ErrorBanner(error: e, onRecover: { a in
                            if a == .measureAgain { wizard.measureAgain() }
                            else if let u = a.settingsURL { wizard.app.environment.urlOpener.open(u) }
                        }, onDismiss: { wizard.error = nil })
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
        .disabled(false)
    }

    private var stepBar: some View {
        HStack(spacing: 6) {
            ForEach(wizard.steps, id: \.self) { s in
                Text(s.title)
                    .font(.caption.weight(s == wizard.step ? .semibold : .regular))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(s == wizard.step ? Color.accentColor.opacity(0.2) : Color.clear))
                    .foregroundStyle(s <= wizard.step ? .primary : .secondary)
                if s != .verify { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch wizard.step {
        case .setup: SetupStep(wizard: wizard)
        case .levelCheck: LevelStep(wizard: wizard)
        case .subwooferSetup: SubwooferHardwareStep(wizard: wizard)
        case .measure: GuidedMeasureStep(wizard: wizard)
        case .result: ResultStep(wizard: wizard)
        case .fit: FitStep(wizard: wizard)
        case .subwoofer: SubwooferStep(wizard: wizard)
        case .save: SaveStep(wizard: wizard)
        case .verify: VerifyStep(wizard: wizard)
        }
    }

    private var footer: some View {
        HStack {
            if wizard.step > .setup {
                Button("Back") { wizard.back() }.disabled(wizard.busy)
            }
            if wizard.busy {
                ProgressView(value: wizard.progress).frame(width: 160)
                Text(wizard.statusText ?? "").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            nextButton
        }
    }

    /// Leaves for the Measure step (starting the first sweep, except for a moving-mic capture).
    @ViewBuilder
    private var startMeasuringButton: some View {
        if wizard.isMovingMic {   // T38: the capture starts from the Measure step's own Start button
            Button("Next: Measure (moving mic)") { wizard.goTo(.measure) }
                .disabled(!wizard.canStartMeasuring || wizard.busy).keyboardShortcut(.defaultAction)
        } else {
            Button(wizard.positions > 1 ? "Start: measure position 1" : (wizard.isLeftRight ? "Start: measure left, then right" : "Start measurement")) {
                Task { await wizard.measureNextPosition() }
            }
            .disabled(!wizard.canStartMeasuring || wizard.busy).keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder
    private var nextButton: some View {
        switch wizard.step {
        case .setup:
            Button("Next: Level check") { wizard.goTo(.levelCheck) }
                .disabled(!wizard.canLeaveSetup).keyboardShortcut(.defaultAction)
        case .levelCheck:
            if wizard.hasSharedSubwoofer {   // SB11: the sub's own controls come before the measurement
                Button("Next: Subwoofer setup") { wizard.goTo(.subwooferSetup) }
                    .disabled(!wizard.canStartMeasuring || wizard.busy).keyboardShortcut(.defaultAction)
            } else {
                startMeasuringButton
            }
        case .subwooferSetup:
            startMeasuringButton
        case .measure:
            if wizard.isMovingMic {
                Button("Next: Result") { wizard.continueToResult() }
                    .disabled(!wizard.canContinueToResult).keyboardShortcut(.defaultAction)
            } else if wizard.allPositionsDone {
                Button("Next: Result" + (wizard.takes.count > 1 ? " (average of \(wizard.takes.count))" : "")) { wizard.continueToResult() }
                    .disabled(!wizard.canContinueToResult).keyboardShortcut(.defaultAction)
            } else {
                if wizard.positions > 1 && !wizard.takes.isEmpty {
                    Button("Continue with \(wizard.takes.count) of \(wizard.positions)") { wizard.continueToResult() }
                        .disabled(!wizard.canContinueToResult)
                        .help("Skip the remaining positions and use the average of those measured.")
                }
                Button("Measure position \(wizard.nextPosition)") { Task { await wizard.measureNextPosition() } }
                    .disabled(wizard.busy).keyboardShortcut(.defaultAction)
            }
        case .result:
            Button("Next: Fit correction") { Task { await wizard.runFit() } }
                .disabled(!wizard.measurementsUsable || wizard.busy).keyboardShortcut(.defaultAction)
        case .fit:
            if wizard.hasSubwoofer {   // SB10
                Button("Next: Subwoofer") { wizard.goTo(.subwoofer) }
                    .disabled(wizard.fit == nil || wizard.busy).keyboardShortcut(.defaultAction)
            } else {
                Button("Save profile") { wizard.saveProfile() }
                    .disabled(wizard.fit == nil || wizard.busy).keyboardShortcut(.defaultAction)
            }
        case .subwoofer:
            if wizard.subwooferSetup == nil {
                Button("Save without the subwoofer") { wizard.saveProfile() }
                    .disabled(wizard.busy || wizard.isRefreshingSubwoofer)
                    .help("Saves the main speakers' correction only: no crossover, nothing sent to the subwoofer's output.")
                Button(wizard.subwooferMeasurement == nil ? "Measure subwoofer" : "Measure subwoofer again") {
                    Task { await wizard.measureSubwoofer() }
                }
                .disabled(wizard.busy).keyboardShortcut(.defaultAction)
            } else {
                Button("Save profile") { wizard.saveProfile() }
                    .disabled(wizard.busy || wizard.isRefreshingSubwoofer).keyboardShortcut(.defaultAction)
            }
        case .save:
            Button("Verify (plays one more sweep)") { Task { await wizard.runVerification() } }
                .disabled(wizard.busy)
        case .verify:
            Button("Verify again") { Task { await wizard.runVerification() } }.disabled(wizard.busy)
        }
    }
}

// MARK: - Steps

private struct SetupStep: View {
    @Bindable var wizard: MeasurementWizardModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Form {
            Section("Output (what plays the sweep)") {
                Picker("Device", selection: $wizard.outputUID) {
                    Text("Choose…").tag(String?.none)
                    ForEach(wizard.outputs) { d in Text(d.name + (d.isVirtual ? " (virtual)" : "")).tag(Optional(d.uid)) }
                }
                if let o = wizard.outputDevice {
                    Picker("Calibrate", selection: $wizard.calibrationMode) {
                        ForEach(MeasurementWizardModel.CalibrationMode.allCases) { Text($0.displayName).tag($0) }
                    }
                    if wizard.isLeftRight {
                        Picker("Left speaker", selection: $wizard.leftSpeakerChannel) {
                            ForEach(0..<max(o.outputChannels, 1), id: \.self) { Text("Output \($0 + 1)").tag($0) }
                        }
                        Picker("Right speaker", selection: $wizard.rightSpeakerChannel) {
                            ForEach(0..<max(o.outputChannels, 1), id: \.self) { Text("Output \($0 + 1)").tag($0) }
                        }
                        Picker("Loopback output", selection: $wizard.loopbackOutputChannel) {
                            Text("None").tag(Int?.none)
                            ForEach(0..<max(o.outputChannels, 1), id: \.self) { c in Text("Output \(c + 1)").tag(Optional(c)) }
                        }
                        .help("Optional: the output wired to the loopback cable. It plays along with each speaker so the loopback reference works.")
                        Text("Each speaker is swept on its own (plus the loopback output) and gets its own correction; both are level-matched.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        channelToggles(count: o.outputChannels, selection: $wizard.outputChannels)
                        Text("The sweep plays on every ticked channel, e.g. a loopback output and a speaker together.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("\(Int(o.sampleRate)) Hz · \(o.transport)").font(.caption).foregroundStyle(.secondary)
                    if !o.isVirtual {
                        Toggle(isOn: $wizard.physicalOutputConfirmed) {
                            Text("I understand sound will play through **\(o.name)**. My volume is turned down to a comfortable level.")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            if let o = wizard.outputDevice {   // SB10
                Section("Subwoofer (optional)") {
                    Picker("Subwoofer", selection: $wizard.subwooferConnection) {
                        ForEach(SubwooferConnection.allCases) { Text($0.displayName).tag($0) }
                    }
                    .help("On its own output: Roomtone splits the bass off to it, and it is measured on its own after the main speakers. On the main speakers' outputs: the subwoofer's own crossover does the split, and Roomtone advises where to set it.")
                    if wizard.hasSubwoofer {
                        Picker("Subwoofer output", selection: $wizard.subwooferChannel) {
                            ForEach(0..<max(o.outputChannels, 1), id: \.self) { c in Text("Output \(c + 1)").tag(Optional(c)) }
                        }
                        SubwooferCrossoverControls(wizard: wizard)
                    }
                    if wizard.hasSharedSubwoofer {
                        Picker("Its low-pass slope", selection: $wizard.subwooferLowPassSlope) {
                            Text("12 dB/oct").tag(Crossover.Slope.bw2); Text("24 dB/oct").tag(Crossover.Slope.lr4)
                        }
                        .help("The slope of the subwoofer's own crossover, from its manual. If you don't know, leave 24 dB/oct: the check sweep shows whether the advice was reached.")
                    }
                    if wizard.hasSubwoofer || wizard.hasSharedSubwoofer {
                        if !wizard.isLeftRight {
                            Picker("Loopback output", selection: $wizard.loopbackOutputChannel) {
                                Text("None").tag(Int?.none)
                                ForEach(0..<max(o.outputChannels, 1), id: \.self) { c in Text("Output \(c + 1)").tag(Optional(c)) }
                            }
                            .help("The output wired to the loopback cable. It plays along with the main speakers and with the subwoofer, so both are timed against the same reference.")
                        }
                    }
                    if wizard.hasSubwoofer {
                        Text("After the fit, one more sweep measures the subwoofer alone. Its level, delay, polarity and EQ are saved with the profile.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if let n = wizard.subwooferTimingNote { NoticeText(text: n) }
                    }
                    if wizard.hasSharedSubwoofer {
                        Text("After the level check, three sweeps work out where to set the subwoofer's own low-pass, volume and phase switch so that it and the main speakers need the least correction. You need to be able to switch the subwoofer and the main speakers off separately.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if wizard.loopbackChannel == nil {
                            NoticeText(text: "Without a loopback reference the phase switch can't be advised, only the low-pass and the volume.")
                        }
                    }
                }
            }
            Section("Input (measurement microphone)") {
                Picker("Device", selection: $wizard.inputUID) {
                    Text("Choose…").tag(String?.none)
                    ForEach(wizard.inputs) { d in Text(d.name).tag(Optional(d.uid)) }
                }
                if let i = wizard.inputDevice {
                    Picker("Mic channel", selection: $wizard.inputChannel) {
                        ForEach(0..<max(i.inputChannels, 1), id: \.self) { Text("Input \($0 + 1)").tag($0) }
                    }
                    Picker("Loopback reference", selection: $wizard.loopbackChannel) {
                        Text("None").tag(Int?.none)
                        ForEach(0..<max(i.inputChannels, 1), id: \.self) { c in Text("Input \(c + 1)").tag(Optional(c)) }
                    }
                    .help("Optional: an input wired straight to the output with a cable, used as a timing reference.")
                }
                HStack {
                    Picker("Mic calibration", selection: $wizard.micCalID) {
                        Text("None").tag(String?.none)
                        ForEach(wizard.app.micCals.entries) { e in Text(e.displayName).tag(Optional(e.id)) }
                    }
                    Button("Import…") {
                        if let u = FilePanels.open(types: [.plainText, .commaSeparatedText, .data]) { wizard.importMicCal(from: u) }
                    }
                }
                if wizard.micCalID != nil {
                    Toggle("Invert (file stores the correction, not the mic's response)", isOn: $wizard.micCalInverted)
                        .help("Most files (miniDSP, Dayton, REW) list the mic's own response, which is subtracted. Turn this on only for a file that lists the correction to add.")
                }
                HStack {
                    Text("Remembered for this input device (the invert setting for this file).").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("No file? Calibrate a mic…") { activateApp(); openWindow(id: WindowID.micCalibration) }
                        .controlSize(.small)
                        .help("Make a calibration file for this mic from a calibrated reference mic, a loopback cable or a speaker you measured before.")
                }
            }
            Section("Target") {
                HStack {
                    Picker("Target curve", selection: $wizard.targetID) {
                        ForEach(wizard.app.targets.all) { t in Text(t.displayName).tag(t.id) }
                    }
                    TargetPrimerButton(topic: .init(category: wizard.app.targets.curve(id: wizard.targetID)?.category))   // T80
                    Button("Import…") {
                        if let u = FilePanels.open(types: [.plainText, .commaSeparatedText, .data]) { wizard.importTarget(from: u) }
                    }
                    TargetEditorButton(app: wizard.app, title: "Edit…", targetID: wizard.targetID,
                                       onSaved: { wizard.targetID = $0.id })   // T48 target editor
                }
                if wizard.isParametricRoomTarget {
                    LabeledContent("Bass boost") {
                        Slider(value: $wizard.roomBassShelfDB, in: 0...10, step: 0.5).accessibilityLabel("Room bass boost").accessibilityValue(Fmt.db(wizard.roomBassShelfDB))
                        Text(Fmt.db(wizard.roomBassShelfDB)).monospacedDigit().frame(width: 64, alignment: .trailing)
                    }
                    LabeledContent("Treble tilt") {
                        Slider(value: $wizard.roomTiltDBPerOctave, in: -1.5...0.5, step: 0.1).accessibilityLabel("Room treble tilt").accessibilityValue(Fmt.db(wizard.roomTiltDBPerOctave, unit: " dB per octave"))
                        Text(Fmt.db(wizard.roomTiltDBPerOctave, unit: "/oct")).monospacedDigit().frame(width: 64, alignment: .trailing)
                    }
                }
                if let t = wizard.effectiveTarget {
                    Text(t.description).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Sweep") {
                Picker("Measure with", selection: $wizard.measureMethod) {   // T38
                    Text("Sweeps at numbered positions").tag(MeasureMethod.positions)
                    Text("Moving mic (pink noise while you move the mic)").tag(MeasureMethod.movingMic)
                }
                .help("Moving mic: one 20–30 s pink-noise capture averaged over the listening area. Magnitude only (no delay). Can also be chosen on the Measure step.")
                Picker("Length", selection: $wizard.sweepDuration) {
                    ForEach(WizardAnalysis.sweepDurations, id: \.self) { Text("\(Int($0)) s").tag($0) }
                }
                Stepper("Repeats per sweep: \(wizard.sweepRepeats)", value: $wizard.sweepRepeats, in: WizardAnalysis.sweepRepeatRange)
                    .help("Back-to-back sweeps averaged together: each doubling adds about 3 dB of signal-to-noise.")
                Picker("Microphone positions", selection: $wizard.positions) {
                    ForEach(Set(MeasurementSpotLayout.offeredCounts + [wizard.positions]).sorted(), id: \.self) { n in
                        Text(n == 1 ? "Centre only (quick)" : "\(n) around the listening position").tag(n)
                    }
                }
                Text("Longer sweeps or repeats clean up the bass in a noisy room. Several positions around the listening spot (30–50 cm apart, shown on a map in the Measure step) are averaged for a steadier result.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Label(wizard.estimatedTimeText, systemImage: "clock").font(.caption)
            }
            if !wizard.setupProblems.isEmpty {
                Section {
                    ForEach(Array(wizard.setupProblems.enumerated()), id: \.offset) { _, p in
                        NoticeText(text: p.message, systemImage: "exclamationmark.circle")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { wizard.refreshDevices() }
        .onChange(of: wizard.app.micCalRevision) { wizard.reloadMicCalAssignment() }
    }

    private func channelToggles(count: Int, selection: Binding<Set<Int>>) -> some View {
        LabeledContent("Channels") {
            HStack {
                ForEach(0..<min(max(count, 1), 8), id: \.self) { c in
                    Toggle("\(c + 1)", isOn: Binding(
                        get: { selection.wrappedValue.contains(c) },
                        set: { on in if on { selection.wrappedValue.insert(c) } else { selection.wrappedValue.remove(c) } }))
                        .toggleStyle(.button)
                }
            }
        }
    }
}

private struct LevelStep: View {
    @Bindable var wizard: MeasurementWizardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Level check").font(.title3.weight(.semibold))
            Text("Click **Play test signal** to play a 1-second sweep at the level shown and see what the microphone receives. Start quiet; raise the level in small steps until the input reads “Good”.")
                .fixedSize(horizontal: false, vertical: true)
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Output level").frame(width: 110, alignment: .leading)
                        Button { wizard.lowerLevel() } label: { Image(systemName: "minus") }.accessibilityLabel("Lower output level").accessibilityValue(Fmt.dbfs(wizard.levelDBFS))
                        Text(Fmt.dbfs(wizard.levelDBFS)).font(.title3.monospacedDigit()).frame(width: 110)
                        Button { wizard.raiseLevel() } label: { Image(systemName: "plus") }.disabled(!wizard.canRaiseLevel).accessibilityLabel("Raise output level").accessibilityValue(Fmt.dbfs(wizard.levelDBFS))
                        Picker("Step", selection: $wizard.fineLevelSteps) {
                            Text("3 dB").tag(false); Text("1 dB").tag(true)
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 100)
                        .help("Size of one − / + step.")
                        Spacer()
                        Button("Play test signal") { Task { await wizard.playLevelCheck() } }
                            .disabled(wizard.busy || !wizard.canLeaveSetup)
                    }
                    HStack {
                        Text("Safety ceiling").frame(width: 110, alignment: .leading)
                        Text(Fmt.dbfs(wizard.ceilingDBFS)).monospacedDigit()
                        Button("Allow 6 dB louder") { wizard.raiseCeiling() }.disabled(!wizard.canRaiseCeiling).controlSize(.small)
                        Text("max \(Fmt.dbfs(AudioSafety.hardMaxDBFS))").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(4)
            }
            GroupBox("Live microphone level") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        if wizard.liveMeterRunning {
                            Button("Stop live meter") { wizard.stopLiveMeter() }.controlSize(.small)
                        } else {
                            Button("Show live input level") { Task { await wizard.startLiveMeter() } }
                                .controlSize(.small).disabled(wizard.inputDevice == nil)
                        }
                        Text("Listens only; nothing is played.").font(.caption).foregroundStyle(.secondary)
                    }
                    if let mic = wizard.liveInput.first {
                        HStack {
                            Text("Mic").font(.caption).frame(width: 60, alignment: .leading)
                            DBMeterBar(peakDBFS: mic.peakDBFS, rmsDBFS: mic.rmsDBFS, height: 10)
                            Text(Fmt.dbfs(mic.peakDBFS)).font(.caption.monospacedDigit()).frame(width: 80, alignment: .trailing)
                        }
                        if wizard.liveInput.count > 1 {
                            let lb = wizard.liveInput[1]
                            HStack {
                                Text("Loopback").font(.caption).frame(width: 60, alignment: .leading)
                                DBMeterBar(peakDBFS: lb.peakDBFS, rmsDBFS: lb.rmsDBFS, height: 10)
                                Text(Fmt.dbfs(lb.peakDBFS)).font(.caption.monospacedDigit()).frame(width: 80, alignment: .trailing)
                            }
                        }
                        if mic.clipped { Label("Clipping — lower the input gain.", systemImage: "xmark.octagon").font(.caption).foregroundStyle(.red) }
                        else if wizard.liveVerdict == .noSignal {
                            Text("Background only — that's expected while nothing plays. Click Play test signal to check the level.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(4)
            }
            .onDisappear { wizard.stopLiveMeter() }
            if let r = wizard.lastReading {
                GroupBox("Microphone input") {
                    VStack(alignment: .leading, spacing: 6) {
                        LevelMeter(peakDBFS: r.peakDBFS, verdict: r.verdict)
                        InfoRow(label: "Peak", value: Fmt.dbfs(r.peakDBFS))
                        InfoRow(label: "Average (RMS)", value: Fmt.dbfs(r.rmsDBFS))
                        if let l = r.loopbackPeakDBFS { InfoRow(label: "Loopback peak", value: Fmt.dbfs(l)) }
                        Label(r.message, systemImage: r.allowsProceed ? "checkmark.circle" : "xmark.octagon")
                            .foregroundStyle(r.allowsProceed ? (r.verdict == .good ? .green : .orange) : .red)
                        if !wizard.readingIsCurrent {
                            NoticeText(text: "The level changed since this reading: play the test signal again.")
                        }
                    }
                    .padding(4)
                }
            }
            if wizard.isLeftRight {
                NoticeText(text: "The test signal plays on both speakers at once, so it reads a little hotter than each speaker's own sweep will.")
            }
            Label("Next: \(wizard.estimatedTimeText).", systemImage: "clock").font(.caption).foregroundStyle(.secondary)
            NoticeText(text: "Roomtone never changes your device volume or sample rate. If it's still too quiet at the ceiling, raise the speaker/amp volume or the mic preamp gain instead.")
        }
    }
}

/// Horizontal input meter, −60…0 dBFS.
struct LevelMeter: View {
    let peakDBFS: Double
    let verdict: LevelReading.Verdict

    var body: some View {
        GeometryReader { g in
            let frac = max(0, min(1, (peakDBFS + 60) / 60))
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.15))
                RoundedRectangle(cornerRadius: 3).fill(color).frame(width: g.size.width * frac)
            }
        }
        .frame(height: 10)
        .accessibilityLabel("Input peak \(Fmt.dbfs(peakDBFS))")
    }

    private var color: Color {
        switch verdict {
        case .clipping: return .red
        case .hot, .low: return .orange
        case .good: return .green
        case .noSignal: return .gray
        }
    }
}

private struct ResultStep: View {
    @Bindable var wizard: MeasurementWizardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let o = wizard.outcome {
                headline(o, prefix: wizard.isLeftRight ? "Left: " : "")
                if let r = wizard.rightOutcome { headline(r, prefix: "Right: ") }
                if let plot = wizard.resultPlot { ResponsePlotView(model: plot).frame(minHeight: 260) }
                if let n = wizard.driftNote { NoticeText(text: n, systemImage: "exclamationmark.triangle") }   // T37
                ForEach(o.details, id: \.self) { NoticeText(text: (wizard.isLeftRight ? "Left: " : "") + $0, systemImage: "info.circle") }
                if let r = wizard.rightOutcome {
                    ForEach(r.details, id: \.self) { NoticeText(text: "Right: " + $0, systemImage: "info.circle") }
                }
                if let s = wizard.suggestedSweep {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("The analyser suggests more sweep energy for \(s.bands.map(Fmt.hz).joined(separator: ", ")): \(s.settings.label)\(s.reaches ? "" : " (the most offered; it won't fully get there)").")
                                .fixedSize(horizontal: false, vertical: true)
                            HStack {
                                Button("Use suggested settings (\(s.settings.label))") { wizard.applySuggestedSettings() }
                                Text("Starts over at the level check; nothing plays until you click.").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(4)
                    }
                }
                if !wizard.measurementsUsable {
                    Button("Measure again") { wizard.measureAgain() }
                }
            }
        }
    }

    private func headline(_ o: MeasurementOutcome, prefix: String) -> some View {
        Label(prefix + o.headline, systemImage: o.isUsable ? (o.verdict == .pass ? "checkmark.seal" : "checkmark.circle") : "xmark.octagon")
            .font(.title3.weight(.semibold))
            .foregroundStyle(o.isUsable ? (o.verdict == .pass ? Color.green : Color.orange) : Color.red)
    }
}

private struct FitStep: View {
    @Bindable var wizard: MeasurementWizardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Correction").font(.title3.weight(.semibold))
            Form {
                Picker("Type", selection: $wizard.preset) {
                    ForEach(FitPreset.allCases) { Text($0.displayName).tag($0) }
                }
                if wizard.isLeftRight {
                    Picker("Left/right", selection: $wizard.stereoFitMode) {
                        Text("Separate correction per speaker").tag(StereoFit.Mode.separate)
                        Text("Average both, one linked correction").tag(StereoFit.Mode.linked)
                    }
                }
                Picker("Filters", selection: $wizard.maxFilters) {
                    ForEach([4, 6, 8, 10, 16], id: \.self) { Text("Up to \($0)").tag($0) }
                }
                Picker("Boost", selection: $wizard.maxBoostDB) {
                    Text("Cuts only").tag(0.0); Text("Up to +3 dB").tag(3.0); Text("Up to +6 dB").tag(6.0)
                    if wizard.preset == .headphone { Text("Up to +12 dB").tag(12.0) }
                }
                Toggle("Allow a tilt filter", isOn: $wizard.allowTilt)
                    .help("One broad slope that brightens or darkens the whole band around a pivot frequency")
                Toggle("Only correct the trustworthy range", isOn: $wizard.limitToUsableRange)
                Toggle("Phase correction", isOn: $wizard.phaseCorrectionEnabled)
                    .help("Also straightens the speakers' low-frequency phase (20–500 Hz). Adds latency to everything you play, so leave it off for video and live monitoring. Needs at least three measured positions.")
                if let s = wizard.phaseCorrectionStatus {
                    NoticeText(text: s.text, systemImage: s.correction != nil ? "clock.arrow.circlepath" : "info.circle")
                }
                if let c = wizard.fitConfig { Text("Correction band \(Fmt.range(c.fmin...c.fmax))").font(.caption).foregroundStyle(.secondary) }
                if !wizard.limitToUsableRange {
                    NoticeText(text: "Correcting outside the trustworthy range fits noise, not your speakers.", systemImage: "exclamationmark.triangle")
                }
                Button("Re-fit with these options") { Task { await wizard.runFit() } }.disabled(wizard.busy)
            }
            .formStyle(.grouped)
            if let fit = wizard.fit {
                if let plot = wizard.fitPlot { ResponsePlotView(model: plot).frame(minHeight: 240) }
                if let st = wizard.stereoFit {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                        GridRow { Text("").bold(); Text("Error before").bold(); Text("after").bold(); Text("Full band").bold(); Text("Preamp").bold(); Text("Filters").bold() }
                        ForEach(st.mode == .linked ? [("Both", st.left, st.leftPreampDB)] : [("Left", st.left, st.leftPreampDB), ("Right", st.right, st.rightPreampDB)],
                                id: \.0) { row in
                            GridRow {
                                Text(row.0)
                                Text(FitStep.rms(row.1.correctableBeforeStats.rmsDB)).monospacedDigit()
                                Text(FitStep.rms(row.1.correctableAfterStats.rmsDB)).monospacedDigit()
                                Text("\(FitStep.rms(row.1.before.rmsDB, unit: "")) → \(FitStep.rms(row.1.after.rmsDB))").monospacedDigit().foregroundStyle(.secondary)
                                Text(Fmt.db(row.2)).monospacedDigit()
                                Text("\(row.1.filters.count)")
                            }
                        }
                    }
                    .font(.caption)
                    Text(FitStep.scoringNote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    ForEach(wizard.changeSummaries, id: \.self) { NoticeText(text: $0, systemImage: "text.bubble") }
                    if st.mode == .linked {
                        Text("Right preamp \(Fmt.db(st.rightPreampDB)) (same filters).").font(.caption).foregroundStyle(.secondary)
                    }
                    if let s = wizard.levelMatchSummary { NoticeText(text: s, systemImage: "speaker.wave.2") }
                    ArrivalAlignmentOption(wizard: wizard)   // T43
                    ForEach(st.warnings, id: \.self) { NoticeText(text: $0, systemImage: "exclamationmark.circle") }
                } else {
                    HStack(spacing: 24) {
                        InfoRow(label: "Error before", value: FitStep.rms(fit.correctableBeforeStats.rmsDB, unit: " dB RMS"))
                        InfoRow(label: "after", value: FitStep.rms(fit.correctableAfterStats.rmsDB, unit: " dB RMS"))
                        InfoRow(label: "Preamp", value: Fmt.db(fit.preampDB))
                    }
                    Text("\(fit.filters.count) filters · \(FitStep.scoringNote) Full band including those: \(FitStep.rms(fit.before.rmsDB, unit: "")) → \(FitStep.rms(fit.after.rmsDB)) RMS.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    ForEach(wizard.changeSummaries, id: \.self) { NoticeText(text: $0, systemImage: "text.bubble") }
                    ForEach(fit.warnings, id: \.self) { NoticeText(text: $0, systemImage: "exclamationmark.circle") }
                }
                Form {
                    TextField("Profile name", text: $wizard.profileName)
                    Picker("Kind", selection: $wizard.profileKind) {
                        Text("Speakers").tag(Profile.Kind.speakers); Text("Headphones").tag(Profile.Kind.headphones); Text("Other").tag(Profile.Kind.other)
                    }
                    if let o = wizard.outputDevice {
                        Toggle("Use for \(o.name)", isOn: $wizard.assignToOutput)
                        if let ds = o.outputDataSource {
                            Toggle("Only when “\(ds)” is selected", isOn: $wizard.assignToDataSourceOnly).disabled(!wizard.assignToOutput)
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
    }
}

extension FitStep {
    /// "5.02 dB" (no sign).
    static func rms(_ v: Double, unit: String = " dB") -> String {
        Fmt.db(v, decimals: 2, unit: unit).replacingOccurrences(of: "+", with: "")
    }

    /// How the error figures are scored (T32).
    static let scoringNote = "Error is scored over the correctable band only; shaded regions are left alone by design."
}

private struct SaveStep: View {
    @Bindable var wizard: MeasurementWizardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let p = wizard.savedProfile {
                Label("Saved “\(p.name)”", systemImage: "checkmark.circle.fill").font(.title3.weight(.semibold)).foregroundStyle(.green)
                if wizard.assignToOutput, let o = wizard.outputDevice {
                    Text("It is now used whenever \(o.name) is the output\(wizard.app.engineStatus.isRunning ? " — correction is already applying it." : ". Correction starts by itself when it can run; check the menu if you don't hear it.")")
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let bm = p.bassManagement, bm.isActive {   // SB10
                    NoticeText(text: "Subwoofer: \(bm.summary).", systemImage: "speaker.wave.3")
                }
                Text("Optional: verify the result. One more sweep is played with the correction applied (at the same level) and compared with the target.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct VerifyStep: View {
    @Bindable var wizard: MeasurementWizardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let v = wizard.verification {
                section(v, plot: wizard.verificationPlot, prefix: wizard.isLeftRight ? "Left: " : "")
                if let r = wizard.rightVerification { section(r, plot: wizard.rightVerificationPlot, prefix: "Right: ") }
                NoticeText(text: "Verification applies the same filters offline to the sweep (identical DSP to the live engine); it does not route through the system-wide tap.")
                if wizard.savedProfile?.bassManagement?.isActive == true {   // SB10
                    NoticeText(text: "Verification sweeps the main speakers on their own, full range: the crossover and the subwoofer are not part of it.", systemImage: "info.circle")
                }
                if wizard.isMovingMic {   // T38
                    NoticeText(text: "Verification uses one sweep wherever the mic is now (put it back at the centre of the listening position). The correction was fitted to the moving-mic area average, so bass deviations at one spot are expected to be larger.", systemImage: "info.circle")
                }
            }
        }
    }

    @ViewBuilder
    private func section(_ v: VerificationOutcome, plot: PlotModel?, prefix: String) -> some View {
        Label(prefix + v.headline, systemImage: v.pass ? "checkmark.seal.fill" : "xmark.seal")
            .font(.title3.weight(.semibold)).foregroundStyle(v.pass ? .green : .orange)
        if let plot { ResponsePlotView(model: plot).frame(minHeight: 240) }
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
            GridRow { Text("Octave").bold(); Text("Max deviation").bold(); Text("").bold() }
            ForEach(v.bands, id: \.centerFrequency) { b in
                GridRow {
                    Text(Fmt.hz(b.centerFrequency))
                    if !b.assessed {
                        Text("not assessed").foregroundStyle(.secondary)
                        Text("too noisy").foregroundStyle(.secondary)
                    } else if let region = b.leftAlone {
                        Text(region.verdictPhrase).foregroundStyle(.secondary)
                        Text(region.shortReason).foregroundStyle(.secondary)
                    } else {
                        Text(Fmt.db(b.maxAbsDB, unit: " dB").replacingOccurrences(of: "+", with: "")).monospacedDigit()
                        Image(systemName: b.pass ? "checkmark" : "xmark").foregroundStyle(b.pass ? .green : .red)
                    }
                }
            }
        }
        .font(.caption)
        if let c = v.correctable, !v.regions.isEmpty {
            Text("Correctable band: \(Fmt.db(c.rmsDB, decimals: 1, unit: " dB").replacingOccurrences(of: "+", with: "")) RMS, max \(Fmt.db(c.maxAbsDB, decimals: 1, unit: " dB").replacingOccurrences(of: "+", with: "")) (full band \(Fmt.db(v.rmsDB, decimals: 1, unit: " dB").replacingOccurrences(of: "+", with: "")) RMS).")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let p = v.predictionRMSDB {
            NoticeText(text: "Matches the prediction within \(Fmt.db(p, decimals: 1, unit: " dB")) RMS.".replacingOccurrences(of: "+", with: ""))
        }
    }
}
