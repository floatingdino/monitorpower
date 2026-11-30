import AppKit
import Foundation
import MPAudio
import MPEngine
import Observation

/// The engine-side facts the coverage check needs, read from the app model.
public struct CoverageEngineState: Equatable, Sendable {
    /// Correction is wanted on (enabled, running, starting or waiting for a device).
    public var correctionOn: Bool
    /// Device the engine renders to (nil = follows the default output).
    public var correctedDeviceUID: String?
    public var correctedDeviceName: String?
    /// The process tap running (`EngineStatus.tapKind`); nil while stopped or starting.
    public var tapKind: CorrectionEngine.TapKind?

    public init(correctionOn: Bool, correctedDeviceUID: String? = nil, correctedDeviceName: String? = nil,
                tapKind: CorrectionEngine.TapKind? = nil) {
        self.correctionOn = correctionOn; self.correctedDeviceUID = correctedDeviceUID; self.correctedDeviceName = correctedDeviceName
        self.tapKind = tapKind
    }

    /// What the running tap captures (T50).
    public var tapScope: AudioCoverage.TapScope { Self.tapScope(for: tapKind) }

    /// Device-stream and device-only taps capture only the corrected device (apps on other devices play there,
    /// uncorrected); the global and include-list mixdowns capture processes wherever they play. nil (not running yet)
    /// → the product's configured device-stream tap.
    public static func tapScope(for kind: CorrectionEngine.TapKind?) -> AudioCoverage.TapScope {
        switch kind {
        case nil, .outputDeviceStream, .outputDeviceOnly, .processesStream: return .correctedDeviceOnly
        case .global, .processesMixdown: return .allProcesses
        }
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
    /// Counts in the "N apps not corrected" headline. False for informational rows: apps left on another device
    /// (intended: only the chosen output is corrected) and apps moved to the corrected output (T50).
    public var isProblem: Bool = true
}

/// Coverage indicator (T42): "All audio corrected" / "2 apps not corrected", and what to do about each.
///
/// Observes the probe only while `setVisible(true)` (the menu is open) and correction is on; otherwise it does no
/// work. Classification is MPAudio's pure `AudioCoverage.classify`, with the tap scope taken from the engine status
/// on every refresh (T50): on the product's device-stream tap, apps pinned to another device are listed as a note
/// ("not corrected: playing to …") that does not count in the headline, since correcting only the chosen output is
/// intended; on the global fallback tap they are noted as moved to the corrected output (unverified live — T16).
/// Problems that count: hog mode, an aggregate/Multi-Output default output, exclusions (none in the product).
@MainActor
@Observable
public final class CoverageModel {
    public private(set) var report: AudioCoverage.Report?
    /// Uncorrected apps and output problems, in display order.
    public private(set) var items: [CoverageItem] = []
    /// Informational rows that don't count in the headline: apps left on another device (device-stream tap) or
    /// moved from the device they chose to the corrected one (global fallback tap).
    public private(set) var notes: [CoverageItem] = []
    /// The scope the last classification used.
    public private(set) var tapScope: AudioCoverage.TapScope = .correctedDeviceOnly
    public private(set) var engineState: CoverageEngineState
    public private(set) var isVisible = false
    /// Snapshots taken (tests/diagnostics).
    public private(set) var refreshCount = 0

    @ObservationIgnored public let probe: CoverageProbing
    @ObservationIgnored private let stateProvider: @MainActor () -> CoverageEngineState
    @ObservationIgnored private var lastSnapshot: AudioCoverage.Snapshot?
    @ObservationIgnored private let ignoredPIDs: Set<pid_t>
    @ObservationIgnored private let excludedPIDs: Set<pid_t>
    @ObservationIgnored private var observeTask: Task<Void, Never>?

    /// - Parameters:
    ///   - state: read on every refresh (the app model's engine status / current output / running tap kind).
    ///   - excludedPIDs: the engine's tap exclusion list (empty in the product).
    public init(probe: CoverageProbing, excludedPIDs: Set<pid_t> = [],
                ignoredPIDs: Set<pid_t> = [ProcessInfo.processInfo.processIdentifier],
                state: @escaping @MainActor () -> CoverageEngineState) {
        self.probe = probe; self.excludedPIDs = excludedPIDs; self.ignoredPIDs = ignoredPIDs
        stateProvider = state
        engineState = state()
        tapScope = engineState.tapScope
    }

    // MARK: Display

    /// Show the menu line at all.
    public var isApplicable: Bool { engineState.correctionOn }
    public var allCorrected: Bool { items.isEmpty }
    public var uncorrectedAppCount: Int { items.filter { $0.pid != nil }.count }

    /// "All audio corrected", "1 app not corrected", "2 apps not corrected", or "Output can't be corrected".
    /// Apps left on another device don't count; while any are listed the all-clear names the corrected output
    /// ("All audio on Speakers corrected") so it doesn't claim more than it does.
    public var headline: String {
        guard report != nil else { return "Checking what's corrected…" }
        let n = uncorrectedAppCount
        if n == 1 { return "1 app not corrected" }
        if n > 1 { return "\(n) apps not corrected" }
        if !items.isEmpty { return "Output can't be corrected" }
        if notes.contains(where: { $0.kind == .otherDevice }) { return "All audio on \(correctedName) corrected" }
        return "All audio corrected"
    }

    /// Title of the informational section of the list.
    public var notesTitle: String {
        tapScope == .allProcesses ? "Moved to the corrected output" : "Playing to other outputs (not corrected)"
    }

