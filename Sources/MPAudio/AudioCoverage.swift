import CoreAudio
import Foundation

/// Coverage check (T42): which audio-producing processes bypass the correction, and why.
///
/// Two halves:
/// * ``AudioCoverage/classify(_:context:)`` — a pure function over plain value types (``Snapshot`` +
///   ``Context``), fully testable without hardware.
/// * ``AudioCoverage/snapshot(nameLookup:)`` and ``AudioCoverageMonitor`` — read-only HAL access: process objects
///   (`kAudioHardwarePropertyProcessObjectList`, `kAudioProcessPropertyPID/BundleID/IsRunningOutput/Devices`,
///   macOS 14.2+), device transport types and `kAudioDevicePropertyHogMode`. Nothing here starts audio I/O, creates a
///   tap or aggregate, acquires hog mode, or asks for a permission.
///
/// The product engine taps the corrected device's own output stream (T49), so apps playing to other devices are not
/// corrected (``TapScope/correctedDeviceOnly``); on its global fallback tap they are expected to be moved to the
/// corrected device instead (``TapScope/allProcesses``). The caller picks the scope from the running tap.
///
/// What is detectable is limited to what the HAL publishes. Whether each case really bypasses the tap is the T16
/// coverage matrix (`docs/engine.md`), which has not run live yet: the rules below encode the documented
/// expectations, not observations.
public enum AudioCoverage {

    // MARK: Snapshot (plain values)

    /// One HAL audio client.
    public struct Process: Sendable, Hashable {
        public var pid: pid_t
        /// Empty when the HAL does not report one (command-line tools, daemons).
        public var bundleID: String
        /// Display name when the caller could resolve one (MPAudio itself never does: no AppKit here).
        public var name: String?
        /// `kAudioProcessPropertyIsRunningOutput`.
        public var isRunningOutput: Bool
        /// UIDs of the devices the process currently uses for output (`kAudioProcessPropertyDevices`, output scope).
        /// Empty = not reported; treated as "the default output".
        public var outputDeviceUIDs: [String]

        public init(pid: pid_t, bundleID: String = "", name: String? = nil, isRunningOutput: Bool = true,
                    outputDeviceUIDs: [String] = []) {
            self.pid = pid; self.bundleID = bundleID; self.name = name
            self.isRunningOutput = isRunningOutput; self.outputDeviceUIDs = outputDeviceUIDs
        }
    }

    /// One output device as the classifier needs it.
    public struct Device: Sendable, Hashable {
        public var uid: String
        public var name: String
        public var transport: AudioTransportType
        /// Process holding the device in hog (exclusive) mode, nil when nobody does.
        public var hogModeOwnerPID: pid_t?

        public init(uid: String, name: String, transport: AudioTransportType = .usb, hogModeOwnerPID: pid_t? = nil) {
            self.uid = uid; self.name = name; self.transport = transport; self.hogModeOwnerPID = hogModeOwnerPID
        }

        /// Aggregate and Multi-Output devices can't carry a tap aggregate (taps cannot nest).
        public var isAggregate: Bool { transport == .aggregate || transport == .autoAggregate }
    }

    /// Everything the classifier looks at, read at one moment.
    public struct Snapshot: Sendable, Hashable {
        public var processes: [Process]
        /// Output devices.
        public var devices: [Device]
        public var defaultOutputUID: String?

        public init(processes: [Process] = [], devices: [Device] = [], defaultOutputUID: String? = nil) {
            self.processes = processes; self.devices = devices; self.defaultOutputUID = defaultOutputUID
        }

        public func device(uid: String) -> Device? { devices.first { $0.uid == uid } }
    }

    /// What the running tap captures, mirroring MPEngine's `CorrectionEngine.TapKind` (MPAudio can't import MPEngine;
    /// MPAppKit maps the engine status onto this on every refresh, T50).
    public enum TapScope: String, Sendable, Hashable {
        /// `.global` (the product's fallback since T49): a stereo mixdown of every process. Apps pinned to another
        /// device are expected to be captured, muted there and played corrected on the corrected device
        /// (docs/engine.md, unverified live).
        case allProcesses
        /// `.outputDeviceStream` (the product default since T49) or `.outputDeviceOnly`: only what is sent to the
        /// corrected device. Apps playing to other devices are left alone: they play there, uncorrected.
        case correctedDeviceOnly
    }

