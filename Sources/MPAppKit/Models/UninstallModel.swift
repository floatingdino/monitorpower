import AppKit
import CoreAudio
import Foundation
import MPAudio
import MPProfile
import Observation
import ServiceManagement

// T62: the in-app uninstall path. MonitorPower can install an audio driver (a HAL plug-in in
// /Library/Audio/Plug-Ins/HAL), so it must also be able to take it — and everything else it leaves on the Mac —
// away again. Nothing here runs without the explicit "Uninstall" click in `UninstallSheet`; every side effect goes
// through `UninstallSystem` so tests use fakes; safe mode (`MP_APP_SAFE_MODE=1`) is always a dry run.

// MARK: - Constants

/// Fixed facts about what MonitorPower installs. Mirrors `Driver/install.sh` / `Driver/uninstall.sh`.
public enum UninstallConstants {
    /// The app's bundle identifier (`scripts/bundle.sh` `BUNDLE_ID`), used for permissions and preferences.
    public static let appBundleID = "com.monitorpower.app"
    /// The driver bundle's `CFBundleIdentifier` (`Driver/Info.plist.in`).
    public static let driverBundleID = "com.monitorpower.driver"
    public static let driverBundleName = "MonitorPowerDevice.driver"
    public static let halDirectory = "/Library/Audio/Plug-Ins/HAL"
    /// `/Library/Audio/Plug-Ins/HAL/MonitorPowerDevice.driver`.
    public static var driverURL: URL { URL(fileURLWithPath: halDirectory).appendingPathComponent(driverBundleName, isDirectory: true) }
    /// Leftover staging copy of an interrupted `install.sh`.
    public static var driverStagingURL: URL { URL(fileURLWithPath: halDirectory).appendingPathComponent(".\(driverBundleName).new", isDirectory: true) }

    /// Exact commands that clear MonitorPower's privacy permissions. `All` covers both Microphone and System Audio
    /// Recording (TCC service `AudioCapture`); the two per-service lines are the narrower equivalents.
    public static func permissionResetCommands(bundleID: String = appBundleID) -> [String] {
        ["tccutil reset All \(bundleID)",
         "tccutil reset Microphone \(bundleID)",
         "tccutil reset AudioCapture \(bundleID)"]
    }

    /// Shows whether the driver's devices are still known to Core Audio (no output = gone).
    public static let verifyCommand = "system_profiler SPAudioDataType | grep -i 'MonitorPower'"

    /// The one command that runs as root, through the standard macOS administrator prompt. It is a constant: no
    /// path, name or user input is interpolated into it. It does what `Driver/uninstall.sh` does:
    /// 1. refuses symbolic links and any bundle whose identifier is not `com.monitorpower.driver`;
    /// 2. moves `MonitorPowerDevice.driver` (and a leftover `.MonitorPowerDevice.driver.new`) from
    ///    /Library/Audio/Plug-Ins/HAL to the logged-in user's Trash (recoverable), owned by that user;
    /// 3. restarts Core Audio with `killall coreaudiod` (Apple's documented way since macOS 14.4; launchd relaunches
    ///    it) and waits up to 10 s for the new process.
    /// It prints `MP-…` marker lines that `DriverRemovalOutcome.parse` reads, and exits 0 after an `MP-ERROR` too:
    /// `do shell script` drops stdout when the exit status is non-zero. Idempotent: prints `MP-NOTHING` and changes
    /// nothing if the driver is not there.
    public static let privilegedDriverRemovalScript = """
    PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
    H=/Library/Audio/Plug-Ins/HAL
    D="$H/MonitorPowerDevice.driver"
    S="$H/.MonitorPowerDevice.driver.new"
    if [ -L "$D" ] || [ -L "$S" ]; then echo 'MP-ERROR symbolic link in place of the driver; nothing was changed'; exit 0; fi
    if [ ! -e "$D" ] && [ ! -e "$S" ]; then echo 'MP-NOTHING'; exit 0; fi
    if [ -e "$D" ]; then
      I=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$D/Contents/Info.plist" 2>/dev/null || true)
      if [ "$I" != 'com.monitorpower.driver' ]; then echo "MP-ERROR unexpected bundle identifier '$I'; nothing was changed"; exit 0; fi
    fi
    U=$(stat -f %Su /dev/console)
    UH=$(dscl . -read "/Users/$U" NFSHomeDirectory 2>/dev/null | awk '{print $2}')
    if [ -z "$U" ] || [ "$U" = root ] || [ -z "$UH" ] || [ ! -d "$UH" ]; then echo 'MP-ERROR could not find the Trash of the logged-in user; nothing was changed'; exit 0; fi
    T="$UH/.Trash"
    if [ ! -d "$T" ]; then mkdir -m 700 "$T" && chown "$U" "$T" || { echo 'MP-ERROR could not create the Trash folder; nothing was changed'; exit 0; }; fi
    N=$(date +%Y%m%d-%H%M%S)
    if [ -e "$D" ]; then
      mv "$D" "$T/MonitorPowerDevice.driver.$N" || { echo 'MP-ERROR could not move the driver to the Trash'; exit 0; }
      chown -R "$U" "$T/MonitorPowerDevice.driver.$N" || true
      echo "MP-REMOVED $T/MonitorPowerDevice.driver.$N"
    fi
    if [ -e "$S" ]; then
      mv "$S" "$T/MonitorPowerDevice.driver.new.$N" && chown -R "$U" "$T/MonitorPowerDevice.driver.new.$N" && echo 'MP-REMOVED-STAGING'
    fi
    O=$(pgrep -x coreaudiod || true)
    killall coreaudiod || true
    W=''
    i=0
    while [ $i -lt 50 ]; do
      sleep 0.2
      W=$(pgrep -x coreaudiod || true)
      if [ -n "$W" ] && [ "$W" != "$O" ]; then break; fi
      i=$((i+1))
    done
    if [ -n "$W" ] && [ "$W" != "$O" ]; then echo 'MP-RESTARTED'; else echo 'MP-NOT-RESTARTED'; fi
    exit 0
    """

