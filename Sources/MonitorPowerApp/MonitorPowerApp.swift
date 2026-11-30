import Foundation
import MPAppKit
import SwiftUI

/// Thin entry point: all logic lives in MPAppKit (see docs/app.md).
///
/// Command-line actions (no UI): `--live-selftest <out.json>` (headless live tap check on the virtual simulators,
/// see `LiveSelfTestCommand`), `--list-targets` (bundle check) and `--render-previews <dir>` (offscreen PNGs of
/// the main views with sample data; requires `MP_APP_SAFE_MODE=1`). Otherwise the SwiftUI app starts.
@main
enum Launcher {
    static func main() {
        let args = CommandLine.arguments
        // Headless live self-test (T24): before anything else, so no engine / store / login item / UI starts.
        _ = LiveSelfTestCommand.runIfRequested(arguments: args)
        _ = TapGainCheckCommand.runIfRequested(arguments: args)
        if let code = AppCommandLine.run(arguments: args) { exit(code) }
        if let i = args.firstIndex(of: "--render-previews") {
            guard AppLaunchFlags.from().safeMode else {
                FileHandle.standardError.write(Data("--render-previews needs MP_APP_SAFE_MODE=1\n".utf8))
                exit(64)
            }
            let dir = args.indices.contains(i + 1) ? args[i + 1] : "dist/previews"
            MainActor.assumeIsolated { PreviewRenderer.runApp(outputDirectory: dir) }
        }
        MonitorPowerMain.main()
    }
}

struct MonitorPowerMain: App {
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var delegate

    var body: some Scene {
        MonitorPowerScenes(model: delegate.model)
    }
}
