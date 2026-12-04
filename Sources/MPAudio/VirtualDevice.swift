import CoreAudio
import Foundation

/// UIDs and properties of the optional MonitorPower virtual audio driver (T18, `Driver/`), mirrored from
/// `Driver/src/DeviceConstants.hpp` (see `docs/driver.md`).
///
/// Two isolated loopback pairs:
/// - **MonitorPower Mic** (visible input, default-input capable) ← **Mic Feed** (hidden output we write);
/// - **MonitorPower Output** (visible output, default-output capable) → **Output Return** (hidden input we read).
///
/// Hidden devices are not in `kAudioHardwarePropertyDevices` (so not in `AudioDevice.all()`); look them up by UID
/// (`AudioDevice.lookup(uid:)`, which translates UIDs directly). Nothing here installs, changes defaults or starts I/O.
public enum MonitorPowerVirtualDevice {
    /// Visible virtual microphone (2 ch input) other apps record from.
    public static let micUID = "com.monitorpower.device.mic"
    /// Hidden output (2 ch) MonitorPower writes the processed mic signal to.
    public static let micFeedUID = "com.monitorpower.device.mic.feed"
    /// Visible virtual output (2 ch) other apps play into.
    public static let outputUID = "com.monitorpower.device.output"
    /// Hidden input (2 ch) MonitorPower reads what apps played into `outputUID` from.
    public static let outputReturnUID = "com.monitorpower.device.output.return"
    /// Nominal sample rates every driver device supports.
    public static let supportedRates: [Double] = [44_100, 48_000, 88_200, 96_000]
    /// Model UID shared by the driver's devices.
    public static let modelUID = "com.monitorpower.device.loopback"
    /// Manufacturer string the devices report.
    public static let manufacturer = "MonitorPower"
    /// Channel count of every driver device (in its one direction).
    public static let channelCount = 2
    /// Bundle identifier of the driver plug-in (`kAudioHardwarePropertyTranslateBundleIDToPlugIn`).
    public static let driverBundleID = "com.monitorpower.driver"
    /// Where `Driver/install.sh` puts the driver (read-only use: version of an installed bundle).
    public static let installedDriverPath = "/Library/Audio/Plug-Ins/HAL/MonitorPowerDevice.driver"
    /// Since driver 0.2.0 (T64) the four devices exist only while the app is announced; see
    /// `VirtualDevicePresence`. Older drivers publish them always.
    public static let onDemandSinceVersion = "0.2.0"

    /// The four driver devices.
    public enum Role: String, CaseIterable, Sendable {
        case mic, micFeed, output, outputReturn

        /// The device UID.
        public var uid: String {
            switch self {
            case .mic: MonitorPowerVirtualDevice.micUID
            case .micFeed: MonitorPowerVirtualDevice.micFeedUID
            case .output: MonitorPowerVirtualDevice.outputUID
            case .outputReturn: MonitorPowerVirtualDevice.outputReturnUID
            }
        }

        /// True for the two devices other apps see (`mic`, `output`).
        public var isVisible: Bool { self == .mic || self == .output }
        /// True for input devices (`mic`, `outputReturn`).
        public var isInput: Bool { self == .mic || self == .outputReturn }
        /// The other end of this device's loopback pair.
        public var twin: Role {
            switch self {
            case .mic: .micFeed
            case .micFeed: .mic
            case .output: .outputReturn
            case .outputReturn: .output
            }
        }

        /// The role whose UID is `uid`, if it is one of the driver's.
        public init?(uid: String) {
            guard let r = Role.allCases.first(where: { $0.uid == uid }) else { return nil }
            self = r
        }
    }

    /// All four UIDs.
    public static var allUIDs: [String] { Role.allCases.map(\.uid) }

    /// True when `uid` belongs to the driver.
    public static func isVirtualDeviceUID(_ uid: String) -> Bool { Role(uid: uid) != nil }

    /// True when `rate` (Hz) is one of `supportedRates` (±0.5 Hz).
    public static func supports(sampleRate rate: Double) -> Bool { supportedRates.contains { abs($0 - rate) < 0.5 } }

    /// The device for `role`, if the driver is loaded.
    public static func device(_ role: Role) -> AudioDevice? { AudioDevice.lookup(uid: role.uid) }

    /// "Driver installed" per `docs/driver.md`: the visible mic resolves by UID.
    public static var isInstalled: Bool { isInstalled(lookup: { AudioDevice.lookup(uid: $0) != nil }) }

    /// Testable form of `isInstalled` with an injected UID lookup.
    public static func isInstalled(lookup: (String) -> Bool) -> Bool { lookup(micUID) }

    /// Roles whose device currently resolves (all four when the driver is healthy).
    public static func presentRoles(lookup: (String) -> Bool = { AudioDevice.lookup(uid: $0) != nil }) -> [Role] {
        Role.allCases.filter { lookup($0.uid) }
    }
}
