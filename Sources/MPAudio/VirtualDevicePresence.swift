import CoreAudio
import Foundation

// On-demand virtual devices (T64, docs/driver.md "On-demand devices").
//
// Driver 0.2.0+ publishes "MonitorPower Mic"/"Output" and their hidden twins only while the
// app is announced: the app sets the custom property 'MPpr' on the driver's plug-in object
// and repeats it as a heartbeat; when the heartbeat stops (quit, crash, force quit) the driver
// withdraws the devices by itself after `ttl` seconds. Mirrors `Driver/src/DeviceConstants.hpp`.

/// What the installed MonitorPower driver is and can do.
public struct VirtualDriverInfo: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// No MonitorPower plug-in is loaded in Core Audio (see `installedBundleVersion` for a bundle on disk
        /// that is not loaded yet, i.e. Core Audio has not been restarted since install).
        case notInstalled
        /// Driver 0.1.x: devices always visible, no presence protocol. The user should rerun `Driver/install.sh`.
        case alwaysVisible
        /// Driver 0.2.0+: devices only while the app is announced.
        case onDemand
    }

    public var kind: Kind
    /// Version the loaded driver reports (`onDemand`), else the installed bundle's version if readable.
    public var version: String?
    /// Presence protocol of the loaded driver; 0 for `alwaysVisible` / `notInstalled`.
    public var protocolVersion: Int
    /// The driver currently publishes its devices.
    public var devicesPublished: Bool
    /// Processes currently announced to the driver (normally 0 or 1).
    public var announcers: Int
    /// `CFBundleShortVersionString` of the bundle at `MonitorPowerVirtualDevice.installedDriverPath`, if any.
    public var installedBundleVersion: String?

    public init(kind: Kind, version: String? = nil, protocolVersion: Int = 0, devicesPublished: Bool = false,
                announcers: Int = 0, installedBundleVersion: String? = nil) {
        self.kind = kind
        self.version = version
        self.protocolVersion = protocolVersion
        self.devicesPublished = devicesPublished
        self.announcers = announcers
        self.installedBundleVersion = installedBundleVersion
    }

    /// True when the app can announce itself and the devices follow the app's lifetime.
    public var supportsOnDemandDevices: Bool {
        kind == .onDemand && protocolVersion >= VirtualDevicePresence.protocolVersion
    }

    /// True for an installed driver older than this app expects ("update the driver": rerun `Driver/install.sh`).
    public var needsUpdate: Bool {
        switch kind {
        case .notInstalled: false
        case .alwaysVisible: true
        case .onDemand: protocolVersion < VirtualDevicePresence.protocolVersion
        }
    }

    /// A bundle is on disk but Core Audio has not loaded it (install finished without a Core Audio restart),
    /// or the bundle on disk is newer than the loaded one.
    public var needsCoreAudioRestart: Bool {
        guard let installed = installedBundleVersion else { return false }
        if kind == .notInstalled { return true }
        if let v = version, kind == .onDemand { return v != installed }
        return false
    }
}

public enum VirtualDevicePresenceError: Error, Equatable, CustomStringConvertible {
    /// The MonitorPower driver is not loaded.
    case driverNotInstalled
    /// The loaded driver predates on-demand devices (its devices are always visible).
    case driverNeedsUpdate(version: String?)
    /// Announced, but the devices did not appear (or disappear) within the timeout.
    case timeout(seconds: Double)
    /// Writing the presence property failed.
    case coreAudio(status: OSStatus)

    public var description: String {
        switch self {
        case .driverNotInstalled: "The MonitorPower virtual audio driver is not installed."
        case let .driverNeedsUpdate(v):
            "The installed MonitorPower driver (\(v ?? "0.1.x")) is out of date; rerun Driver/install.sh."
        case let .timeout(s): "The MonitorPower virtual devices did not respond within \(s) s."
        case let .coreAudio(status): "Announcing to the MonitorPower driver failed: \(fourCC(status)) (\(status))"
        }
    }
}

