import Darwin
import Foundation
import RTAudio
import RTCore
import RTEngine
import RTProfile
import XCTest

// NOTE: this test target deliberately uses no `@testable import`, so `swift test -c release` works for the
// release-mode performance numbers.

enum EngineTestEnv {
    static var liveEngineOptIn: Bool { ProcessInfo.processInfo.environment["RT_LIVE_ENGINE_TEST"] == "1" }
    static func wing() -> AudioDevice? { AudioDevice.lookup(uid: "WingSimulator_Device_UID") }
    static func x32() -> AudioDevice? { AudioDevice.lookup(uid: "X32Simulator_Device_UID") }
    static var isOptimized: Bool { !_isDebugAssertConfiguration() }
    /// Multiplier for wall-clock bounds: shared CI runners are several times slower and noisier than a development Mac.
    static var wallClockSlack: Double { ProcessInfo.processInfo.environment["CI"] != nil ? 3 : 1 }
}

/// Deterministic white noise in [-amp, amp].
struct Noise {
    var state: UInt64
    init(seed: UInt64 = 0x9E37_79B9_7F4A_7C15) { state = seed }
    mutating func next() -> Float {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return Float(Double(state >> 11) / Double(1 << 53) * 2 - 1)
    }
    mutating func block(_ n: Int, amplitude: Float) -> [Float] { (0..<n).map { _ in next() * amplitude } }
}

enum DSPCheck {
    /// Renders an impulse of amplitude `amp` on every channel and returns the impulse responses scaled by 1/amp.
    static func impulseResponses(_ r: EQRenderer, channels: Int, length: Int, amp: Float = 0.05) -> [[Double]] {
        var bufs = (0..<channels).map { _ -> [Float] in var b = [Float](repeating: 0, count: length); b[0] = amp; return b }
        r.process(&bufs)
        return bufs.map { $0.map { Double($0) / Double(amp) } }
    }

    /// |DFT| of `x` at `f` in dB (direct evaluation, exact frequency).
    static func magnitudeDB(_ x: [Double], at f: Double, sampleRate: Double) -> Double {
        let w = 2 * Double.pi * f / sampleRate
        var re = 0.0, im = 0.0
        // Recurrence for cos/sin(w n) keeps it O(N) without libm calls per sample (re-seeded to bound drift).
        var c = 1.0, s = 0.0
        let cw = cos(w), sw = sin(w)
        for (n, v) in x.enumerated() {
            if n % 4096 == 0 { c = cos(w * Double(n)); s = sin(w * Double(n)) }
            re += v * c; im -= v * s
            let nc = c * cw - s * sw
            s = s * cw + c * sw
            c = nc
        }
        return 10 * log10(re * re + im * im)
    }

    static func logFrequencies(from lo: Double = 20, to hi: Double = 20_000, perOctave: Double = 12) -> [Double] {
        var out: [Double] = []
        var f = lo
        while f <= hi * 1.0001 { out.append(f); f *= pow(2, 1 / perOctave) }
        return out
    }

    /// Max |measured − analytic| (dB) over frequencies where the analytic response is above `floorDB`.
    static func maxError(ir: [Double], eq: EQSettings, sampleRate: Double, floorDB: Double = -60) -> (err: Double, at: Double) {
        let freqs = logFrequencies(to: min(20_000, sampleRate * 0.45))
        let analytic = FilterCascade.response(filters: eq.filters, preampDB: eq.preampDB, frequencies: freqs, sampleRate: sampleRate)
        var worst = (0.0, 0.0)
        for (i, f) in freqs.enumerated() where analytic.magnitudeDB[i] > floorDB {
            let e = abs(magnitudeDB(ir, at: f, sampleRate: sampleRate) - analytic.magnitudeDB[i])
            if e > worst.0 { worst = (e, f) }
        }
        return worst
    }

    /// Largest |second difference| in a range — a click detector (a sinusoid's bound is A·ω²).
    static func maxSecondDifference(_ y: [Float], _ range: Range<Int>) -> Float {
        var m: Float = 0
        for i in max(2, range.lowerBound)..<min(y.count, range.upperBound) {
            m = max(m, abs(y[i] - 2 * y[i - 1] + y[i - 2]))
        }
        return m
    }
}

enum TestProfiles {
    static let speakers = EQSettings(preampDB: -6, filters: [
        PEQFilter(kind: .lowShelf, frequency: 100, gainDB: 4, q: 0.707),
        PEQFilter(kind: .peaking, frequency: 60, gainDB: -8, q: 4),
        PEQFilter(kind: .peaking, frequency: 1_000, gainDB: 6, q: 1.4),
        PEQFilter(kind: .highShelf, frequency: 8_000, gainDB: -3, q: 0.707),
    ])

    static let tenBand: EQSettings = {
        var rng = Noise(seed: 42)
        var filters: [PEQFilter] = []
        for i in 0..<10 {
            let f = 30 * pow(500, Double(i) / 9) * (1 + 0.1 * Double(rng.next()))
            filters.append(PEQFilter(kind: .peaking, frequency: f, gainDB: 10 * Double(rng.next()),
                                     q: 0.5 + 3.75 * (1 + Double(rng.next()))))
        }
        return EQSettings(preampDB: -10, filters: filters)
    }()

