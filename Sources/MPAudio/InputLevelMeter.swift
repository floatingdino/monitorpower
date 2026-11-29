import CoreAudio
import Foundation

/// Continuous input level meter: a lightweight IOProc on one input device that only *reads* chosen channels.
///
/// * No output is opened: the IOProc's output streams are switched off for this IOProc
///   (`kAudioDevicePropertyIOProcStreamUsage`, best effort) and any output buffer the HAL still hands over is written
///   as silence, so nothing is ever added to what the device plays.
/// * Lock-free readout: the IO thread writes plain words; ``read()`` returns peak-hold (and a clip flag) since the
///   previous read plus an RMS averaged over ~300 ms. One reader (e.g. a UI timer) is expected.
/// * Needs the Microphone permission to receive non-silent input (from any input device, incl. virtual ones).
///   Starting it on a physical microphone may therefore trigger the system prompt — start it only on a user action.
public final class InputLevelMeter: @unchecked Sendable {
    /// One channel's reading.
    public struct Level: Sendable, Equatable {
        /// Highest |sample| since the previous read, dBFS (silence: ``InputLevelMeter/floorDB``).
        public var peakDBFS: Double
        /// RMS over ~300 ms, dBFS.
        public var rmsDBFS: Double
        /// A sample reached ≥ −0.01 dBFS since the previous read.
        public var clipped: Bool
        public init(peakDBFS: Double, rmsDBFS: Double, clipped: Bool) {
            self.peakDBFS = peakDBFS; self.rmsDBFS = rmsDBFS; self.clipped = clipped
        }
    }

    /// Reading for silence.
    public static let floorDB = -120.0
    /// RMS averaging time constant.
    public static let rmsSeconds = 0.3
    static let clipThreshold: Float = 0.9989   // −0.0095 dBFS

    public let deviceUID: String
    /// 0-based input channels metered.
    public let channels: [Int]
    public let ioBufferFrames: Int?

    private let lock = NSLock()
    private var deviceID: AudioObjectID?
    private var procID: AudioDeviceIOProcID?
    private let state: MeterState

    /// - Parameters:
    ///   - channels: 0-based input channels of the device (1…16).
    ///   - ioBufferFrames: optional per-client buffer request (nil leaves the device's).
    public init(deviceUID: String, channels: [Int], ioBufferFrames: Int? = nil) {
        self.deviceUID = deviceUID
        self.channels = channels
        self.ioBufferFrames = ioBufferFrames
        state = MeterState(channels: channels)
    }

    deinit { stop() }

    public var isRunning: Bool { lock.withLock { procID != nil } }
    /// IO cycles since the last start.
    public var cycles: Int { state.cycles.pointee }
    /// Device nominal rate while running (0 otherwise).
    public var sampleRate: Double { state.rate.pointee }

    /// Starts metering. Throws `MPAudioError` for a missing device, invalid channels or HAL failures, and
    /// `.timeout` when no IO cycle arrives within `firstCycleTimeout` (device stalled). Idempotent.
    public func start(firstCycleTimeout: TimeInterval = 2) throws {
        try lock.withLock {
            guard procID == nil else { return }
            guard !channels.isEmpty, channels.count <= 16 else {
                throw MPAudioError.invalidConfiguration("meter needs 1…16 channels")
            }
            guard let dev = AudioDevice.lookup(uid: deviceUID) else { throw MPAudioError.deviceNotFound(uid: deviceUID) }
            for c in channels where c < 0 || c >= dev.inputChannels {
                throw MPAudioError.invalidChannel(deviceUID: deviceUID, channel: c, available: dev.inputChannels)
            }
            guard HAL.isFloat32IO(dev.id, scope: kAudioObjectPropertyScopeInput) else {
                throw MPAudioError.invalidConfiguration("\(dev.name) input is not Float32 linear PCM")
            }
            if let want = ioBufferFrames { SystemAudioTap.setBufferFrameSize(dev.id, want) }
            state.reset(rate: dev.nominalSampleRate > 0 ? dev.nominalSampleRate : 48_000)
            let st = state
            var pid: AudioDeviceIOProcID?
            try check(AudioDeviceCreateIOProcIDWithBlock(&pid, dev.id, nil) { _, inInput, _, outOutput, _ in
                for b in UnsafeMutableAudioBufferListPointer(outOutput) { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
                st.accumulate(UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput)))
            }, "AudioDeviceCreateIOProcIDWithBlock(meter)")
            guard let pid else { throw MPAudioError.coreAudio(status: -1, operation: "AudioDeviceCreateIOProcIDWithBlock(meter)") }
            Self.disableOutputStreams(device: dev.id, proc: pid)
            do { try check(AudioDeviceStart(dev.id, pid), "AudioDeviceStart(meter)") }
            catch { AudioDeviceDestroyIOProcID(dev.id, pid); throw error }
            deviceID = dev.id
            procID = pid
        }
        let deadline = Date().addingTimeInterval(firstCycleTimeout)
        while state.cycles.pointee == 0 && Date() < deadline { usleep(2_000) }
        if state.cycles.pointee == 0 {
            stop()
            throw MPAudioError.timeout("no input cycle from \(deviceUID) within \(firstCycleTimeout) s")
        }
    }

    /// Stops metering and destroys the IOProc. Idempotent.
    public func stop() {
        lock.withLock {
            if let dev = deviceID, let pid = procID {
                AudioDeviceStop(dev, pid)
                AudioDeviceDestroyIOProcID(dev, pid)
            }
            deviceID = nil
            procID = nil
        }
    }

    /// Per-channel reading (in `channels` order); resets peak-hold and the clip flag.
    public func read() -> [Level] { state.read() }

    /// Best effort: switch off every output stream for our IOProc so the meter never takes part in output.
    static func disableOutputStreams(device: AudioObjectID, proc: AudioDeviceIOProcID) {
        var addr = HAL.address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectHasProperty(device, &addr),
              AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { raw.deallocate() }
        let usage = raw.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        usage.pointee.mIOProc = unsafeBitCast(proc, to: UnsafeMutableRawPointer.self)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return }
        let n = Int(usage.pointee.mNumberStreams)
        let flags = raw.advanced(by: MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!)
            .assumingMemoryBound(to: UInt32.self)
        for i in 0..<n { flags[i] = 0 }
        _ = AudioObjectSetPropertyData(device, &addr, 0, nil, size, raw)
    }

    // MARK: Pure math (tested offline)

    /// dBFS of a linear value, floored at ``floorDB``.
    public static func dbfs(_ linear: Double) -> Double { linear > 0 ? max(floorDB, 20 * log10(linear)) : floorDB }
}