    /// The engine's side of the question.
    public struct Context: Sendable, Hashable {
        /// Device the engine renders to; nil = follow the default output.
        public var correctedDeviceUID: String?
        public var tapScope: TapScope
        /// PIDs the engine's tap excludes (besides itself). The product engine excludes none today.
        public var excludedPIDs: Set<pid_t>
        /// Bundle IDs on an exclusion list (none in the product today; for a future per-app exclusion feature).
        public var excludedBundleIDs: Set<String>
        /// Never listed: the engine's own process and our helpers.
        public var ignoredPIDs: Set<pid_t>
        /// Never listed: processes whose bundle ID starts with one of these (our app and helpers).
        public var ignoredBundleIDPrefixes: [String]

        public init(correctedDeviceUID: String? = nil, tapScope: TapScope = .correctedDeviceOnly,
                    excludedPIDs: Set<pid_t> = [], excludedBundleIDs: Set<String> = [],
                    ignoredPIDs: Set<pid_t> = [], ignoredBundleIDPrefixes: [String] = AudioCoverage.ownBundleIDPrefixes) {
            self.correctedDeviceUID = correctedDeviceUID; self.tapScope = tapScope
            self.excludedPIDs = excludedPIDs; self.excludedBundleIDs = excludedBundleIDs
            self.ignoredPIDs = ignoredPIDs; self.ignoredBundleIDPrefixes = ignoredBundleIDPrefixes
        }

        /// The product engine (muted-when-tapped device-stream tap, follow default; T49) seen from inside its own
        /// process. Pass `.allProcesses` while the engine runs on its global fallback tap.
        public static func product(correctedDeviceUID: String?, tapScope: TapScope = .correctedDeviceOnly) -> Context {
            Context(correctedDeviceUID: correctedDeviceUID, tapScope: tapScope,
                    ignoredPIDs: [ProcessInfo.processInfo.processIdentifier])
        }
    }

    /// Bundle-ID prefixes of MonitorPower's own processes.
    public static let ownBundleIDPrefixes = ["com.monitorpower."]

    // MARK: Result

    public enum Reason: Sendable, Hashable {
        /// The process holds `deviceUID` in hog (exclusive) mode: it talks to the device directly, past the tap.
        case hogMode(deviceUID: String, deviceName: String)
        /// The process plays to a device that isn't the corrected one and the tap is limited to the corrected device
        /// (the product's device-stream tap): it plays there, uncorrected. Uncorrected but intended — MonitorPower
        /// corrects the chosen output only — so it is not a problem (``Finding/isProblem`` is false).
        case otherDevice(deviceUID: String, deviceName: String)
        /// The process plays to the default output, which is an aggregate / Multi-Output device (taps can't nest).
        case unsupportedOutput(deviceUID: String, deviceName: String)
        /// The process is on the engine's exclusion list.
        case excluded
        /// The process plays to another device; with a global tap it is expected to be captured there and moved to
        /// the corrected device (corrected, but not where the app sends it). Informational; unverified live.
        case redirected(fromUID: String, fromName: String)
    }

    public struct Finding: Sendable, Hashable, Identifiable {
        public var id: pid_t { pid }
        public var pid: pid_t
        public var bundleID: String
        public var name: String?
        public var reason: Reason

        public init(pid: pid_t, bundleID: String = "", name: String? = nil, reason: Reason) {
            self.pid = pid; self.bundleID = bundleID; self.name = name; self.reason = reason
        }

        /// False for ``Reason/redirected(fromUID:fromName:)`` (expected to be corrected, just moved).
        public var isUncorrected: Bool {
            if case .redirected = reason { return false }
            return true
        }

        /// Something the user may want to fix: the app was meant to be corrected and isn't. False for
        /// ``Reason/otherDevice(deviceUID:deviceName:)`` (correcting only the chosen output is the intended behaviour)
        /// and ``Reason/redirected(fromUID:fromName:)`` (corrected, just moved). Those are informational (T50).
        public var isProblem: Bool {
            switch reason {
            case .otherDevice, .redirected: return false
            case .hogMode, .unsupportedOutput, .excluded: return true
            }
        }
    }

