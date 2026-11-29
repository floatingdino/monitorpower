import Foundation
import MPProfile

/// Where the app keeps its files. Everything lives under one support directory so tests (and safe
/// mode) can point the whole app at a scratch folder.
///
/// Layout:
/// - `Profiles/`, `assignments.json` — the `ProfileStore`;
/// - `Targets/` — imported / custom target curves (`TargetCurve` JSON, one per file);
/// - `MicCalibrations/` — copies of imported microphone calibration files;
/// - `app-settings.json` — `AppSettings`.
public struct AppPaths: Sendable, Equatable {
    /// Root support directory (also the `ProfileStore` directory).
    public var support: URL
    /// AutoEq download cache.
    public var autoEqCache: URL

    public init(support: URL, autoEqCache: URL? = nil) {
        self.support = support
        self.autoEqCache = autoEqCache ?? support.appendingPathComponent("AutoEqCache", isDirectory: true)
    }

    public var targets: URL { support.appendingPathComponent("Targets", isDirectory: true) }
    public var micCalibrations: URL { support.appendingPathComponent("MicCalibrations", isDirectory: true) }
    public var settingsFile: URL { support.appendingPathComponent("app-settings.json") }

    /// Production paths: `~/Library/Application Support/MonitorPower/` (the `ProfileStore` default) and
    /// `~/Library/Caches/MonitorPower/AutoEq/`. `MP_APP_SUPPORT_DIR` overrides the support directory
    /// (and puts the AutoEq cache inside it), which is how safe-mode smoke launches stay out of the
    /// user's real data.
    public static func live(environment: [String: String] = ProcessInfo.processInfo.environment) -> AppPaths {
        if let override = environment["MP_APP_SUPPORT_DIR"], !override.isEmpty {
            let url = URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
            return AppPaths(support: url)
        }
        return AppPaths(support: ProfileStore.defaultDirectory, autoEqCache: AutoEqConfiguration.defaultCacheDirectory)
    }
}

/// Launch flags read from the environment.
public struct AppLaunchFlags: Sendable, Equatable {
    /// `MP_APP_SAFE_MODE=1`: the correction engine never starts, nothing is played or recorded, no
    /// permission is requested, and no login item is registered. Used for smoke launches with nobody
    /// at the speakers.
    public var safeMode: Bool
    /// `MP_ENABLE_LOGIN_ITEM=1`: allow the launch-at-login toggle to really register with
    /// `SMAppService` (additionally requires the app to run from /Applications).
    public var allowLoginItemRegistration: Bool

    public init(safeMode: Bool = false, allowLoginItemRegistration: Bool = false) {
        self.safeMode = safeMode
        self.allowLoginItemRegistration = allowLoginItemRegistration
    }

    public static func from(environment: [String: String] = ProcessInfo.processInfo.environment) -> AppLaunchFlags {
        func on(_ k: String) -> Bool {
            guard let v = environment[k]?.lowercased() else { return false }
            return ["1", "true", "yes", "on"].contains(v)
        }
        return AppLaunchFlags(safeMode: on("MP_APP_SAFE_MODE"), allowLoginItemRegistration: on("MP_ENABLE_LOGIN_ITEM"))
    }
}
