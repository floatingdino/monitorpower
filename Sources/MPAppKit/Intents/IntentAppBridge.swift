import Foundation

/// How App Intents reach the running app's `AppModel` (T36).
///
/// Intents are performed inside the MonitorPower process. When the app isn't running, macOS launches it (in the
/// background: it is a menu-bar agent, `LSUIElement`) to perform the intent, so the normal launch path runs —
/// `AppLifecycleDelegate` registers its model here and marks it ready once `AppModel.launch()` (which may restore
/// the engine) has finished. An intent waits up to `timeout` for that, then fails with `.appNotReady`.
/// No intent sets `openAppWhenRun`: there is no window to bring forward.
@MainActor
public enum IntentAppBridge {
    private static var model: AppModel?
    private static var ready = false

    /// Called by the app delegate as soon as the model exists (before launch).
    public static func register(_ app: AppModel) {
        model = app
        ready = false
    }

    /// Called after `AppModel.launch()` returns.
    public static func markReady() { ready = model != nil }

    /// Tests: forget the registered model.
    public static func reset() { model = nil; ready = false }

    /// The launched model, waiting for launch to finish.
    public static func app(timeout: Duration = .seconds(10)) async throws(AppControlError) -> AppModel {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while true {
            if ready, let model { return model }
            if clock.now >= deadline { throw .appNotReady }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The registered model's profiles, or nil when no model is registered yet (entity queries wait briefly).
    static func profilesIfAvailable(timeout: Duration = .seconds(10)) async -> [ProfileEntity]? {
        guard let app = try? await app(timeout: timeout) else { return nil }
        return app.profiles.map(ProfileEntity.init(profile:))
    }
}