    /// A problem with the output itself, independent of any one app.
    public enum DeviceProblem: Sendable, Hashable {
        /// The default output is an aggregate or Multi-Output device.
        case unsupportedDefaultOutput(uid: String, name: String)
        /// The corrected device is held in hog mode by another process (nothing else can play there).
        case correctedDeviceHogged(uid: String, name: String, ownerPID: pid_t)
    }

    public struct Report: Sendable, Hashable {
        /// Sorted: problems first, then informational findings, each by name/bundle ID/PID.
        public var findings: [Finding]
        public var deviceProblems: [DeviceProblem]
        /// Processes producing output that were considered (excludes ours).
        public var playingProcessCount: Int

        public init(findings: [Finding] = [], deviceProblems: [DeviceProblem] = [], playingProcessCount: Int = 0) {
            self.findings = findings; self.deviceProblems = deviceProblems; self.playingProcessCount = playingProcessCount
        }

        public var uncorrected: [Finding] { findings.filter(\.isUncorrected) }
        public var redirected: [Finding] { findings.filter { !$0.isUncorrected } }
        /// Findings worth fixing (see ``Finding/isProblem``).
        public var problems: [Finding] { findings.filter(\.isProblem) }
        /// Findings that are expected behaviour: apps left on another device, or moved to the corrected one.
        public var informational: [Finding] { findings.filter { !$0.isProblem } }
        /// Nothing known to bypass the correction (apps on other devices count as bypassing it).
        public var allCorrected: Bool { uncorrected.isEmpty && deviceProblems.isEmpty }
        /// No problems: everything meant to be corrected is (apps left on other devices are fine).
        public var noProblems: Bool { problems.isEmpty && deviceProblems.isEmpty }
    }

    // MARK: Classification (pure)

    /// Classifies every process producing output (plus hog-mode owners) against the engine's context.
    ///
    /// Rules, first match wins per process:
    /// 1. ours (``Context/ignoredPIDs`` / ``Context/ignoredBundleIDPrefixes``) → never listed;
    /// 2. holds any output device in hog mode → ``Reason/hogMode(deviceUID:deviceName:)`` (listed even when not
    ///    currently running output if it hogs the corrected device, since it blocks everyone there);
    /// 3. not running output → not listed;
    /// 4. on the exclusion list → ``Reason/excluded``;
    /// 5. plays (or defaults) to an aggregate/Multi-Output default output → ``Reason/unsupportedOutput(deviceUID:deviceName:)``;
    /// 6. plays only to devices other than the corrected one → ``Reason/otherDevice(deviceUID:deviceName:)`` when the
    ///    tap is limited to the corrected device, else ``Reason/redirected(fromUID:fromName:)``;
    /// 7. otherwise covered.
    public static func classify(_ snapshot: Snapshot, context: Context) -> Report {
        let corrected = context.correctedDeviceUID ?? snapshot.defaultOutputUID
        let defaultDevice = snapshot.defaultOutputUID.flatMap(snapshot.device(uid:))
        let unsupportedDefault = defaultDevice.flatMap { $0.isAggregate ? $0 : nil }

        func isOurs(_ p: Process) -> Bool {
            context.ignoredPIDs.contains(p.pid)
                || (!p.bundleID.isEmpty && context.ignoredBundleIDPrefixes.contains { p.bundleID.hasPrefix($0) })
        }

        var hogged: [pid_t: Device] = [:]
        for d in snapshot.devices {
            guard let owner = d.hogModeOwnerPID, owner > 0 else { continue }
            // Prefer reporting the corrected device when a process hogs several.
            if hogged[owner] == nil || d.uid == corrected { hogged[owner] = d }
        }

        var problems: [DeviceProblem] = []
        if let d = unsupportedDefault { problems.append(.unsupportedDefaultOutput(uid: d.uid, name: d.name)) }
        if let uid = corrected, let d = snapshot.device(uid: uid), let owner = d.hogModeOwnerPID, owner > 0,
           !context.ignoredPIDs.contains(owner) {
            problems.append(.correctedDeviceHogged(uid: d.uid, name: d.name, ownerPID: owner))
        }

        var findings: [Finding] = []
        var seen = Set<pid_t>()
        var playing = 0
        for p in snapshot.processes {
            guard !isOurs(p), seen.insert(p.pid).inserted else { continue }
            if p.isRunningOutput { playing += 1 }
            func add(_ r: Reason) { findings.append(Finding(pid: p.pid, bundleID: p.bundleID, name: p.name, reason: r)) }

            if let d = hogged[p.pid], p.isRunningOutput || d.uid == corrected {
                add(.hogMode(deviceUID: d.uid, deviceName: d.name)); continue
            }
            guard p.isRunningOutput else { continue }
            if context.excludedPIDs.contains(p.pid) || (!p.bundleID.isEmpty && context.excludedBundleIDs.contains(p.bundleID)) {
                add(.excluded); continue
            }
            let targets = p.outputDeviceUIDs.isEmpty ? [snapshot.defaultOutputUID].compactMap { $0 } : p.outputDeviceUIDs
            if let d = unsupportedDefault, targets.contains(d.uid) {
                add(.unsupportedOutput(deviceUID: d.uid, deviceName: d.name)); continue
            }
            if let corrected, !targets.isEmpty, !targets.contains(corrected) {
                let uid = targets[0]
                let name = snapshot.device(uid: uid)?.name ?? uid
                switch context.tapScope {
                case .correctedDeviceOnly: add(.otherDevice(deviceUID: uid, deviceName: name))
                case .allProcesses: add(.redirected(fromUID: uid, fromName: name))
                }
            }
        }
        // Hog owners the process list didn't mention (it only lists HAL clients it knows about).
        for (owner, d) in hogged where d.uid == corrected && !seen.contains(owner) && !context.ignoredPIDs.contains(owner) {
            findings.append(Finding(pid: owner, reason: .hogMode(deviceUID: d.uid, deviceName: d.name)))
        }
        findings.sort { a, b in
            if a.isProblem != b.isProblem { return a.isProblem }
            let na = a.name ?? a.bundleID, nb = b.name ?? b.bundleID
            if na != nb { return na.localizedCaseInsensitiveCompare(nb) == .orderedAscending }
            return a.pid < b.pid
        }
        return Report(findings: findings, deviceProblems: problems, playingProcessCount: playing)
    }