    /// Text of the administrator prompt.
    public static let adminPromptText = "MonitorPower wants to remove its audio driver (MonitorPowerDevice.driver) and restart Core Audio."

    /// AppleScript string literal for `s` (backslashes and double quotes escaped). Only ever applied to the constants
    /// above.
    public static func appleScriptStringLiteral(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// The AppleScript handed to `/usr/bin/osascript -e` (as one argument; no shell in between).
    public static var privilegedAppleScript: String {
        "do shell script \(appleScriptStringLiteral(privilegedDriverRemovalScript)) with prompt \(appleScriptStringLiteral(adminPromptText)) with administrator privileges"
    }
}

// MARK: - Values

/// A device as the uninstall needs to see it.
public struct UninstallDevice: Equatable, Sendable {
    public var uid: String
    public var name: String
    public var hasInput: Bool
    public var hasOutput: Bool
    /// "builtIn", "usb", "virtual", "aggregate", …
    public var transport: String

    public init(uid: String, name: String, hasInput: Bool = false, hasOutput: Bool = false, transport: String = "usb") {
        self.uid = uid; self.name = name; self.hasInput = hasInput; self.hasOutput = hasOutput; self.transport = transport
    }

    public var isMonitorPower: Bool { MonitorPowerVirtualDevice.isVirtualDeviceUID(uid) }
}

/// The system default devices.
public struct UninstallDefaults: Equatable, Sendable {
    public var inputUID: String?
    public var outputUID: String?
    public var systemOutputUID: String?
    public init(inputUID: String? = nil, outputUID: String? = nil, systemOutputUID: String? = nil) {
        self.inputUID = inputUID; self.outputUID = outputUID; self.systemOutputUID = systemOutputUID
    }
}

/// Where MonitorPower keeps things on disk, grouped by the sheet's checkboxes.
public struct UninstallLocations: Equatable, Sendable {
    /// `~/Library/Application Support/MonitorPower` (or `MP_APP_SUPPORT_DIR`).
    public var support: URL
    /// Settings: `app-settings.json` (incl. hotkeys, processed-mic state), `input-strips.json`.
    public var settings: [URL]
    /// Caches: `~/Library/Caches/MonitorPower` (AutoEq, plug-in catalogue), or the AutoEq cache inside `support`.
    public var caches: [URL]
    /// Your calibration work: `Profiles/`, `assignments.json`, `Targets/`, `MicCalibrations/`.
    public var profiles: [URL]
    /// Measurement history: `History/`.
    public var measurements: [URL]
    /// `~/Library/Preferences/<bundle id>.plist` (window positions etc.), nil when the app has no bundle id.
    public var preferencesFile: URL?
    public var preferencesDomain: String?

