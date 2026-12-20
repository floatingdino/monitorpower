import Foundation
import MPCore

// First-principles acoustic models behind MonitorPower's own target curves (T78).
//
// Every curve MonitorPower ships under its own name is *computed* from the physical models in this file — a rigid
// sphere for the head, a lumped resonator for the concha, a lossy transmission line for the ear canal, baffled
// pistons for a loudspeaker's directivity and Barron's revised room theory for the room — with parameters taken
// from published measurements of ears, loudspeakers and rooms (see `docs/target-research.md` and
// `docs/targets.md`). No published target curve is digitised, copied or fitted to, so the curves are ours.
//
// Conventions: frequencies in Hz, levels in dB, SI units elsewhere; c = 343 m/s, ρ = 1.204 kg/m³ (20 °C).

/// Physical constants shared by the models.
public enum Acoustics {
    /// Speed of sound in air at 20 °C, m/s.
    public static let speedOfSound = 343.0
    /// Density of air at 20 °C, kg/m³.
    public static let airDensity = 1.204
}

// MARK: - Head: rigid sphere

/// Sound pressure on the surface of a rigid sphere in a plane wave (Rayleigh 1904; series as in Duda & Martens 1998),
/// relative to the free-field pressure at the sphere's centre with the sphere absent.
public enum RigidSphereHead {
    /// Typical adult head radius, m (Algazi et al. 2001 put the best-fit sphere at 8.7–8.9 cm).
    public static let defaultRadius = 0.0875

    /// Complex pressure ratio at a surface point that is `incidenceDegrees` from the direction the wave arrives from
    /// (0° = the point faces the source, 180° = the far side).
    public static func pressure(frequency: Double, incidenceDegrees: Double, radius: Double = defaultRadius) -> Complex {
        let mu = 2 * Double.pi * frequency * radius / Acoustics.speedOfSound
        guard mu > 1e-6 else { return Complex(re: 1, im: 0) }
        let n = terms(mu)
        let dh = hankelDerivatives(mu, n)
        let p = legendre(n, cos(incidenceDegrees * .pi / 180))
        // H = (1/μ²) Σ (−i)^{m−1} (2m+1) P_m(cos θ) / h_m'(μ)
        var sum = Complex(re: 0, im: 0)
        for m in 0...n {
            sum = sum + minusIPower(m - 1) * ((2 * Double(m) + 1) * p[m]) / dh[m]
        }
        return sum * (1 / (mu * mu))
    }

    /// Level (dB) at a surface point; see ``pressure(frequency:incidenceDegrees:radius:)``.
    public static func level(frequency: Double, incidenceDegrees: Double, radius: Double = defaultRadius) -> Double {
        20 * log10(max(pressure(frequency: frequency, incidenceDegrees: incidenceDegrees, radius: radius).magnitude, 1e-12))
    }

    /// Diffuse-field (random-incidence) level in dB at any surface point: |H|² averaged over all directions of
    /// arrival. Legendre orthogonality collapses the double sum to `(1/μ⁴) Σ (2m+1) / |h_m'(μ)|²`, which is 0 dB at
    /// low frequency and rises to +3 dB (2× power: the surface reflects as much as it receives) well above ka ≈ 1.
    public static func diffuseFieldLevel(frequency: Double, radius: Double = defaultRadius) -> Double {
        let mu = 2 * Double.pi * frequency * radius / Acoustics.speedOfSound
        guard mu > 1e-6 else { return 0 }
        let n = terms(mu)
        let dh = hankelDerivatives(mu, n)
        var power = 0.0
        for m in 0...n {
            let d = dh[m].re * dh[m].re + dh[m].im * dh[m].im
            power += (2 * Double(m) + 1) / d
        }
        return 10 * log10(power / pow(mu, 4))
    }

    private static func terms(_ mu: Double) -> Int { Int(mu) + 25 }

    /// (−i)^k for any integer k.
    private static func minusIPower(_ k: Int) -> Complex {
        switch ((k % 4) + 4) % 4 {
        case 0: return Complex(re: 1, im: 0)
        case 1: return Complex(re: 0, im: -1)
        case 2: return Complex(re: -1, im: 0)
        default: return Complex(re: 0, im: 1)
        }
    }

