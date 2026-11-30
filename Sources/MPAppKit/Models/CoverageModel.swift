import AppKit
import Foundation
import MPAudio
import Observation

/// The engine-side facts the coverage check needs, read from the app model.
public struct CoverageEngineState: Equatable, Sendable {
    /// Correction is wanted on (enabled, running, starting or waiting for a device).
    public var correctionOn: Bool
    /// Device the engine renders to (nil = follows the default output).
    public var correctedDeviceUID: String?
    public var correctedDeviceName: String?

    public init(correctionOn: Bool, correctedDeviceUID: String? = nil, correctedDeviceName: String? = nil) {
        self.correctionOn = correctionOn; self.correctedDeviceUID = correctedDeviceUID; self.correctedDeviceName = correctedDeviceName
    }
}

/// One row of the coverage list: an app (or the output itself) with a one-line reason and fix.
public struct CoverageItem: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case hogMode, otherDevice, unsupportedOutput, excluded, redirected, device }
    /// "pid:<n>" for apps, "device:<uid>" for output problems.
    public var id: String
    public var pid: Int32?
    public var bundleID: String
    public var appName: String
    public var kind: Kind
    public var reason: String
    public var fix: String
    /// False for redirected apps (expected to be corrected, just on another device).
    public var isUncorrected: Bool
}

/// Coverage indicator (T42): "All audio corrected" / "2 apps not corrected", and what to do about each.
///
/// Observes the probe only while `setVisible(true)` (the menu is open) and correction is on; otherwise it does no
/// work. Classification is MPAudio's pure `AudioCoverage.classify`. The product engine uses a global tap with no
/// exclusion list, so the cases that can show up today are hog mode, an aggregate/Multi-Output default output and
/// apps pinned to another device (listed as a note: expected to be captured and moved, unverified live — T16).
@MainActor
@Observable
public final class CoverageModel {
    public private(set) var report: AudioCoverage.Report?
    /// Uncorrected apps and output problems, in display order.
    public private(set) var items: [CoverageItem] = []
    /// Apps expected to be corrected but moved from the device they chose (informational).
    public private(set) var notes: [CoverageItem] = []
    public private(set) var engineState: CoverageEngineState
    public private(set) var isVisible = false
    /// Snapshots taken (tests/diagnostics).
    public private(set) var refreshCount = 0

    @ObservationIgnored public let probe: CoverageProbing
    @ObservationIgnored private let stateProvider: @MainActor () -> CoverageEngineState
    @ObservationIgnored private let tapScope: AudioCoverage.TapScope
    @ObservationIgnored private let ignoredPIDs: Set<pid_t>
    @ObservationIgnored private let excludedPIDs: Set<pid_t>
    @ObservationIgnored private var observeTask: Task<Void, Never>?

    /// - Parameters:
    ///   - state: read on every refresh (the app model's engine status / current output).
    ///   - tapScope: `.allProcesses` for the product engine (`.global` tap).
    ///   - excludedPIDs: the engine's tap exclusion list (empty in the product).
    public init(probe: CoverageProbing, tapScope: AudioCoverage.TapScope = .allProcesses,
                excludedPIDs: Set<pid_t> = [], ignoredPIDs: Set<pid_t> = [ProcessInfo.processInfo.processIdentifier],
                state: @escaping @MainActor () -> CoverageEngineState) {
        self.probe = probe; self.tapScope = tapScope; self.excludedPIDs = excludedPIDs; self.ignoredPIDs = ignoredPIDs
        stateProvider = state
        engineState = state()
    }

    // MARK: Display

    /// Show the menu line at all.
    public var isApplicable: Bool { engineState.correctionOn }
    public var allCorrected: Bool { items.isEmpty }
    public var uncorrectedAppCount: Int { items.filter { $0.pid != nil }.count }

    /// "All audio corrected", "1 app not corrected", "2 apps not corrected", or "Output can't be corrected".
    public var headline: String {
        guard report != nil else { return "Checking what's corrected…" }
        let n = uncorrectedAppCount
        if n == 1 { return "1 app not corrected" }
        if n > 1 { return "\(n) apps not corrected" }
        return items.isEmpty ? "All audio corrected" : "Output can't be corrected"
    }

    public func icon(for item: CoverageItem) -> NSImage? {
        guard let pid = item.pid else { return nil }
        return probe.appIcon(pid: pid, bundleID: item.bundleID)
    }

    // MARK: Lifecycle

    /// The menu (or popover) became visible / hidden. Observation runs only while visible and correction is on.
    public func setVisible(_ visible: Bool) {
        isVisible = visible
        updateObservation()
    }

    /// Re-read the engine state (call when the engine status changes) and start/stop observing accordingly.
    public func engineStateChanged() {
        engineState = stateProvider()
        updateObservation()
    }

    private func updateObservation() {
        engineState = stateProvider()
        let want = isVisible && engineState.correctionOn
        if want, observeTask == nil {
            let probe = self.probe
            observeTask = Task { [weak self] in
                await self?.refresh()
                for await _ in probe.changes() {
                    guard let self, !Task.isCancelled else { return }
                    await self.refresh()
                }
            }
        } else if !want, let t = observeTask {
            t.cancel()
            observeTask = nil
            if !engineState.correctionOn { clear() }
        }
    }

