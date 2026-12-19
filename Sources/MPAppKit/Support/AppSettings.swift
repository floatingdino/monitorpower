import Foundation
import MPHost
import MPProfile

/// Small persisted app preferences (not profiles or assignments: those live in the `ProfileStore`).
public struct AppSettings: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int = AppSettings.currentSchemaVersion
    /// The user's last on/off choice for the correction engine. Off until they enable it once.
    public var engineEnabled: Bool = false
    /// The first-run explanation before the System Audio Recording prompt was acknowledged.
    public var introAcknowledged: Bool = false
    /// Launch-at-login preference (registration itself is gated, see `LoginItemControlling`).
    public var launchAtLogin: Bool = false
    /// Mic calibration file (its id in `MicCalLibrary`) remembered per input device UID.
    public var micCalibrationByInputUID: [String: String] = [:]
    /// Last devices used by the measurement wizard.
    public var lastMeasurementOutputUID: String?
    public var lastMeasurementInputUID: String?
    /// Sweep length used by the wizard, seconds.
    public var sweepDuration: Double = 6
    /// Back-to-back sweeps per measurement, synchronously averaged (T23, 1…8).
    public var sweepRepeats: Int = 1
    /// Mic calibrations (their `MicCalLibrary` ids) whose file stores the correction rather than the response (T23).
    public var invertedMicCalibrations: [String] = []
    /// Sidetone ("hear yourself") configuration (T22). `allowPhysicalOutput` is never persisted as true: the
    /// model sets it per start, only for an output the user confirmed.
    public var sidetone: Sidetone.Settings = Sidetone.Settings(gainDB: -20)
    /// Outputs the user confirmed as headphones for the sidetone (device UID + data source).
    public var sidetoneConfirmations: [LoudspeakerPolicy.Confirmation] = []
    /// Processed microphone for other apps (needs the T18 driver).
    public var processedMic = ProcessedMicSettings()
    /// The first-run setup assistant (T33) was shown once; it no longer opens by itself (menu: "Setup assistant…").
    public var setupAssistantSeen = false
    /// Global shortcuts (T36), keyed by `HotkeyAction.rawValue`. Empty until the user records one (no defaults).
    public var hotkeys: [String: KeyCombo] = [:]
    /// Bypass plays at the correction's loudness (T31; default). False = bit-transparent bypass.
    public var levelMatchedBypass = true
    /// Display smoothing of response plots (T40). Display only: never changes what is fitted or stored.
    public var plotSmoothing: DisplaySmoothing = .default
    /// The listener's "My hearing" layer (HL2; docs/hearing-support.md). nil = never set up. Applied by the render
    /// transform only (never stored in a profile, never exported). Lenient: an unreadable value decodes as nil.
    public var hearing: HearingSettings?

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? d.schemaVersion
        engineEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .engineEnabled)) ?? d.engineEnabled
        introAcknowledged = (try? c.decodeIfPresent(Bool.self, forKey: .introAcknowledged)) ?? d.introAcknowledged
        launchAtLogin = (try? c.decodeIfPresent(Bool.self, forKey: .launchAtLogin)) ?? d.launchAtLogin
        micCalibrationByInputUID = (try? c.decodeIfPresent([String: String].self, forKey: .micCalibrationByInputUID)) ?? [:]
        lastMeasurementOutputUID = try? c.decodeIfPresent(String.self, forKey: .lastMeasurementOutputUID)
        lastMeasurementInputUID = try? c.decodeIfPresent(String.self, forKey: .lastMeasurementInputUID)
        sweepDuration = (try? c.decodeIfPresent(Double.self, forKey: .sweepDuration)) ?? d.sweepDuration
        sweepRepeats = (try? c.decodeIfPresent(Int.self, forKey: .sweepRepeats)) ?? d.sweepRepeats
        invertedMicCalibrations = (try? c.decodeIfPresent([String].self, forKey: .invertedMicCalibrations)) ?? []
        sidetone = (try? c.decodeIfPresent(Sidetone.Settings.self, forKey: .sidetone)) ?? d.sidetone
        sidetone.allowPhysicalOutput = false
        sidetoneConfirmations = (try? c.decodeIfPresent([LoudspeakerPolicy.Confirmation].self, forKey: .sidetoneConfirmations)) ?? []
        processedMic = (try? c.decodeIfPresent(ProcessedMicSettings.self, forKey: .processedMic)) ?? d.processedMic
        setupAssistantSeen = (try? c.decodeIfPresent(Bool.self, forKey: .setupAssistantSeen)) ?? d.setupAssistantSeen
        hotkeys = (try? c.decodeIfPresent([String: KeyCombo].self, forKey: .hotkeys)) ?? [:]
        levelMatchedBypass = (try? c.decodeIfPresent(Bool.self, forKey: .levelMatchedBypass)) ?? d.levelMatchedBypass
        plotSmoothing = (try? c.decodeIfPresent(DisplaySmoothing.self, forKey: .plotSmoothing)) ?? d.plotSmoothing
        hearing = (try? c.decodeIfPresent(HearingSettings.self, forKey: .hearing)) ?? nil
    }
}

/// Settings of the processed-microphone route (physical mic → input plug-ins → "MonitorPower Mic").
public struct ProcessedMicSettings: Codable, Equatable, Sendable {
    /// The physical microphone (nil = not chosen yet).
    public var inputUID: String?
    /// 0-based input channels (1 or 2).
    public var inputChannels: [Int] = [0]
    /// Input plug-in chain (role `input`).
    public var chain: PluginChainState?
    /// The user turned the route on (restored at launch only when the driver is present; never in safe mode).
    public var enabled = false
    /// "MonitorPower Mic" was made the default input by us; `previousDefaultInputUID` is what to restore.
    public var madeDefault = false
    public var previousDefaultInputUID: String?

    public init() {}
}

/// Loads and atomically saves `AppSettings` as JSON. Main-actor confined (it is owned by `AppModel`).
@MainActor
public final class SettingsStore {
    public let url: URL
    /// Current settings. Mutate through ``update(_:)`` so changes are written.
    public private(set) var settings: AppSettings
    /// Set when the file existed but could not be read (defaults are used; the file is replaced on
    /// the next write).
    public private(set) var loadProblem: String?

    public init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url) {
            do {
                settings = try JSONDecoder().decode(AppSettings.self, from: data)
            } catch {
                settings = AppSettings()
                loadProblem = "Settings file unreadable (\(error.localizedDescription)); using defaults."
            }
        } else {
            settings = AppSettings()
        }
    }

    /// Applies `body` and writes the file if anything changed.
    @discardableResult
    public func update(_ body: (inout AppSettings) -> Void) -> AppSettings {
        var s = settings
        body(&s)
        guard s != settings else { return s }
        settings = s
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(s).write(to: url, options: .atomic)
        } catch {
            loadProblem = "Could not save settings: \(error.localizedDescription)"
        }
        return s
    }
}