    /// Name of the corrected device as shown in the text.
    public private(set) var correctedName = "the corrected output"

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

    /// Re-read the engine state (call when the engine status changes) and start/stop observing accordingly. When
    /// the state changed (e.g. the engine fell back to the global tap) the last snapshot is reclassified at once.
    public func engineStateChanged() {
        let old = engineState
        engineState = stateProvider()
        if engineState != old, engineState.correctionOn, let s = lastSnapshot { apply(s) }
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

    private func clear() { report = nil; items = []; notes = []; lastSnapshot = nil }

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
        lastSnapshot = snapshot
        tapScope = engineState.tapScope
        let context = AudioCoverage.Context(correctedDeviceUID: engineState.correctedDeviceUID, tapScope: tapScope,
                                            excludedPIDs: excludedPIDs, ignoredPIDs: ignoredPIDs)
        let r = AudioCoverage.classify(snapshot, context: context)
        report = r
        let corrected = engineState.correctedDeviceName
            ?? (context.correctedDeviceUID ?? snapshot.defaultOutputUID).flatMap { snapshot.device(uid: $0)?.name }
            ?? "the corrected output"
        correctedName = corrected
        let rows = r.findings.map { Self.item($0, correctedName: corrected) }
        let hogOwners = Set(r.findings.compactMap { f -> pid_t? in if case .hogMode = f.reason { return f.pid }; return nil })
        let deviceRows = r.deviceProblems.compactMap { p -> CoverageItem? in
            if case let .correctedDeviceHogged(_, _, owner) = p, hogOwners.contains(owner) { return nil }   // already listed
            return Self.item(p, snapshot: snapshot)
        }
        items = deviceRows + rows.filter(\.isProblem)
        notes = rows.filter { !$0.isProblem }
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
            reason = "Not corrected: playing to \(device)."
            fix = "Switch \(name)'s output to \(correctedName), or make \(device) the Mac's output to correct it instead."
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
                            reason: reason, fix: fix, isUncorrected: f.isUncorrected, isProblem: f.isProblem)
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
    /// What the coverage check needs from the engine: on/off intent, the device being corrected (the engine's
    /// reported output while it has one, else the current default output) and the running tap kind.
    public var coverageEngineState: CoverageEngineState {
        let out = engineStatus.output ?? currentOutput
        return CoverageEngineState(correctionOn: engineEnabled || engineStatus.isActive,
                                   correctedDeviceUID: out?.uid, correctedDeviceName: out?.name,
                                   tapKind: engineStatus.tapKind)
    }

    /// The menu's compatibility-tap warning (T50): correction is on and the engine runs a mixdown tap of unknown gain.
    public var tapFallbackWarning: TapFallbackWarning? {
        TapFallbackWarning(correctionOn: engineEnabled || engineStatus.isActive, status: engineStatus)
    }

    /// A coverage model over this app's engine state. Probe: `probe`, else the environment's, else the live one
    /// (read-only HAL access).
    public func makeCoverageModel(probe: CoverageProbing? = nil) -> CoverageModel {
        CoverageModel(probe: probe ?? environment.coverage ?? LiveCoverageProbe()) { [weak self] in
            self?.coverageEngineState ?? CoverageEngineState(correctionOn: false)
        }
    }
}

/// "Level may be reduced (compatibility tap)" (T50): the engine couldn't use the output's own stream and runs the
/// global stereo-mixdown tap, whose gain is unknown, so corrected sound may be quieter than uncorrected.
public struct TapFallbackWarning: Equatable, Sendable {
    public static let headline = "Level may be reduced (compatibility tap)"

    /// Raw reason from the engine (`EngineStatus.tapFallbackReason`), nil when it gave none.
    public var technicalReason: String?
    /// The running tap also captures apps playing to other outputs (they play corrected on this one instead).
    public var capturesOtherOutputs: Bool

    /// Shown only while correction is on and the running tap's gain is unknown.
    public init?(correctionOn: Bool, status: EngineStatus) {
        guard correctionOn, status.tapGainUnknown else { return nil }
        technicalReason = status.tapFallbackReason.flatMap { $0.isEmpty ? nil : $0 }
        capturesOtherOutputs = CoverageEngineState.tapScope(for: status.tapKind) == .allProcesses
    }

    /// Why, in plain words.
    public var reason: String { Self.plainReason(technicalReason) }

    /// The whole explanation for the popover.
    public var explanation: String {
        var s = reason + " MonitorPower is using its compatibility tap instead, which mixes every app down to stereo."
        s += " Correction still works, but it can sound a few dB quieter than with correction off."
        if capturesOtherOutputs { s += " Apps set to play to other outputs are also moved here and corrected." }
        return s
    }

    public static let advice = "Turn the volume up a little if needed. Turning correction off and on again retries the normal capture."

    /// Maps the engine's fallback reasons (MPEngine `streamTapPlan` / start failure) to plain words.
    public static func plainReason(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "The normal way of capturing this output's audio isn't available." }
        let r = raw.lowercased()
        if r.contains("not all on one output stream") {
            return "This output's left and right channels are on separate streams, which the normal capture can't follow."
        }
        if r.contains("streams could not be read") {
            return "macOS didn't report how this output's channels are arranged."
        }
        if r.contains("channels (at most") {
            return "This output has more channels than the normal capture supports."
        }
        if r.hasPrefix("device-stream tap failed") {
            return "macOS wouldn't start the normal capture for this output."
        }
        return "The normal way of capturing this output's audio couldn't be used."
    }
}
