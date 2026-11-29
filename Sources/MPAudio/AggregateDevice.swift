import CoreAudio
import Foundation

/// A process-private aggregate device, destroyed on ``destroy()`` / deinit.
///
/// Private aggregates (`kAudioAggregateDeviceIsPrivateKey = 1`) are invisible to other processes and
/// never become a system default, so creating one does not alter the user's audio setup. They vanish
/// automatically if the process dies.
final class PrivateAggregateDevice {
    let id: AudioObjectID
    let uid: String
    private var destroyed = false

    /// - Parameters:
    ///   - subDeviceUIDs: real devices, in channel order. The first is the clock main unless `mainUID` is set.
    ///   - driftCompensateUIDs: sub-devices whose clock should be resampled to the main's clock.
    ///   - taps: process-tap UIDs to include (drift-compensated).
    init(name: String, subDeviceUIDs: [String], mainUID: String? = nil,
         driftCompensateUIDs: Set<String> = [], taps: [String] = [], tapAutoStart: Bool = true) throws {
        let uid = "com.monitorpower.private-aggregate.\(UUID().uuidString)"
        var desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0,
        ]
        if !subDeviceUIDs.isEmpty {
            desc[kAudioAggregateDeviceSubDeviceListKey] = subDeviceUIDs.map { sub -> [String: Any] in
                [kAudioSubDeviceUIDKey: sub,
                 kAudioSubDeviceDriftCompensationKey: driftCompensateUIDs.contains(sub) ? 1 : 0]
            }
            desc[kAudioAggregateDeviceMainSubDeviceKey] = mainUID ?? subDeviceUIDs[0]
        }
        if !taps.isEmpty {
            desc[kAudioAggregateDeviceTapListKey] = taps.map {
                [kAudioSubTapUIDKey: $0, kAudioSubTapDriftCompensationKey: 1] as [String: Any]
            }
            desc[kAudioAggregateDeviceTapAutoStartKey] = tapAutoStart ? 1 : 0
        }
        var newID = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(desc as CFDictionary, &newID), "AudioHardwareCreateAggregateDevice")
        self.id = newID
        self.uid = uid
    }

    /// Wait (polling, bounded) until the aggregate exposes the expected channel counts. New aggregates
    /// publish their stream configuration asynchronously.
    func waitForChannels(input: Int, output: Int, timeout: TimeInterval = 2) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if HAL.channelCount(id, scope: kAudioObjectPropertyScopeInput) >= input,
               HAL.channelCount(id, scope: kAudioObjectPropertyScopeOutput) >= output { return true }
            usleep(10_000)
        } while Date() < deadline
        return false
    }

    func destroy() {
        guard !destroyed else { return }
        destroyed = true
        _ = AudioHardwareDestroyAggregateDevice(id)
    }

    deinit { destroy() }
}
