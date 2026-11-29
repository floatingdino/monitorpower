import CoreAudio
import Foundation

// Design note — why AudioDeviceIOProc and not AVAudioEngine / AUHAL:
// * AVAudioEngine binds to one device per engine (input+output must share it unless you juggle two
//   engines with independent clocks), hides the HAL sample-time timeline, and may reconfigure on
//   default-device changes. AUHAL is similar but splits input and output into separate render callbacks.
// * A single HAL IOProc on one device (or on a process-private aggregate built from two devices) gets the
//   input and output buffers *in the same callback* together with `inInputTime`/`inOutputTime` sample
//   times on one clock. That lets us place every output sample and every captured sample on a common
//   timeline, which is exactly what a measurement needs (sample-accurate on one device; drift-compensated
//   by the HAL when two devices are combined). It also never touches system defaults.

/// One synchronous play+record measurement run.
///
/// Plays `signal` on chosen output channels of one device while recording chosen input channels of the same
/// or another device. When the devices differ, a process-private aggregate device is created with the output
/// device as clock main and drift compensation on the input device; it is destroyed afterwards.
///
/// Recording alignment: `recording[c][0]` was captured at the same device sample time at which the HAL was
/// asked to present `signal[0]`. Any delay you see in the recording is therefore the real round-trip
/// (driver/converter latencies + safety offsets + acoustic/cable path). The HAL-reported figures are in
/// ``PlayRecordResult/outputLatency``/``PlayRecordResult/inputLatency``.
///
/// Safety: output is limited by the mandatory ``Configuration/maxOutputGainDB`` ceiling, and output to a
/// non-virtual device is refused unless ``Configuration/allowPhysicalOutput`` is set. Device sample rates are
/// never changed: the requested rate must equal both devices' nominal rate.
public final class PlayRecordSession: Sendable {

    /// Conservative default ceiling for ``Configuration/maxOutputGainDB``: −40 dBFS peak.
    public static let conservativeMaxOutputGainDB: Double = -40

    /// Everything a run needs. Channel indices are 0-based device channels within the scope.
    public struct Configuration: Sendable {
        /// UID of the device to play on.
        public var outputDeviceUID: String
        /// 0-based output channels to drive. `signal` must have one row per channel, or exactly one row (broadcast).
        public var outputChannels: [Int]
        /// UID of the device to record from (may equal `outputDeviceUID`).
        public var inputDeviceUID: String
        /// 0-based input channels to capture.
        public var inputChannels: [Int]
        /// Requested sample rate. Must match both devices' nominal rate (rates are never changed).
        public var sampleRate: Double
        /// Hard output ceiling in dBFS (peak). If the signal's peak exceeds it, the whole signal is scaled down.
        /// There is intentionally no default; use ``PlayRecordSession/conservativeMaxOutputGainDB`` (−40) unless you
        /// have a reason to go louder. Values above 0 are rejected.
        public var maxOutputGainDB: Double
        /// Extra recording after the signal ends, to catch the latency + reverb tail.
        public var tailSeconds: Double
        /// Silence played (and not recorded) before the signal, to let the devices settle.
        public var warmupSeconds: Double
        /// Must be true to play on anything that is not a `.virtual` transport device.
        public var allowPhysicalOutput: Bool
        /// Extra wall-clock allowance beyond the expected duration before throwing ``MPAudioError/timeout(_:)``.
        public var timeoutSlackSeconds: Double

        public init(outputDeviceUID: String, outputChannels: [Int],
                    inputDeviceUID: String, inputChannels: [Int],
                    sampleRate: Double, maxOutputGainDB: Double,
                    tailSeconds: Double = 0.5, warmupSeconds: Double = 0.1,
                    allowPhysicalOutput: Bool = false, timeoutSlackSeconds: Double = 3) {
            self.outputDeviceUID = outputDeviceUID
            self.outputChannels = outputChannels
            self.inputDeviceUID = inputDeviceUID
            self.inputChannels = inputChannels
            self.sampleRate = sampleRate
            self.maxOutputGainDB = maxOutputGainDB
            self.tailSeconds = tailSeconds
            self.warmupSeconds = warmupSeconds
            self.allowPhysicalOutput = allowPhysicalOutput
            self.timeoutSlackSeconds = timeoutSlackSeconds
        }
    }

