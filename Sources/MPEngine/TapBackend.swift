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
    var aggregateSampleRate: Double? { get }
    var bufferFrameSize: Int? { get }
    func start(outputDeviceUID: String, timeout: TimeInterval, bufferFrames: Int?, render: @escaping (TapIO) -> Void) throws
    func waitForFirstCycle(timeout: TimeInterval) -> Bool
    func stop()
    func invalidate()
}

// MARK: - Process tap via MPAudio.SystemAudioTap (every source: global, device-scoped, include-lists)

final class SystemTapBackend: TapBackend {
    let tap: SystemAudioTap

    init(options: SystemAudioTap.Options) throws {
        tap = try SystemAudioTap(options: options)
    }

    var tapChannelCount: Int { Int(tap.format.mChannelsPerFrame) }
    var tapSampleRate: Double { tap.format.mSampleRate }
    var aggregateID: AudioObjectID? { tap.aggregateDeviceID }
    var cycles: Int { tap.ioCycleCount }
    var aggregateSampleRate: Double? { tap.aggregateSampleRate }
    var bufferFrameSize: Int? { tap.bufferFrameSize }

    func start(outputDeviceUID: String, timeout: TimeInterval, bufferFrames: Int?, render: @escaping (TapIO) -> Void) throws {
        try tap.start(outputDeviceUID: outputDeviceUID, startTimeout: timeout, bufferFrameSize: bufferFrames) { ctx in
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

// MARK: - Minimal HAL helpers (overload listener address only; everything else comes from MPAudio)

enum EHAL {
    static func addr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
}
