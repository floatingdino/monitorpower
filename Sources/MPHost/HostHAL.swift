import CoreAudio
import Foundation
import MPAudio

// Minimal Core Audio helpers for the passthrough engine. MPAudio keeps its HAL wrappers and
// `PrivateAggregateDevice` internal, so MPHost carries its own small copy (see docs/host.md, "Requested changes":
// making MPAudio's `PrivateAggregateDevice` + a public IOProc helper public would let this file shrink to nothing).

enum HostHAL {
    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func check(_ status: OSStatus, _ op: @autoclosure () -> String) throws {
        if status != noErr { throw MPAudioError.coreAudio(status: status, operation: op()) }
    }

    static func get<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
        var a = address(selector, scope)
        var v = initial
        var size = UInt32(MemoryLayout<T>.size)
        let st = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(object, &a, 0, nil, &size, $0) }
        return st == noErr ? v : nil
    }

    @discardableResult
    static func set<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: T,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> OSStatus {
        var a = address(selector, scope)
        var v = value
        return withUnsafePointer(to: &v) { AudioObjectSetPropertyData(object, &a, 0, nil, UInt32(MemoryLayout<T>.size), $0) }
    }

    /// Per-buffer channel counts of the device's IO buffer list in a scope.
    static func bufferChannelCounts(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> [Int] {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, raw) == noErr else { return [] }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).map { Int($0.mNumberChannels) }
    }

    static func channelCount(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        bufferChannelCounts(device, scope: scope).reduce(0, +)
    }

    static func nominalRate(_ device: AudioObjectID) -> Double {
        get(device, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0
    }

    static func bufferFrames(_ device: AudioObjectID) -> Int {
        Int(get(device, kAudioDevicePropertyBufferFrameSize, UInt32(0)) ?? 0)
    }

    /// Request a per-client IO buffer size, clamped to the device's range. Returns the size in effect.
    @discardableResult
    static func setBufferFrames(_ device: AudioObjectID, _ frames: Int) -> Int {
        var lo = frames, hi = frames
        if let r = get(device, kAudioDevicePropertyBufferFrameSizeRange, AudioValueRange()) {
            lo = Int(r.mMinimum); hi = Int(r.mMaximum)
        }
        let want = UInt32(min(max(frames, lo), max(lo, hi)))
        set(device, kAudioDevicePropertyBufferFrameSize, want)
        return bufferFrames(device)
    }

    /// True if every stream in the scope delivers Float32 linear PCM to IOProcs.
    static func isFloat32IO(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> Bool {
        var a = address(kAudioDevicePropertyStreams, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr else { return false }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, &ids) == noErr else { return false }
        for s in ids {
            guard let f = get(s, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription()) else { return false }
            if f.mFormatID != kAudioFormatLinearPCM || f.mFormatFlags & kAudioFormatFlagIsFloat == 0 || f.mBitsPerChannel != 32 {
                return false
            }
        }
        return true
    }

    static func objectID(uid: String) -> AudioObjectID? { AudioDevice.lookup(uid: uid)?.id }
}

/// A process-private aggregate (invisible to other apps, never a default, vanishes with the process).
final class HostAggregate {
    let id: AudioObjectID
    private var destroyed = false

    init(name: String, subDeviceUIDs: [String], mainUID: String, driftCompensate: Set<String>) throws {
        let uid = "com.monitorpower.host-aggregate.\(UUID().uuidString)"
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceMainSubDeviceKey: mainUID,
            kAudioAggregateDeviceSubDeviceListKey: subDeviceUIDs.map {
                [kAudioSubDeviceUIDKey: $0, kAudioSubDeviceDriftCompensationKey: driftCompensate.contains($0) ? 1 : 0] as [String: Any]
            },
        ]
        var newID = AudioObjectID(kAudioObjectUnknown)
        try HostHAL.check(AudioHardwareCreateAggregateDevice(desc as CFDictionary, &newID), "AudioHardwareCreateAggregateDevice")
        id = newID
    }

    func waitForChannels(input: Int, output: Int, timeout: TimeInterval = 2) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if HostHAL.channelCount(id, scope: kAudioObjectPropertyScopeInput) >= input,
               HostHAL.channelCount(id, scope: kAudioObjectPropertyScopeOutput) >= output { return true }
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

/// Source of device-change events (``AudioDeviceMonitor`` in production; a fake in tests).
public protocol DeviceEventSource: AnyObject {
    @discardableResult
    func addHandler(_ handler: @escaping @Sendable (AudioDeviceEvent) -> Void) -> UUID
    func removeHandler(_ token: UUID)
}

extension AudioDeviceMonitor: DeviceEventSource {}
