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

        public init(mono: Bool = false, excludeCurrentProcess: Bool = true, excludedPIDs: [pid_t] = [],
                    muteBehavior: MuteBehavior = .unmuted, name: String = "MonitorPower System Tap") {
            self.mono = mono
            self.excludeCurrentProcess = excludeCurrentProcess
            self.excludedPIDs = excludedPIDs
            self.muteBehavior = muteBehavior
            self.name = name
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

    /// Create the tap (no I/O yet, no prompt observed at this stage on macOS 26).
    public init(options: Options = Options()) throws {
        self.options = options
        var excluded: [AudioObjectID] = []
        if options.excludeCurrentProcess, let me = SystemAudioTap.processObject(pid: getpid()) { excluded.append(me) }
        excluded += options.excludedPIDs.compactMap { SystemAudioTap.processObject(pid: $0) }
        let desc = options.mono
            ? CATapDescription(monoGlobalTapButExcludeProcesses: excluded)
            : CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        desc.name = options.name
        desc.isPrivate = true
        desc.muteBehavior = options.muteBehavior.ca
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
    /// IOProc is simply **never called** — `AudioDeviceStart` still returns `noErr`. So a `false` here almost
    /// always means "permission missing"; check ``AudioPermissions/systemAudioCapture()``.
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
    public func start(outputDeviceUID: String? = nil, startTimeout: TimeInterval = 2,
                      render: @escaping RenderBlock) throws {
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
                                             taps: [tapUID])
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