/// The app-facing API (fake it in app-level tests).
public protocol VirtualDevicePresenceControlling: AnyObject, Sendable {
    /// Fresh read of the driver's state.
    func driverInfo() -> VirtualDriverInfo
    /// True between a successful `announce` and `withdraw`.
    var isAnnounced: Bool { get }
    /// Announce the app, start the heartbeat and wait until all four devices resolve.
    /// - `.onDemand` driver: returns the refreshed info once the devices exist; throws `.timeout` if they don't
    ///   appear (the heartbeat keeps running, so they may still come; call `withdraw` to stop it).
    /// - `.alwaysVisible` (old) driver: returns its info without announcing (devices already exist); check
    ///   `needsUpdate` and tell the user to rerun `Driver/install.sh`.
    /// - not installed: throws `.driverNotInstalled`.
    @discardableResult
    func announce() async throws -> VirtualDriverInfo
    /// Stop the heartbeat, tell the driver to withdraw and wait (best effort) until the devices are gone.
    /// Restore the system default input/output *before* calling this.
    func withdraw() async
    /// Synchronous variant for termination paths that cannot await (`applicationWillTerminate`, a SIGTERM
    /// dispatch source): stops the heartbeat and sends the withdrawal; does not wait.
    func withdrawImmediately()
    /// Wait until all four device UIDs resolve (`present == true`) or none does (`false`).
    func waitForDevices(present: Bool, timeout: TimeInterval) async throws
}

/// Low-level access to the driver, injectable for tests.
public protocol VirtualDriverTransport: Sendable {
    /// The driver's plug-in object, if Core Audio has it loaded.
    func pluginObjectID() -> AudioObjectID?
    /// The driver-info dictionary ('MPdi'), or nil if the plug-in has no such property (old driver).
    func readDriverInfo(plugin: AudioObjectID) -> [String: Any]?
    /// Set the presence property ('MPpr') to `payload`.
    func writePresence(plugin: AudioObjectID, payload: [String: Any]) throws
    /// Which of `uids` currently resolve to a device (hidden ones included).
    func presentUIDs(_ uids: [String]) -> Set<String>
    /// Version of the driver bundle installed on disk, if readable.
    func installedBundleVersion() -> String?
    /// Call `handler` (on any queue) when the device list may have changed. Keep the token; `cancel()` stops it.
    func observeDeviceListChanges(_ handler: @escaping @Sendable () -> Void) -> VirtualDriverObservation
}

/// Cancels a device-list observation.
public protocol VirtualDriverObservation: AnyObject, Sendable {
    func cancel()
}

/// Announces MonitorPower to the driver for as long as it runs. Thread-safe; the heartbeat runs on its own queue
/// (not the main thread) and holds an App Nap exemption while announced, so a busy main thread or a napping menu
/// bar app does not let the driver time out.
public final class VirtualDevicePresence: VirtualDevicePresenceControlling, @unchecked Sendable {
    // MARK: Protocol constants (keep in sync with Driver/src/DeviceConstants.hpp)

    /// Presence protocol this app speaks.
    public static let protocolVersion = 1
    /// Custom property selectors on the plug-in object.
    public static let driverInfoSelector: AudioObjectPropertySelector = 0x4D50_6469 // 'MPdi'
    public static let presenceSelector: AudioObjectPropertySelector = 0x4D50_7072 // 'MPpr'
    /// Dictionary keys and actions.
    public enum Key {
        public static let action = "action", pid = "pid", ttl = "ttl"
        public static let version = "version", protocolVersion = "protocol", published = "published"
        public static let announcers = "announcers"
    }

    public static let announceAction = "announce"
    public static let withdrawAction = "withdraw"

    /// Timing.
    public struct Configuration: Sendable, Equatable {
        /// How often the announce is repeated.
        public var heartbeatInterval: TimeInterval = 1.0
        /// How long the driver keeps the devices without a heartbeat (crash timeout).
        public var ttl: TimeInterval = 5.0
        /// How long `announce()` waits for the devices to appear.
        public var appearTimeout: TimeInterval = 3.0
        /// How long `withdraw()` waits for them to go.
        public var vanishTimeout: TimeInterval = 2.0
        /// Fallback polling interval while waiting (the device-list listener normally wakes the wait earlier).
        public var pollInterval: TimeInterval = 0.1
        /// Hold a `ProcessInfo` activity (no App Nap) while announced.
        public var preventAppNap = true

        public init() {}
    }

    /// Shared instance for the app.
    public static let shared = VirtualDevicePresence()

    public let configuration: Configuration
    private let transport: VirtualDriverTransport
    private let pid: Int32
    private let queue = DispatchQueue(label: "com.monitorpower.presence.heartbeat")
    private let lock = NSLock()
    /// Serialises writes to the driver so a heartbeat can never land after the withdrawal.
    private let sendLock = NSLock()
    private var timer: DispatchSourceTimer? // guarded by lock
    private var activity: NSObjectProtocol? // guarded by lock
    private var announced = false // guarded by lock
    private var heartbeatCount = 0 // guarded by lock

    public init(transport: VirtualDriverTransport = CoreAudioVirtualDriverTransport(),
                configuration: Configuration = Configuration(),
                processID: Int32 = ProcessInfo.processInfo.processIdentifier) {
        self.transport = transport
        self.configuration = configuration
        self.pid = processID
    }