    static let bandLimit = EQSettings(preampDB: 0, filters: [
        PEQFilter(kind: .highPass, frequency: 40, gainDB: 0, q: 0.707),
        PEQFilter(kind: .lowPass, frequency: 18_000, gainDB: 0, q: 0.707),
        PEQFilter(kind: .peaking, frequency: 3_000, gainDB: -4, q: 2, enabled: false),
    ])

    static let headphonesRight = EQSettings(preampDB: -3, filters: [
        PEQFilter(kind: .highShelf, frequency: 6_000, gainDB: 3, q: 0.707),
        PEQFilter(kind: .peaking, frequency: 250, gainDB: -5, q: 2),
    ])
}

// MARK: - Swift runtime probe (allocation / ARC on one thread)

/// Counts Swift runtime allocations (`swift_allocObject`) and retain/release calls made by one thread, via the
/// runtime's instrumentation hooks (`_swift_allocObject`, `_swift_retain`, `_swift_release`, enabled with
/// `_swift_enableSwizzlingOfAllocationAndRefCountingFunctions_forInstrumentsOnly`). Plain `malloc` is not
/// covered (on macOS 26 the xzone fast path bypasses both `malloc_logger` and zone hooks); the realtime code
/// never calls malloc directly, so any hidden allocation would come through the Swift runtime.
final class RuntimeProbe {
    struct Counts { var allocs = 0; var retains = 0; var releases = 0 }

    static let shared = RuntimeProbe()
    let available: Bool

    private init() {
        let rtld = UnsafeMutableRawPointer(bitPattern: -2)
        guard let flag = dlsym(rtld, "_swift_enableSwizzlingOfAllocationAndRefCountingFunctions_forInstrumentsOnly"),
              let a = dlsym(rtld, "_swift_allocObject"), let r = dlsym(rtld, "_swift_retain"),
              let l = dlsym(rtld, "_swift_release") else { available = false; return }
        _ = probeState   // initialise the global before any hook can run
        flag.assumingMemoryBound(to: Bool.self).pointee = true
        let pa = a.assumingMemoryBound(to: UnsafeRawPointer?.self)
        let pr = r.assumingMemoryBound(to: UnsafeRawPointer?.self)
        let pl = l.assumingMemoryBound(to: UnsafeRawPointer?.self)
        probeState.pointee.origAlloc = pa.pointee
        probeState.pointee.origRetain = pr.pointee
        probeState.pointee.origRelease = pl.pointee
        pa.pointee = unsafeBitCast(probeAlloc, to: UnsafeRawPointer.self)
        pr.pointee = unsafeBitCast(probeRetain, to: UnsafeRawPointer.self)
        pl.pointee = unsafeBitCast(probeRelease, to: UnsafeRawPointer.self)
        available = true
    }

    /// Run `body` and count runtime calls made by the current thread inside it.
    func measure(_ body: () -> Void) -> Counts {
        probeState.pointee.thread = pthread_self()
        probeState.pointee.allocs = 0; probeState.pointee.retains = 0; probeState.pointee.releases = 0
        probeState.pointee.armed = 1
        body()
        probeState.pointee.armed = 0
        let s = probeState.pointee
        return Counts(allocs: s.allocs, retains: s.retains, releases: s.releases)
    }
}

struct ProbeState {
    var allocs = 0, retains = 0, releases = 0, armed = 0
    var thread: pthread_t?
    var origAlloc: UnsafeRawPointer?, origRetain: UnsafeRawPointer?, origRelease: UnsafeRawPointer?
}

let probeState: UnsafeMutablePointer<ProbeState> = {
    let p = UnsafeMutablePointer<ProbeState>.allocate(capacity: 1)
    p.initialize(to: ProbeState())
    return p
}()

private typealias AllocFn = @convention(c) (UnsafeRawPointer?, Int, Int) -> UnsafeMutableRawPointer?
private typealias RetainFn = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
private typealias ReleaseFn = @convention(c) (UnsafeMutableRawPointer?) -> Void

@inline(__always) private func probing() -> Bool {
    let s = probeState
    guard s.pointee.armed != 0, let t = s.pointee.thread else { return false }
    return pthread_equal(pthread_self(), t) != 0
}

private let probeAlloc: AllocFn = { m, size, align in
    if probing() { probeState.pointee.allocs += 1 }
    return unsafeBitCast(probeState.pointee.origAlloc!, to: AllocFn.self)(m, size, align)
}
private let probeRetain: RetainFn = { o in
    if probing() { probeState.pointee.retains += 1 }
    return unsafeBitCast(probeState.pointee.origRetain!, to: RetainFn.self)(o)
}
private let probeRelease: ReleaseFn = { o in
    if probing() { probeState.pointee.releases += 1 }
    unsafeBitCast(probeState.pointee.origRelease!, to: ReleaseFn.self)(o)
}