    public let configuration: Configuration

    /// Create a session. Nothing is opened until ``run(signal:)``.
    public init(_ configuration: Configuration) {
        self.configuration = configuration
    }

    /// Mono convenience: play `signal` on every configured output channel.
    public func run(signal: [Float]) throws -> PlayRecordResult {
        try run(signal: [signal])
    }

    /// Async wrapper that runs the blocking I/O off the caller's executor.
    public func runAsync(signal: [[Float]]) async throws -> PlayRecordResult {
        let s = self
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(with: Result { try s.run(signal: signal) })
            }
        }
    }

    /// Play `signal` (one row per output channel, or one row broadcast) and record. Blocks until done.
    public func run(signal: [[Float]]) throws -> PlayRecordResult {
        let cfg = configuration
        // ---- Validate
        guard cfg.maxOutputGainDB.isFinite, cfg.maxOutputGainDB <= 0 else {
            throw MPAudioError.invalidConfiguration("maxOutputGainDB must be finite and <= 0 dBFS")
        }
        guard !cfg.outputChannels.isEmpty, !cfg.inputChannels.isEmpty else {
            throw MPAudioError.invalidConfiguration("need at least one output and one input channel")
        }
        guard !signal.isEmpty, let length = signal.first?.count, length > 0,
              signal.allSatisfy({ $0.count == length }) else {
            throw MPAudioError.invalidConfiguration("signal must be non-empty with equal-length rows")
        }
        guard signal.count == 1 || signal.count == cfg.outputChannels.count else {
            throw MPAudioError.invalidConfiguration("signal rows (\(signal.count)) must be 1 or match outputChannels")
        }
        guard cfg.sampleRate > 0, cfg.tailSeconds >= 0, cfg.warmupSeconds >= 0 else {
            throw MPAudioError.invalidConfiguration("sampleRate/tail/warmup out of range")
        }
        guard let outDev = AudioDevice.lookup(uid: cfg.outputDeviceUID) else {
            throw MPAudioError.deviceNotFound(uid: cfg.outputDeviceUID)
        }
        guard let inDev = AudioDevice.lookup(uid: cfg.inputDeviceUID) else {
            throw MPAudioError.deviceNotFound(uid: cfg.inputDeviceUID)
        }
        if !outDev.isVirtual && !cfg.allowPhysicalOutput {
            throw MPAudioError.physicalOutputNotAllowed(deviceUID: outDev.uid)
        }
        for ch in cfg.outputChannels where ch < 0 || ch >= outDev.outputChannels {
            throw MPAudioError.invalidChannel(deviceUID: outDev.uid, channel: ch, available: outDev.outputChannels)
        }
        for ch in cfg.inputChannels where ch < 0 || ch >= inDev.inputChannels {
            throw MPAudioError.invalidChannel(deviceUID: inDev.uid, channel: ch, available: inDev.inputChannels)
        }
        for d in [outDev, inDev] where abs(d.nominalSampleRate - cfg.sampleRate) > 0.5 {
            throw MPAudioError.sampleRateMismatch(deviceUID: d.uid, nominal: d.nominalSampleRate, requested: cfg.sampleRate)
        }

        // ---- Gain guard
        let ceiling = Float(pow(10, cfg.maxOutputGainDB / 20))
        let peak = signal.reduce(Float(0)) { m, row in max(m, row.reduce(0) { max($0, abs($1)) }) }
        guard peak.isFinite else { throw MPAudioError.invalidConfiguration("signal contains NaN/Inf") }
        let scale: Float = peak > ceiling ? ceiling / peak : 1

        // ---- Choose the I/O device: the device itself, or a private aggregate for two devices.
        let sameDevice = outDev.id == inDev.id
        var aggregate: PrivateAggregateDevice?
        let ioDevice: AudioObjectID
        let outChannelOffset = 0
        let inChannelOffset: Int
        if sameDevice {
            ioDevice = outDev.id
            inChannelOffset = 0
        } else {
            let agg = try PrivateAggregateDevice(name: "MonitorPower PlayRecord",
                                                 subDeviceUIDs: [outDev.uid, inDev.uid], mainUID: outDev.uid,
                                                 driftCompensateUIDs: [inDev.uid])
            aggregate = agg
            // Channel order in an aggregate follows the sub-device list: output device's channels first.
            guard agg.waitForChannels(input: outDev.inputChannels + inDev.inputChannels,
                                      output: outDev.outputChannels + inDev.outputChannels) else {
                agg.destroy()
                throw MPAudioError.timeout("private aggregate did not publish its channels")
            }
            ioDevice = agg.id
            inChannelOffset = outDev.inputChannels
        }
        defer { aggregate?.destroy() }
        for scope in [kAudioObjectPropertyScopeOutput, kAudioObjectPropertyScopeInput] where !HAL.isFloat32IO(ioDevice, scope: scope) {
            throw MPAudioError.invalidConfiguration("device \(ioDevice) IO format is not Float32 linear PCM")
        }

        // ---- Prepare realtime state
        let sr = cfg.sampleRate
        let recordLength = length + Int((cfg.tailSeconds * sr).rounded())
        let warmup = Int((cfg.warmupSeconds * sr).rounded())
        let state = IOState(signal: signal, scale: scale, outChannels: cfg.outputChannels.map { $0 + outChannelOffset },
                            inChannels: cfg.inputChannels.map { $0 + inChannelOffset },
                            outLayout: HAL.bufferChannelCounts(ioDevice, scope: kAudioObjectPropertyScopeOutput),
                            inLayout: HAL.bufferChannelCounts(ioDevice, scope: kAudioObjectPropertyScopeInput),
                            recordLength: recordLength, warmupFrames: warmup)
        defer { state.deallocate() }

        let overloads = OverloadCounter(device: ioDevice)
        defer { overloads.stop() }

        var procID: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, ioDevice, nil) { _, inInput, inInputTime, outOutput, inOutputTime in
            state.process(input: inInput, inputTime: inInputTime, output: outOutput, outputTime: inOutputTime)
        }, "AudioDeviceCreateIOProcIDWithBlock")
        guard let procID else { throw MPAudioError.coreAudio(status: -1, operation: "AudioDeviceCreateIOProcIDWithBlock") }
        defer { AudioDeviceDestroyIOProcID(ioDevice, procID) }

        try check(AudioDeviceStart(ioDevice, procID), "AudioDeviceStart")
        let expected = Double(warmup + recordLength) / sr
        let deadline = Date().addingTimeInterval(expected + cfg.timeoutSlackSeconds)
        while !state.isDone && Date() < deadline { usleep(5_000) }
        AudioDeviceStop(ioDevice, procID)
        guard state.isDone else {
            throw MPAudioError.timeout("I/O on device \(ioDevice) produced \(state.recordedFrames)/\(recordLength) frames; "
                                       + "cycles=\(state.cycles)")
        }

        let outLat = outDev.latency(input: false)
        let inLat = inDev.latency(input: true)
        return PlayRecordResult(
            recording: state.recordingArrays(),
            sampleRate: sr,
            signalFrames: length,
            appliedGainDB: Double(20 * log10(scale)),
            outputLatency: outLat,
            inputLatency: inLat,
            usedPrivateAggregate: !sameDevice,
            overloadCount: overloads.count,
            discontinuityCount: state.discontinuities,
            ioCycles: state.cycles)
    }
}

