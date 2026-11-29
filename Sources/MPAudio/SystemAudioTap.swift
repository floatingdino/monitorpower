import CoreAudio
import Foundation

/// Process-tap spike: capture the mixed output of all processes (optionally excluding some, and by default
/// excluding this process), optionally muting the originals, through a process-private aggregate device.
///
/// Flow (see `docs/process-tap.md`):
/// 1. `CATapDescription` (global stereo/mono tap, exclusion list, mute behaviour, private) →
///    `AudioHardwareCreateProcessTap` → tap `AudioObjectID`, read `kAudioTapPropertyUID` / `kAudioTapPropertyFormat`.
/// 2. Private aggregate device with the tap in `kAudioAggregateDeviceTapListKey` (drift-compensated) and,
///    optionally, a real output device as clock main sub-device.
/// 3. One IOProc on the aggregate: the tap's audio arrives in the *input* buffer list (after any input channels
///    of the sub-device), and the output buffer list feeds the sub-device. A later EQ stage processes in between.
///
/// Requires macOS 14.2+ and the "System Audio Recording" TCC permission for the responsible process; without
/// it, creation succeeds but the tap delivers silence. Nothing here prompts synchronously or waits for a prompt.
public final class SystemAudioTap {

    /// What happens to the tapped processes' audio on its original device.
    public enum MuteBehavior: Sendable {
        /// Original audio keeps playing (safe default for analysis).
        case unmuted
        /// Original audio is silenced only while our IOProc is running on the tap.
        case mutedWhenTapped
        /// Original audio is silenced as long as the tap exists.
        case muted

        var ca: CATapMuteBehavior {
            switch self {
            case .unmuted: return .unmuted
            case .mutedWhenTapped: return .mutedWhenTapped
            case .muted: return .muted
            }
        }
    }

    /// Tap construction options.
    public struct Options: Sendable {
        /// Mix down to mono instead of stereo.
        public var mono: Bool = false
        /// Exclude this process's own audio (so our corrected output isn't re-captured). Default true.
        public var excludeCurrentProcess: Bool = true
        /// Additional PIDs to exclude (only those currently known to the HAL as audio processes take effect).
        public var excludedPIDs: [pid_t] = []
        /// Mute behaviour of the original audio. Default `.unmuted`.
        public var muteBehavior: MuteBehavior = .unmuted
        /// Name shown in HAL diagnostics.
        public var name: String = "MonitorPower System Tap"
        /// Tap only these processes (an include-list) instead of all-but-excluded (T20). PIDs without
        /// a HAL audio-process object are skipped; `excludeCurrentProcess`/`excludedPIDs` are ignored.
        public var includedPIDs: [pid_t]? = nil
        /// Tap only audio destined for this output device (T20). With `stream` the tap follows that
        /// device stream's format; without, it is a stereo/mono mixdown restricted to the device.
        public var deviceUID: String? = nil
        /// Device stream index for `deviceUID` (0 = first output stream). Ignored without `deviceUID`.
        public var stream: Int? = nil

        public init(mono: Bool = false, excludeCurrentProcess: Bool = true, excludedPIDs: [pid_t] = [],
                    muteBehavior: MuteBehavior = .unmuted, name: String = "MonitorPower System Tap",
                    includedPIDs: [pid_t]? = nil, deviceUID: String? = nil, stream: Int? = nil) {
            self.mono = mono
            self.excludeCurrentProcess = excludeCurrentProcess
            self.excludedPIDs = excludedPIDs
            self.muteBehavior = muteBehavior
            self.name = name
            self.includedPIDs = includedPIDs
            self.deviceUID = deviceUID
            self.stream = stream
        }

        /// The `CATapDescription` these options describe (public CoreAudio API only).
        public func makeDescription() -> CATapDescription {
            let desc: CATapDescription
            if let pids = includedPIDs {
                let objs = pids.compactMap { SystemAudioTap.processObject(pid: $0) }
                if let uid = deviceUID, let stream {
                    desc = CATapDescription(processes: objs, deviceUID: uid, stream: UInt(max(0, stream)))
                } else {
                    desc = mono ? CATapDescription(monoMixdownOfProcesses: objs)
                                : CATapDescription(stereoMixdownOfProcesses: objs)
                    if let uid = deviceUID { desc.deviceUID = uid }
                }
            } else {
                var excluded: [AudioObjectID] = []
                if excludeCurrentProcess, let me = SystemAudioTap.processObject(pid: getpid()) { excluded.append(me) }
                excluded += excludedPIDs.compactMap { SystemAudioTap.processObject(pid: $0) }
                if let uid = deviceUID, let stream {
                    desc = CATapDescription(excludingProcesses: excluded, deviceUID: uid, stream: UInt(max(0, stream)))
                } else {
                    desc = mono ? CATapDescription(monoGlobalTapButExcludeProcesses: excluded)
                                : CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
                    if let uid = deviceUID { desc.deviceUID = uid }
                }
            }
            desc.name = name
            desc.isPrivate = true
            desc.muteBehavior = muteBehavior.ca
            return desc
        }
    }