    deinit { stopHeartbeat() }

    public var isAnnounced: Bool { lock.withLock { announced } }

    /// Heartbeats sent since the last `announce` (tests, diagnostics).
    public var heartbeatsSent: Int { lock.withLock { heartbeatCount } }

    // MARK: Driver info

    public func driverInfo() -> VirtualDriverInfo {
        Self.driverInfo(transport: transport)
    }

    /// Classify the driver behind `transport`.
    public static func driverInfo(transport: VirtualDriverTransport) -> VirtualDriverInfo {
        let installed = transport.installedBundleVersion()
        if let plugin = transport.pluginObjectID() {
            if let dict = transport.readDriverInfo(plugin: plugin) {
                return VirtualDriverInfo(kind: .onDemand,
                                         version: dict[Key.version] as? String,
                                         protocolVersion: (dict[Key.protocolVersion] as? NSNumber)?.intValue ?? 0,
                                         devicesPublished: (dict[Key.published] as? NSNumber)?.boolValue ?? false,
                                         announcers: (dict[Key.announcers] as? NSNumber)?.intValue ?? 0,
                                         installedBundleVersion: installed)
            }
            return VirtualDriverInfo(kind: .alwaysVisible, version: installed, devicesPublished: true,
                                     installedBundleVersion: installed)
        }
        // No plug-in object, but the devices resolve: an old driver whose plug-in lookup failed.
        if transport.presentUIDs([MonitorPowerVirtualDevice.micUID]).contains(MonitorPowerVirtualDevice.micUID) {
            return VirtualDriverInfo(kind: .alwaysVisible, version: installed, devicesPublished: true,
                                     installedBundleVersion: installed)
        }
        return VirtualDriverInfo(kind: .notInstalled, installedBundleVersion: installed)
    }

    // MARK: Announce / withdraw

    @discardableResult
    public func announce() async throws -> VirtualDriverInfo {
        let info = driverInfo()
        switch info.kind {
        case .notInstalled:
            throw VirtualDevicePresenceError.driverNotInstalled
        case .alwaysVisible:
            return info
        case .onDemand:
            guard info.supportsOnDemandDevices else { throw VirtualDevicePresenceError.driverNeedsUpdate(version: info.version) }
        }
        try sendLock.withLock { try sendAnnounce() }
        startHeartbeat()
        try await waitForDevices(present: true, timeout: configuration.appearTimeout)
        return driverInfo()
    }

    public func withdraw() async {
        let wasAnnounced = stopHeartbeat()
        guard wasAnnounced else { return }
        sendWithdraw()
        try? await waitForDevices(present: false, timeout: configuration.vanishTimeout)
    }

    public func withdrawImmediately() {
        if stopHeartbeat() { sendWithdraw() }
    }

    // MARK: Waiting

    public func waitForDevices(present: Bool, timeout: TimeInterval) async throws {
        let uids = MonitorPowerVirtualDevice.allUIDs
        let done: () -> Bool = { [transport] in
            let found = transport.presentUIDs(uids)
            return present ? found.count == uids.count : found.isEmpty
        }
        if done() { return }
        let signal = ChangeSignal()
        let observation = transport.observeDeviceListChanges { signal.fire() }
        defer { observation.cancel() }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if done() { return }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { throw VirtualDevicePresenceError.timeout(seconds: timeout) }
            try Task.checkCancellation()
            await signal.wait(upTo: min(configuration.pollInterval, remaining))
        }
    }

    // MARK: Private

    private func payload(_ action: String) -> [String: Any] {
        var p: [String: Any] = [Key.action: action, Key.pid: NSNumber(value: pid)]
        if action == Self.announceAction { p[Key.ttl] = NSNumber(value: configuration.ttl) }
        return p
    }

    private func sendAnnounce() throws {
        guard let plugin = transport.pluginObjectID() else { throw VirtualDevicePresenceError.driverNotInstalled }
        try transport.writePresence(plugin: plugin, payload: payload(Self.announceAction))
    }

    private func sendWithdraw() {
        sendLock.withLock {
            guard let plugin = transport.pluginObjectID() else { return }
            try? transport.writePresence(plugin: plugin, payload: payload(Self.withdrawAction))
        }
    }

    private func startHeartbeat() {
        lock.lock()
        defer { lock.unlock() }
        announced = true
        heartbeatCount = 0
        guard timer == nil else { return }
        if configuration.preventAppNap, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Keeps the MonitorPower virtual audio devices published")
        }
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        let interval = configuration.heartbeatInterval
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.beat() }
        timer = t
        t.resume()
    }

    private func beat() {
        sendLock.withLock {
            // Checked under sendLock: `stopHeartbeat` clears it before the withdrawal takes sendLock.
            guard isAnnounced else { return }
            // Re-resolves the plug-in every time, so a Core Audio restart (driver reinstall) is picked up and the
            // devices come back within one interval.
            try? sendAnnounce()
            lock.withLock { heartbeatCount += 1 }
        }
    }

    /// Returns whether we were announced.
    @discardableResult
    private func stopHeartbeat() -> Bool {
        lock.lock()
        let was = announced
        announced = false
        let t = timer
        timer = nil
        let a = activity
        activity = nil
        lock.unlock()
        t?.cancel()
        if let a { ProcessInfo.processInfo.endActivity(a) }
        return was
    }
}