    public init(support: URL, settings: [URL], caches: [URL], profiles: [URL], measurements: [URL],
                preferencesFile: URL? = nil, preferencesDomain: String? = nil) {
        self.support = support; self.settings = settings; self.caches = caches; self.profiles = profiles
        self.measurements = measurements; self.preferencesFile = preferencesFile; self.preferencesDomain = preferencesDomain
    }

    /// The layout for `paths` (see `AppPaths`). `userCaches` is `~/Library/Caches/MonitorPower` in production.
    public static func from(paths: AppPaths, userCaches: URL?, preferencesDirectory: URL?, bundleID: String?) -> UninstallLocations {
        let s = paths.support
        var caches: [URL] = []
        if let userCaches { caches.append(userCaches) }
        if !caches.contains(where: { isInside(paths.autoEqCache, $0) }) { caches.append(paths.autoEqCache) }
        let prefsFile = bundleID.flatMap { id in preferencesDirectory?.appendingPathComponent("\(id).plist") }
        return UninstallLocations(
            support: s,
            settings: [paths.settingsFile, paths.inputStripsFile],
            caches: caches,
            profiles: [s.appendingPathComponent("Profiles", isDirectory: true), s.appendingPathComponent("assignments.json"),
                       paths.targets, paths.micCalibrations],
            measurements: [s.appendingPathComponent("History", isDirectory: true)],
            preferencesFile: prefsFile, preferencesDomain: bundleID)
    }

    /// True when `child` is `parent` or inside it.
    static func isInside(_ child: URL, _ parent: URL) -> Bool {
        let c = child.standardizedFileURL.path, p = parent.standardizedFileURL.path
        return c == p || c.hasPrefix(p.hasSuffix("/") ? p : p + "/")
    }
}

/// What the uninstall found on this Mac.
public struct UninstallInventory: Equatable, Sendable {
    /// The bundle is in /Library/Audio/Plug-Ins/HAL.
    public var driverOnDisk: Bool
    /// Core Audio currently publishes "MonitorPower Mic".
    public var driverLoaded: Bool
    public var driverBytes: Int64?
    /// Existing items per group with their sizes.
    public var settings: [Item]
    public var caches: [Item]
    public var profiles: [Item]
    public var measurements: [Item]
    public var preferences: Item?
    public var loginItemEnabled: Bool
    public var defaults: UninstallDefaults

    public struct Item: Equatable, Sendable {
        public var url: URL
        public var bytes: Int64
        public init(url: URL, bytes: Int64) { self.url = url; self.bytes = bytes }
    }

    public var driverInstalled: Bool { driverOnDisk || driverLoaded }
    public var settingsBytes: Int64 { (settings + caches + [preferences].compactMap { $0 }).reduce(0) { $0 + $1.bytes } }
    public var userDataBytes: Int64 { (profiles + measurements).reduce(0) { $0 + $1.bytes } }
    public var hasSettings: Bool { !settings.isEmpty || !caches.isEmpty || preferences != nil || loginItemEnabled }
    public var hasUserData: Bool { !profiles.isEmpty || !measurements.isEmpty }
    /// A MonitorPower device is a system default right now.
    public var monitorPowerIsDefault: Bool {
        [defaults.inputUID, defaults.outputUID, defaults.systemOutputUID].contains { $0.map(MonitorPowerVirtualDevice.isVirtualDeviceUID) ?? false }
    }
}

/// The sheet's checkboxes.
public struct UninstallOptions: Equatable, Sendable {
    public var removeDriver: Bool
    public var removeSettings: Bool
    /// Moves profiles and measurements to the Trash. Off by default: it is the user's calibration work.
    public var trashUserData: Bool

    public init(removeDriver: Bool, removeSettings: Bool = true, trashUserData: Bool = false) {
        self.removeDriver = removeDriver; self.removeSettings = removeSettings; self.trashUserData = trashUserData
    }

    /// Driver on when it is installed, settings on, profiles and measurements off.
    public static func defaults(for inv: UninstallInventory) -> UninstallOptions {
        UninstallOptions(removeDriver: inv.driverInstalled, removeSettings: true, trashUserData: false)
    }