    /// Per-cycle view handed to the realtime render block. Valid only during the call.
    public struct RenderContext {
        /// Full aggregate input list: sub-device input channels first, then the tap's channels.
        public let input: UnsafePointer<AudioBufferList>
        /// Output list of the clock/output sub-device (empty when the tap was started without an output device).
        /// Pre-zeroed; write processed audio here.
        public let output: UnsafeMutablePointer<AudioBufferList>
        /// Frames in this cycle.
        public let frameCount: Int
        /// Index (into the flattened input channels) of the tap's first channel.
        public let tapFirstChannel: Int
        /// Number of tap channels (1 or 2).
        public let tapChannelCount: Int
        /// HAL timestamps for the cycle.
        public let inputTime: AudioTimeStamp
        public let outputTime: AudioTimeStamp

        /// Memberwise initialiser (T20): lets tests drive render blocks with their own buffer lists,
        /// without Core Audio. The pointers must stay valid for the duration of the call.
        public init(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>,
                    frameCount: Int, tapFirstChannel: Int, tapChannelCount: Int,
                    inputTime: AudioTimeStamp = AudioTimeStamp(), outputTime: AudioTimeStamp = AudioTimeStamp()) {
            self.input = input
            self.output = output
            self.frameCount = frameCount
            self.tapFirstChannel = tapFirstChannel
            self.tapChannelCount = tapChannelCount
            self.inputTime = inputTime
            self.outputTime = outputTime
        }