/// Wakes waiters when the device list changes; each wait also ends after a timeout.
private final class ChangeSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var nextID = 0

    func fire() {
        let all: [CheckedContinuation<Void, Never>] = lock.withLock {
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        all.forEach { $0.resume() }
    }

    func wait(upTo seconds: TimeInterval) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let id: Int = lock.withLock {
                nextID += 1
                waiters[nextID] = c
                return nextID
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + max(0, seconds)) { [weak self] in
                self?.resume(id)
            }
        }
    }

    private func resume(_ id: Int) {
        let c = lock.withLock { waiters.removeValue(forKey: id) }
        c?.resume()
    }
}

// MARK: - Core Audio transport

/// The real transport: Core Audio HAL calls only. Reads never change anything; `writePresence` only talks to the
/// MonitorPower plug-in.
public struct CoreAudioVirtualDriverTransport: VirtualDriverTransport {
    public init() {}

    public func pluginObjectID() -> AudioObjectID? {
        var addr = HAL.address(kAudioHardwarePropertyTranslateBundleIDToPlugIn)
        var bundleID = MonitorPowerVirtualDevice.driverBundleID as CFString
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &bundleID) { qual in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<CFString>.size), qual, &size, &id)
        }
        guard status == noErr, id != kAudioObjectUnknown else { return nil }
        return id
    }

    public func readDriverInfo(plugin: AudioObjectID) -> [String: Any]? {
        var addr = HAL.address(VirtualDevicePresence.driverInfoSelector)
        guard AudioObjectHasProperty(plugin, &addr) else { return nil }
        var value: Unmanaged<CFPropertyList>?
        var size = UInt32(MemoryLayout<Unmanaged<CFPropertyList>?>.size)
        guard AudioObjectGetPropertyData(plugin, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as? [String: Any]
    }

    public func writePresence(plugin: AudioObjectID, payload: [String: Any]) throws {
        var addr = HAL.address(VirtualDevicePresence.presenceSelector)
        var plist: CFPropertyList = payload as CFDictionary
        let status = withUnsafeMutablePointer(to: &plist) {
            AudioObjectSetPropertyData(plugin, &addr, 0, nil, UInt32(MemoryLayout<CFPropertyList>.size), $0)
        }
        guard status == noErr else { throw VirtualDevicePresenceError.coreAudio(status: status) }
    }

    public func presentUIDs(_ uids: [String]) -> Set<String> {
        Set(uids.filter { AudioDevice.objectID(forUID: $0) != nil })
    }

    public func installedBundleVersion() -> String? {
        let url = URL(fileURLWithPath: MonitorPowerVirtualDevice.installedDriverPath)
            .appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist["CFBundleShortVersionString"] as? String
    }

    public func observeDeviceListChanges(_ handler: @escaping @Sendable () -> Void) -> VirtualDriverObservation {
        let obs = HALObservation(queue: DispatchQueue(label: "com.monitorpower.presence.listener"))
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        // Visible devices change the system device list; the plug-in's own list also covers the hidden twins.
        obs.add(AudioObjectID(kAudioObjectSystemObject), HAL.address(kAudioHardwarePropertyDevices), block)
        if let plugin = pluginObjectID() {
            obs.add(plugin, HAL.address(kAudioPlugInPropertyDeviceList), block)
        }
        return obs
    }
}

private final class HALObservation: VirtualDriverObservation, @unchecked Sendable {
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    init(queue: DispatchQueue) { self.queue = queue }
    deinit { cancel() }

    func add(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ block: @escaping AudioObjectPropertyListenerBlock) {
        var a = address
        guard AudioObjectAddPropertyListenerBlock(object, &a, queue, block) == noErr else { return }
        lock.withLock { listeners.append((object, address, block)) }
    }

    func cancel() {
        let all = lock.withLock {
            defer { listeners.removeAll() }
            return listeners
        }
        for (object, address, block) in all {
            var a = address
            AudioObjectRemovePropertyListenerBlock(object, &a, queue, block)
        }
    }
}
