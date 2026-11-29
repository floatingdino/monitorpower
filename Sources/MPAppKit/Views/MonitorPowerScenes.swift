import AppKit
import SwiftUI

/// All scenes of the app: the menu-bar extra (window style) and the Measure / Headphones / More windows.
public struct MonitorPowerScenes: Scene {
    let model: AppModel

    public init(model: AppModel) { self.model = model }

    public var body: some Scene {
        MenuBarExtra {
            MenuBarView(model: model)
        } label: {
            Image(systemName: menuBarSymbol)
                .accessibilityLabel("MonitorPower")
        }
        .menuBarExtraStyle(.window)

        Window("Measure", id: WindowID.wizard) {
            WizardWindowRoot(app: model)
        }
        .windowResizability(.contentMinSize)

        Window("Headphones", id: WindowID.headphones) {
            HeadphonesWindowRoot(app: model)
        }
        .windowResizability(.contentMinSize)

        Window("MonitorPower", id: WindowID.more) {
            MoreWindowRoot(app: model)
        }
        .windowResizability(.contentMinSize)

        Window("Calibrate a Microphone", id: WindowID.micCalibration) {
            MicCalibrationWindowRoot(app: model)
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
        Task { await model.launch() }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        model.shutdown()
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
