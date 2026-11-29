import AudioToolbox
import Darwin
import Foundation
import MPAudio
import MPEngine
@testable import MPHost
import XCTest

enum HostTestEnv {
    static let wingUID = "WingSimulator_Device_UID"
    static let x32UID = "X32Simulator_Device_UID"
    static func wing() -> AudioDevice? { AudioDevice.lookup(uid: wingUID) }
    static func x32() -> AudioDevice? { AudioDevice.lookup(uid: x32UID) }
    static var isOptimized: Bool { !_isDebugAssertConfiguration() }
}

enum Sig {
    static func sine(_ f: Double, amp: Float, frames: Int, rate: Double = 48_000) -> [Float] {
        (0..<frames).map { amp * Float(sin(2 * Double.pi * f * Double($0) / rate)) }
    }
    static func impulse(_ frames: Int, at index: Int = 0, amp: Float = 1) -> [Float] {
        var x = [Float](repeating: 0, count: frames); x[index] = amp; return x
    }
    static func noise(_ frames: Int, amp: Float, seed: UInt64 = 1) -> [Float] {
        var s = seed
        return (0..<frames).map { _ in
            s ^= s << 13; s ^= s >> 7; s ^= s << 17
            return amp * Float(Double(s >> 11) / Double(1 << 53) * 2 - 1)
        }
    }
    static func rms(_ x: ArraySlice<Float>) -> Double {
        guard !x.isEmpty else { return 0 }
        return sqrt(x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(x.count))
    }
    static func db(_ v: Double) -> Double { 20 * log10(max(v, 1e-12)) }
    static func peak(_ x: ArraySlice<Float>) -> Float { x.reduce(0) { max($0, abs($1)) } }
    /// Amplitude of frequency `f` in `x` (single-bin DFT, normalised so a sine of amplitude A gives A).
    static func toneAmplitude(_ x: ArraySlice<Float>, f: Double, rate: Double = 48_000) -> Double {
        var re = 0.0, im = 0.0
        let w = 2 * Double.pi * f / rate
        for (n, v) in x.enumerated() { re += Double(v) * cos(w * Double(n)); im -= Double(v) * sin(w * Double(n)) }
        return 2 * sqrt(re * re + im * im) / Double(x.count)
    }
    /// Lag (0…maxLag) at which `y` best matches `x` (cross-correlation peak).
    static func bestLag(_ x: [Float], _ y: [Float], maxLag: Int) -> Int {
        var best = 0; var bestV = -Double.infinity
        let n = min(x.count, y.count - maxLag)
        for lag in 0...maxLag {
            var acc = 0.0
            for i in stride(from: 0, to: n, by: 1) { acc += Double(x[i]) * Double(y[i + lag]) }
            if acc > bestV { bestV = acc; best = lag }
        }
        return best
    }
}

extension PluginSlot {
    /// Apple AU params used in tests.
    enum P {
        // AUNBandEQ
        static func nbBypass(_ b: Int) -> UInt64 { UInt64(kAUNBandEQParam_BypassBand) + UInt64(b) }
        static func nbType(_ b: Int) -> UInt64 { UInt64(kAUNBandEQParam_FilterType) + UInt64(b) }
        static func nbFreq(_ b: Int) -> UInt64 { UInt64(kAUNBandEQParam_Frequency) + UInt64(b) }
        static func nbGain(_ b: Int) -> UInt64 { UInt64(kAUNBandEQParam_Gain) + UInt64(b) }
        static func nbBW(_ b: Int) -> UInt64 { UInt64(kAUNBandEQParam_Bandwidth) + UInt64(b) }
        static let nbGlobalGain = UInt64(kAUNBandEQParam_GlobalGain)
        // AUDelay
        static let delayWetDry = UInt64(kDelayParam_WetDryMix)
        static let delayTime = UInt64(kDelayParam_DelayTime)
        static let delayFeedback = UInt64(kDelayParam_Feedback)
        static let delayLopass = UInt64(kDelayParam_LopassCutoff)
        // AUPeakLimiter
        static let limiterPreGain = UInt64(kLimiterParam_PreGain)
        static let limiterAttack = UInt64(kLimiterParam_AttackTime)
        static let limiterDecay = UInt64(kLimiterParam_DecayTime)
    }

