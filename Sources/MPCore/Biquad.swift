import Foundation

/// Minimal complex number used for filter frequency responses.
public struct Complex: Equatable, Sendable {
    public var re: Double
    public var im: Double

    public init(re: Double, im: Double) { self.re = re; self.im = im }

    /// |z|
    public var magnitude: Double { (re * re + im * im).squareRoot() }
    /// arg(z) in radians, in (-π, π].
    public var phase: Double { atan2(im, re) }

    public static func + (a: Complex, b: Complex) -> Complex { Complex(re: a.re + b.re, im: a.im + b.im) }
    public static func * (a: Complex, b: Complex) -> Complex {
        Complex(re: a.re * b.re - a.im * b.im, im: a.re * b.im + a.im * b.re)
    }
    public static func / (a: Complex, b: Complex) -> Complex {
        let d = b.re * b.re + b.im * b.im
        return Complex(re: (a.re * b.re + a.im * b.im) / d, im: (a.im * b.re - a.re * b.im) / d)
    }
    /// Real scalar multiply.
    public static func * (a: Complex, s: Double) -> Complex { Complex(re: a.re * s, im: a.im * s) }
}

/// Second-order IIR section with coefficients normalised so that a0 == 1:
///
///     H(z) = (b0 + b1 z⁻¹ + b2 z⁻²) / (1 + a1 z⁻¹ + a2 z⁻²)
///
/// Coefficients follow Robert Bristow-Johnson's "Audio EQ Cookbook".
public struct Biquad: Equatable, Sendable {
    public var b0: Double
    public var b1: Double
    public var b2: Double
    public var a1: Double
    public var a2: Double