    public var isEmpty: Bool { !removeDriver && !removeSettings && !trashUserData }
}

/// Where a default device should go before the driver disappears.
public enum DefaultRestoreDecision: Equatable, Sendable {
    /// The default is not a MonitorPower device.
    case notNeeded
    case switchTo(UninstallDevice, remembered: Bool)
    /// Nothing else to switch to (macOS picks a device itself once the driver is gone).
    case noCandidate
}

/// Result of the privileged driver removal.
public enum DriverRemovalOutcome: Equatable, Sendable {
    case removed(trashedAt: String?, coreAudioRestarted: Bool)
    case notInstalled
    /// The user cancelled the administrator prompt.
    case cancelled
    case failed(String)

    /// Reads the output of `osascript` running `UninstallConstants.privilegedAppleScript`.
    public static func parse(exitCode: Int32, stdout: String, stderr: String) -> DriverRemovalOutcome {
        if stderr.contains("(-128)") || stderr.localizedCaseInsensitiveContains("User canceled") { return .cancelled }
        let lines = stdout.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespaces) }
        if let e = lines.first(where: { $0.hasPrefix("MP-ERROR") }) {
            return .failed(String(e.dropFirst("MP-ERROR".count)).trimmingCharacters(in: .whitespaces).capitalizedFirst)
        }
        guard exitCode == 0 else {
            let msg = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(msg.isEmpty ? "The removal command failed (exit code \(exitCode))." : msg)
        }
        if lines.contains("MP-NOTHING") { return .notInstalled }
        let removed = lines.first(where: { $0.hasPrefix("MP-REMOVED ") }).map { String($0.dropFirst("MP-REMOVED ".count)) }
        guard removed != nil || lines.contains("MP-REMOVED-STAGING") else {
            return .failed("The removal command finished without confirming that the driver was removed.")
        }
        return .removed(trashedAt: removed, coreAudioRestarted: lines.contains("MP-RESTARTED"))
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

/// One step of the uninstall, in the order it runs.
public enum UninstallStep: Equatable, Sendable {
    case stopAudio
    case restoreDefaultInput(UninstallDevice?)
    case restoreDefaultOutput(UninstallDevice?)
    case removeDriver
    case unregisterLoginItem
    case trash(URL, group: Group)
    case resetPreferences(domain: String)
    /// The (then nearly empty) support folder, when both data groups were chosen.
    case trashSupportFolder(URL)

    public enum Group: String, Equatable, Sendable { case settings, caches, profiles, measurements }

    /// "Caches/MonitorPower", "MonitorPower/app-settings.json": the folder plus the name, so same-named items differ.
    public static func shortName(_ u: URL) -> String {
        "\(u.deletingLastPathComponent().lastPathComponent)/\(u.lastPathComponent)"
    }

    public var title: String {
        switch self {
        case .stopAudio: "Stop correction, input effects and the processed mic"
        case .restoreDefaultInput(let d): d.map { "Switch the default input to “\($0.name)”" } ?? "Switch the default input away from MonitorPower Mic"
        case .restoreDefaultOutput(let d): d.map { "Switch the default output to “\($0.name)”" } ?? "Switch the default output away from MonitorPower Output"
        case .removeDriver: "Remove the audio driver (administrator password) and restart Core Audio"
        case .unregisterLoginItem: "Turn off “Open MonitorPower at login”"
        case .trash(let u, _): "Move \(Self.shortName(u)) to the Trash"
        case .resetPreferences: "Reset MonitorPower’s preferences (window positions)"
        case .trashSupportFolder(let u): "Move the empty \(u.lastPathComponent) folder to the Trash"
        }
    }
}

/// How a step went.
public enum UninstallStepStatus: Equatable, Sendable {
    case done(String)
    /// Dry run (safe mode): what would have happened.
    case wouldDo
    case skipped(String)
    case cancelled(String)
    case failed(String)