    /// One NBandEQ band as a parametric peak.
    func configurePeak(band: Int = 0, frequency: Float, gainDB: Float, bandwidthOctaves: Float = 1) throws {
        try setValue(0, for: P.nbBypass(band))
        try setValue(Float(kAUNBandEQFilterType_Parametric), for: P.nbType(band))
        try setValue(frequency, for: P.nbFreq(band))
        try setValue(gainDB, for: P.nbGain(band))
        try setValue(bandwidthOctaves, for: P.nbBW(band))
    }
}

// MARK: - Swift runtime probe (allocation / ARC on one thread). Same technique as MPEngineTests.

/// Counts Swift runtime allocations and retain/release calls made by one thread, via the runtime's
/// instrumentation hooks. ObjC `objc_retain`/`objc_msgSend` and plain malloc are not covered.
final class RuntimeProbe {
    struct Counts { var allocs = 0; var retains = 0; var releases = 0 }

    static let shared = RuntimeProbe()
    let available: Bool

    private init() {
        let rtld = UnsafeMutableRawPointer(bitPattern: -2)
        guard let flag = dlsym(rtld, "_swift_enableSwizzlingOfAllocationAndRefCountingFunctions_forInstrumentsOnly"),
              let a = dlsym(rtld, "_swift_allocObject"), let r = dlsym(rtld, "_swift_retain"),
              let l = dlsym(rtld, "_swift_release") else { available = false; return }
        _ = hostProbeState
        flag.assumingMemoryBound(to: Bool.self).pointee = true
        let pa = a.assumingMemoryBound(to: UnsafeRawPointer?.self)
        let pr = r.assumingMemoryBound(to: UnsafeRawPointer?.self)
        let pl = l.assumingMemoryBound(to: UnsafeRawPointer?.self)
        hostProbeState.pointee.origAlloc = pa.pointee
        hostProbeState.pointee.origRetain = pr.pointee
        hostProbeState.pointee.origRelease = pl.pointee
        pa.pointee = unsafeBitCast(hostProbeAlloc, to: UnsafeRawPointer.self)
        pr.pointee = unsafeBitCast(hostProbeRetain, to: UnsafeRawPointer.self)
        pl.pointee = unsafeBitCast(hostProbeRelease, to: UnsafeRawPointer.self)
        available = true
    }

    func measure(_ body: () -> Void) -> Counts {
        hostProbeState.pointee.thread = pthread_self()
        hostProbeState.pointee.allocs = 0; hostProbeState.pointee.retains = 0; hostProbeState.pointee.releases = 0
        hostProbeState.pointee.armed = 1
        body()
        hostProbeState.pointee.armed = 0
        let s = hostProbeState.pointee
        return Counts(allocs: s.allocs, retains: s.retains, releases: s.releases)
    }
}

struct HostProbeState {
    var allocs = 0, retains = 0, releases = 0, armed = 0
    var thread: pthread_t?
    var origAlloc: UnsafeRawPointer?, origRetain: UnsafeRawPointer?, origRelease: UnsafeRawPointer?
}

let hostProbeState: UnsafeMutablePointer<HostProbeState> = {
    let p = UnsafeMutablePointer<HostProbeState>.allocate(capacity: 1)
    p.initialize(to: HostProbeState())
    return p
}()

private typealias AllocFn = @convention(c) (UnsafeRawPointer?, Int, Int) -> UnsafeMutableRawPointer?
private typealias RetainFn = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
private typealias ReleaseFn = @convention(c) (UnsafeMutableRawPointer?) -> Void

@inline(__always) private func probing() -> Bool {
    let s = hostProbeState
    guard s.pointee.armed != 0, let t = s.pointee.thread else { return false }
    return pthread_equal(pthread_self(), t) != 0
}

private let hostProbeAlloc: AllocFn = { m, size, align in
    if probing() { hostProbeState.pointee.allocs += 1 }
    return unsafeBitCast(hostProbeState.pointee.origAlloc!, to: AllocFn.self)(m, size, align)
}
private let hostProbeRetain: RetainFn = { o in
    if probing() { hostProbeState.pointee.retains += 1 }
    return unsafeBitCast(hostProbeState.pointee.origRetain!, to: RetainFn.self)(o)
}
private let hostProbeRelease: ReleaseFn = { o in
    if probing() { hostProbeState.pointee.releases += 1 }
    unsafeBitCast(hostProbeState.pointee.origRelease!, to: ReleaseFn.self)(o)
}