/// IO-thread state (raw storage only).
final class MeterState: @unchecked Sendable {
    let count: Int
    let channelIndex: UnsafeMutablePointer<Int>
    let peak: UnsafeMutablePointer<Float>
    let meanSquare: UnsafeMutablePointer<Float>
    let clip: UnsafeMutablePointer<Bool>
    let cycles: UnsafeMutablePointer<Int>
    let rate: UnsafeMutablePointer<Double>

    init(channels: [Int]) {
        count = channels.count
        channelIndex = .allocate(capacity: max(1, count)); channelIndex.initialize(from: channels, count: count)
        peak = .allocate(capacity: max(1, count)); peak.initialize(repeating: 0, count: max(1, count))
        meanSquare = .allocate(capacity: max(1, count)); meanSquare.initialize(repeating: 0, count: max(1, count))
        clip = .allocate(capacity: max(1, count)); clip.initialize(repeating: false, count: max(1, count))
        cycles = .allocate(capacity: 1); cycles.initialize(to: 0)
        rate = .allocate(capacity: 1); rate.initialize(to: 0)
    }

    deinit {
        channelIndex.deallocate(); peak.deallocate(); meanSquare.deallocate(); clip.deallocate()
        cycles.deallocate(); rate.deallocate()
    }

    func reset(rate r: Double) {
        for c in 0..<count { peak[c] = 0; meanSquare[c] = 0; clip[c] = false }
        cycles.pointee = 0
        rate.pointee = r
    }

    /// IO thread.
    @inline(__always)
    func accumulate(_ abl: UnsafeMutableAudioBufferListPointer) {
        for c in 0..<count {
            var remaining = channelIndex[c]
            for b in abl {
                let n = Int(b.mNumberChannels)
                if remaining < n {
                    if let d = b.mData?.assumingMemoryBound(to: Float.self), n > 0 {
                        let frames = Int(b.mDataByteSize) / (4 * n)
                        accumulate(channel: c, base: d + remaining, stride: n, frames: frames)
                    }
                    break
                }
                remaining -= n
            }
        }
        cycles.pointee &+= 1
    }

    @inline(__always)
    func accumulate(channel c: Int, base: UnsafePointer<Float>, stride: Int, frames: Int) {
        guard frames > 0 else { return }
        var pk: Float = 0, sum: Float = 0
        for i in 0..<frames { let v = base[i * stride]; let a = abs(v); if a > pk { pk = a }; sum += v * v }
        if pk > peak[c] { peak[c] = pk }
        if pk >= InputLevelMeter.clipThreshold { clip[c] = true }
        let decay = Float(exp(-Double(frames) / max(1, rate.pointee * InputLevelMeter.rmsSeconds)))
        meanSquare[c] = meanSquare[c] * decay + (sum / Float(frames)) * (1 - decay)
    }

    func read() -> [InputLevelMeter.Level] {
        (0..<count).map { c in
            let p = peak[c], ms = meanSquare[c], cl = clip[c]
            peak[c] = 0; clip[c] = false
            return .init(peakDBFS: InputLevelMeter.dbfs(Double(p)), rmsDBFS: InputLevelMeter.dbfs(Double(ms).squareRoot()), clipped: cl)
        }
    }
}

extension InputLevelMeter {
    /// Feeds planar samples through the same IO-thread accumulation (for tests and offline previews).
    public func feedForTesting(_ planar: [[Float]], sampleRate: Double) {
        if state.rate.pointee <= 0 { state.rate.pointee = sampleRate }
        for (c, ch) in planar.enumerated() where c < state.count {
            ch.withUnsafeBufferPointer { state.accumulate(channel: c, base: $0.baseAddress!, stride: 1, frames: ch.count) }
        }
        state.cycles.pointee &+= 1
    }
}
