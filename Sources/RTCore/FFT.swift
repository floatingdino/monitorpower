import Accelerate

/// Complex FFT (double precision). Length must be a power of two.
/// `inverse` is normalised by 1/N so inverse(forward(x)) == x.
public enum FFT {
    public static func forward(real: [Double], imag: [Double]? = nil) -> (real: [Double], imag: [Double]) {
        transform(real: real, imag: imag ?? [Double](repeating: 0, count: real.count), direction: .FORWARD)
    }

    public static func inverse(real: [Double], imag: [Double]) -> (real: [Double], imag: [Double]) {
        var out = transform(real: real, imag: imag, direction: .INVERSE)
        var scale = 1.0 / Double(real.count)
        vDSP_vsmulD(out.real, 1, &scale, &out.real, 1, vDSP_Length(real.count))
        vDSP_vsmulD(out.imag, 1, &scale, &out.imag, 1, vDSP_Length(real.count))
        return out
    }

    public static func nextPowerOfTwo(_ n: Int) -> Int {
        var p = 1
        while p < n { p <<= 1 }
        return p
    }

    private static func transform(real: [Double], imag: [Double], direction: vDSP_DFT_Direction) -> (real: [Double], imag: [Double]) {
        let n = real.count
        precondition(n == imag.count && n > 0 && (n & (n - 1)) == 0, "FFT length must be a power of two")
        guard let setup = vDSP_DFT_zop_CreateSetupD(nil, vDSP_Length(n), direction) else {
            preconditionFailure("vDSP DFT setup failed for n=\(n)")
        }
        defer { vDSP_DFT_DestroySetupD(setup) }
        var outR = [Double](repeating: 0, count: n)
        var outI = [Double](repeating: 0, count: n)
        vDSP_DFT_ExecuteD(setup, real, imag, &outR, &outI)
        return (outR, outI)
    }
}
