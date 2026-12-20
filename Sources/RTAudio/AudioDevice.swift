import CoreAudio
import Foundation

/// How a device is connected, from `kAudioDevicePropertyTransportType`.
public enum AudioTransportType: String, Sendable, Codable, CaseIterable {
    case builtIn, usb, firewire, bluetooth, bluetoothLE, hdmi, displayPort, airPlay, avb, thunderbolt, pci
    case virtual, aggregate, autoAggregate, continuityCaptureWired, continuityCaptureWireless, unknown

    init(code: UInt32) {
        switch code {
        case kAudioDeviceTransportTypeBuiltIn: self = .builtIn
        case kAudioDeviceTransportTypeUSB: self = .usb
        case kAudioDeviceTransportTypeFireWire: self = .firewire
        case kAudioDeviceTransportTypeBluetooth: self = .bluetooth
        case kAudioDeviceTransportTypeBluetoothLE: self = .bluetoothLE
        case kAudioDeviceTransportTypeHDMI: self = .hdmi
        case kAudioDeviceTransportTypeDisplayPort: self = .displayPort
        case kAudioDeviceTransportTypeAirPlay: self = .airPlay
        case kAudioDeviceTransportTypeAVB: self = .avb
        case kAudioDeviceTransportTypeThunderbolt: self = .thunderbolt
        case kAudioDeviceTransportTypePCI: self = .pci
        case kAudioDeviceTransportTypeVirtual: self = .virtual
        case kAudioDeviceTransportTypeAggregate: self = .aggregate
        case kAudioDeviceTransportTypeAutoAggregate: self = .autoAggregate
        case kAudioDeviceTransportTypeContinuityCaptureWired: self = .continuityCaptureWired
        case kAudioDeviceTransportTypeContinuityCaptureWireless: self = .continuityCaptureWireless
        default: self = .unknown
        }
    }
}

/// A snapshot of one Core Audio HAL device. Values are read once at enumeration time;
/// call ``AudioDevice/all()`` or ``AudioDevice/lookup(uid:)`` again after a change notification.
///
/// `id` (the `AudioObjectID`) is only valid for this boot/plug session; persist ``uid`` instead.
public struct AudioDevice: Sendable, Hashable, Identifiable, CustomStringConvertible {
    /// HAL object ID. Not stable across replug/reboot.
    public let id: AudioObjectID
    /// Persistent unique identifier (`kAudioDevicePropertyDeviceUID`). Use this to store device choices.
    public let uid: String
    /// Human-readable name, e.g. "Scarlett 2i4 USB".
    public let name: String
    /// Manufacturer string; may be empty.
    public let manufacturer: String
    /// Physical/virtual transport.
    public let transportType: AudioTransportType
    /// Total input channels across all input streams.
    public let inputChannels: Int
    /// Total output channels across all output streams.
    public let outputChannels: Int
    /// Current nominal sample rate in Hz.
    public let nominalSampleRate: Double
    /// Supported nominal rates. Ranges are reported as their endpoints (`min...max`); discrete rates have `min == max`.
    public let availableSampleRates: [ClosedRange<Double>]
    /// True if this is the current default input device.
    public let isDefaultInput: Bool
    /// True if this is the current default output device.
    public let isDefaultOutput: Bool
    /// True if this is the current system-output (alerts/sound effects) device.
    public let isDefaultSystemOutput: Bool
    /// True if the HAL hides the device from user lists (`kAudioDevicePropertyIsHidden`), e.g. private aggregates.
    public let isHidden: Bool
    /// Name of the currently selected output data source (e.g. "Headphones" vs "MacBook Pro Speakers"), when the device has one.
    public let outputDataSourceName: String?
    /// Name of the currently selected input data source, when the device has one.
    public let inputDataSourceName: String?