    public var isProblem: Bool {
        switch self { case .failed, .cancelled: true; default: false }
    }
}

public struct UninstallStepResult: Equatable, Sendable, Identifiable {
    public var id: Int
    public var step: UninstallStep
    public var status: UninstallStepStatus
}

// MARK: - System seam

/// Every read and side effect of the uninstall. `LiveUninstallSystem` is the real one; tests use a fake.
@MainActor
public protocol UninstallSystem: AnyObject {
    var locations: UninstallLocations { get }
    var bundleID: String { get }
    // Reads (no side effects).
    func driverOnDisk() -> Bool
    func driverLoaded() -> Bool
    func driverBytes() -> Int64?
    /// Size in bytes of the file or folder at `url`; nil when it does not exist.
    func size(of url: URL) -> Int64?
    func devices() -> [UninstallDevice]
    func currentDefaults() -> UninstallDefaults
    /// The input that was the default before MonitorPower made "MonitorPower Mic" the default.
    func rememberedDefaultInputUID() -> String?
    func loginItemEnabled() -> Bool
    // Side effects (only called by `UninstallModel.run()` outside a dry run).
    func stopAudio() async
    func setDefaultInput(uid: String) throws
    /// Sets the default output and the system-sound output.
    func setDefaultOutput(uid: String) throws
    func removeDriver() async -> DriverRemovalOutcome
    /// Moves `url` to the Trash (never deletes).
    func trash(_ url: URL) throws
    func resetPreferences(domain: String) throws
    func unregisterLoginItem() throws
}

// MARK: - Model

/// The uninstall sheet's state: inventory → options → plan → run → results.
@MainActor
@Observable
public final class UninstallModel {
    @ObservationIgnored public let system: UninstallSystem
    /// Safe mode: every step is reported, nothing is executed.
    public let dryRun: Bool
    public private(set) var inventory: UninstallInventory?
    public var options = UninstallOptions(removeDriver: false)
    public private(set) var isRunning = false
    public private(set) var results: [UninstallStepResult] = []
    /// `run()` finished (the sheet shows results and the manual steps).
    public private(set) var finished = false

    public init(system: UninstallSystem, dryRun: Bool) {
        self.system = system
        self.dryRun = dryRun
    }

    /// Reads what is on the Mac and resets the checkboxes to their defaults.
    public func refresh() {
        let inv = Self.inventory(system)
        inventory = inv
        options = .defaults(for: inv)
        results = []
        finished = false
    }

    public static func inventory(_ s: UninstallSystem) -> UninstallInventory {
        func items(_ urls: [URL]) -> [UninstallInventory.Item] {
            urls.compactMap { u in s.size(of: u).map { .init(url: u, bytes: $0) } }
        }
        let loc = s.locations
        return UninstallInventory(
            driverOnDisk: s.driverOnDisk(), driverLoaded: s.driverLoaded(), driverBytes: s.driverBytes(),
            settings: items(loc.settings), caches: items(loc.caches), profiles: items(loc.profiles),
            measurements: items(loc.measurements),
            preferences: loc.preferencesFile.flatMap { u in s.size(of: u).map { .init(url: u, bytes: $0) } },
            loginItemEnabled: s.loginItemEnabled(), defaults: s.currentDefaults())
    }

    /// Where the default input goes: the remembered previous input if it is still there, else a built-in input,
    /// else any other physical input. Only when the current default is a MonitorPower device.
    public static func inputDecision(current: String?, remembered: String?, devices: [UninstallDevice]) -> DefaultRestoreDecision {
        guard let current, MonitorPowerVirtualDevice.isVirtualDeviceUID(current) else { return .notNeeded }
        let candidates = devices.filter { $0.hasInput && !$0.isMonitorPower && $0.uid != current }
        return decide(candidates: candidates, remembered: remembered)
    }

    /// Where the default output goes (nothing is remembered for outputs): a built-in output, else another physical one.
    public static func outputDecision(current: String?, devices: [UninstallDevice]) -> DefaultRestoreDecision {
        guard let current, MonitorPowerVirtualDevice.isVirtualDeviceUID(current) else { return .notNeeded }
        let candidates = devices.filter { $0.hasOutput && !$0.isMonitorPower && $0.uid != current }
        return decide(candidates: candidates, remembered: nil)
    }

    private static func decide(candidates: [UninstallDevice], remembered: String?) -> DefaultRestoreDecision {
        if let r = remembered, let d = candidates.first(where: { $0.uid == r }) { return .switchTo(d, remembered: true) }
        let physical = candidates.filter { !["virtual", "aggregate", "autoAggregate"].contains($0.transport) }
        if let d = physical.first(where: { $0.transport == "builtIn" }) ?? physical.first ?? candidates.first {
            return .switchTo(d, remembered: false)
        }
        return .noCandidate
    }