/// The outcome of ``PlayRecordSession/run(signal:)``.
public struct PlayRecordResult: Sendable {
    /// One row per configured input channel; length = signal length + tail. Index 0 is time-aligned with signal[0].
    public var recording: [[Float]]
    /// Sample rate of `recording`.
    public var sampleRate: Double
    /// Length of the played signal in frames.
    public var signalFrames: Int
    /// Gain applied by the output guard (0 dB if the signal already respected the ceiling, negative otherwise).
    public var appliedGainDB: Double
    /// HAL-reported output-side latency of the output device.
    public var outputLatency: AudioDevice.Latency
    /// HAL-reported input-side latency of the input device.
    public var inputLatency: AudioDevice.Latency
    /// True when the devices differed and a private drift-compensated aggregate was used.
    public var usedPrivateAggregate: Bool
    /// `kAudioDeviceProcessorOverload` notifications seen during the run.
    public var overloadCount: Int
    /// IO cycles whose sample time did not follow the previous one (dropouts / timeline jumps).
    public var discontinuityCount: Int
    /// Number of IO callbacks processed.
    public var ioCycles: Int
    /// What the HAL says the round trip should be: output (latency + safety + stream) + input (same), in frames.
    public var reportedRoundTripFrames: Int { outputLatency.total + inputLatency.total }
    /// True if the run had no overloads and no discontinuities.
    public var isClean: Bool { overloadCount == 0 && discontinuityCount == 0 }

