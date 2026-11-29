import AppKit
import Foundation
import MPAudio

// Read-only device conditions for the first-run setup assistant (T33). Nothing here changes a device,
// starts I/O or asks for a permission.

/// Who holds an output in hog (exclusive) mode.
public struct HogModeOwner: Equatable, Sendable {
    public var pid: Int32
    /// The owning app's name when it can be looked up.
    public var appName: String?

    public init(pid: Int32, appName: String? = nil) { self.pid = pid; self.appName = appName }

    /// "Logic Pro" or "process 1234".
    public var displayName: String { appName ?? "process \(pid)" }
}

/// Live per-device state that `DeviceSummary` doesn't carry.
public protocol DeviceConditionProviding: Sendable {
    /// The process holding device `uid` in hog mode, nil when nobody does (or the device is unknown).
    func hogModeOwner(uid: String) -> HogModeOwner?
}

/// Reads `kAudioDevicePropertyHogMode` through MPAudio (`AudioDevice.hogModeOwnerPID`); read-only.
public struct LiveDeviceConditions: DeviceConditionProviding {
    public init() {}
    public func hogModeOwner(uid: String) -> HogModeOwner? {
        guard let pid = AudioDevice.lookup(uid: uid)?.hogModeOwnerPID else { return nil }
        // Our own process never hogs; if it ever reads as ours, it isn't a problem for the user to fix.
        guard pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        return HogModeOwner(pid: pid, appName: NSRunningApplication(processIdentifier: pid)?.localizedName)
    }
}

/// No device is ever hogged (previews; tests use their own fake).
public struct NoDeviceConditions: DeviceConditionProviding {
    public init() {}
    public func hogModeOwner(uid: String) -> HogModeOwner? { nil }
}