    /// The steps `options` lead to, in execution order.
    public static func plan(inventory inv: UninstallInventory, options o: UninstallOptions, locations loc: UninstallLocations,
                            devices: [UninstallDevice], rememberedInput: String?) -> [UninstallStep] {
        guard !o.isEmpty else { return [] }
        var steps: [UninstallStep] = [.stopAudio]
        if o.removeDriver && inv.driverInstalled {
            let defaults = inv.defaults
            switch inputDecision(current: defaults.inputUID, remembered: rememberedInput, devices: devices) {
            case .notNeeded: break
            case .switchTo(let d, _): steps.append(.restoreDefaultInput(d))
            case .noCandidate: steps.append(.restoreDefaultInput(nil))
            }
            let outCurrent = [defaults.outputUID, defaults.systemOutputUID].compactMap { $0 }
                .first(where: MonitorPowerVirtualDevice.isVirtualDeviceUID)
            switch outputDecision(current: outCurrent, devices: devices) {
            case .notNeeded: break
            case .switchTo(let d, _): steps.append(.restoreDefaultOutput(d))
            case .noCandidate: steps.append(.restoreDefaultOutput(nil))
            }
            steps.append(.removeDriver)
        }
        if o.removeSettings {
            if inv.loginItemEnabled { steps.append(.unregisterLoginItem) }
            steps += inv.settings.map { .trash($0.url, group: .settings) }
            steps += inv.caches.map { .trash($0.url, group: .caches) }
            if let domain = loc.preferencesDomain, inv.preferences != nil { steps.append(.resetPreferences(domain: domain)) }
        }
        if o.trashUserData {
            steps += inv.profiles.map { .trash($0.url, group: .profiles) }
            steps += inv.measurements.map { .trash($0.url, group: .measurements) }
        }
        if o.removeSettings && o.trashUserData { steps.append(.trashSupportFolder(loc.support)) }
        return steps.count == 1 ? [] : steps   // stopping audio alone is not an uninstall
    }

    /// The plan for the current inventory and options.
    public var plannedSteps: [UninstallStep] {
        guard let inv = inventory else { return [] }
        return Self.plan(inventory: inv, options: options, locations: system.locations, devices: system.devices(),
                         rememberedInput: system.rememberedDefaultInputUID())
    }

    public var canRun: Bool { inventory != nil && !isRunning && !finished && !plannedSteps.isEmpty }

    /// Runs the plan. Called only from the sheet's Uninstall button (the explicit confirmation). In a dry run no
    /// side-effecting method of `system` is called. If the administrator prompt is cancelled or the driver removal
    /// fails, nothing after it runs.
    public func run() async {
        guard canRun else { return }
        isRunning = true
        defer { isRunning = false; finished = true }
        let steps = plannedSteps
        results = []
        var haltReason: String?
        for (i, step) in steps.enumerated() {
            let status: UninstallStepStatus
            if let haltReason {
                status = .skipped(haltReason)
            } else if dryRun {
                status = .wouldDo
            } else {
                status = await execute(step)
                if step == .removeDriver {
                    if case .cancelled = status { haltReason = "Not done: the password prompt was cancelled." }
                    if case .failed = status { haltReason = "Not done because the driver could not be removed." }
                }
            }
            results.append(UninstallStepResult(id: i, step: step, status: status))
        }
    }

