import MPAppKit
import SwiftUI

/// Thin entry point: all logic lives in MPAppKit (see docs/app.md).
@main
struct MonitorPowerMain: App {
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var delegate

    var body: some Scene {
        MonitorPowerScenes(model: delegate.model)
    }
}