    /// Memberwise initialiser (T20), e.g. for fakes in hardware-free tests.
    public init(recording: [[Float]], sampleRate: Double, signalFrames: Int, appliedGainDB: Double = 0,
                outputLatency: AudioDevice.Latency = AudioDevice.Latency(device: 0, safetyOffset: 0, stream: 0, bufferFrames: 0),
                inputLatency: AudioDevice.Latency = AudioDevice.Latency(device: 0, safetyOffset: 0, stream: 0, bufferFrames: 0),
                usedPrivateAggregate: Bool = false, overloadCount: Int = 0, discontinuityCount: Int = 0, ioCycles: Int = 0) {
        self.recording = recording
        self.sampleRate = sampleRate
        self.signalFrames = signalFrames
        self.appliedGainDB = appliedGainDB
        self.outputLatency = outputLatency
        self.inputLatency = inputLatency
        self.usedPrivateAggregate = usedPrivateAggregate
        self.overloadCount = overloadCount
        self.discontinuityCount = discontinuityCount
        self.ioCycles = ioCycles
    }
}

// MARK: - Realtime state

/// All memory is allocated before `AudioDeviceStart`; `process` does no allocation, locking or ObjC.
private final class IOState: @unchecked Sendable {
    let outCount: Int
    let inCount: Int
    let length: Int
    let recordLength: Int
    let warmupFrames: Int
    let signal: UnsafeMutablePointer<Float>       // outCount * length, row-major (scaled)
    let recording: UnsafeMutablePointer<Float>    // inCount * recordLength
    // channel -> (buffer index, channel within buffer); -1 if unmapped
    let outMap: UnsafeMutablePointer<Int>
    let inMap: UnsafeMutablePointer<Int>

    // Written by the IO thread, read by the waiting thread after polling. Word-sized aligned stores.
    private let flags: UnsafeMutablePointer<Int>  // [done, recordedFrames, cycles, discontinuities]
    private var playStart: Double = -1
    private var lastOutTime: Double = -1
    private var lastFrames: Int = 0

    init(signal rows: [[Float]], scale: Float, outChannels: [Int], inChannels: [Int],
         outLayout: [Int], inLayout: [Int], recordLength: Int, warmupFrames: Int) {
        outCount = outChannels.count
        inCount = inChannels.count
        length = rows[0].count
        self.recordLength = recordLength
        self.warmupFrames = warmupFrames
        signal = .allocate(capacity: outCount * length)
        for c in 0..<outCount {
            let row = rows.count == 1 ? rows[0] : rows[c]
            for i in 0..<length { signal[c * length + i] = row[i] * scale }
        }
        recording = .allocate(capacity: inCount * recordLength)
        recording.initialize(repeating: 0, count: inCount * recordLength)
        func map(_ chans: [Int], _ layout: [Int]) -> UnsafeMutablePointer<Int> {
            let p = UnsafeMutablePointer<Int>.allocate(capacity: chans.count * 2)
            for (k, ch) in chans.enumerated() {
                var remaining = ch, buf = -1, sub = -1
                for (b, n) in layout.enumerated() {
                    if remaining < n { buf = b; sub = remaining; break }
                    remaining -= n
                }
                p[2 * k] = buf; p[2 * k + 1] = sub
            }
            return p
        }
        outMap = map(outChannels, outLayout)
        inMap = map(inChannels, inLayout)
        flags = .allocate(capacity: 4)
        flags.initialize(repeating: 0, count: 4)
    }

