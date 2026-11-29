import Foundation
import MPAudio

/// The facts about an output the safety policies decide on. Built from an `AudioDevice` snapshot, or by hand in
/// tests (the policies never touch Core Audio themselves).
public struct OutputDeviceTraits: Sendable, Equatable, Hashable {
    public var uid: String
    public var name: String
    public var manufacturer: String
    public var transport: AudioTransportType
    /// Name of the selected output data source, e.g. "Headphones", "MacBook Pro Speakers" (nil when the device
    /// has no data-source control).
    public var dataSourceName: String?

    public init(uid: String, name: String, manufacturer: String = "", transport: AudioTransportType,
                dataSourceName: String? = nil) {
        self.uid = uid; self.name = name; self.manufacturer = manufacturer; self.transport = transport
        self.dataSourceName = dataSourceName
    }

    public init(_ d: AudioDevice) {
        self.init(uid: d.uid, name: d.name, manufacturer: d.manufacturer, transport: d.transportType,
                  dataSourceName: d.outputDataSourceName)
    }

    /// Transport `.virtual`: no direct acoustic path (but see ``LoudspeakerPolicy/loopsToLoudspeakerUIDs``).
    public var isVirtual: Bool { transport == .virtual }
}

/// UIDs of MonitorPower's own virtual devices (mirrors `Driver/src/DeviceConstants.hpp`, docs/driver.md). Kept
/// here as string constants so MPHost does not depend on the driver being installed.
public enum MonitorPowerDeviceUID {
    /// Visible virtual microphone (input) other apps record from.
    public static let mic = "com.monitorpower.device.mic"
    /// Hidden output we write the processed mic into; loops to ``mic``.
    public static let micFeed = "com.monitorpower.device.mic.feed"
    /// Visible virtual output (fallback route); its audio is EQ'd and played on the user's real speakers.
    public static let output = "com.monitorpower.device.output"
    /// Hidden input that returns what apps played into ``output``.
    public static let outputReturn = "com.monitorpower.device.output.return"
}

/// Rule 1 (passthrough and sidetone): live input may only be rendered to a physical device when the caller says
/// so explicitly. Virtual devices are allowed (no acoustic path), except MonitorPower's own Output, which is
/// played on real speakers by the correction engine.
public struct PhysicalOutputGuard: Sendable, Equatable {
    public var allowPhysicalOutput: Bool

    public init(allowPhysicalOutput: Bool = false) { self.allowPhysicalOutput = allowPhysicalOutput }

    public enum Verdict: Sendable, Equatable {
        case allowed
        case refused(String)
        public var isAllowed: Bool { self == .allowed }
    }

    public func evaluate(_ t: OutputDeviceTraits) -> Verdict {
        if t.uid == MonitorPowerDeviceUID.output || t.uid == MonitorPowerDeviceUID.mic {
            return .refused("\(t.name) is routed to the loudspeakers (or is an input) — never a passthrough destination")
        }
        if t.transport == .aggregate || t.transport == .autoAggregate {
            return allowPhysicalOutput ? .allowed : .refused("\(t.name) is an aggregate that may contain physical outputs")
        }
        if t.isVirtual { return .allowed }
        return allowPhysicalOutput ? .allowed
            : .refused("\(t.name) is a physical output; set allowPhysicalOutput to render live input to it")
    }
}

/// Rule 2 (sidetone): a live microphone must not reach loudspeakers (acoustic feedback, and it is never what a
/// monitor is for). Classifies an output as headphones / loudspeakers / unknown from its transport, data source and
/// name, and refuses anything that is not positively headphones unless the user confirmed that output.
///
/// | Output | Verdict |
/// |---|---|
/// | built-in with a "Headphones" data source | allowed |
/// | built-in speakers (any other built-in data source) | refused — not overridable |
/// | HDMI / DisplayPort (display audio) / AirPlay | needs confirmation (monitors can have a headphone jack) |
/// | USB / Thunderbolt / FireWire / PCI / AVB interface with a "headphone" data source | allowed |
/// | … without one (e.g. Scarlett: monitors and headphones share outputs) | needs confirmation |
/// | Bluetooth with a headphone-like name (AirPods, Buds, WH-1000…, headset) | allowed |
/// | Bluetooth with a speaker-like name (speaker, HomePod, soundbar, Boom, …) | refused — not overridable |
/// | other Bluetooth | needs confirmation |
/// | virtual (e.g. test simulators, MonitorPower Mic Feed) | allowed (no acoustic path) |
/// | MonitorPower Output / known loop-to-speaker virtual devices | refused — not overridable |
/// | aggregate / unknown transport | needs confirmation |
///
/// A name that says "speaker" also refuses any otherwise-confirmable device. Confirmation is per device UID *and*
/// data source (a confirmed jack does not cover the same device's speaker data source).
public struct LoudspeakerPolicy: Sendable, Equatable {

