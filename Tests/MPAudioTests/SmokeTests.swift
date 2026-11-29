import CoreAudio
import XCTest
@testable import MPAudio

/// Shared helpers for MPAudio tests.
enum TestEnv {
    static var hardwareTestsEnabled: Bool { ProcessInfo.processInfo.environment["MP_HW_TESTS"] == "1" }

    /// The "Wing Simulator" virtual device, if installed. Established (see docs/process-tap.md) to loop
    /// output channel N back to input channel N.
    static func loopbackDevice() -> AudioDevice? {
        (try? AudioDevice.all())?.first { $0.name == "Wing Simulator" && $0.isVirtual && $0.hasInput && $0.hasOutput }
    }
}