    private func execute(_ step: UninstallStep) async -> UninstallStepStatus {
        let s = system
        switch step {
        case .stopAudio:
            await s.stopAudio()
            return .done("Stopped. Audio plays uncorrected.")
        case .restoreDefaultInput(let d):
            // Re-read: stopping the processed mic may already have put the previous input back.
            guard let cur = s.currentDefaults().inputUID, MonitorPowerVirtualDevice.isVirtualDeviceUID(cur) else {
                return .done("The default input is no longer a MonitorPower device.")
            }
            guard let d else { return .failed("No other input found. macOS picks one once the driver is gone; check System Settings → Sound.") }
            do { try s.setDefaultInput(uid: d.uid); return .done("Default input: \(d.name).") }
            catch { return .failed("Couldn't switch the default input (\(error.localizedDescription)). macOS picks another once the driver is gone.") }
        case .restoreDefaultOutput(let d):
            let cur = s.currentDefaults()
            guard [cur.outputUID, cur.systemOutputUID].contains(where: { $0.map(MonitorPowerVirtualDevice.isVirtualDeviceUID) ?? false }) else {
                return .done("The default output is no longer a MonitorPower device.")
            }
            guard let d else { return .failed("No other output found. macOS picks one once the driver is gone; check System Settings → Sound.") }
            do { try s.setDefaultOutput(uid: d.uid); return .done("Default output: \(d.name).") }
            catch { return .failed("Couldn't switch the default output (\(error.localizedDescription)). macOS picks another once the driver is gone.") }
        case .removeDriver:
            switch await s.removeDriver() {
            case .removed(let at, let restarted):
                let where_ = at.map { " It is in your Trash (\(URL(fileURLWithPath: $0).lastPathComponent))." } ?? ""
                return .done("Driver removed.\(where_)" + (restarted ? " Core Audio restarted." : " Core Audio did not visibly restart: restart the Mac to be sure the driver is unloaded."))
            case .notInstalled: return .done("The driver was already gone.")
            case .cancelled: return .cancelled("You cancelled the password prompt. The driver is still installed.")
            case .failed(let m): return .failed("The driver was not removed: \(m)")
            }
        case .unregisterLoginItem:
            do { try s.unregisterLoginItem(); return .done("MonitorPower no longer opens at login.") }
            catch { return .failed("Couldn't turn off the login item (\(error.localizedDescription)). Remove it in System Settings → General → Login Items.") }
        case .trash(let u, _):
            do { try s.trash(u); return .done("In the Trash.") }
            catch { return .failed("Couldn't move it to the Trash: \(error.localizedDescription)") }
        case .resetPreferences(let domain):
            do { try s.resetPreferences(domain: domain); return .done("Reset.") }
            catch { return .failed("Couldn't reset preferences: \(error.localizedDescription)") }
        case .trashSupportFolder(let u):
            guard s.size(of: u) != nil else { return .done("Already gone.") }
            do { try s.trash(u); return .done("In the Trash.") }
            catch { return .failed("Couldn't move it to the Trash: \(error.localizedDescription)") }
        }
    }

    /// The driver step was cancelled or failed, so the later steps did not run.
    public var halted: Bool {
        results.contains { r in
            guard r.step == .removeDriver else { return false }
            if case .cancelled = r.status { return true }
            if case .failed = r.status { return true }
            return false
        }
    }

    /// Overall outcome line for the results.
    public var summary: String {
        if dryRun { return "Dry run (safe mode): nothing was changed. This is what Uninstall would do." }
        if results.contains(where: { if case .cancelled = $0.status { true } else { false } }) {
            return "You cancelled the password prompt. The audio driver is still installed and nothing after that step was changed."
        }
        if results.contains(where: { $0.status.isProblem }) { return "Some steps did not work. See below; the README's Uninstalling section has the manual route." }
        return "Done. Finish with the steps below."
    }