        /// Pointer + stride to read tap channel `c` (0-based within the tap), or nil if absent.
        public func tapChannel(_ c: Int) -> (UnsafePointer<Float>, stride: Int)? {
            channel(UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)), tapFirstChannel + c)
                .map { (UnsafePointer($0.0), $0.1) }
        }

        /// Pointer + stride to write output channel `c` (0-based device channel), or nil if absent.
        public func outputChannel(_ c: Int) -> (UnsafeMutablePointer<Float>, stride: Int)? {
            channel(UnsafeMutableAudioBufferListPointer(output), c)
        }

        /// Copy tap channels straight to output channels `[firstOutputChannel, firstOutputChannel + tapChannelCount)`.
        /// The "no EQ yet" passthrough a later engine replaces.
        public func passthrough(toOutputChannel firstOutputChannel: Int = 0, gain: Float = 1) {
            for c in 0..<tapChannelCount {
                guard let (src, ss) = tapChannel(c), let (dst, ds) = outputChannel(firstOutputChannel + c) else { continue }
                for i in 0..<frameCount { dst[i * ds] = src[i * ss] * gain }
            }
        }

        private func channel(_ abl: UnsafeMutableAudioBufferListPointer, _ index: Int) -> (UnsafeMutablePointer<Float>, Int)? {
            var remaining = index
            for b in abl {
                let n = Int(b.mNumberChannels)
                if remaining < n {
                    guard let d = b.mData?.assumingMemoryBound(to: Float.self) else { return nil }
                    return (d + remaining, n)
                }
                remaining -= n
            }
            return nil
        }
    }

    /// Realtime render callback: called on the HAL IO thread. Must not allocate, lock, log or call ObjC.
    public typealias RenderBlock = (RenderContext) -> Void

    /// HAL object ID of the tap.
    public let tapID: AudioObjectID
    /// Tap UID (`kAudioTapPropertyUID`), used to reference it from aggregates.
    public let tapUID: String
    /// The tap's stream format (sample rate follows the tapped output device; typically 2-ch Float32).
    public let format: AudioStreamBasicDescription
    /// The options the tap was created with.
    public let options: Options

    private var aggregate: PrivateAggregateDevice?
    private var procID: AudioDeviceIOProcID?
    private var destroyed = false
    /// IO cycle counter written by the IO thread (aligned word store), read by ``ioCycleCount``.
    private let cycleCounter: UnsafeMutablePointer<Int> = {
        let p = UnsafeMutablePointer<Int>.allocate(capacity: 1); p.initialize(to: 0); return p
    }()

    /// Create the tap (no I/O yet, no prompt observed at this stage on macOS 26). The tap is built
    /// from `options.makeDescription()` (global, process include-list and/or device-scoped).
    public convenience init(options: Options = Options()) throws {
        try self.init(description: options.makeDescription(), options: options)
    }

    /// Create a tap from a prepared `CATapDescription` (T20), e.g. one MPEngine built itself.
    /// `options` is kept for `name` (aggregate naming) and reference; its tap fields are not
    /// applied. The description is used as is (set `isPrivate` yourself if wanted).
    public init(description desc: CATapDescription, options: Options = Options()) throws {
        self.options = options
        var id = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(desc, &id), "AudioHardwareCreateProcessTap")
        tapID = id
        do {
            tapUID = try HAL.getString(id, HAL.address(kAudioTapPropertyUID))
            format = try HAL.get(id, HAL.address(kAudioTapPropertyFormat), initial: AudioStreamBasicDescription())
        } catch {
            AudioHardwareDestroyProcessTap(id)
            throw error
        }
    }

    deinit {
        invalidate()
        cycleCounter.deallocate()
    }

    /// Number of IOProc callbacks since the last ``start(outputDeviceUID:startTimeout:render:)``.
    public var ioCycleCount: Int { cycleCounter.pointee }

    /// Poll (bounded, non-blocking for prompts) until the IOProc has run at least once.
    ///
    /// Observed on macOS 26: when the responsible process lacks System Audio Recording permission, coreaudiod
    /// asks TCC (which may show a prompt to whoever is at the screen), gets "denied/pending", and the aggregate's
    /// IOProc is simply **never called** — `AudioDeviceStart` still returns `noErr`. So a `false` here usually
    /// means "permission missing"; check ``AudioPermissions/systemAudioCapture()``. (Until T29 the aggregate was
    /// created with `kAudioAggregateDeviceTapAutoStartKey = 1`, which produced the same symptom with permission
    /// granted whenever no tapped process was playing; the aggregate is now created without tap auto-start.)
    public func waitForFirstCycle(timeout: TimeInterval = 1) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while cycleCounter.pointee == 0 && Date() < deadline { usleep(5_000) }
        return cycleCounter.pointee > 0
    }

    /// HAL ID of the running aggregate device (nil when stopped).
    public var aggregateDeviceID: AudioObjectID? { aggregate?.id }

    /// Nominal sample rate of the aggregate (= the output device's rate when one is given; the tap is
    /// drift-compensated/resampled to it).
    public var aggregateSampleRate: Double? {
        aggregate.flatMap { try? HAL.get($0.id, HAL.address(kAudioDevicePropertyNominalSampleRate), initial: Float64(0)) }
    }

    /// Build the aggregate and start the IOProc.
    /// - Parameters:
    ///   - outputDeviceUID: optional real (or virtual) device used as clock and render destination. Nil → tap-only
    ///     aggregate whose output list is empty (a "null sink").
    ///   - startTimeout: how long to wait for the aggregate to publish the tap's input channels.
    ///   - render: realtime block (see ``RenderBlock``).
    ///   - bufferFrameSize: optional IO buffer size (frames) requested on the aggregate *before*
    ///     `AudioDeviceStart` (clamped to `kAudioDevicePropertyBufferFrameSizeRange`), so the IOProc
    ///     starts at that size without a reconfiguration. Nil keeps the HAL default.
    public func start(outputDeviceUID: String? = nil, startTimeout: TimeInterval = 2,
                      bufferFrameSize: Int? = nil, render: @escaping RenderBlock) throws {
        precondition(!destroyed, "tap invalidated")
        guard aggregate == nil else { return }
        var subInputs = 0, subOutputs = 0
        if let uid = outputDeviceUID {
            guard let dev = AudioDevice.lookup(uid: uid) else { throw MPAudioError.deviceNotFound(uid: uid) }
            subInputs = dev.inputChannels
            subOutputs = dev.outputChannels
        }
        let tapChannels = Int(format.mChannelsPerFrame)
        let agg = try PrivateAggregateDevice(name: "\(options.name) Aggregate",
                                             subDeviceUIDs: outputDeviceUID.map { [$0] } ?? [],
                                             taps: [tapUID], tapAutoStart: false)
        guard agg.waitForChannels(input: subInputs + tapChannels, output: subOutputs, timeout: startTimeout) else {
            agg.destroy()
            throw MPAudioError.timeout("tap aggregate did not publish \(subInputs + tapChannels) input channels")
        }
        let tapFirst = HAL.channelCount(agg.id, scope: kAudioObjectPropertyScopeInput) - tapChannels
        let counter = cycleCounter
        counter.pointee = 0
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, agg.id, nil) { _, inInput, inInputTime, outOutput, inOutputTime in
            counter.pointee &+= 1
            let out = UnsafeMutableAudioBufferListPointer(outOutput)
            for b in out { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
            let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
            let frames = inList.first.map { Int($0.mDataByteSize) / (4 * max(1, Int($0.mNumberChannels))) } ?? 0
            render(RenderContext(input: inInput, output: outOutput, frameCount: frames, tapFirstChannel: tapFirst,
                                 tapChannelCount: tapChannels, inputTime: inInputTime.pointee,
                                 outputTime: inOutputTime.pointee))
        }
        guard status == noErr, let proc else {
            agg.destroy()
            throw MPAudioError.coreAudio(status: status, operation: "AudioDeviceCreateIOProcIDWithBlock(tap)")
        }
        if let bufferFrameSize { Self.setBufferFrameSize(agg.id, bufferFrameSize) }
        let startStatus = AudioDeviceStart(agg.id, proc)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(agg.id, proc)
            agg.destroy()
            throw MPAudioError.coreAudio(status: startStatus, operation: "AudioDeviceStart(tap aggregate)")
        }
        aggregate = agg
        procID = proc
    }

    /// Stop the IOProc and destroy the aggregate. The tap itself stays valid and can be started again.
    public func stop() {
        if let agg = aggregate, let proc = procID {
            AudioDeviceStop(agg.id, proc)
            AudioDeviceDestroyIOProcID(agg.id, proc)
        }
        aggregate?.destroy()
        aggregate = nil
        procID = nil
    }

    /// Stop and destroy the tap. Called automatically on deinit.
    public func invalidate() {
        stop()
        guard !destroyed else { return }
        destroyed = true
        AudioHardwareDestroyProcessTap(tapID)
    }

    /// Requests `frames` as this process's IO buffer size on `device`, clamped to the device's
    /// `kAudioDevicePropertyBufferFrameSizeRange`. Returns the size the device reports afterwards.
    @discardableResult
    static func setBufferFrameSize(_ device: AudioObjectID, _ frames: Int) -> Int? {
        var target = UInt32(max(1, frames))
        if let range = try? HAL.get(device, HAL.address(kAudioDevicePropertyBufferFrameSizeRange),
                                    initial: AudioValueRange(mMinimum: 0, mMaximum: 0)), range.mMaximum > 0 {
            target = UInt32(min(max(Double(target), range.mMinimum), range.mMaximum))
        }
        try? HAL.set(device, HAL.address(kAudioDevicePropertyBufferFrameSize), target)
        return (try? HAL.get(device, HAL.address(kAudioDevicePropertyBufferFrameSize), initial: UInt32(0))).map(Int.init)
    }

    /// IO buffer size of the running aggregate in frames (nil when stopped).
    public var bufferFrameSize: Int? {
        aggregate.flatMap { try? HAL.get($0.id, HAL.address(kAudioDevicePropertyBufferFrameSize), initial: UInt32(0)) }
            .map(Int.init)
    }

    // MARK: Process objects

    /// The HAL's audio-process object for a PID (`kAudioHardwarePropertyTranslatePIDToProcessObject`), or nil
    /// if the process has no audio presence.
    public static func processObject(pid: pid_t) -> AudioObjectID? {
        var addr = HAL.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var qualifier = pid
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                                UInt32(MemoryLayout<pid_t>.size), &qualifier, &size, &id)
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    /// A process known to the HAL as an audio client.
    public struct AudioProcess: Sendable, Hashable {
        public let objectID: AudioObjectID
        public let pid: pid_t
        public let bundleID: String
        /// True while the process is producing output.
        public let isRunningOutput: Bool
    }

    /// All audio client processes (`kAudioHardwarePropertyProcessObjectList`).
    public static func audioProcesses() -> [AudioProcess] {
        let ids = (try? HAL.getArray(AudioObjectID(kAudioObjectSystemObject),
                                     HAL.address(kAudioHardwarePropertyProcessObjectList), of: AudioObjectID.self)) ?? []
        return ids.map { id in
            AudioProcess(
                objectID: id,
                pid: (try? HAL.get(id, HAL.address(kAudioProcessPropertyPID), initial: pid_t(0))) ?? 0,
                bundleID: (try? HAL.getString(id, HAL.address(kAudioProcessPropertyBundleID))) ?? "",
                isRunningOutput: ((try? HAL.get(id, HAL.address(kAudioProcessPropertyIsRunningOutput), initial: UInt32(0))) ?? 0) != 0)
        }
    }
}
