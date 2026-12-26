// Biquad sections in series (transposed direct form II, Double), the EQ's inner loop.
//
// Each section's output feeds its own next sample, so one section of one channel at a time leaves the CPU waiting on
// that chain. Sections do not wait on each other's chains, so `run` takes four of them per pass over the block, and
// `runPair` also takes two channels at once. The operations and their order per sample are those of the plain loop, so
// the output is the same bit for bit. Realtime-safe: raw pointers only.
//
// Layout: coefficients [b0 b1 b2 a1 a2] and state [z1 z2] per section.

enum BiquadCascade {
    /// Per section of both channels: [b0 b1 b2 a1 a2] as (a, b) lanes.
    private struct Pair {
        var b0, b1, b2, a1, a2: SIMD2<Double>
        var z1, z2: SIMD2<Double>

        @inline(__always)
        init(_ ca: UnsafePointer<Double>, _ cb: UnsafePointer<Double>, _ za: UnsafePointer<Double>, _ zb: UnsafePointer<Double>) {
            b0 = SIMD2(ca[0], cb[0]); b1 = SIMD2(ca[1], cb[1]); b2 = SIMD2(ca[2], cb[2])
            a1 = SIMD2(ca[3], cb[3]); a2 = SIMD2(ca[4], cb[4])
            z1 = SIMD2(za[0], zb[0]); z2 = SIMD2(za[1], zb[1])
        }

        @inline(__always)
        mutating func step(_ x: SIMD2<Double>) -> SIMD2<Double> {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }

        @inline(__always)
        func store(_ za: UnsafeMutablePointer<Double>, _ zb: UnsafeMutablePointer<Double>) {
            za[0] = flushed(z1.x); za[1] = flushed(z2.x)
            zb[0] = flushed(z1.y); zb[1] = flushed(z2.y)
        }
    }

    private struct Single {
        var b0, b1, b2, a1, a2: Double
        var z1, z2: Double

        @inline(__always)
        init(_ c: UnsafePointer<Double>, _ z: UnsafePointer<Double>) {
            b0 = c[0]; b1 = c[1]; b2 = c[2]; a1 = c[3]; a2 = c[4]
            z1 = z[0]; z2 = z[1]
        }

        @inline(__always)
        mutating func step(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }

        @inline(__always)
        func store(_ z: UnsafeMutablePointer<Double>) { z[0] = flushed(z1); z[1] = flushed(z2) }
    }

    /// Flush denormal-range state so silence never costs extra CPU.
    @inline(__always)
    private static func flushed(_ z: Double) -> Double { abs(z) < 1e-30 ? 0 : z }

    /// `count` sections in place over `x[0], x[stride], …`.
    @inline(__always)
    static func run(_ coeffs: UnsafePointer<Double>, _ count: Int, _ state: UnsafeMutablePointer<Double>,
                    _ x: UnsafeMutablePointer<Double>, stride: Int, frames: Int) {
        var k = 0
        while k + 4 <= count {
            let c = coeffs + k * 5, z = state + k * 2
            var s0 = Single(c, z), s1 = Single(c + 5, z + 2), s2 = Single(c + 10, z + 4), s3 = Single(c + 15, z + 6)
            for i in 0..<frames { x[i * stride] = s3.step(s2.step(s1.step(s0.step(x[i * stride])))) }
            s0.store(z); s1.store(z + 2); s2.store(z + 4); s3.store(z + 6)
            k += 4
        }
        if k + 2 <= count {
            let c = coeffs + k * 5, z = state + k * 2
            var s0 = Single(c, z), s1 = Single(c + 5, z + 2)
            for i in 0..<frames { x[i * stride] = s1.step(s0.step(x[i * stride])) }
            s0.store(z); s1.store(z + 2)
            k += 2
        }
        if k < count {
            var s0 = Single(coeffs + k * 5, state + k * 2)
            for i in 0..<frames { x[i * stride] = s0.step(x[i * stride]) }
            s0.store(state + k * 2)
        }
    }

    /// `count` sections of channels a and b in place over their interleaved samples.
    @inline(__always)
    static func runPair(_ ca: UnsafePointer<Double>, _ cb: UnsafePointer<Double>, _ count: Int,
                        _ za: UnsafeMutablePointer<Double>, _ zb: UnsafeMutablePointer<Double>,
                        _ x: UnsafeMutablePointer<SIMD2<Double>>, frames: Int) {
        var k = 0
        while k + 4 <= count {
            let a = ca + k * 5, b = cb + k * 5, u = za + k * 2, v = zb + k * 2
            var s0 = Pair(a, b, u, v), s1 = Pair(a + 5, b + 5, u + 2, v + 2)
            var s2 = Pair(a + 10, b + 10, u + 4, v + 4), s3 = Pair(a + 15, b + 15, u + 6, v + 6)
            for i in 0..<frames { x[i] = s3.step(s2.step(s1.step(s0.step(x[i])))) }
            s0.store(u, v); s1.store(u + 2, v + 2); s2.store(u + 4, v + 4); s3.store(u + 6, v + 6)
            k += 4
        }
        if k + 2 <= count {
            let a = ca + k * 5, b = cb + k * 5, u = za + k * 2, v = zb + k * 2
            var s0 = Pair(a, b, u, v), s1 = Pair(a + 5, b + 5, u + 2, v + 2)
            for i in 0..<frames { x[i] = s1.step(s0.step(x[i])) }
            s0.store(u, v); s1.store(u + 2, v + 2)
            k += 2
        }
        if k < count {
            var s0 = Pair(ca + k * 5, cb + k * 5, za + k * 2, zb + k * 2)
            for i in 0..<frames { x[i] = s0.step(x[i]) }
            s0.store(za + k * 2, zb + k * 2)
        }
    }
}