    /// Transport is `.virtual` (software driver such as "Wing Simulator", BlackHole, Loopback).
    public var isVirtual: Bool { transportType == .virtual }
    /// Transport is an aggregate or auto-aggregate (incl. multi-output devices).
    public var isAggregate: Bool { transportType == .aggregate || transportType == .autoAggregate }
    /// Device has at least one input channel.
    public var hasInput: Bool { inputChannels > 0 }
    /// Device has at least one output channel.
    public var hasOutput: Bool { outputChannels > 0 }
    /// True when `rate` falls in one of ``availableSampleRates``.
    public func supports(sampleRate rate: Double) -> Bool {
        availableSampleRates.contains { $0.contains(rate) }
    }

    public var description: String {
        "\(name) [\(uid)] \(transportType.rawValue) in:\(inputChannels) out:\(outputChannels) @\(Int(nominalSampleRate))Hz"
    }

    // MARK: Enumeration

    /// All devices currently known to the HAL, in HAL order. Devices that disappear mid-read are skipped.
    public static func all() throws -> [AudioDevice] {
        let ids = try HAL.getArray(AudioObjectID(kAudioObjectSystemObject),
                                   HAL.address(kAudioHardwarePropertyDevices), of: AudioObjectID.self)
        let defaults = DefaultIDs.current()
        return ids.compactMap { try? AudioDevice(id: $0, defaults: defaults) }
    }

    /// Devices with at least one output channel.
    public static func outputs() throws -> [AudioDevice] { try all().filter(\.hasOutput) }
    /// Devices with at least one input channel.
    public static func inputs() throws -> [AudioDevice] { try all().filter(\.hasInput) }

    /// Find a present device by its persistent UID. Returns nil if it isn't connected.
    public static func lookup(uid: String) -> AudioDevice? {
        guard let id = objectID(forUID: uid) else { return nil }
        return try? AudioDevice(id: id, defaults: .current())
    }

    /// Read a device snapshot by HAL object ID.
    public static func device(id: AudioObjectID) throws -> AudioDevice {
        try AudioDevice(id: id, defaults: .current())
    }

    /// The current default output device (what the user picked in System Settings), if any.
    public static func defaultOutput() -> AudioDevice? {
        DefaultIDs.current().output.flatMap { try? device(id: $0) }
    }
    /// The current default input device, if any.
    public static func defaultInput() -> AudioDevice? {
        DefaultIDs.current().input.flatMap { try? device(id: $0) }
    }
    /// The current system-output (alert sounds) device, if any.
    public static func defaultSystemOutput() -> AudioDevice? {
        DefaultIDs.current().system.flatMap { try? device(id: $0) }
    }

