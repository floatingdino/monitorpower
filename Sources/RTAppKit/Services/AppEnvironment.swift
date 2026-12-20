import Foundation
import RTAudio
import RTProfile

/// Every external dependency of the app in one value, so tests can swap all of them.
public struct AppEnvironment: @unchecked Sendable {
    public var paths: AppPaths
    public var flags: AppLaunchFlags
    public var engine: EngineControlling
    public var devices: AudioDeviceProviding
    public var audio: MeasurementAudioRunning
    public var permissions: PermissionProviding
    public var trash: FileTrashing
    public var loginItem: LoginItemControlling
    public var urlOpener: URLOpening
    /// Network seam of the AutoEq catalog.
    public var autoEqTransport: AutoEqTransport
    public var now: @Sendable () -> Date
    /// Effects, sidetone, processed mic, default-input switch, live input meter (T22).
    public var host: HostServices
    /// Coverage probe for the "what isn't corrected" line (T42); nil = `LiveCoverageProbe` (read-only HAL access).
    public var coverage: CoverageProbing? = nil
    /// Announces the app to the audio driver so its virtual devices exist only while the app runs (T64);
    /// nil = never announce (tests, safe mode).
    public var virtualDevices: (any VirtualDevicePresenceControlling)? = nil

    public init(paths: AppPaths, flags: AppLaunchFlags, engine: EngineControlling, devices: AudioDeviceProviding,
                audio: MeasurementAudioRunning, permissions: PermissionProviding, trash: FileTrashing,
                loginItem: LoginItemControlling, urlOpener: URLOpening, autoEqTransport: AutoEqTransport,
                now: @escaping @Sendable () -> Date = { Date() }, host: HostServices = .inert()) {
        self.paths = paths; self.flags = flags; self.engine = engine; self.devices = devices; self.audio = audio
        self.permissions = permissions; self.trash = trash; self.loginItem = loginItem; self.urlOpener = urlOpener
        self.autoEqTransport = autoEqTransport; self.now = now; self.host = host
    }

    public var safeMode: Bool { flags.safeMode }

    /// The production environment. In safe mode (`RT_APP_SAFE_MODE=1`) the engine, audio runner,
    /// permission requests and every host service (effects loading, sidetone, processed mic, default-input
    /// switch, input meter) are replaced by inert versions *here*, so no code path can reach them.
    public static func live(environment env: [String: String] = ProcessInfo.processInfo.environment) -> AppEnvironment {
        let flags = AppLaunchFlags.from(environment: env)
        // Data saved before the rename from MonitorPower moves over once, on a normal launch only.
        if !flags.safeMode, (env["RT_APP_SUPPORT_DIR"] ?? "").isEmpty {
            ProfileStore.migrateLegacyDirectoryIfNeeded()
        }
        let paths = AppPaths.live(environment: env)
        var e = AppEnvironment(
            paths: paths, flags: flags,
            engine: flags.safeMode ? InertEngine() : LiveCorrectionEngine(),
            devices: LiveDeviceProvider(),
            audio: flags.safeMode ? RefusingAudioRunner() : LiveAudioRunner(),
            permissions: flags.safeMode ? NonPromptingPermissions() : LivePermissions(),
            trash: SystemTrash(),
            loginItem: LoginItemController(allowRegistration: flags.allowLoginItemRegistration && !flags.safeMode),
            urlOpener: WorkspaceURLOpener(),
            autoEqTransport: URLSessionAutoEqTransport(),
            host: flags.safeMode ? .inert() : .live())
        if !flags.safeMode { e.virtualDevices = VirtualDevicePresence.shared }
        return e
    }
}
