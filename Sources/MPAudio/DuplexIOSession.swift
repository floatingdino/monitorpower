import CoreAudio
import Foundation

/// One IOProc that receives input from one device and writes output to another (or the same) device.
///
/// * **Same device**: the IOProc runs on the device itself; input and output buffers arrive in the same callback.
/// * **Two devices**: a process-private aggregate (invisible to other apps, never a default, gone with the process)
///   with the *output* device as clock main and the input device drift-compensated. Aggregate channel order follows
///   the sub-device list (output device first), so the input device's channels start at ``inputChannelOffset``.
///
/// Nothing here changes sample rates, defaults or volumes; the only device property set is the optional per-client
/// IO buffer size. What is written to the output list is played — callers decide what may be rendered where
/// (MPHost's `PhysicalOutputGuard`). Not thread-safe: drive it from one control thread/queue.
public final class DuplexIOSession {
    /// The IOProc body (HAL IO thread; must be realtime-safe). The output list is **not** pre-zeroed.
    public typealias IOBlock = (_ input: UnsafePointer<AudioBufferList>, _ inputTime: UnsafePointer<AudioTimeStamp>,
                                _ output: UnsafeMutablePointer<AudioBufferList>, _ outputTime: UnsafePointer<AudioTimeStamp>) -> Void

    /// Why a session could not be built.
    public enum SessionError: Error, Equatable, CustomStringConvertible {
        /// The private aggregate did not publish the expected channels in time.
        case aggregateTimeout(expectedInputs: Int, expectedOutputs: Int)
        /// The device delivers something other than Float32 linear PCM to IOProcs.
        case notFloat32(scope: String)
        public var description: String {
            switch self {
            case let .aggregateTimeout(i, o): return "private aggregate did not publish \(i) inputs / \(o) outputs"
            case let .notFloat32(s): return "IO is not Float32 linear PCM (\(s))"
            }
        }
    }

    public let input: AudioDevice
    public let output: AudioDevice
    /// Device (or aggregate) the IOProc runs on.
    public let deviceID: AudioObjectID
    /// True when a private aggregate joins two devices.
    public var usesAggregate: Bool { aggregate != nil }
    /// Index of the input device's first channel in the IOProc's flattened input list.
    public let inputChannelOffset: Int
    /// Nominal rate of the IO device (the output device's rate when aggregated).
    public let sampleRate: Double
    /// IO buffer size in effect after the optional request.
    public let bufferFrames: Int
    public var isRunning: Bool { procID != nil && started }

    private let aggregate: PrivateAggregateDevice?
    private var procID: AudioDeviceIOProcID?
    private var started = false

    /// Builds the device/aggregate (no I/O yet).
    /// - Parameters:
    ///   - ioBufferFrames: per-client IO buffer request, clamped to the device range; nil leaves it.
    ///   - requireFloat32: refuse devices whose IO format is not Float32 (what realtime code here assumes).
    public init(input: AudioDevice, output: AudioDevice, ioBufferFrames: Int? = nil,
                name: String = "MonitorPower Duplex", channelTimeout: TimeInterval = 2, requireFloat32: Bool = true) throws {
        self.input = input
        self.output = output
        if input.id == output.id {
            deviceID = input.id
            aggregate = nil
            inputChannelOffset = 0
        } else {
            let agg = try PrivateAggregateDevice(name: name, subDeviceUIDs: [output.uid, input.uid], mainUID: output.uid,
                                                 driftCompensateUIDs: [input.uid])
            let ins = output.inputChannels + input.inputChannels, outs = output.outputChannels + input.outputChannels
            guard agg.waitForChannels(input: ins, output: outs, timeout: channelTimeout) else {
                agg.destroy()
                throw SessionError.aggregateTimeout(expectedInputs: ins, expectedOutputs: outs)
            }
            deviceID = agg.id
            aggregate = agg
            inputChannelOffset = output.inputChannels
        }
        if requireFloat32 {
            for (scope, label) in [(kAudioObjectPropertyScopeInput, "input"), (kAudioObjectPropertyScopeOutput, "output")]
            where !HAL.isFloat32IO(deviceID, scope: scope) {
                aggregate?.destroy()
                throw SessionError.notFloat32(scope: label)
            }
        }
        if let want = ioBufferFrames { SystemAudioTap.setBufferFrameSize(deviceID, want) }
        bufferFrames = Int((try? HAL.get(deviceID, HAL.address(kAudioDevicePropertyBufferFrameSize), initial: UInt32(0))) ?? 0)
        sampleRate = (try? HAL.get(deviceID, HAL.address(kAudioDevicePropertyNominalSampleRate), initial: Float64(0))) ?? 0
    }

    deinit { invalidate() }

    /// Per-buffer channel counts of the IO device's buffer list in a scope (what the IOProc sees).
    public func bufferChannelCounts(input: Bool) -> [Int] {
        HAL.bufferChannelCounts(deviceID, scope: input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput)
    }

    /// Creates the IOProc and starts the device. Throws `MPAudioError.coreAudio` on HAL failures.
    public func start(_ block: @escaping IOBlock) throws {
        guard procID == nil else { return }
        var pid: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&pid, deviceID, nil) { _, inInput, inInputTime, outOutput, inOutputTime in
            block(inInput, inInputTime, outOutput, inOutputTime)
        }, "AudioDeviceCreateIOProcIDWithBlock")
        guard let pid else { throw MPAudioError.coreAudio(status: -1, operation: "AudioDeviceCreateIOProcIDWithBlock (no id)") }
        procID = pid
        do { try check(AudioDeviceStart(deviceID, pid), "AudioDeviceStart") }
        catch { AudioDeviceDestroyIOProcID(deviceID, pid); procID = nil; throw error }
        started = true
    }

    /// Stops and destroys the IOProc (the aggregate stays; ``start(_:)`` may be called again).
    public func stop() {
        if let pid = procID {
            if started { AudioDeviceStop(deviceID, pid) }
            AudioDeviceDestroyIOProcID(deviceID, pid)
        }
        procID = nil
        started = false
    }

    /// Stops and destroys the aggregate. Called on deinit.
    public func invalidate() {
        stop()
        aggregate?.destroy()
    }

    /// Reported HAL latency of the input side (device + stream) and output side, in frames, to add to the IOProc's
    /// output − input sample time for the full path.
    ///
    /// Read from the device the IOProc runs on. A private aggregate folds its sub-devices' latencies into its own
    /// safety offsets (which the IOProc timestamps already include) and reports its own device latency; adding the
    /// sub-devices' figures on top double-counted them (measured: Scarlett 2i4 → Mic Feed at 64 frames is 304 frames
    /// end to end, the same as Scarlett → its own outputs, but read 378).
    public var deviceLatencies: (input: Int, output: Int) {
        let io = aggregate == nil ? nil : try? AudioDevice.device(id: deviceID)
        let i = (io ?? input).latency(input: true), o = (io ?? output).latency(input: false)
        return (i.device + i.stream, o.device + o.stream)
    }
}
