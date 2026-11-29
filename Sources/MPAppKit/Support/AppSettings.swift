import Foundation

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
    }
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
