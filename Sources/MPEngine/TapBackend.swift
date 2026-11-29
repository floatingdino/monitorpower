import CoreAudio
import Foundation
import MPAudio

/// Per-cycle view of the tap aggregate's buffers, shared by every tap backend. Valid only during the call.
struct TapIO {
    /// Aggregate input list: output-device input channels first, then the tap's channels.
    let input: UnsafePointer<AudioBufferList>
    /// Output list of the output sub-device (pre-zeroed).
    let output: UnsafeMutablePointer<AudioBufferList>
    let frameCount: Int
    let tapFirstChannel: Int
    let tapChannelCount: Int
    let inputSampleTime: Float64
    let outputSampleTime: Float64
    let hostTime: UInt64
}

/// What the engine needs from a process tap + private aggregate + IOProc.
protocol TapBackend: AnyObject {
    var tapChannelCount: Int { get }
    var tapSampleRate: Double { get }
    var aggregateID: AudioObjectID? { get }
    var cycles: Int { get }
    func start(outputDeviceUID: String, timeout: TimeInterval, render: @escaping (TapIO) -> Void) throws
    func waitForFirstCycle(timeout: TimeInterval) -> Bool
    func stop()
    func invalidate()
}

// MARK: - Global tap via MPAudio.SystemAudioTap (the product path)

final class SystemTapBackend: TapBackend {
    let tap: SystemAudioTap

    init(mute: SystemAudioTap.MuteBehavior, excludedPIDs: [pid_t]) throws {
        tap = try SystemAudioTap(options: .init(mono: false, excludeCurrentProcess: true, excludedPIDs: excludedPIDs,
                                                muteBehavior: mute, name: "MonitorPower Correction Tap"))
    }

    var tapChannelCount: Int { Int(tap.format.mChannelsPerFrame) }
    var tapSampleRate: Double { tap.format.mSampleRate }
    var aggregateID: AudioObjectID? { tap.aggregateDeviceID }
    var cycles: Int { tap.ioCycleCount }

    func start(outputDeviceUID: String, timeout: TimeInterval, render: @escaping (TapIO) -> Void) throws {
        try tap.start(outputDeviceUID: outputDeviceUID, startTimeout: timeout) { ctx in
            render(TapIO(input: ctx.input, output: ctx.output, frameCount: ctx.frameCount,
                         tapFirstChannel: ctx.tapFirstChannel, tapChannelCount: ctx.tapChannelCount,
                         inputSampleTime: ctx.inputTime.mSampleTime, outputSampleTime: ctx.outputTime.mSampleTime,
                         hostTime: ctx.outputTime.mHostTime))
        }
    }

    func waitForFirstCycle(timeout: TimeInterval) -> Bool { tap.waitForFirstCycle(timeout: timeout) }
    func stop() { tap.stop() }
    func invalidate() { tap.invalidate() }
}

// MARK: - Taps MPAudio cannot describe yet (include-lists, device-scoped)

/// A process tap built from an arbitrary `CATapDescription`, wrapped in a private aggregate with the output
/// device as clock main. Mirrors `SystemAudioTap` (which only builds global exclude-list taps).
/// Remove once MPAudio's `SystemAudioTap` accepts a custom description (see docs/engine.md, "Requested changes").
final class DescribedTapBackend: TapBackend {
    let tapID: AudioObjectID
    let tapUID: String
    let format: AudioStreamBasicDescription
    private var aggregate: AudioObjectID?
    private var procID: AudioDeviceIOProcID?
    private var destroyed = false
    private let counter: UnsafeMutablePointer<Int> = {
        let p = UnsafeMutablePointer<Int>.allocate(capacity: 1); p.initialize(to: 0); return p
    }()

    init(description desc: CATapDescription) throws {
        desc.isPrivate = true
        var id = AudioObjectID(kAudioObjectUnknown)
        try EHAL.check(AudioHardwareCreateProcessTap(desc, &id), "AudioHardwareCreateProcessTap")
        tapID = id
        do {
            tapUID = try EHAL.string(id, kAudioTapPropertyUID)
            format = try EHAL.get(id, kAudioTapPropertyFormat, AudioStreamBasicDescription())
        } catch {
            AudioHardwareDestroyProcessTap(id)
            throw error
        }
    }

    deinit {
        invalidate()
        counter.deallocate()
    }

    var tapChannelCount: Int { Int(format.mChannelsPerFrame) }
    var tapSampleRate: Double { format.mSampleRate }
    var aggregateID: AudioObjectID? { aggregate }
    var cycles: Int { counter.pointee }

