import CoreAudio
import Foundation

/// A change in the HAL device landscape.
public enum AudioDeviceEvent: Sendable, Hashable {
    /// Devices were added or removed (`kAudioHardwarePropertyDevices`).
    case deviceListChanged
    /// The default output device changed; payload is the new device's UID (nil if none).
    case defaultOutputChanged(uid: String?)
    /// The default input device changed.
    case defaultInputChanged(uid: String?)
    /// The system-output (alerts) device changed.
    case defaultSystemOutputChanged(uid: String?)
    /// A device's selected data source changed (e.g. headphones plugged into the built-in jack).
    /// `isInput` tells which scope; `sourceName` is the new source's name when readable.
    case dataSourceChanged(uid: String, isInput: Bool, sourceName: String?)
    /// A device's nominal sample rate changed.
    case sampleRateChanged(uid: String, rate: Double)
}

/// Listens to HAL property changes and forwards them as ``AudioDeviceEvent``s.
///
/// Listeners are installed on `start` and removed on `stop` (or deinit). Per-device listeners
/// (data source, sample rate) are re-armed automatically whenever the device list changes.
///
/// ```swift
/// let monitor = AudioDeviceMonitor()
/// for await event in monitor.events() { ... }   // stream; stops listening when the consumer cancels
/// ```
public final class AudioDeviceMonitor: @unchecked Sendable {
    /// Callback form. Called on the monitor's private serial queue.
    public typealias Handler = @Sendable (AudioDeviceEvent) -> Void

    private let queue = DispatchQueue(label: "MPAudio.AudioDeviceMonitor")
    private var handlers: [UUID: Handler] = [:]
    private var systemListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var deviceListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var running = false

    public init() {}

    // No queue.sync here: the last strong reference may be dropped by a listener block running on `queue`.
    // Listener blocks hold only weak references, so nothing else can touch state during deinit.
    deinit { uninstallAll() }

    /// Number of HAL property listeners currently installed (system + per-device). Exposed for tests.
    public var installedListenerCount: Int { queue.sync { systemListeners.count + deviceListeners.count } }

    /// True while at least one handler/stream is registered.
    public var isRunning: Bool { queue.sync { running } }

    /// Register a callback. Listening starts with the first registration and stops when the last token is removed.
    /// - Returns: a token for ``removeHandler(_:)``.
    @discardableResult
    public func addHandler(_ handler: @escaping Handler) -> UUID {
        let token = UUID()
        queue.sync {
            handlers[token] = handler
            if !running { installAll() }
        }
        return token
    }

    /// Unregister a callback. When no handlers remain all HAL listeners are removed.
    public func removeHandler(_ token: UUID) {
        queue.sync {
            handlers[token] = nil
            if handlers.isEmpty { uninstallAll() }
        }
    }

    /// Events as an `AsyncStream`. Cancelling/finishing the consuming task unregisters it.
    public func events(bufferingPolicy: AsyncStream<AudioDeviceEvent>.Continuation.BufferingPolicy = .bufferingNewest(64))
        -> AsyncStream<AudioDeviceEvent> {
        AsyncStream(bufferingPolicy: bufferingPolicy) { continuation in
            let token = self.addHandler { continuation.yield($0) }
            continuation.onTermination = { [weak self] _ in self?.removeHandler(token) }
        }
    }

    // MARK: Private (always on `queue`)

    private func emit(_ e: AudioDeviceEvent) {
        for h in handlers.values { h(e) }
    }

    private func installAll() {
        running = true
        let sys = AudioObjectID(kAudioObjectSystemObject)
        let pairs: [(AudioObjectPropertySelector, () -> AudioDeviceEvent?)] = [
            (kAudioHardwarePropertyDevices, { [weak self] in self?.rearmDeviceListeners(); return .deviceListChanged }),
            (kAudioHardwarePropertyDefaultOutputDevice, { .defaultOutputChanged(uid: AudioDevice.defaultOutput()?.uid) }),
            (kAudioHardwarePropertyDefaultInputDevice, { .defaultInputChanged(uid: AudioDevice.defaultInput()?.uid) }),
            (kAudioHardwarePropertyDefaultSystemOutputDevice,
             { .defaultSystemOutputChanged(uid: AudioDevice.defaultSystemOutput()?.uid) }),
        ]
        for (sel, make) in pairs {
            var addr = HAL.address(sel)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.running, let e = make() else { return }
                self.emit(e)
            }
            if AudioObjectAddPropertyListenerBlock(sys, &addr, queue, block) == noErr {
                systemListeners.append((addr, block))
            }
        }
        rearmDeviceListeners()
    }

    private func rearmDeviceListeners() {
        removeDeviceListeners()
        let ids = (try? HAL.getArray(AudioObjectID(kAudioObjectSystemObject),
                                     HAL.address(kAudioHardwarePropertyDevices), of: AudioObjectID.self)) ?? []
        for id in ids {
            guard let uid = try? HAL.getString(id, HAL.address(kAudioDevicePropertyDeviceUID)) else { continue }
            for scope in [kAudioObjectPropertyScopeOutput, kAudioObjectPropertyScopeInput] {
                var addr = HAL.address(kAudioDevicePropertyDataSource, scope)
                guard AudioObjectHasProperty(id, &addr) else { continue }
                let isInput = scope == kAudioObjectPropertyScopeInput
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    guard let self, self.running else { return }
                    self.emit(.dataSourceChanged(uid: uid, isInput: isInput,
                                                 sourceName: AudioDevice.dataSourceName(id, scope: scope)))
                }
                if AudioObjectAddPropertyListenerBlock(id, &addr, queue, block) == noErr {
                    deviceListeners.append((id, addr, block))
                }
            }
            var rateAddr = HAL.address(kAudioDevicePropertyNominalSampleRate)
            let rateBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.running else { return }
                let r = (try? HAL.get(id, HAL.address(kAudioDevicePropertyNominalSampleRate), initial: Float64(0))) ?? 0
                self.emit(.sampleRateChanged(uid: uid, rate: r))
            }
            if AudioObjectAddPropertyListenerBlock(id, &rateAddr, queue, rateBlock) == noErr {
                deviceListeners.append((id, rateAddr, rateBlock))
            }
        }
    }

    private func removeDeviceListeners() {
        for (id, addr, block) in deviceListeners {
            var a = addr
            // Fails harmlessly with '!obj' if the device already vanished.
            _ = AudioObjectRemovePropertyListenerBlock(id, &a, queue, block)
        }
        deviceListeners.removeAll()
    }

    private func uninstallAll() {
        running = false
        for (addr, block) in systemListeners {
            var a = addr
            _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue, block)
        }
        systemListeners.removeAll()
        removeDeviceListeners()
    }
}
