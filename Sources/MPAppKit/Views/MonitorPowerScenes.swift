import AppKit
import SwiftUI

/// All scenes of the app: the menu-bar extra (window style) and the Measure / Headphones / More windows.
public struct MonitorPowerScenes: Scene {
    let model: AppModel
    /// Plot display smoothing shared by every window (T40), persisted in the settings.
    @State private var plotPreferences: PlotDisplayPreferences

    public init(model: AppModel) {
        self.model = model
        _plotPreferences = State(initialValue: PlotDisplayPreferences(store: model.settings))
    }

    public var body: some Scene {
        MenuBarExtra {
            MenuBarView(model: model)
                .environment(plotPreferences)
        } label: {
            Image(systemName: menuBarSymbol)
                .accessibilityLabel("MonitorPower")
                .opensSetupAssistantOnFirstLaunch(model)   // T33
        }
        .menuBarExtraStyle(.window)

        Window("Measure", id: WindowID.wizard) {
            WizardWindowRoot(app: model).environment(plotPreferences)
        }
        .windowResizability(.contentMinSize)

        Window("Headphones", id: WindowID.headphones) {
            HeadphonesWindowRoot(app: model).environment(plotPreferences)
        }
        .windowResizability(.contentMinSize)

        Window("MonitorPower", id: WindowID.more) {
            MoreWindowRoot(app: model).environment(plotPreferences)
        }
        .windowResizability(.contentMinSize)

        Window("Calibrate a Microphone", id: WindowID.micCalibration) {
            MicCalibrationWindowRoot(app: model).environment(plotPreferences)
        }
        .windowResizability(.contentMinSize)

        Window("Setup Assistant", id: WindowID.setupAssistant) {
            SetupAssistantWindowRoot(app: model)
        }
        .windowResizability(.contentMinSize)
    }

    private var menuBarSymbol: String {
        switch model.engineStatus.phase {
        case .running: return model.engineStatus.bypassed ? "slider.horizontal.below.square.filled.and.square" : "slider.horizontal.3"
        case .failed: return "exclamationmark.triangle"
        default: return "slider.horizontal.below.rectangle"
        }
    }
}

private struct WizardWindowRoot: View {
    let app: AppModel
    @State private var wizard: MeasurementWizardModel?

    var body: some View {
        Group {
            if let wizard { WizardView(wizard: wizard) } else { ProgressView() }
        }
        .onAppear { if wizard == nil { wizard = app.makeWizard() } }
        .toolbar {
            ToolbarItem {
                Button("Start over") { wizard = app.makeWizard() }.disabled(wizard?.busy == true)
            }
        }
    }
}

private struct MicCalibrationWindowRoot: View {
    let app: AppModel
    @State private var model: MicTransferCalibrationModel?

    var body: some View {
        Group {
            if let model { MicCalibrationView(model: model) } else { ProgressView() }
        }
        .onAppear { if model == nil { model = app.makeMicCalibrator() } }
        .toolbar {
            ToolbarItem {
                Button("Start over") { model = app.makeMicCalibrator() }.disabled(model?.busy == true)
            }
        }
    }
}

private struct HeadphonesWindowRoot: View {
    let app: AppModel
    @State private var library: HeadphoneLibraryModel?

    var body: some View {
        Group {
            if let library { HeadphoneLibraryView(library: library) } else { ProgressView() }
        }
        .onAppear { if library == nil { library = app.makeHeadphoneLibrary() } }
    }
}

private struct MoreWindowRoot: View {
    let app: AppModel
    @State private var manager: ProfileManagerModel?

    var body: some View {
        Group {
            if let manager { MoreWindowView(manager: manager) } else { ProgressView() }
        }
        .onAppear { if manager == nil { manager = app.makeProfileManager() } }
    }
}

/// Application delegate: creates the model, restores state on launch, and makes sure the engine is
/// stopped (normal playback restored) on quit, SIGTERM and SIGINT.
@MainActor
public final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    public let model: AppModel
    private var signalSources: [DispatchSourceSignal] = []

    public override init() {
        model = AppModel(environment: .live())
        super.init()
        // T36: App Intents may be performed as soon as the process runs; they wait for `markReady()`.
        IntentAppBridge.register(model)
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        if model.safeMode {
            FileHandle.standardError.write(Data("MonitorPower: SAFE MODE — engine, playback and permission requests disabled.\n".utf8))
            let t = model.targets
            let line = "MonitorPower: targets \(t.all.map(\.id).joined(separator: ",")); problems: \(t.problems.isEmpty ? "none" : t.problems.joined(separator: "; ")); support: \(model.environment.paths.support.path)\n"
            FileHandle.standardError.write(Data(line.utf8))
        }
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                self?.model.shutdown()
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
        // T36: global shortcuts (Carbon hot keys, no permission). Nothing is registered until the user records one.
        let hotkeys = HotkeyModel(app: model, registrar: CarbonHotkeyRegistrar())
        model.hotkeys = hotkeys
        hotkeys.start()
        Task {
            await model.launch()
            IntentAppBridge.markReady()
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        model.hotkeys?.stop()
        model.shutdown()
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