    /// h_m'(x) for m = 0…n, spherical Hankel functions of the first kind by upward recurrence (stable for h, since
    /// the growing y_m part dominates).
    private static func hankelDerivatives(_ x: Double, _ n: Int) -> [Complex] {
        let e = Complex(re: cos(x), im: sin(x))                        // e^{ix}
        var h = [Complex](repeating: Complex(re: 0, im: 0), count: n + 2)
        h[0] = e / Complex(re: 0, im: x)                               // e^{ix} / (ix)
        h[1] = (e * Complex(re: x, im: 1)) * (-1 / (x * x))           // −e^{ix}(x + i) / x²
        if n >= 1 {
            for m in 1...n {
                h[m + 1] = h[m] * ((2 * Double(m) + 1) / x) + h[m - 1] * -1
            }
        }
        var d = [Complex](repeating: Complex(re: 0, im: 0), count: n + 1)
        d[0] = h[1] * -1
        if n >= 1 {
            for m in 1...n { d[m] = h[m - 1] + h[m] * (-(Double(m) + 1) / x) }
        }
        return d
    }

    private static func legendre(_ n: Int, _ x: Double) -> [Double] {
        var p = [Double](repeating: 0, count: n + 1)
        p[0] = 1
        if n >= 1 { p[1] = x }
        if n >= 2 {
            for m in 1..<n { p[m + 1] = ((2 * Double(m) + 1) * x * p[m] - Double(m) * p[m - 1]) / (Double(m) + 1) }
        }
        return p
    }
}

// MARK: - Pinna and concha

/// The outer ear (pinna) as a set of damped resonators acting on the pressure at the blocked entrance of the ear
/// canal, relative to the pressure on the head (sphere) surface without the pinna.
///
/// Each mode is `1 + g·B(f)`, where `B` is a unit-peak second-order band-pass: the cavity adds `g` times the
/// driving pressure at its resonance and nothing well away from it. Mode 1 is the concha's depth (quarter-wave)
/// resonance, excited from every direction (Shaw 1974; Shaw & Teranishi 1968); the higher modes are the pinna's
/// smaller, direction-dependent ones, used here only as their diffuse-field average.
public struct PinnaModel: Codable, Equatable, Hashable, Sendable {
    /// One resonance.
    public struct Mode: Codable, Equatable, Hashable, Sendable {
        public var frequency: Double
        public var q: Double
        /// Peak gain as a pressure ratio above 1 (e.g. 1.5 → ×2.5 = +8 dB at resonance).
        public var gain: Double
        public init(frequency: Double, q: Double, gain: Double) {
            self.frequency = frequency; self.q = q; self.gain = gain
        }
    }

    public var modes: [Mode]

    public init(modes: [Mode]) { self.modes = modes }

    /// Average adult pinna (see docs/targets.md for the sources of each number).
    public static let average = PinnaModel(modes: [
        Mode(frequency: 5_000, q: 2.0, gain: 1.6),   // concha depth mode
        Mode(frequency: 12_000, q: 3.0, gain: 0.25),  // higher pinna modes, direction-averaged
    ])

    /// Complex pressure ratio at `frequency`.
    public func pressure(frequency: Double) -> Complex {
        var out = Complex(re: 1, im: 0)
        for m in modes {
            let s = Complex(re: 0, im: frequency / m.frequency)
            let num = s * (1 / m.q)
            let den = s * s + s * (1 / m.q) + Complex(re: 1, im: 0)
            out = out * (Complex(re: 1, im: 0) + (num / den) * m.gain)
        }
        return out
    }

    public func level(frequency: Double) -> Double { 20 * log10(pressure(frequency: frequency).magnitude) }
}

// MARK: - Ear canal

/// The open ear canal as a lossless uniform tube (plane waves) between the concha and the eardrum, driven by the
/// blocked-entrance pressure through the radiation impedance of its own opening (a Thévenin source), and terminated
/// by the eardrum's impedance: a resistance plus the compliance of the eardrum and middle ear.
///
/// The result is the pressure at the eardrum (DRP) relative to the blocked-entrance pressure. Its quarter-wave
/// resonance (~2.7 kHz for a 25 mm canal plus end correction) gives the familiar ~10 dB "ear-canal gain".
public struct EarCanalModel: Codable, Equatable, Hashable, Sendable {
    /// Canal length from the entrance to the eardrum, m.
    public var length: Double
    /// Canal radius, m.
    public var radius: Double
    /// Eardrum resistance in units of the canal's characteristic impedance ρc/S (1 = no reflection).
    public var eardrumResistance: Double
    /// Equivalent air volume of the eardrum + middle-ear compliance, m³.
    public var eardrumVolume: Double