    // MARK: Live snapshot (read-only)

    /// Reads the HAL process objects and output devices once. Read-only: no I/O, taps, hog mode or prompts.
    /// - Parameter nameLookup: optional pid/bundle-ID → display name resolver (e.g. `NSRunningApplication`).
    public static func snapshot(nameLookup: ((pid_t, String) -> String?)? = nil) -> Snapshot {
        let devices = ((try? AudioDevice.all()) ?? []).filter(\.hasOutput)
        let uidByID = Dictionary(devices.map { ($0.id, $0.uid) }, uniquingKeysWith: { a, _ in a })
        let deviceInfos = devices.map {
            Device(uid: $0.uid, name: $0.name, transport: $0.transportType, hogModeOwnerPID: $0.hogModeOwnerPID)
        }
        let ids = (try? HAL.getArray(AudioObjectID(kAudioObjectSystemObject),
                                     HAL.address(kAudioHardwarePropertyProcessObjectList), of: AudioObjectID.self)) ?? []
        let processes: [Process] = ids.compactMap { id in
            guard let pid = try? HAL.get(id, HAL.address(kAudioProcessPropertyPID), initial: pid_t(0)), pid > 0 else { return nil }
            let bundle = (try? HAL.getString(id, HAL.address(kAudioProcessPropertyBundleID))) ?? ""
            let running = ((try? HAL.get(id, HAL.address(kAudioProcessPropertyIsRunningOutput), initial: UInt32(0))) ?? 0) != 0
            let devAddr = HAL.address(kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput)
            let devIDs = (try? HAL.getArray(id, devAddr, of: AudioObjectID.self)) ?? []
            let uids = devIDs.compactMap { uidByID[$0] ?? (try? HAL.getString($0, HAL.address(kAudioDevicePropertyDeviceUID))) }
            return Process(pid: pid, bundleID: bundle, name: nameLookup?(pid, bundle), isRunningOutput: running,
                           outputDeviceUIDs: uids)
        }
        return Snapshot(processes: processes, devices: deviceInfos, defaultOutputUID: devices.first(where: \.isDefaultOutput)?.uid)
    }
}