    /// Creates a section from already-normalised coefficients (a0 == 1).
    public init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        self.b0 = b0; self.b1 = b1; self.b2 = b2; self.a1 = a1; self.a2 = a2
    }

    /// Pass-through section (H(z) = 1).
    public static let identity = Biquad(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

    /// RBJ cookbook coefficients for `filter` at `sampleRate`.
    ///
    /// - Peaking: gain `gainDB` at `frequency`, bandwidth set by `q`.
    /// - Low/high shelf: gain `gainDB`, transition steepness set by `q` (Q form of the cookbook,
    ///   not the slope form); `q = 1/√2` is the classic maximally steep shelf without overshoot.
    /// - Low/high pass: 12 dB/oct, `q` sets resonance (`1/√2` = Butterworth); `gainDB` ignored.
    /// - Tilt (T77): the high shelf of `gainDB` scaled by 10^(−gainDB/40), i.e. −gainDB/2 at DC, 0 dB at the pivot
    ///   `frequency`, +gainDB/2 towards Nyquist, transition breadth set by `q` like a shelf. One section, so it is
    ///   also exactly the low shelf of −gainDB scaled by 10^(+gainDB/40) (`PEQFilter.tiltAsShelf`).
    ///
    /// A disabled filter yields `.identity`. `frequency` is clamped to (0, 0.4999·fs) and `q` to ≥ 1e-6.
    public init(filter: PEQFilter, sampleRate: Double) {
        guard filter.enabled else { self = .identity; return }
        precondition(sampleRate > 0, "sampleRate must be > 0")
        let f0 = min(max(filter.frequency, 1e-6), 0.4999 * sampleRate)
        let q = max(filter.q, 1e-6)
        let w0 = 2 * Double.pi * f0 / sampleRate
        let cw = cos(w0), sw = sin(w0)
        let alpha = sw / (2 * q)
        let A = pow(10, filter.gainDB / 40)
        var b0, b1, b2, a0, a1, a2: Double
        switch filter.kind {
        case .peaking:
            b0 = 1 + alpha * A; b1 = -2 * cw; b2 = 1 - alpha * A
            a0 = 1 + alpha / A; a1 = -2 * cw; a2 = 1 - alpha / A
        case .lowShelf:
            let s = 2 * A.squareRoot() * alpha
            b0 = A * ((A + 1) - (A - 1) * cw + s)
            b1 = 2 * A * ((A - 1) - (A + 1) * cw)
            b2 = A * ((A + 1) - (A - 1) * cw - s)
            a0 = (A + 1) + (A - 1) * cw + s
            a1 = -2 * ((A - 1) + (A + 1) * cw)
            a2 = (A + 1) + (A - 1) * cw - s
        case .highShelf, .tilt:
            let s = 2 * A.squareRoot() * alpha
            // Tilt: the high shelf without its leading A (a broadband −gainDB/2), centring the slope on 0 dB.
            let k = filter.kind == .tilt ? 1 : A
            b0 = k * ((A + 1) + (A - 1) * cw + s)
            b1 = -2 * k * ((A - 1) + (A + 1) * cw)
            b2 = k * ((A + 1) + (A - 1) * cw - s)
            a0 = (A + 1) - (A - 1) * cw + s
            a1 = 2 * ((A - 1) - (A + 1) * cw)
            a2 = (A + 1) - (A - 1) * cw - s
        case .lowPass:
            b0 = (1 - cw) / 2; b1 = 1 - cw; b2 = (1 - cw) / 2
            a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha
        case .highPass:
            b0 = (1 + cw) / 2; b1 = -(1 + cw); b2 = (1 + cw) / 2
            a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha
        }
        self.init(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }

    /// Complex response H(e^{jω}) at `frequency` Hz for a section running at `sampleRate`.
    public func response(at frequency: Double, sampleRate: Double) -> Complex {
        let w = 2 * Double.pi * frequency / sampleRate
        let c1 = cos(w), s1 = sin(w), c2 = cos(2 * w), s2 = sin(2 * w)
        // e^{-jw} = c1 - j s1
        let num = Complex(re: b0 + b1 * c1 + b2 * c2, im: -(b1 * s1 + b2 * s2))
        let den = Complex(re: 1 + a1 * c1 + a2 * c2, im: -(a1 * s1 + a2 * s2))
        return num / den
    }

    /// Magnitude in dB at `frequency`.
    public func magnitudeDB(at frequency: Double, sampleRate: Double) -> Double {
        20 * log10(response(at: frequency, sampleRate: sampleRate).magnitude)
    }

    /// Phase in degrees, in (-180, 180], at `frequency`.
    public func phaseDeg(at frequency: Double, sampleRate: Double) -> Double {
        response(at: frequency, sampleRate: sampleRate).phase * 180 / Double.pi
    }
}

public extension PEQFilter {
    /// RBJ biquad for this filter at `sampleRate` (see `Biquad.init(filter:sampleRate:)`).
    func biquad(sampleRate: Double) -> Biquad { Biquad(filter: self, sampleRate: sampleRate) }

    /// Magnitude/phase response of this single filter on `frequencies`.
    func response(on frequencies: [Double], sampleRate: Double) -> FrequencyResponse {
        FilterCascade.response(filters: [self], preampDB: 0, frequencies: frequencies, sampleRate: sampleRate)
    }
}

/// Responses of a series chain of PEQ filters plus a broadband preamp gain.
public enum FilterCascade {
    /// Complex response of the cascade (product of all enabled sections × preamp) at one frequency.
    public static func complexResponse(filters: [PEQFilter], preampDB: Double = 0,
                                       at frequency: Double, sampleRate: Double) -> Complex {
        var h = Complex(re: pow(10, preampDB / 20), im: 0)
        for f in filters where f.enabled {
            h = h * Biquad(filter: f, sampleRate: sampleRate).response(at: frequency, sampleRate: sampleRate)
        }
        return h
    }

    /// Magnitude (dB) and phase (degrees, wrapped to (-180, 180]) of the cascade on `frequencies`.
    /// Disabled filters are skipped. Phase is always provided.
    public static func response(filters: [PEQFilter], preampDB: Double = 0,
                                frequencies: [Double], sampleRate: Double) -> FrequencyResponse {
        let sections = filters.filter(\.enabled).map { Biquad(filter: $0, sampleRate: sampleRate) }
        let g = pow(10, preampDB / 20)
        var mag = [Double](), ph = [Double]()
        mag.reserveCapacity(frequencies.count); ph.reserveCapacity(frequencies.count)
        for f in frequencies {
            var h = Complex(re: g, im: 0)
            for s in sections { h = h * s.response(at: f, sampleRate: sampleRate) }
            mag.append(20 * log10(h.magnitude))
            ph.append(h.phase * 180 / Double.pi)
        }
        return FrequencyResponse(frequencies: frequencies, magnitudeDB: mag, phaseDeg: ph)
    }
}
