import Foundation

/// Realtime-safe multichannel biquad cascade (transposed direct form II, double-precision state,
/// Float32 I/O) with a broadband preamp gain.
///
/// All memory is allocated in `init`. The `process` calls perform no allocation, locking or
/// Objective-C/Swift runtime calls, so they may run on a Core Audio IO thread.
///
/// Threading: `process`, `update` and `reset` mutate shared state and must not run concurrently
/// with each other. A realtime host should either call `update` from the audio thread between
/// buffers or swap between two processors (the higher-level engine owns that policy).
public final class BiquadProcessor {
    /// Number of independent channels (each has its own filter state).
    public let channelCount: Int
    /// Maximum number of sections this processor can hold.
    public let maxSections: Int
    /// Number of sections currently active.
    public private(set) var sectionCount: Int = 0
    /// Linear broadband gain applied after the cascade.
    public private(set) var preampGain: Float = 1

    // coeffs: [b0, b1, b2, a1, a2] × maxSections
    private let coeffs: UnsafeMutablePointer<Double>
    // state: [s1, s2] × maxSections × channelCount (channel-major)
    private let state: UnsafeMutablePointer<Double>

    /// - Parameters:
    ///   - channelCount: number of channels to process (≥ 1).
    ///   - maxSections: capacity for biquad sections (≥ 1); `update` beyond this traps.
    public init(channelCount: Int, maxSections: Int = 32) {
        precondition(channelCount >= 1 && maxSections >= 1)
        self.channelCount = channelCount
        self.maxSections = maxSections
        coeffs = .allocate(capacity: maxSections * 5)
        coeffs.initialize(repeating: 0, count: maxSections * 5)
        state = .allocate(capacity: maxSections * 2 * channelCount)
        state.initialize(repeating: 0, count: maxSections * 2 * channelCount)
    }

    /// Convenience: build and configure in one step.
    public convenience init(channelCount: Int, filters: [PEQFilter], preampDB: Double = 0,
                            sampleRate: Double, maxSections: Int = 32) {
        self.init(channelCount: channelCount, maxSections: max(maxSections, filters.count, 1))
        update(filters: filters, preampDB: preampDB, sampleRate: sampleRate)
    }

    deinit {
        coeffs.deallocate()
        state.deallocate()
    }

    /// Sets the cascade from PEQ filters (disabled filters are skipped). Not realtime-safe
    /// (computes coefficients and may allocate). Filter state is kept unless `resetState`.
    public func update(filters: [PEQFilter], preampDB: Double, sampleRate: Double, resetState: Bool = false) {
        let sections = filters.filter(\.enabled).map { Biquad(filter: $0, sampleRate: sampleRate) }
        update(sections: sections, preampGain: Float(pow(10, preampDB / 20)), resetState: resetState)
    }

    /// Sets the cascade from precomputed sections. Performs no allocation (copies into preallocated
    /// storage). Filter state is kept unless `resetState`.
    public func update(sections: [Biquad], preampGain: Float = 1, resetState: Bool = false) {
        precondition(sections.count <= maxSections, "too many sections (\(sections.count) > \(maxSections))")
        for (i, s) in sections.enumerated() {
            let c = coeffs + i * 5
            c[0] = s.b0; c[1] = s.b1; c[2] = s.b2; c[3] = s.a1; c[4] = s.a2
        }
        sectionCount = sections.count
        self.preampGain = preampGain
        if resetState { reset() }
    }

    /// Clears all filter state (silence history).
    public func reset() {
        state.update(repeating: 0, count: maxSections * 2 * channelCount)
    }

    /// Processes one channel's samples in place with a given stride (1 for planar buffers,
    /// `channelCount` for interleaved). Realtime-safe.
    @inline(__always)
    private func run(channel: Int, _ buf: UnsafeMutablePointer<Float>, frames: Int, stride: Int) {
        let st = state + channel * maxSections * 2
        let n = sectionCount
        let g = preampGain
        var idx = 0
        for _ in 0..<frames {
            var x = Double(buf[idx])
            for s in 0..<n {
                let c = coeffs + s * 5
                let z = st + s * 2
                let y = c[0] * x + z[0]
                z[0] = c[1] * x - c[3] * y + z[1]
                z[1] = c[2] * x - c[4] * y
                x = y
            }
            buf[idx] = Float(x) * g
            idx += stride
        }
        // Flush denormals in state to avoid CPU spikes on silence.
        for i in 0..<(n * 2) where abs(st[i]) < 1e-30 { st[i] = 0 }
    }

    /// Processes a single planar channel buffer in place. Realtime-safe.
    public func process(channel: Int, buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        precondition(channel >= 0 && channel < channelCount)
        run(channel: channel, buffer, frames: frameCount, stride: 1)
    }

    /// Processes an interleaved buffer of `frameCount × channelCount` samples in place. Realtime-safe.
    public func process(interleaved buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        for ch in 0..<channelCount {
            run(channel: ch, buffer + ch, frames: frameCount, stride: channelCount)
        }
    }

    /// Processes non-interleaved (planar) buffers in place; `channels` holds one pointer per
    /// channel. Extra pointers beyond `channelCount` are ignored. Realtime-safe.
    public func process(planar channels: UnsafePointer<UnsafeMutablePointer<Float>>, channelCount count: Int,
                        frameCount: Int) {
        for ch in 0..<min(count, channelCount) {
            run(channel: ch, channels[ch], frames: frameCount, stride: 1)
        }
    }

    /// Convenience for offline use: processes Swift arrays (one per channel) in place.
    /// Not intended for the realtime thread.
    public func process(_ channels: inout [[Float]]) {
        for ch in 0..<min(channels.count, channelCount) {
            let n = channels[ch].count
            channels[ch].withUnsafeMutableBufferPointer { bp in
                if let base = bp.baseAddress { run(channel: ch, base, frames: n, stride: 1) }
            }
        }
    }
}