    /// Stops observing (e.g. on app shutdown).
    public func stop() {
        observeTask?.cancel()
        observeTask = nil
    }

    private func clear() { report = nil; items = []; notes = [] }

    /// Takes one snapshot (off the main thread) and classifies it.
    public func refresh() async {
        engineState = stateProvider()
        guard engineState.correctionOn else { clear(); return }
        let probe = self.probe
        let snapshot = await Task.detached(priority: .utility) { probe.snapshot() }.value
        apply(snapshot)
    }

    /// Classifies `snapshot` against the current engine state (synchronous; used by `refresh` and previews).
    public func apply(_ snapshot: AudioCoverage.Snapshot) {
        refreshCount += 1
        let context = AudioCoverage.Context(correctedDeviceUID: engineState.correctedDeviceUID, tapScope: tapScope,
                                            excludedPIDs: excludedPIDs, ignoredPIDs: ignoredPIDs)
        let r = AudioCoverage.classify(snapshot, context: context)
        report = r
        let corrected = engineState.correctedDeviceName
            ?? (context.correctedDeviceUID ?? snapshot.defaultOutputUID).flatMap { snapshot.device(uid: $0)?.name }
            ?? "the corrected output"
        let rows = r.findings.map { Self.item($0, correctedName: corrected) }
        let hogOwners = Set(r.findings.compactMap { f -> pid_t? in if case .hogMode = f.reason { return f.pid }; return nil })
        let deviceRows = r.deviceProblems.compactMap { p -> CoverageItem? in
            if case let .correctedDeviceHogged(_, _, owner) = p, hogOwners.contains(owner) { return nil }   // already listed
            return Self.item(p, snapshot: snapshot)
        }
        items = deviceRows + rows.filter(\.isUncorrected)
        notes = rows.filter { !$0.isUncorrected }
    }

    // MARK: Text

    static func displayName(_ f: AudioCoverage.Finding) -> String {
        if let n = f.name, !n.isEmpty { return n }
        if !f.bundleID.isEmpty { return f.bundleID }
        return "Process \(f.pid)"
    }

    static func item(_ f: AudioCoverage.Finding, correctedName: String) -> CoverageItem {
        let name = displayName(f)
        let kind: CoverageItem.Kind, reason: String, fix: String
        switch f.reason {
        case let .hogMode(_, device):
            kind = .hogMode
            reason = "Has exclusive (hog mode) access to \(device), past the correction."
            fix = "Turn off exclusive or hog mode in \(name)'s audio settings, or quit it."
        case let .otherDevice(_, device):
            kind = .otherDevice
            reason = "Plays to \(device), which isn't corrected."
            fix = "Set \(name)'s output to the system default (\(correctedName))."
        case let .unsupportedOutput(_, device):
            kind = .unsupportedOutput
            reason = "Plays to \(device), a Multi-Output or aggregate device."
            fix = "Choose a real device in System Settings → Sound → Output."
        case .excluded:
            kind = .excluded
            reason = "Excluded from correction."
            fix = "Remove \(name) from the exclusion list."
        case let .redirected(_, from):
            kind = .redirected
            reason = "Sent to \(from); expected to play corrected on \(correctedName) instead (not yet verified)."
            fix = "If you hear it in both places, turn correction off and report it."
        }
        return CoverageItem(id: "pid:\(f.pid)", pid: f.pid, bundleID: f.bundleID, appName: name, kind: kind,
                            reason: reason, fix: fix, isUncorrected: f.isUncorrected)
    }

    static func item(_ p: AudioCoverage.DeviceProblem, snapshot: AudioCoverage.Snapshot) -> CoverageItem {
        switch p {
        case let .unsupportedDefaultOutput(uid, name):
            return CoverageItem(id: "device:\(uid)", pid: nil, bundleID: "", appName: name, kind: .device,
                                reason: "The default output is a Multi-Output or aggregate device; it can't be corrected.",
                                fix: "Choose a real device in System Settings → Sound → Output.", isUncorrected: true)
        case let .correctedDeviceHogged(uid, name, owner):
            let ownerName = NSRunningApplication(processIdentifier: owner)?.localizedName
                ?? snapshot.processes.first { $0.pid == owner }?.name ?? "process \(owner)"
            return CoverageItem(id: "device:\(uid)", pid: nil, bundleID: "", appName: name, kind: .device,
                                reason: "\(ownerName) has exclusive access to this device.",
                                fix: "Turn off exclusive or hog mode in \(ownerName), or quit it.", isUncorrected: true)
        }
    }
}

extension AppModel {
    /// What the coverage check needs from the engine: on/off intent, and the device being corrected (the engine's
    /// reported output while it has one, else the current default output).
    public var coverageEngineState: CoverageEngineState {
        let out = engineStatus.output ?? currentOutput
        return CoverageEngineState(correctionOn: engineEnabled || engineStatus.isActive,
                                   correctedDeviceUID: out?.uid, correctedDeviceName: out?.name)
    }

    /// A coverage model over this app's engine state. Probe: `probe`, else the environment's, else the live one
    /// (read-only HAL access).
    public func makeCoverageModel(probe: CoverageProbing? = nil) -> CoverageModel {
        CoverageModel(probe: probe ?? environment.coverage ?? LiveCoverageProbe()) { [weak self] in
            self?.coverageEngineState ?? CoverageEngineState(correctionOn: false)
        }
    }
}