    public enum Classification: String, Sendable, Equatable { case headphones, loudspeakers, unknown, noAcousticPath }

    public enum Verdict: Sendable, Equatable {
        case allowed(Classification, String)
        case needsConfirmation(String)
        case refused(String)
        public var isAllowed: Bool { if case .allowed = self { return true } else { return false } }
        public var reason: String {
            switch self { case let .allowed(_, r), let .needsConfirmation(r), let .refused(r): return r }
        }
    }

    /// A user's "yes, this output is headphones" (UI: "I'm using headphones on this output").
    public struct Confirmation: Sendable, Hashable, Codable {
        public var uid: String
        public var dataSourceName: String?
        public init(uid: String, dataSourceName: String?) { self.uid = uid; self.dataSourceName = dataSourceName }
        public init(_ t: OutputDeviceTraits) { self.init(uid: t.uid, dataSourceName: t.dataSourceName) }
    }

    /// Outputs the user confirmed as headphones.
    public var confirmedHeadphones: Set<Confirmation>
    /// Virtual devices known to be played on loudspeakers (always refused).
    public var loopsToLoudspeakerUIDs: Set<String>

    public init(confirmedHeadphones: Set<Confirmation> = [],
                loopsToLoudspeakerUIDs: Set<String> = [MonitorPowerDeviceUID.output]) {
        self.confirmedHeadphones = confirmedHeadphones
        self.loopsToLoudspeakerUIDs = loopsToLoudspeakerUIDs
    }

    static let headphoneWords = ["headphone", "headset", "earphone", "earbud", "airpods", "buds", "in-ear", "iem",
                                 "wh-1000", "wf-1000", "beats", "momentum", "quietcomfort", "qc35", "qc45", "bose nc"]
    static let speakerWords = ["speaker", "homepod", "soundbar", "sound bar", "boom", "soundlink", "jbl flip",
                               "jbl charge", "sonos", "tv", "monitor speakers"]

    static func contains(_ s: String?, _ words: [String]) -> Bool {
        guard let s = s?.lowercased() else { return false }
        return words.contains { s.contains($0) }
    }

    public func classify(_ t: OutputDeviceTraits) -> Classification {
        if loopsToLoudspeakerUIDs.contains(t.uid) { return .loudspeakers }
        if t.isVirtual { return .noAcousticPath }
        let source = t.dataSourceName
        if Self.contains(source, ["headphone", "headset"]) { return .headphones }
        if Self.contains(source, ["speaker"]) || Self.contains(t.name, Self.speakerWords) { return .loudspeakers }
        switch t.transport {
        case .builtIn:
            return .loudspeakers   // no headphone data source selected → the internal speakers
        case .bluetooth, .bluetoothLE:
            return Self.contains(t.name, Self.headphoneWords) ? .headphones : .unknown
        case .hdmi, .displayPort, .airPlay:
            return .loudspeakers
        default:
            return Self.contains(t.name, Self.headphoneWords) ? .headphones : .unknown
        }
    }

    public func evaluate(_ t: OutputDeviceTraits) -> Verdict {
        let c = classify(t)
        let confirmed = confirmedHeadphones.contains(Confirmation(t))
        switch c {
        case .headphones:
            return .allowed(.headphones, "\(t.name) (\(t.dataSourceName ?? t.transport.rawValue)) looks like headphones")
        case .noAcousticPath:
            return .allowed(.noAcousticPath, "\(t.name) is virtual (no acoustic path)")
        case .loudspeakers:
            // Positively identified speakers can never be confirmed away.
            let hardSpeaker = loopsToLoudspeakerUIDs.contains(t.uid)
                || Self.contains(t.dataSourceName, ["speaker"]) || Self.contains(t.name, Self.speakerWords)
                || (t.transport == .builtIn)
            if hardSpeaker {
                return .refused("\(t.name) (\(t.dataSourceName ?? t.transport.rawValue)) is a loudspeaker output")
            }
            // Display audio / HDMI / AirPlay: usually speakers, but a monitor's headphone jack is possible.
            return confirmed ? .allowed(.headphones, "\(t.name) confirmed as headphones by the user")
                : .needsConfirmation("\(t.name) (\(t.transport.rawValue)) usually drives speakers; confirm only if headphones are plugged into it")
        case .unknown:
            return confirmed ? .allowed(.headphones, "\(t.name) confirmed as headphones by the user")
                : .needsConfirmation("\(t.name) has no headphone data source; confirm that you are listening on headphones (and that no speakers share these outputs)")
        }
    }
}