    public var permissionResetCommands: [String] { UninstallConstants.permissionResetCommands(bundleID: system.bundleID) }
}

// MARK: - Sizes

enum FileSizes {
    /// Allocated size of a file, or the sum over a folder's contents; nil when nothing is at `url`.
    static func bytes(at url: URL, fileManager fm: FileManager = .default) -> Int64? {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey]
        func size(_ u: URL) -> Int64 {
            guard let v = try? u.resourceValues(forKeys: Set(keys)) else { return 0 }
            return Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? v.fileSize ?? 0)
        }
        guard isDir.boolValue else { return size(url) }
        var total: Int64 = 0
        if let e = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) {
            for case let u as URL in e where (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { total += size(u) }
        }
        return total
    }

    static func format(_ bytes: Int64) -> String {
        bytes == 0 ? "empty" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - Live system

/// The real Mac. Reads freely; every side effect refuses in safe mode (the model never calls them in a dry run
/// either). The driver goes through one administrator prompt (`UninstallConstants.privilegedAppleScript`).
@MainActor
public final class LiveUninstallSystem: UninstallSystem {
    public let app: AppModel
    public let locations: UninstallLocations
    public let bundleID: String

    public init(app: AppModel, bundle: Bundle = .main) {
        self.app = app
        let fm = FileManager.default
        let paths = app.environment.paths
        // With MP_APP_SUPPORT_DIR (scratch/safe-mode launches, tests) the real ~/Library folders are not ours to list.
        let overridden = paths.support.standardizedFileURL != ProfileStore.defaultDirectory.standardizedFileURL
        let userCaches = overridden ? nil : fm.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MonitorPower", isDirectory: true)
        let prefsDir = overridden ? nil : fm.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Preferences", isDirectory: true)
        let id = bundle.bundleIdentifier
        bundleID = id ?? UninstallConstants.appBundleID
        locations = .from(paths: paths, userCaches: userCaches, preferencesDirectory: prefsDir, bundleID: id)
    }

    private var safeMode: Bool { app.safeMode }

    public func driverOnDisk() -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: UninstallConstants.driverURL.path) || fm.fileExists(atPath: UninstallConstants.driverStagingURL.path)
    }
    public func driverLoaded() -> Bool { MonitorPowerVirtualDevice.isInstalled }
    public func driverBytes() -> Int64? { FileSizes.bytes(at: UninstallConstants.driverURL) }
    public func size(of url: URL) -> Int64? { FileSizes.bytes(at: url) }

    public func devices() -> [UninstallDevice] {
        ((try? AudioDevice.all()) ?? []).map {
            UninstallDevice(uid: $0.uid, name: $0.name, hasInput: $0.hasInput, hasOutput: $0.hasOutput, transport: $0.transportType.uninstallName)
        }
    }

    public func currentDefaults() -> UninstallDefaults {
        UninstallDefaults(inputUID: AudioDevice.defaultInput()?.uid, outputUID: AudioDevice.defaultOutput()?.uid,
                          systemOutputUID: AudioDevice.defaultSystemOutput()?.uid)
    }

    public func rememberedDefaultInputUID() -> String? { app.settings.settings.processedMic.previousDefaultInputUID }

    public func loginItemEnabled() -> Bool { SMAppService.mainApp.status == .enabled }

    public func stopAudio() async {
        guard !safeMode else { return }
        app.processedMic.stop()   // restores the remembered default input first
        app.sidetone.stop()
        app.environment.host.inputFX.stopAll()
        await app.setEngineEnabled(false)
    }

    public func setDefaultInput(uid: String) throws {
        guard !safeMode else { throw WizardRefusal.safeMode }
        try Self.setDefault(kAudioHardwarePropertyDefaultInputDevice, uid: uid)
    }

    public func setDefaultOutput(uid: String) throws {
        guard !safeMode else { throw WizardRefusal.safeMode }
        try Self.setDefault(kAudioHardwarePropertyDefaultOutputDevice, uid: uid)
        if let sys = AudioDevice.defaultSystemOutput()?.uid, MonitorPowerVirtualDevice.isVirtualDeviceUID(sys) {
            try Self.setDefault(kAudioHardwarePropertyDefaultSystemOutputDevice, uid: uid)
        }
    }

    private static func setDefault(_ selector: AudioObjectPropertySelector, uid: String) throws {
        guard let dev = AudioDevice.lookup(uid: uid) else { throw MPAudioError.deviceNotFound(uid: uid) }
        var id = dev.id
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let st = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                            UInt32(MemoryLayout<AudioObjectID>.size), &id)
        if st != noErr { throw MPAudioError.coreAudio(status: st, operation: "set default device") }
    }

    /// Runs `/usr/bin/osascript -e <constant script>` (no shell, no interpolation). macOS shows its standard
    /// administrator prompt; the password never passes through MonitorPower.
    public func removeDriver() async -> DriverRemovalOutcome {
        guard !safeMode else { return .failed("Safe mode: nothing was removed.") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", UninstallConstants.privilegedAppleScript]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        return await withCheckedContinuation { (c: CheckedContinuation<DriverRemovalOutcome, Never>) in
            p.terminationHandler = { proc in
                let o = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                c.resume(returning: DriverRemovalOutcome.parse(exitCode: proc.terminationStatus, stdout: o, stderr: e))
            }
            do { try p.run() } catch {
                p.terminationHandler = nil
                c.resume(returning: .failed("Couldn't start osascript: \(error.localizedDescription)"))
            }
        }
    }

    public func trash(_ url: URL) throws {
        guard !safeMode else { throw WizardRefusal.safeMode }
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    public func resetPreferences(domain: String) throws {
        guard !safeMode else { throw WizardRefusal.safeMode }
        UserDefaults.standard.removePersistentDomain(forName: domain)
    }

    public func unregisterLoginItem() throws {
        guard !safeMode else { throw WizardRefusal.safeMode }
        try SMAppService.mainApp.unregister()
    }
}

private extension AudioTransportType {
    var uninstallName: String {
        switch self {
        case .builtIn: "builtIn"
        case .virtual: "virtual"
        case .aggregate: "aggregate"
        case .autoAggregate: "autoAggregate"
        default: "other"
        }
    }
}