    public init(length: Double, radius: Double, eardrumResistance: Double, eardrumVolume: Double) {
        self.length = length; self.radius = radius
        self.eardrumResistance = eardrumResistance; self.eardrumVolume = eardrumVolume
    }

    /// Average adult canal (see docs/targets.md).
    public static let average = EarCanalModel(length: 0.025, radius: 0.0037, eardrumResistance: 3.0, eardrumVolume: 0.6e-6)

    /// Eardrum pressure over blocked-entrance pressure at `frequency`.
    public func pressure(frequency: Double) -> Complex {
        let rho = Acoustics.airDensity, c = Acoustics.speedOfSound
        let w = 2 * Double.pi * frequency, k = w / c
        let area = Double.pi * radius * radius
        let z0 = rho * c / area
        let one = Complex(re: 1, im: 0)
        // Eardrum: R + 1/(jωC), C = V / (ρc²).
        let cd = eardrumVolume / (rho * c * c)
        let zd = Complex(re: eardrumResistance * z0, im: -1 / (w * cd))
        // Radiation impedance of the opening, flanged by the concha (low-ka piston in a baffle).
        let kr = k * radius
        let zr = Complex(re: z0 * kr * kr / 2, im: z0 * 0.85 * kr)
        let a = Complex(re: cos(k * length), im: 0)
        let b = Complex(re: 0, im: z0 * sin(k * length))
        let cc = Complex(re: 0, im: sin(k * length) / z0)
        // p_L / p_s = 1 / [A + B/Zd + Zr (C + A/Zd)]
        let den = a + b / zd + zr * (cc + a / zd)
        return one / den
    }

    public func level(frequency: Double) -> Double { 20 * log10(pressure(frequency: frequency).magnitude) }
}

// MARK: - Loudspeaker directivity

/// Directivity of a conventional two-way loudspeaker (cone woofer + dome tweeter on a box baffle) built from baffled
/// circular pistons: Q of a piston in an infinite baffle, `(ka)² / (1 − J₁(2ka)/(ka))` (Kinsler et al.; Beranek),
/// normalised to 1 at low frequency, times a smooth 4π→2π transition for the box's baffle. The two drivers'
/// radiated powers add through a power-complementary 4th-order crossover.
public struct LoudspeakerDirectivityModel: Codable, Equatable, Hashable, Sendable {
    /// Woofer effective piston radius, m.
    public var wooferRadius: Double
    /// Tweeter effective piston radius, m (dome + any shallow waveguide).
    public var tweeterRadius: Double
    /// Crossover frequency, Hz.
    public var crossoverHz: Double
    /// Half the baffle width, m.
    public var baffleHalfWidth: Double

    public init(wooferRadius: Double, tweeterRadius: Double, crossoverHz: Double, baffleHalfWidth: Double) {
        self.wooferRadius = wooferRadius; self.tweeterRadius = tweeterRadius
        self.crossoverHz = crossoverHz; self.baffleHalfWidth = baffleHalfWidth
    }

    /// A typical 6.5-inch two-way monitor.
    public static let typicalTwoWay = LoudspeakerDirectivityModel(
        wooferRadius: 0.065, tweeterRadius: 0.010, crossoverHz: 2_000, baffleHalfWidth: 0.11)

    /// Directivity factor Q (on-axis intensity over the mean intensity over all directions) at `frequency`.
    public func directivityFactor(frequency: Double) -> Double {
        let k = 2 * Double.pi * frequency / Acoustics.speedOfSound
        let kb = k * baffleHalfWidth
        let baffle = 1 + kb * kb / (1 + kb * kb)                 // 1 (omni) → 2 (half space)
        let x = pow(frequency / crossoverHz, 4)
        let woofer = 1 / (1 + x), tweeter = x / (1 + x)           // power shares, sum to 1
        // Each driver is flat on-axis over its band, so its radiated power is (share) / Q.
        let invQ = woofer / Self.pistonQ(k * wooferRadius) + tweeter / Self.pistonQ(k * tweeterRadius)
        return baffle / invQ
    }

    /// Directivity index, dB.
    public func directivityIndex(frequency: Double) -> Double { 10 * log10(directivityFactor(frequency: frequency)) }

    /// Q of a baffled piston relative to its low-frequency value (2).
    static func pistonQ(_ ka: Double) -> Double {
        guard ka > 1e-3 else { return 1 }
        return (ka * ka / (1 - besselJ1(2 * ka) / ka)) / 2
    }
}