/// Calls back (debounced) when anything the coverage classifier looks at may have changed: the process list, a
/// process starting/stopping output or changing devices, the device list, the default output, or a device's hog
/// mode. HAL property listeners only — read-only, no I/O, no prompts. Per-object listeners are re-armed whenever the
/// process or device list changes.
public final class AudioCoverageMonitor: @unchecked Sendable {
    public typealias Handler = @Sendable () -> Void

    private let queue = DispatchQueue(label: "MPAudio.AudioCoverageMonitor")
    private let debounce: TimeInterval
    private var handler: Handler?
    private var systemListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var objectListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var pending = false

    /// - Parameter debounce: bursts of HAL notifications within this window produce one callback.
    public init(debounce: TimeInterval = 0.25) { self.debounce = debounce }

    deinit { uninstall() }

    /// Number of HAL listeners currently installed. Exposed for tests.
    public var installedListenerCount: Int { queue.sync { systemListeners.count + objectListeners.count } }
    public var isRunning: Bool { queue.sync { handler != nil } }

    /// Starts listening (replacing a previous handler). `handler` runs on a private serial queue.
    public func start(_ handler: @escaping Handler) {
        queue.sync {
            let wasRunning = self.handler != nil
            self.handler = handler
            if !wasRunning { install() }
        }
    }

    public func stop() { queue.sync { handler = nil; uninstall() } }

    /// Changes as an `AsyncStream`; finishing the consumer stops the monitor. The stream keeps the monitor alive
    /// until then (the cycle monitor → handler → continuation → monitor is broken by `stop()`).
    public func changes() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { cont in
            self.start { cont.yield(()) }
            cont.onTermination = { _ in self.stop() }
        }
    }

    // MARK: Private (on `queue`)

    private func notify() {
        guard handler != nil, !pending else { return }
        pending = true
        queue.asyncAfter(deadline: .now() + debounce) { [weak self] in
            guard let self else { return }
            self.pending = false
            self.handler?()
        }
    }

    private func install() {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        let rearming: Set<AudioObjectPropertySelector> = [kAudioHardwarePropertyProcessObjectList, kAudioHardwarePropertyDevices]
        for sel in [kAudioHardwarePropertyProcessObjectList, kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var addr = HAL.address(sel)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.handler != nil else { return }
                if rearming.contains(sel) { self.rearm() }
                self.notify()
            }
            if AudioObjectAddPropertyListenerBlock(sys, &addr, queue, block) == noErr { systemListeners.append((addr, block)) }
        }
        rearm()
    }

    private func rearm() {
        removeObjectListeners()
        let sys = AudioObjectID(kAudioObjectSystemObject)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.notify() }
        func listen(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) {
            var a = addr
            guard AudioObjectHasProperty(id, &a), AudioObjectAddPropertyListenerBlock(id, &a, queue, block) == noErr else { return }
            objectListeners.append((id, addr, block))
        }
        let processes = (try? HAL.getArray(sys, HAL.address(kAudioHardwarePropertyProcessObjectList), of: AudioObjectID.self)) ?? []
        for p in processes {
            listen(p, HAL.address(kAudioProcessPropertyIsRunningOutput))
            listen(p, HAL.address(kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput))
        }
        let devices = (try? HAL.getArray(sys, HAL.address(kAudioHardwarePropertyDevices), of: AudioObjectID.self)) ?? []
        for d in devices { listen(d, HAL.address(kAudioDevicePropertyHogMode)) }
    }

    private func removeObjectListeners() {
        for (id, addr, block) in objectListeners {
            var a = addr
            _ = AudioObjectRemovePropertyListenerBlock(id, &a, queue, block)   // '!obj' if it vanished: harmless
        }
        objectListeners.removeAll()
    }

    private func uninstall() {
        for (addr, block) in systemListeners {
            var a = addr
            _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue, block)
        }
        systemListeners.removeAll()
        removeObjectListeners()
        pending = false
    }
}