    /// Translate a UID to an `AudioObjectID` (`kAudioHardwarePropertyTranslateUIDToDevice`).
    static func objectID(forUID uid: String) -> AudioObjectID? {
        var addr = HAL.address(kAudioHardwarePropertyTranslateUIDToDevice)
        var cfUID = uid as CFString
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { qual in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<CFString>.size), qual, &size, &id)
        }
        guard status == noErr, id != kAudioObjectUnknown else { return nil }
        return id
    }

    struct DefaultIDs {
        var input: AudioObjectID?
        var output: AudioObjectID?
        var system: AudioObjectID?
        static func current() -> DefaultIDs {
            func read(_ sel: AudioObjectPropertySelector) -> AudioObjectID? {
                let v = try? HAL.get(AudioObjectID(kAudioObjectSystemObject), HAL.address(sel),
                                     initial: AudioObjectID(kAudioObjectUnknown))
                return (v == nil || v == kAudioObjectUnknown) ? nil : v
            }
            return DefaultIDs(input: read(kAudioHardwarePropertyDefaultInputDevice),
                              output: read(kAudioHardwarePropertyDefaultOutputDevice),
                              system: read(kAudioHardwarePropertyDefaultSystemOutputDevice))
        }
    }

    /// Memberwise initialiser for fakes and tests (no HAL access). Live properties that read the HAL
    /// (`preferredStereoChannels`, `hogModeOwnerPID`, `latency(input:)`) return fallbacks for an unknown `id`.
    public init(id: AudioObjectID = AudioObjectID(kAudioObjectUnknown), uid: String, name: String, manufacturer: String = "",
                transportType: AudioTransportType = .unknown, inputChannels: Int = 0, outputChannels: Int = 0,
                nominalSampleRate: Double = 48_000, availableSampleRates: [ClosedRange<Double>] = [44_100...44_100, 48_000...48_000],
                isDefaultInput: Bool = false, isDefaultOutput: Bool = false, isDefaultSystemOutput: Bool = false,
                isHidden: Bool = false, outputDataSourceName: String? = nil, inputDataSourceName: String? = nil) {
        self.id = id; self.uid = uid; self.name = name; self.manufacturer = manufacturer
        self.transportType = transportType; self.inputChannels = inputChannels; self.outputChannels = outputChannels
        self.nominalSampleRate = nominalSampleRate; self.availableSampleRates = availableSampleRates
        self.isDefaultInput = isDefaultInput; self.isDefaultOutput = isDefaultOutput
        self.isDefaultSystemOutput = isDefaultSystemOutput; self.isHidden = isHidden
        self.outputDataSourceName = outputDataSourceName; self.inputDataSourceName = inputDataSourceName
    }

    init(id: AudioObjectID, defaults: DefaultIDs) throws {
        self.id = id
        uid = try HAL.getString(id, HAL.address(kAudioDevicePropertyDeviceUID))
        name = (try? HAL.getString(id, HAL.address(kAudioObjectPropertyName))) ?? uid
        manufacturer = (try? HAL.getString(id, HAL.address(kAudioObjectPropertyManufacturer))) ?? ""
        let transport = (try? HAL.get(id, HAL.address(kAudioDevicePropertyTransportType), initial: UInt32(0))) ?? 0
        transportType = AudioTransportType(code: transport)
        inputChannels = HAL.channelCount(id, scope: kAudioObjectPropertyScopeInput)
        outputChannels = HAL.channelCount(id, scope: kAudioObjectPropertyScopeOutput)
        nominalSampleRate = (try? HAL.get(id, HAL.address(kAudioDevicePropertyNominalSampleRate), initial: Float64(0))) ?? 0
        let ranges = (try? HAL.getArray(id, HAL.address(kAudioDevicePropertyAvailableNominalSampleRates),
                                        of: AudioValueRange.self)) ?? []
        availableSampleRates = ranges.map { min($0.mMinimum, $0.mMaximum)...max($0.mMinimum, $0.mMaximum) }
        isDefaultInput = defaults.input == id
        isDefaultOutput = defaults.output == id
        isDefaultSystemOutput = defaults.system == id
        isHidden = ((try? HAL.get(id, HAL.address(kAudioDevicePropertyIsHidden), initial: UInt32(0))) ?? 0) != 0
        outputDataSourceName = AudioDevice.dataSourceName(id, scope: kAudioObjectPropertyScopeOutput)
        inputDataSourceName = AudioDevice.dataSourceName(id, scope: kAudioObjectPropertyScopeInput)
    }

    /// Current data source name in a scope via `kAudioDevicePropertyDataSourceNameForIDCFString`.
    static func dataSourceName(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> String? {
        let srcAddr = HAL.address(kAudioDevicePropertyDataSource, scope)
        guard HAL.has(id, srcAddr), let source = try? HAL.get(id, srcAddr, initial: UInt32(0)) else { return nil }
        var addr = HAL.address(kAudioDevicePropertyDataSourceNameForIDCFString, scope)
        var input = source
        var name: Unmanaged<CFString>?
        let status: OSStatus = withUnsafeMutablePointer(to: &input) { inPtr in
            withUnsafeMutablePointer(to: &name) { outPtr in
                var translation = AudioValueTranslation(
                    mInputData: UnsafeMutableRawPointer(inPtr), mInputDataSize: UInt32(MemoryLayout<UInt32>.size),
                    mOutputData: UnsafeMutableRawPointer(outPtr), mOutputDataSize: UInt32(MemoryLayout<CFString?>.size))
                var size = UInt32(MemoryLayout<AudioValueTranslation>.size)
                return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &translation)
            }
        }
        guard status == noErr, let s = name?.takeRetainedValue() else { return nil }
        return s as String
    }

    /// `kAudioDevicePropertyPreferredChannelsForStereo` for `scope` as 0-based channel indices, read live
    /// from the HAL (T20). Falls back to `[0, 1]` when the device does not publish it (or `[0]` for a
    /// mono scope).
    public func preferredStereoChannels(scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeOutput) -> [Int] {
        let count = scope == kAudioObjectPropertyScopeInput ? inputChannels : outputChannels
        let fallback = count >= 2 ? [0, 1] : [0]
        var addr = HAL.address(kAudioDevicePropertyPreferredChannelsForStereo, scope)
        var pair: (UInt32, UInt32) = (0, 0)
        var size = UInt32(MemoryLayout<(UInt32, UInt32)>.size)
        guard AudioObjectHasProperty(id, &addr),
              AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &pair) == noErr,
              pair.0 >= 1, pair.1 >= 1 else { return fallback }
        return [Int(pair.0) - 1, Int(pair.1) - 1]
    }

    /// Preferred stereo output channels (0-based), read live. See `preferredStereoChannels(scope:)`.
    public var preferredStereoChannels: [Int] { preferredStereoChannels(scope: kAudioObjectPropertyScopeOutput) }

    /// PID of the process holding this device in hog (exclusive) mode, read live from
    /// `kAudioDevicePropertyHogMode`; nil when nobody hogs it (T20). Hogged devices can't be tapped
    /// or shared, so the engine should report this rather than fail silently.
    public var hogModeOwnerPID: pid_t? {
        guard let pid = try? HAL.get(id, HAL.address(kAudioDevicePropertyHogMode), initial: pid_t(-1)), pid > 0 else {
            return nil
        }
        return pid
    }

    /// Reported latencies for one direction of this device, in frames at the nominal rate.
    public struct Latency: Sendable, Hashable, Codable {
        /// `kAudioDevicePropertyLatency` (converter/driver latency).
        public var device: Int
        /// `kAudioDevicePropertySafetyOffset`.
        public var safetyOffset: Int
        /// `kAudioStreamPropertyLatency` of the first stream in the scope.
        public var stream: Int
        /// `kAudioDevicePropertyBufferFrameSize` (one IO cycle).
        public var bufferFrames: Int
        /// device + safetyOffset + stream: the total the HAL tells you to compensate (excluding the IO buffer).
        public var total: Int { device + safetyOffset + stream }

        public init(device: Int, safetyOffset: Int, stream: Int, bufferFrames: Int) {
            self.device = device; self.safetyOffset = safetyOffset; self.stream = stream; self.bufferFrames = bufferFrames
        }
    }

    /// Read the HAL's reported latency figures for the input or output side.
    public func latency(input: Bool) -> Latency {
        let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
        func u32(_ sel: AudioObjectPropertySelector, _ obj: AudioObjectID, _ sc: AudioObjectPropertyScope) -> Int {
            Int((try? HAL.get(obj, HAL.address(sel, sc), initial: UInt32(0))) ?? 0)
        }
        let streams = (try? HAL.getArray(id, HAL.address(kAudioDevicePropertyStreams, scope), of: AudioObjectID.self)) ?? []
        let streamLat = streams.first.map { u32(kAudioStreamPropertyLatency, $0, kAudioObjectPropertyScopeGlobal) } ?? 0
        return Latency(device: u32(kAudioDevicePropertyLatency, id, scope),
                       safetyOffset: u32(kAudioDevicePropertySafetyOffset, id, scope),
                       stream: streamLat,
                       bufferFrames: u32(kAudioDevicePropertyBufferFrameSize, id, kAudioObjectPropertyScopeGlobal))
    }
}
