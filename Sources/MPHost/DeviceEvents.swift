import Foundation
import MPAudio

/// Source of device-change events (``AudioDeviceMonitor`` in production; a fake in tests).
public protocol DeviceEventSource: AnyObject {
    @discardableResult
    func addHandler(_ handler: @escaping @Sendable (AudioDeviceEvent) -> Void) -> UUID
    func removeHandler(_ token: UUID)
}

extension AudioDeviceMonitor: DeviceEventSource {}