    func deallocate() {
        signal.deallocate(); recording.deallocate(); outMap.deallocate(); inMap.deallocate(); flags.deallocate()
    }

    var isDone: Bool { flags[0] != 0 }
    var recordedFrames: Int { flags[1] }
    var cycles: Int { flags[2] }
    var discontinuities: Int { flags[3] }

    func recordingArrays() -> [[Float]] {
        (0..<inCount).map { Array(UnsafeBufferPointer(start: recording + $0 * recordLength, count: recordLength)) }
    }

    func process(input: UnsafePointer<AudioBufferList>, inputTime: UnsafePointer<AudioTimeStamp>,
                 output: UnsafeMutablePointer<AudioBufferList>, outputTime: UnsafePointer<AudioTimeStamp>) {
        let outABL = UnsafeMutableAudioBufferListPointer(output)
        let inABL = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        // Silence everything first.
        for b in outABL { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
        flags[2] += 1
        guard flags[0] == 0 else { return }
        guard outputTime.pointee.mFlags.contains(.sampleTimeValid),
              inputTime.pointee.mFlags.contains(.sampleTimeValid) else { return }

        let outT = outputTime.pointee.mSampleTime
        let inT = inputTime.pointee.mSampleTime
        let outFrames = outABL.first.map { Int($0.mDataByteSize) / (MemoryLayout<Float>.size * max(1, Int($0.mNumberChannels))) } ?? 0
        let inFrames = inABL.first.map { Int($0.mDataByteSize) / (MemoryLayout<Float>.size * max(1, Int($0.mNumberChannels))) } ?? 0

        if playStart < 0 { playStart = outT + Double(warmupFrames) }
        if lastOutTime >= 0, abs(outT - (lastOutTime + Double(lastFrames))) > 0.5 { flags[3] += 1 }
        lastOutTime = outT
        lastFrames = outFrames

        // Output: frame i of this cycle is presented at outT + i.
        let outBase = Int(outT - playStart)
        if outBase + outFrames > 0 && outBase < length {
            for c in 0..<outCount {
                let b = outMap[2 * c], sub = outMap[2 * c + 1]
                guard b >= 0, b < outABL.count, let data = outABL[b].mData?.assumingMemoryBound(to: Float.self) else { continue }
                let stride = Int(outABL[b].mNumberChannels)
                let row = signal + c * length
                for i in 0..<outFrames {
                    let k = outBase + i
                    if k >= 0 && k < length { data[i * stride + sub] = row[k] }
                }
            }
        }

        // Input: frame i of this cycle was captured at inT + i.
        let inBase = Int(inT - playStart)
        if inBase + inFrames > 0 {
            var maxK = flags[1]
            for c in 0..<inCount {
                let b = inMap[2 * c], sub = inMap[2 * c + 1]
                guard b >= 0, b < inABL.count, let data = inABL[b].mData?.assumingMemoryBound(to: Float.self) else { continue }
                let stride = Int(inABL[b].mNumberChannels)
                let row = recording + c * recordLength
                for i in 0..<inFrames {
                    let k = inBase + i
                    if k >= 0 && k < recordLength { row[k] = data[i * stride + sub] }
                }
            }
            maxK = max(maxK, min(recordLength, inBase + inFrames))
            flags[1] = maxK
            if maxK >= recordLength { flags[0] = 1 }
        }
    }
}

/// Counts `kAudioDeviceProcessorOverload` notifications on a device while alive.
private final class OverloadCounter: @unchecked Sendable {
    private let device: AudioObjectID
    private let queue = DispatchQueue(label: "MPAudio.overload")
    private var block: AudioObjectPropertyListenerBlock?
    private var _count = 0

    init(device: AudioObjectID) {
        self.device = device
        var addr = HAL.address(kAudioDeviceProcessorOverload)
        let b: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?._count += 1 }
        if AudioObjectAddPropertyListenerBlock(device, &addr, queue, b) == noErr { block = b }
    }

    var count: Int { queue.sync { _count } }

    func stop() {
        guard let b = block else { return }
        var addr = HAL.address(kAudioDeviceProcessorOverload)
        _ = AudioObjectRemovePropertyListenerBlock(device, &addr, queue, b)
        block = nil
    }
}
