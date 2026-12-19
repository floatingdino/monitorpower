import AppKit
import Foundation

/// Sleep/wake notifications via `NSWorkspace`. Delivered on the main thread, so they only arrive in processes
/// that run a main run loop (the app); CLI/test processes rely on the engine's stall watchdog instead.
enum NSWorkspaceBridge {
    static func observeWake(_ body: @escaping @Sendable () -> Void) -> NSObjectProtocol {
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                          queue: nil) { _ in body() }
    }

    static func remove(_ token: NSObjectProtocol) {
        NSWorkspace.shared.notificationCenter.removeObserver(token)
    }
}