    func start(outputDeviceUID: String, timeout: TimeInterval, render: @escaping (TapIO) -> Void) throws {
        precondition(!destroyed)
        guard aggregate == nil else { return }
        guard let dev = AudioDevice.lookup(uid: outputDeviceUID) else { throw MPAudioError.deviceNotFound(uid: outputDeviceUID) }
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MonitorPower Correction Aggregate",
            kAudioAggregateDeviceUIDKey: "com.monitorpower.engine-aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputDeviceUID,
                                                    kAudioSubDeviceDriftCompensationKey: 0]],
            kAudioAggregateDeviceMainSubDeviceKey: outputDeviceUID,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: 1]],
            kAudioAggregateDeviceTapAutoStartKey: 1,
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        try EHAL.check(AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg), "AudioHardwareCreateAggregateDevice")
        let tapCh = tapChannelCount
        let deadline = Date().addingTimeInterval(timeout)
        while EHAL.channelCount(agg, kAudioObjectPropertyScopeInput) < dev.inputChannels + tapCh
                || EHAL.channelCount(agg, kAudioObjectPropertyScopeOutput) < dev.outputChannels {
            if Date() > deadline {
                AudioHardwareDestroyAggregateDevice(agg)
                throw MPAudioError.timeout("tap aggregate did not publish \(dev.inputChannels + tapCh) input channels")
            }
            usleep(10_000)
        }
        let tapFirst = EHAL.channelCount(agg, kAudioObjectPropertyScopeInput) - tapCh
        let counter = self.counter
        counter.pointee = 0
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { _, inInput, inInputTime, outOutput, inOutputTime in
            counter.pointee &+= 1
            let out = UnsafeMutableAudioBufferListPointer(outOutput)
            for b in out { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
            let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
            let frames = inList.first.map { Int($0.mDataByteSize) / (4 * max(1, Int($0.mNumberChannels))) } ?? 0
            render(TapIO(input: inInput, output: outOutput, frameCount: frames, tapFirstChannel: tapFirst,
                         tapChannelCount: tapCh, inputSampleTime: inInputTime.pointee.mSampleTime,
                         outputSampleTime: inOutputTime.pointee.mSampleTime, hostTime: inOutputTime.pointee.mHostTime))
        }
        guard status == noErr, let proc else {
            AudioHardwareDestroyAggregateDevice(agg)
            throw MPAudioError.coreAudio(status: status, operation: "AudioDeviceCreateIOProcIDWithBlock(tap)")
        }
        let st = AudioDeviceStart(agg, proc)
        guard st == noErr else {
            AudioDeviceDestroyIOProcID(agg, proc)
            AudioHardwareDestroyAggregateDevice(agg)
            throw MPAudioError.coreAudio(status: st, operation: "AudioDeviceStart(tap aggregate)")
        }
        aggregate = agg
        procID = proc
    }

    func waitForFirstCycle(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while counter.pointee == 0 && Date() < deadline { usleep(5_000) }
        return counter.pointee > 0
    }

    func stop() {
        if let agg = aggregate, let proc = procID {
            AudioDeviceStop(agg, proc)
            AudioDeviceDestroyIOProcID(agg, proc)
        }
        if let agg = aggregate { AudioHardwareDestroyAggregateDevice(agg) }
        aggregate = nil
        procID = nil
    }

    func invalidate() {
        stop()
        guard !destroyed else { return }
        destroyed = true
        AudioHardwareDestroyProcessTap(tapID)
    }
}

// MARK: - Minimal HAL helpers (MPAudio's are internal)

enum EHAL {
    static func addr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func check(_ status: OSStatus, _ op: String) throws {
        if status != noErr { throw MPAudioError.coreAudio(status: status, operation: op) }
    }

    static func get<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> T {
        var a = addr(sel, scope)
        var v = initial
        var size = UInt32(MemoryLayout<T>.size)
        let st = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0) }
        try check(st, "get property \(sel) on \(obj)")
        return v
    }

    static func string(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) throws -> String {
        var a = addr(sel)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var v: Unmanaged<CFString>?
        try check(AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v), "get string \(sel) on \(obj)")
        return (v?.takeRetainedValue() as String?) ?? ""
    }

    static func channelCount(_ dev: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        var a = addr(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, raw) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// `kAudioDevicePropertyPreferredChannelsForStereo` as 0-based indices (default [0, 1]).
    static func preferredStereo(_ dev: AudioObjectID) -> [Int] {
        var a = addr(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput)
        var pair: (UInt32, UInt32) = (1, 2)
        var size = UInt32(MemoryLayout<(UInt32, UInt32)>.size)
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &pair) == noErr, pair.0 >= 1, pair.1 >= 1 else { return [0, 1] }
        return [Int(pair.0) - 1, Int(pair.1) - 1]
    }

    /// PID holding the device in hog mode, or nil.
    static func hogOwner(_ dev: AudioObjectID) -> pid_t? {
        guard let pid = try? get(dev, kAudioDevicePropertyHogMode, pid_t(-1)), pid != -1 else { return nil }
        return pid
    }

    static func u32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> Int {
        Int((try? get(obj, sel, UInt32(0), scope: scope)) ?? 0)
    }

    /// Request an IO buffer size for this process's use of `dev`, clamped to `kAudioDevicePropertyBufferFrameSizeRange`.
    static func setBufferFrames(_ dev: AudioObjectID, _ frames: Int) {
        var range = AudioValueRange(mMinimum: 0, mMaximum: 0)
        if let r = try? get(dev, kAudioDevicePropertyBufferFrameSizeRange, range) { range = r }
        var n = UInt32(frames)
        if range.mMaximum > 0 { n = UInt32(min(max(Double(frames), range.mMinimum), range.mMaximum)) }
        var a = addr(kAudioDevicePropertyBufferFrameSize)
        _ = AudioObjectSetPropertyData(dev, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &n)
    }

    static func objectID(forUID uid: String) -> AudioObjectID? {
        var a = addr(kAudioHardwarePropertyTranslateUIDToDevice)
        var cf = uid as CFString
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = withUnsafeMutablePointer(to: &cf) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
        }
        return st == noErr && id != kAudioObjectUnknown ? id : nil
    }
}