/// Bessel function of the first kind, order 1.
func besselJ1(_ x: Double) -> Double { j1(x) }

// MARK: - Room

/// Steady-state level at the listener from a loudspeaker in a room, by Barron & Lee's revised theory (1988): the
/// direct sound falls as 1/r², the reflected energy is that of Sabine's room but decays with the source distance
/// as `exp(−0.04 r / T)`. Energies relative to a 1 m free-field reference:
///
///     direct    = 100 / r²
///     reflected = (31200 · T / V) · exp(−0.04 r / T) · W(f)
///
/// where `W(f)` is the loudspeaker's radiated power relative to that of an omnidirectional source with the same
/// on-axis level, i.e. `1 / Q(f)` for a loudspeaker that is flat on axis, times the low-frequency power gain from
/// nearby boundaries (Waterhouse 1958).
public struct RoomModel: Codable, Equatable, Hashable, Sendable {
    /// Room volume, m³.
    public var volume: Double
    /// Mid-frequency reverberation time (500 Hz–2 kHz), s.
    public var midReverbTime: Double
    /// Reverberation time well below the room's absorbers' useful range (≈ 50 Hz), s.
    public var lowReverbTime: Double
    /// Frequency (Hz) where the reverberation time is halfway between the low and mid values.
    public var reverbTransitionHz: Double
    /// Distances (m) from the loudspeaker's acoustic centre to nearby room boundaries (wall behind, floor, …).
    public var boundaryDistances: [Double]

    public init(volume: Double, midReverbTime: Double, lowReverbTime: Double, reverbTransitionHz: Double,
                boundaryDistances: [Double]) {
        self.volume = volume; self.midReverbTime = midReverbTime; self.lowReverbTime = lowReverbTime
        self.reverbTransitionHz = reverbTransitionHz; self.boundaryDistances = boundaryDistances
    }

    /// Reverberation time at `frequency`, s.
    public func reverbTime(frequency: Double) -> Double {
        let r = frequency / reverbTransitionHz
        return midReverbTime + (lowReverbTime - midReverbTime) / (1 + r * r)
    }

    /// Radiated-power gain (ratio) of a small source near rigid boundaries, from its image sources:
    /// `Σ sinc(k·d_ij)` over the source and its images (Waterhouse 1958), for mutually perpendicular boundaries at
    /// the given distances. → (number of images) at low frequency, → 1 once the images are a wavelength away.
    public func boundaryPowerGain(frequency: Double) -> Double {
        let k = 2 * Double.pi * frequency / Acoustics.speedOfSound
        // Images of perpendicular planes: every subset of the boundaries; image offset = 2·d along each axis.
        let n = boundaryDistances.count
        guard n > 0 else { return 1 }
        var total = 0.0
        for mask in 0..<(1 << n) {
            var d2 = 0.0
            for i in 0..<n where mask & (1 << i) != 0 { d2 += pow(2 * boundaryDistances[i], 2) }
            let x = k * d2.squareRoot()
            total += x < 1e-9 ? 1 : sin(x) / x
        }
        return max(total, 0.05)
    }

    /// ``boundaryPowerGain(frequency:)`` averaged over placements with every boundary distance scaled by 0.5…1.5.
    /// A target describes speakers in rooms in general, not one exact placement, so it keeps the low-frequency gain
    /// (the same for every placement) but not the placement-specific interference ripples above it.
    public func placementAveragedBoundaryGain(frequency: Double) -> Double {
        let scales = [0.5, 0.75, 1, 1.25, 1.5]
        var sum = 0.0
        for s in scales {
            var m = self
            m.boundaryDistances = boundaryDistances.map { $0 * s }
            sum += m.boundaryPowerGain(frequency: frequency)
        }
        return sum / Double(scales.count)
    }

    /// Steady-state energy (relative, linear) at `distance` m for a loudspeaker with directivity `speaker` that is
    /// flat on axis.
    public func energy(frequency: Double, distance: Double, speaker: LoudspeakerDirectivityModel) -> (direct: Double, reflected: Double) {
        let t = reverbTime(frequency: frequency)
        let direct = 100 / (distance * distance)
        let power = placementAveragedBoundaryGain(frequency: frequency) / speaker.directivityFactor(frequency: frequency)
        let reflected = (31_200 * t / volume) * exp(-0.04 * distance / t) * power
        return (direct, reflected)
    }
}
