import AppKit
import Foundation
import RTCurves
import RTHost
import RTProfile
import SwiftUI

/// Renders the main views offscreen to PNG with sample data (`Roomtone --render-previews <dir>`, safe mode only).
///
/// Views are hosted in borderless windows that are never ordered on screen; images come from
/// `NSView.cacheDisplay(in:to:)` (the view's own drawing — no screen capture, no Screen Recording permission). The app
/// model runs on `AppEnvironment.preview`: in-memory engine, devices, simulated room, invented headphone index and
/// plug-in catalogue, so nothing touches audio I/O, TCC, the network or the user's data.
@MainActor
public enum PreviewRenderer {
    public struct Output: Sendable {
        public var files: [URL]
        public var problems: [String]
    }

    /// Renders every preview into `directory`. Returns the written files.
    public static func renderAll(to directory: URL) async -> Output {
        var files: [URL] = []
        var problems: [String] = []
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let scratch = fm.temporaryDirectory.appendingPathComponent("RoomtonePreviews-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: scratch) }
        let (env, transport) = AppEnvironment.preview(root: scratch)
        let app = AppModel(environment: env)
        app.settings.update { $0.introAcknowledged = true; $0.engineEnabled = true; $0.setupAssistantSeen = true }
        await app.launch()

        func save<V: View>(_ name: String, _ view: V, size: CGSize, dark: Bool = false) {
            do { files.append(try render(view, size: size, dark: dark, to: directory.appendingPathComponent("\(name).png"))) }
            catch { problems.append("\(name): \(error)") }
        }

        // `RT_PREVIEW_ONLY=plots`: just the plot, spectrum and meter previews (T56 design iteration).
        if ProcessInfo.processInfo.environment["RT_PREVIEW_ONLY"] == "plots" {
            for p in PlotPreviews.views() + PlotPreviews.liveOverlayViews() { save(p.name, p.view, size: PlotPreviews.size(for: p.name), dark: p.dark) }
            problems += MonitorPreviews.render(save: { save($0, $1, size: $2, dark: $3) })
            save("menu", MenuBarView(model: app), size: CGSize(width: 340, height: 640))
            save("menu-dark", MenuBarView(model: app), size: CGSize(width: 340, height: 640), dark: true)
            app.shutdown()
            return Output(files: files, problems: problems)
        }

        // Wizard with a simulated measurement.
        let wizard = app.makeWizard()
        wizard.outputUID = PreviewDevices.interface.uid
        wizard.outputChannels = [1]
        wizard.inputUID = PreviewDevices.interface.uid
        wizard.inputChannel = 1
        wizard.loopbackChannel = 0
        wizard.physicalOutputConfirmed = true
        wizard.positions = 2
        wizard.sweepDuration = 3
        // A Dayton-style calibration file so the setup shows the mic-cal row with its invert toggle.
        let calURL = scratch.appendingPathComponent("EMM-6 1234567.txt")
        try? "*1000Hz\t-39.3\n20\t-1.8\n100\t0.3\n1000\t0.0\n8000\t2.3\n20000\t0.8\n".write(to: calURL, atomically: true, encoding: .utf8)
        wizard.importMicCal(from: calURL)
        let wizardSize = CGSize(width: 700, height: 760)
        save("wizard-1-setup", WizardView(wizard: wizard), size: wizardSize)
        wizard.goTo(.levelCheck)
        for _ in 0..<4 { wizard.raiseCeiling() }
        for _ in 0..<8 { wizard.raiseLevel() }
        await wizard.playLevelCheck()
        await wizard.startLiveMeter()
        try? await Task.sleep(nanoseconds: 300_000_000)
        save("wizard-2-level", WizardView(wizard: wizard), size: wizardSize)
        await wizard.measureNextPosition()
        save("wizard-3-measure", WizardView(wizard: wizard), size: CGSize(width: 700, height: 1000))
        await wizard.measureNextPosition()
        wizard.continueToResult()   // T34: several positions stay on Measure until the user continues
        save("wizard-4-result", WizardView(wizard: wizard), size: wizardSize)
        await wizard.runFit()
        wizard.profileName = "Studio monitors (measured)"
        save("wizard-5-fit", WizardView(wizard: wizard), size: CGSize(width: 700, height: 1150))
        wizard.saveProfile()
        save("wizard-6-save", WizardView(wizard: wizard), size: wizardSize)
        await wizard.runVerification()
        save("wizard-7-verify", WizardView(wizard: wizard), size: CGSize(width: 700, height: 1000))
        if let e = wizard.error { problems.append("wizard: \(e.title): \(e.message)") }
        // Series styles and display smoothing of the response plot (T40).
        for p in PlotPreviews.views() + PlotPreviews.liveOverlayViews() { save(p.name, p.view, size: PlotPreviews.size(for: p.name), dark: p.dark) }
        problems += MonitorPreviews.render(save: { save($0, $1, size: $2, dark: $3) })   // T56

        // First-run setup assistant (T33), after the wizard preview assigned a mic calibration to the interface input.
        let setupProblems = SetupAssistantPreviews.render(app: app, save: { save($0, $1, size: $2, dark: $3) })
        problems += setupProblems
        problems += CoveragePreviews.render(save: { save($0, $1, size: $2, dark: $3) })   // T42
        problems += MenuBarIconPreviews.render(save: { save($0, $1, size: $2, dark: $3) })   // T60
        problems += await MeasureStepPreviews.render(root: scratch, save: { save($0, $1, size: $2, dark: $3) })   // T34
        problems += await SubwooferHardwarePreviews.render(root: scratch, save: { save($0, $1, size: $2, dark: $3) })   // SB11
        problems += await TargetEditorPreviews.render(app: app, save: { save($0, $1, size: $2, dark: $3) })   // T48
        problems += await UninstallPreviews.render(save: { save($0, $1, size: $2, dark: $3) })   // T62

        // Separate left/right calibration (T23): loopback on output 1, speakers on outputs 2 and 3.
        let lr = app.makeWizard()
        lr.outputUID = PreviewDevices.interface.uid
        lr.inputUID = PreviewDevices.interface.uid
        lr.inputChannel = 1
        lr.loopbackChannel = 0
        lr.calibrationMode = .leftRight
        lr.loopbackOutputChannel = 0
        lr.leftSpeakerChannel = 1
        lr.rightSpeakerChannel = 2
        lr.physicalOutputConfirmed = true
        lr.positions = 1
        lr.sweepDuration = 12
        lr.sweepRepeats = 2
        save("wizard-lr-1-setup", WizardView(wizard: lr), size: CGSize(width: 700, height: 1400))
        lr.goTo(.levelCheck)
        lr.fineLevelSteps = true
        for _ in 0..<5 { lr.raiseCeiling() }
        for _ in 0..<27 { lr.raiseLevel() }
        await lr.playLevelCheck()
        save("wizard-lr-2-level", WizardView(wizard: lr), size: wizardSize)
        // Keep the preview fast: the 2 × 12 s settings above are only shown, a 3 s sweep is measured.
        lr.sweepDuration = 3
        lr.sweepRepeats = 1
        await lr.measureNextPosition()
        save("wizard-lr-4-result", WizardView(wizard: lr), size: CGSize(width: 700, height: 900))
        await lr.runFit()
        lr.profileName = "Studio monitors L/R"
        save("wizard-lr-5-fit", WizardView(wizard: lr), size: CGSize(width: 700, height: 1250))
        lr.saveProfile()
        await lr.runVerification()
        save("wizard-lr-7-verify", WizardView(wizard: lr), size: CGSize(width: 700, height: 1450))
        if let e = lr.error { problems.append("wizard L/R: \(e.title): \(e.message)") }

        // Subwoofer step (SB10): the left/right setup above plus a sub on output 4.
        let sw = app.makeWizard()
        sw.outputUID = PreviewDevices.interface.uid
        sw.inputUID = PreviewDevices.interface.uid
        sw.inputChannel = 1
        sw.loopbackChannel = 0
        sw.calibrationMode = .leftRight
        sw.loopbackOutputChannel = 0
        sw.leftSpeakerChannel = 1
        sw.rightSpeakerChannel = 2
        sw.subwooferChannel = 3
        sw.physicalOutputConfirmed = true
        sw.sweepDuration = 3
        save("wizard-sub-1-setup", WizardView(wizard: sw), size: CGSize(width: 700, height: 1700))
        sw.goTo(.levelCheck)
        for _ in 0..<5 { sw.raiseCeiling() }
        for _ in 0..<9 { sw.raiseLevel() }
        await sw.playLevelCheck()
        await sw.measureNextPosition()
        await sw.runFit()
        sw.profileName = "Studio monitors + sub"
        sw.assignToOutput = false   // later scenes keep the profile assigned above
        sw.goTo(.subwoofer)
        save("wizard-sub-6-subwoofer", WizardView(wizard: sw), size: wizardSize)
        await sw.measureSubwoofer()
        save("wizard-sub-6-subwoofer-result", WizardView(wizard: sw), size: CGSize(width: 700, height: 1050))
        if sw.subwooferSetup?.alignment == nil { problems.append("wizard sub: not aligned (\(sw.subwooferProblem ?? sw.subwooferSetup?.levelOnlyReason ?? "no setup"))") }
        sw.saveProfile()
        save("wizard-sub-7-save", WizardView(wizard: sw), size: wizardSize)
        if let e = sw.error { problems.append("wizard sub: \(e.title): \(e.message)") }

        // Mic transfer calibration (T26): substitution on the interface's mic input with a reference file covering
        // 30 Hz–16 kHz (so the untrusted ends are shaded). The preview room is deterministic, so the "new" mic measures
        // like the reference and the derived curve is the reference file's own shape.
        let refCalURL = scratch.appendingPathComponent("ECM8000 reference 0815.txt")
        try? "*1000Hz\t-42.0\n30\t-2.5\n40\t-1.2\n60\t-0.4\n100\t0.0\n1000\t0.0\n3000\t0.4\n6000\t1.5\n9000\t3.0\n12000\t2.2\n16000\t-1.0\n"
            .write(to: refCalURL, atomically: true, encoding: .utf8)
        let mc = app.makeMicCalibrator()
        let micSize = CGSize(width: 700, height: 760)
        save("miccal-1-method", MicCalibrationView(model: mc), size: micSize)
        mc.goTo(.setup)
        mc.outputUID = PreviewDevices.interface.uid
        mc.outputChannels = [1]
        mc.inputUID = PreviewDevices.interface.uid
        mc.dutChannel = 1
        mc.physicalOutputConfirmed = true
        mc.importReferenceCal(from: refCalURL)
        mc.sweepDuration = 3
        mc.takes = 2
        save("miccal-2-setup", MicCalibrationView(model: mc), size: CGSize(width: 700, height: 1150))
        mc.goTo(.level)
        for _ in 0..<4 { mc.raiseCeiling() }
        for _ in 0..<8 { mc.raiseLevel() }
        await mc.playLevelCheck()
        save("miccal-3-level", MicCalibrationView(model: mc), size: micSize)
        await mc.measureNext()
        save("miccal-4-swap", MicCalibrationView(model: mc), size: micSize)
        mc.confirmSwap()
        await mc.playLevelCheck()
        save("miccal-4b-level-new-mic", MicCalibrationView(model: mc), size: micSize)
        await mc.measureNext()
        save("miccal-5-result", MicCalibrationView(model: mc), size: CGSize(width: 700, height: 900))
        mc.calibrationName = "Lavalier 1 (from ECM8000)"
        mc.serialNumber = "LV-0042"
        mc.goTo(.save)
        mc.saveToLibrary()
        save("miccal-6-save", MicCalibrationView(model: mc), size: micSize)
        if let e = mc.error { problems.append("mic calibration: \(e.title): \(e.message)") }
        if mc.result == nil || mc.savedEntry == nil { problems.append("mic calibration: no result saved (\(mc.resultProblem ?? "-"))") }
        let sbs = app.makeMicCalibrator()
        sbs.method = .sideBySide
        sbs.outputUID = PreviewDevices.interface.uid
        sbs.outputChannels = [1]
        sbs.inputUID = PreviewDevices.interface.uid
        sbs.dutChannel = 0
        sbs.referenceChannel = 1
        sbs.referenceCalID = app.micCals.entries.first?.id
        sbs.goTo(.setup)
        save("miccal-sidebyside-setup", MicCalibrationView(model: sbs), size: CGSize(width: 700, height: 1150))

        // Headphone library (invented index served from memory).
        let c = app.catalog
        let sha = AutoEqConfiguration.defaultPinnedCommit
        transport.set(c.rawURL(commit: sha, pathComponents: ["results", "INDEX.md"]), text: PreviewAutoEqTransport.index)
        if let entries = try? AutoEqIndexParser.parse(PreviewAutoEqTransport.index).entries {
            for e in entries {
                transport.set(c.rawURL(commit: sha, entry: e, file: "\(e.fileStem) ParametricEQ.txt"), text: PreviewAutoEqTransport.peq)
                transport.set(c.rawURL(commit: sha, entry: e, file: "\(e.fileStem).csv"), text: PreviewAutoEqTransport.csv)
            }
        }
        let lib = app.makeHeadphoneLibrary()
        await lib.loadIndex()
        lib.query = "acme"
        await lib.search()
        if let first = lib.results.first { await lib.select(first.model) }
        lib.assignOutputUID = PreviewDevices.laptop.uid
        save("headphone-library", HeadphoneLibraryView(library: lib), size: CGSize(width: 960, height: 680))
        lib.importSelected()

        // Effects on the measured profile (one plug-in "missing" to show that state).
        let effects = app.makeEffects()
        effects.loadCatalogue()
        if let measured = app.profiles.first(where: { $0.name.contains("measured") }) { effects.profileID = measured.id }
        if let eq = PreviewCatalogue.all.first(where: { $0.name == "AUNBandEQ" }) { effects.add(eq, position: .preEQ) }
        if let lim = PreviewCatalogue.all.first(where: { $0.name == "AUPeakLimiter" }) { effects.add(lim, position: .postEQ) }
        let missing = PreviewCatalogue.descriptor(PluginIdentifier(string: "aufx.rvrb.Smpl")!, "Sample Room Reverb", "Sample Plug-ins", tags: [])
        effects.add(missing, position: .postEQ)
        if let r = effects.rows(.postEQ).last { effects.setMix(r.id, 0.35); effects.setBypass(r.id, true) }

        let manager = app.makeProfileManager()
        manager.selectedProfileID = effects.profileID
        let moreSize = CGSize(width: 900, height: 640)
        // T66: the Microphones tab before anything is set up: live levels of the default input's channels.
        app.inputFX.beginLevelMetering()
        await waitForLevels(app.inputFX)
        if app.inputFX.levelState != .running || app.inputFX.channelLevels.isEmpty { problems.append("input levels preview: not running") }
        save("more-monitoring-levels", MoreWindowView(manager: manager, effects: effects, initialTab: "monitoring"), size: moreSize)
        // "Hear yourself" (T68: the menu switch over the inputs' "My headphones" sends): the confirmation prompt, then running.
        app.sidetone.start()
        save("sidetone-confirm", MoreWindowView(manager: manager, effects: effects, initialTab: "monitoring"), size: moreSize)
        save("menu-sidetone-confirm", MenuBarView(model: app), size: CGSize(width: 340, height: 640))
        app.sidetone.confirmHeadphones()
        app.processedMic.setInput(PreviewDevices.interface.uid)
        app.processedMic.start()
        await InputFXPreviewScenario.prepare(app)   // per-input strips (T27)
        await waitForLevels(app.inputFX)   // the overview follows the selected device (8 channels)
        if !app.sidetone.isOn { problems.append("hear-yourself preview: not on") }

        save("menu", MenuBarView(model: app), size: CGSize(width: 340, height: 600))
        save("menu-dark", MenuBarView(model: app), size: CGSize(width: 340, height: 600), dark: true)
        save("more-profiles", MoreWindowView(manager: manager, effects: effects, initialTab: "profiles"), size: CGSize(width: 900, height: 760))
        // T69: the profile that is playing, so the editor's plot carries the live spectrum under the output monitor.
        if let active = app.activeProfile?.profile?.id {
            let shown = manager.selectedProfileID
            manager.selectedProfileID = active
            save("more-profiles-active", MoreWindowView(manager: manager, effects: effects, initialTab: "profiles"), size: CGSize(width: 900, height: 760))
            manager.selectedProfileID = shown
        }
        save("more-devices", MoreWindowView(manager: manager, effects: effects, initialTab: "devices"), size: moreSize)
        // Channel pairs (T25): the interface's outputs 3–4 (headphone amp) with their own profile next to the monitors.
        let pairProfile = app.profiles.first { $0.kind == .headphones } ?? app.profiles.last
        manager.setPairProfile(pairProfile?.id, pair: ChannelPair(2, 3), of: PreviewDevices.interface)
        save("more-devices-pairs", MoreWindowView(manager: manager, effects: effects, initialTab: "devices"), size: CGSize(width: 900, height: 760))
        save("menu-pairs", MenuBarView(model: app), size: CGSize(width: 340, height: 660))
        if app.activePairs.isEmpty { problems.append("pairs preview: outputs 3–4 not active") }
        manager.removeAssignment(ProfileManagerModel.pairMatch(PreviewDevices.interface, ChannelPair(2, 3)))
        save("more-effects", MoreWindowView(manager: manager, effects: effects, initialTab: "effects"), size: moreSize)
        save("more-effects-dark", MoreWindowView(manager: manager, effects: effects, initialTab: "effects"), size: moreSize, dark: true)
        save("more-monitoring", MoreWindowView(manager: manager, effects: effects, initialTab: "monitoring"), size: CGSize(width: 900, height: 820))
        save("more-monitoring-inputs", ScrollView { InputStripsSection(model: app.inputFX).padding(12) }, size: CGSize(width: 900, height: 900))
        if !app.inputFX.isRunning || app.inputFX.strips.count != 3 { problems.append("input-fx preview: strips not running") }
        save("more-settings", MoreWindowView(manager: manager, effects: effects, initialTab: "settings"), size: moreSize)
        problems += HearingPreviews.render(app: app, save: { save($0, $1, size: $2, dark: $3) })   // HL3
        // Target switched without recalibrating (T28): the measured profile refitted to B&K 1974, the original target one click away.
        await manager.retargetSelected(to: "room.bk-1974")
        if let e = manager.error { problems.append("retarget: \(e.title): \(e.message)") }
        save("more-profiles-retarget", MoreWindowView(manager: manager, effects: effects, initialTab: "profiles"), size: CGSize(width: 900, height: 820))
        problems += HistoryPreviews.render(app: app, save: { save($0, $1, size: $2, dark: $3) })   // T37
        problems += await DevicesTargetsPreviews.render(root: scratch, save: { save($0, $1, size: $2, dark: $3) })   // T57, T58
        app.processedMic.stop()
        app.shutdown()
        return Output(files: files, problems: problems)
    }

    enum RenderError: Error { case noBitmap, noPNG }

    /// Hosts `view` in an offscreen window (never shown), lets SwiftUI lay out, and writes the drawing as PNG.
    static func render<V: View>(_ view: V, size: CGSize, dark: Bool, to url: URL) throws -> URL {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        }
        host.layoutSubtreeIfNeeded()
        host.display()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw RenderError.noBitmap }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw RenderError.noPNG }
        try png.write(to: url, options: .atomic)
        window.contentView = nil
        window.close()
        return url
    }

    /// Entry point for `--render-previews <dir>`: runs an accessory-less NSApplication (no Dock icon, no menu bar
    /// item, no windows on screen), renders, prints the files and exits.
    public static func runApp(outputDirectory: String) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            let out = await renderAll(to: URL(fileURLWithPath: (outputDirectory as NSString).expandingTildeInPath, isDirectory: true))
            for f in out.files { print(f.path) }
            for p in out.problems { FileHandle.standardError.write(Data("preview problem: \(p)\n".utf8)) }
            exit(out.problems.isEmpty ? 0 : 3)
        }
        app.run()
        exit(0)
    }
}

/// Command-line actions of the app executable that need no UI.
public enum AppCommandLine {
    /// `--list-targets`: prints the built-in targets (and where RTCurves' resources were found) and exits 0, or 2
    /// when a built-in is missing. Used by `scripts/verify-bundle.sh` on the signed `.app`.
    /// Returns nil when no CLI action was requested.
    public static func run(arguments: [String]) -> Int32? {
        guard arguments.contains("--list-targets") else { return nil }
        let r = BuiltInTargets.load()
        print("targets: " + r.targets.map(\.id).joined(separator: ","))
        print("resources: " + (RTCurvesResourcesLocator.bundlePath ?? "not found"))
        print("problems: " + (r.problem ?? "none"))
        return r.problem == nil ? 0 : 2
    }
}

enum RTCurvesResourcesLocator {
    static var bundlePath: String? { RTCurvesResources.bundleURL()?.path }
}
