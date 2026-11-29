import CoreAudio
import Foundation

/// Errors thrown by MPAudio. Every Core Audio failure carries the `OSStatus` and the call that failed.
public enum MPAudioError: Error, CustomStringConvertible, Equatable {
    /// A Core Audio call returned a non-zero status.
    case coreAudio(status: OSStatus, operation: String)
    /// No device with this UID is currently present.
    case deviceNotFound(uid: String)
    /// A requested channel index (0-based) does not exist on the device/scope.
    case invalidChannel(deviceUID: String, channel: Int, available: Int)
    /// The device's nominal rate differs from the requested rate and the session was not allowed to change it.
    case sampleRateMismatch(deviceUID: String, nominal: Double, requested: Double)
    /// Output to a non-virtual (physical) device was requested without `allowPhysicalOutput`.
    case physicalOutputNotAllowed(deviceUID: String)
    /// A configuration value is invalid (empty buffer, NaN gain, …).
    case invalidConfiguration(String)
    /// The I/O did not finish within the allotted time (device stalled, unplugged, or never started).
    case timeout(String)
    /// The feature needs a newer OS.
    case unsupportedOS(String)

    public var description: String {
        switch self {
        case let .coreAudio(status, op): return "\(op) failed: \(fourCC(status)) (\(status))"
        case let .deviceNotFound(uid): return "No audio device with UID \(uid)"
        case let .invalidChannel(uid, ch, n): return "Channel \(ch) out of range for \(uid) (has \(n))"
        case let .sampleRateMismatch(uid, nom, req):
            return "Device \(uid) runs at \(nom) Hz, requested \(req) Hz (changing device rates is disabled)"
        case let .physicalOutputNotAllowed(uid):
            return "Refusing to play to physical device \(uid) without allowPhysicalOutput"
        case let .invalidConfiguration(s): return "Invalid configuration: \(s)"
        case let .timeout(s): return "Timed out: \(s)"
        case let .unsupportedOS(s): return "Unsupported OS: \(s)"
        }
    }
}

/// Render an OSStatus as a four-char code when it looks like one (e.g. `'!dev'`).
func fourCC(_ status: OSStatus) -> String {
    let n = UInt32(bitPattern: status)
    let bytes = [UInt8((n >> 24) & 0xff), UInt8((n >> 16) & 0xff), UInt8((n >> 8) & 0xff), UInt8(n & 0xff)]
    if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) {
        return "'" + String(decoding: bytes, as: UTF8.self) + "'"
    }
    return String(status)
}

@inline(__always)
func check(_ status: OSStatus, _ operation: @autoclosure () -> String) throws {
    if status != noErr { throw MPAudioError.coreAudio(status: status, operation: operation()) }
}

/// Thin typed wrappers over `AudioObjectGetPropertyData` & friends.
enum HAL {
    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func has(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool {
        var a = addr
        return AudioObjectHasProperty(object, &a)
    }

    static func get<T>(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, initial: T) throws -> T {
        var a = addr
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &a, 0, nil, &size, $0) }
        try check(status, "get \(fourCC(OSStatus(bitPattern: addr.mSelector))) on \(object)")
        return value
    }

    static func getArray<T>(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, of _: T.Type) throws -> [T] {
        var a = addr
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size),
                  "size \(fourCC(OSStatus(bitPattern: addr.mSelector))) on \(object)")
        let count = Int(size) / MemoryLayout<T>.stride
        if count == 0 { return [] }
        let buf = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { buf.deallocate() }
        try check(AudioObjectGetPropertyData(object, &a, 0, nil, &size, buf),
                  "get \(fourCC(OSStatus(bitPattern: addr.mSelector))) on \(object)")
        let typed = buf.bindMemory(to: T.self, capacity: count)
        return Array(UnsafeBufferPointer(start: typed, count: Int(size) / MemoryLayout<T>.stride))
    }

    static func getString(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress) throws -> String {
        var a = addr
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        try check(AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value),
                  "get \(fourCC(OSStatus(bitPattern: addr.mSelector))) on \(object)")
        return (value?.takeRetainedValue() as String?) ?? ""
    }

    static func set<T>(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ value: T) throws {
        var a = addr
        var v = value
        let status = withUnsafePointer(to: &v) { AudioObjectSetPropertyData(object, &a, 0, nil, UInt32(MemoryLayout<T>.size), $0) }
        try check(status, "set \(fourCC(OSStatus(bitPattern: addr.mSelector))) on \(object)")
    }

    /// True if every stream in the scope uses a 32-bit float linear-PCM virtual format (what IOProcs receive).
    static func isFloat32IO(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> Bool {
        let streams = (try? getArray(device, address(kAudioDevicePropertyStreams, scope), of: AudioObjectID.self)) ?? []
        for s in streams {
            guard let f = try? get(s, address(kAudioStreamPropertyVirtualFormat), initial: AudioStreamBasicDescription()) else {
                return false
            }
            if f.mFormatID != kAudioFormatLinearPCM || f.mFormatFlags & kAudioFormatFlagIsFloat == 0 || f.mBitsPerChannel != 32 {
                return false
            }
        }
        return true
    }

    /// Total channel count in a scope, from the stream configuration (`AudioBufferList`).
    static func channelCount(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        bufferChannelCounts(device, scope: scope).reduce(0, +)
    }

    /// Per-buffer channel counts of the device's I/O buffer list in a scope (what the IOProc will see).
    static func bufferChannelCounts(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> [Int] {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, raw) == noErr else { return [] }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.map { Int($0.mNumberChannels) }
    }
}
