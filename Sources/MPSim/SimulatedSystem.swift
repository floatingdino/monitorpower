import Foundation
import MPCore

// MARK: - Loudspeaker

/// A Butterworth-style high- or low-pass roll-off built from RBJ biquads.
public struct RollOff: Codable, Equatable, Sendable {
    /// Corner (−3 dB for Butterworth) frequency in Hz.
    public var frequency: Double
    /// Filter order: 2 (12 dB/oct, one biquad with `q`) or 4 (24 dB/oct Butterworth, two biquads).
    public var order: Int
    /// Q of the 2nd-order section (1/√2 = Butterworth; e.g. 0.9 for a slightly peaky sealed box).
    /// Ignored for order 4.
    public var q: Double

    /// Creates a roll-off. `order` must be 2 or 4.
    public init(frequency: Double, order: Int = 2, q: Double = 1 / 2.0.squareRoot()) {
        precondition(order == 2 || order == 4, "RollOff order must be 2 or 4")
        self.frequency = frequency
        self.order = order
        self.q = q
    }

    /// The equivalent PEQ sections (`.highPass` or `.lowPass` kind).
    public func filters(highPass: Bool) -> [PEQFilter] {
        let kind: PEQFilter.Kind = highPass ? .highPass : .lowPass
        let qs = order == 4 ? [0.541_196_100_146_197, 1.306_562_964_876_377] : [q]
        return qs.map { PEQFilter(kind: kind, frequency: frequency, gainDB: 0, q: $0) }
    }
}

/// Memoryless polynomial distortion y = x + a2·x² + a3·x³ applied to the speaker drive signal.
///
/// For a sine of amplitude A the 2nd harmonic is `a2·A/2` and the 3rd `a3·A²/4` relative to the
/// fundamental; the coefficients are chosen so that at `referenceAmplitude` these equal the given
/// percentages. The level-dependent fundamental gain change (+¾·a3·A²) is *not* part of
/// `trueResponse` (it is < 0.1 dB for a few % H3).
public struct Nonlinearity: Codable, Equatable, Sendable {
    /// 2nd-harmonic level in percent of the fundamental at `referenceAmplitude`.
    public var secondHarmonicPercent: Double
    /// 3rd-harmonic level in percent of the fundamental at `referenceAmplitude`.
    public var thirdHarmonicPercent: Double
    /// Sine amplitude (linear, at the nonlinearity input) the percentages refer to.
    public var referenceAmplitude: Double

    /// Creates a distortion model.
    public init(secondHarmonicPercent: Double = 0, thirdHarmonicPercent: Double = 0,
                referenceAmplitude: Double = 0.5) {
        self.secondHarmonicPercent = secondHarmonicPercent
        self.thirdHarmonicPercent = thirdHarmonicPercent
        self.referenceAmplitude = referenceAmplitude
    }

    /// Quadratic coefficient a2.
    public var a2: Double { 2 * secondHarmonicPercent / 100 / referenceAmplitude }
    /// Cubic coefficient a3.
    public var a3: Double { 4 * thirdHarmonicPercent / 100 / (referenceAmplitude * referenceAmplitude) }
}

/// Anechoic loudspeaker model: roll-offs, resonances/dips, sensitivity, optional distortion.
///
/// Signal order: [LF roll-off → HF roll-off → resonances] → nonlinearity → sensitivity gain.
public struct Loudspeaker: Codable, Equatable, Sendable {
    /// Low-frequency (high-pass) roll-off, nil for none.
    public var lowFrequencyRollOff: RollOff?
    /// High-frequency (low-pass) roll-off, nil for none.
    public var highFrequencyRollOff: RollOff?
    /// Resonances, dips, shelves… as PEQ sections (any kind).
    public var resonances: [PEQFilter]
    /// Broadband gain in dB (applied after the nonlinearity).
    public var sensitivityDB: Double
    /// Optional harmonic distortion.
    public var nonlinearity: Nonlinearity?

    /// Creates a loudspeaker. Defaults are an ideal flat, linear, unity-gain transducer.
    public init(lowFrequencyRollOff: RollOff? = nil, highFrequencyRollOff: RollOff? = nil,
                resonances: [PEQFilter] = [], sensitivityDB: Double = 0, nonlinearity: Nonlinearity? = nil) {
        self.lowFrequencyRollOff = lowFrequencyRollOff
        self.highFrequencyRollOff = highFrequencyRollOff
        self.resonances = resonances
        self.sensitivityDB = sensitivityDB
        self.nonlinearity = nonlinearity
    }

    /// An ideal flat speaker.
    public static let ideal = Loudspeaker()

    /// All linear filter sections of the speaker, in processing order.
    public var linearFilters: [PEQFilter] {
        (lowFrequencyRollOff?.filters(highPass: true) ?? [])
            + (highFrequencyRollOff?.filters(highPass: false) ?? [])
            + resonances
    }
}

// MARK: - Room

/// A room mode at the listening position, realised as a peaking biquad (negative gain = a
/// position-dependent dip).
public struct RoomMode: Codable, Equatable, Sendable {
    /// Centre frequency in Hz.
    public var frequency: Double
    /// Quality factor.
    public var q: Double
    /// Peak (or dip) gain in dB.
    public var gainDB: Double

    /// Creates a mode.
    public init(frequency: Double, q: Double, gainDB: Double) {
        self.frequency = frequency; self.q = q; self.gainDB = gainDB
    }

    /// The equivalent PEQ section.
    public var filter: PEQFilter { PEQFilter(kind: .peaking, frequency: frequency, gainDB: gainDB, q: q) }
}

/// A discrete early reflection: a delayed, scaled (optionally low-passed) copy of the direct sound.
public struct Reflection: Codable, Equatable, Sendable {
    /// Delay after the direct sound in milliseconds (rounded to whole samples at process time).
    public var delayMs: Double
    /// Linear gain relative to the direct sound (negative inverts polarity).
    public var gain: Double
    /// Corner of a one-pole low-pass modelling HF absorption by the surface, nil for none.
    public var absorptionCutoffHz: Double?

    /// Creates a reflection.
    public init(delayMs: Double, gain: Double, absorptionCutoffHz: Double? = nil) {
        self.delayMs = delayMs; self.gain = gain; self.absorptionCutoffHz = absorptionCutoffHz
    }
}

/// Diffuse reverberant tail: seeded Gaussian noise with an exponential decay.
public struct ReverberantTail: Codable, Equatable, Sendable {
    /// Time for the tail to decay by 60 dB, seconds. The tail is truncated after RT60.
    public var rt60: Double
    /// Total tail energy relative to the direct sound's energy, dB (e.g. −10 → DRR of +10 dB).
    public var levelDB: Double
    /// Start of the tail after the direct sound, milliseconds.
    public var predelayMs: Double
    /// Raised-cosine onset length, milliseconds.
    public var fadeInMs: Double

    /// Creates a tail.
    public init(rt60: Double, levelDB: Double, predelayMs: Double = 10, fadeInMs: Double = 5) {
        self.rt60 = rt60; self.levelDB = levelDB; self.predelayMs = predelayMs; self.fadeInMs = fadeInMs
    }
}

/// Room acoustics between the speaker and the mic.
///
/// Signal order: modes (IIR) → [direct + reflections + tail] (FIR).
public struct Room: Codable, Equatable, Sendable {
    /// Modal resonances (peaking biquads).
    public var modes: [RoomMode]
    /// Discrete early reflections.
    public var reflections: [Reflection]
    /// Optional diffuse tail (seeded from `SimulatedSystem.seed`).
    public var tail: ReverberantTail?

    /// Creates a room.
    public init(modes: [RoomMode] = [], reflections: [Reflection] = [], tail: ReverberantTail? = nil) {
        self.modes = modes; self.reflections = reflections; self.tail = tail
    }

    /// No room at all (free field / headphone coupling).
    public static let anechoic = Room()

    /// True when the room leaves the signal untouched.
    public var isAnechoic: Bool {
        modes.allSatisfy { $0.gainDB == 0 } && reflections.allSatisfy { $0.gain == 0 } && tail == nil
    }
}

// MARK: - Microphone

/// Measurement microphone.
public struct Microphone: Codable, Equatable, Sendable {
    /// The mic's own magnitude deviation in dB (how much it *over-reads*, MPCurves `MicCalibration`
    /// convention), realised as a minimum-phase FIR. Held constant outside its frequency range.
    /// nil = perfectly flat.
    public var colouration: FrequencyResponse?
    /// Broadband gain in dB.
    public var sensitivityDB: Double
    /// Self-noise as sine-referenced RMS dBFS at the recording with 0 dB input gain (white), nil
    /// for none.
    public var selfNoiseDBFS: Double?

    /// Creates a microphone.
    public init(colouration: FrequencyResponse? = nil, sensitivityDB: Double = 0, selfNoiseDBFS: Double? = nil) {
        self.colouration = colouration; self.sensitivityDB = sensitivityDB; self.selfNoiseDBFS = selfNoiseDBFS
    }

    /// A flat, noiseless, unity-gain microphone.
    public static let ideal = Microphone()

    /// The data a calibration file for this mic would contain (its colouration, phase dropped),
    /// sampled on `frequencies`; 0 dB everywhere for a flat mic. Subtract it from a measurement to
    /// remove the colouration.
    public func calibrationData(on frequencies: [Double]) -> FrequencyResponse {
        guard let c = colouration, let r = c.resampled(to: frequencies, extrapolation: .hold) else {
            return FrequencyResponse(frequencies: frequencies, magnitudeDB: frequencies.map { _ in 0 })
        }
        return FrequencyResponse(frequencies: r.frequencies, magnitudeDB: r.magnitudeDB)
    }
}

// MARK: - Interface

/// Spectral colour of additive noise.
public enum NoiseColour: String, Codable, Sendable, CaseIterable {
    /// Flat power spectral density.
    case white
    /// −3 dB/octave.
    case pink
}

/// Additive stationary noise.
public struct BackgroundNoise: Codable, Equatable, Sendable {
    /// Spectral colour.
    public var colour: NoiseColour
    /// Sine-referenced RMS level in dBFS (RMS = 10^(L/20)/√2), i.e. what MPMeasure reports as the
    /// noise floor.
    public var levelDBFS: Double

    /// Creates a noise source.
    public init(colour: NoiseColour = .pink, levelDBFS: Double) {
        self.colour = colour; self.levelDBFS = levelDBFS
    }
}

/// Audio interface (playback + capture converter pair).
///
/// Signal order: latency / clock offset → mic self-noise → input gain → background noise → clip.
public struct AudioInterface: Codable, Equatable, Sendable {
    /// Playback→capture latency in samples (≥ 0). Integer values are an exact shift; fractional
    /// values use a 64-tap Kaiser-windowed-sinc interpolator (flat to ≈ 0.45·fs).
    public var latencySamples: Double
    /// Capture gain in dB (applied to the signal and to mic self-noise, not to `noise`).
    public var inputGainDB: Double
    /// Background noise added at the converter, nil for none.
    public var noise: BackgroundNoise?
    /// Hard-clip the recording to ±1 (full scale).
    public var clips: Bool
    /// Capture clock offset relative to playback in ppm (positive = capture runs fast, so the
    /// recording is stretched by (1 + ppm·1e-6)). 0 = shared clock.
    public var clockOffsetPPM: Double

    /// Creates an interface. Defaults: no latency, unity gain, noiseless, clipping on, shared clock.
    public init(latencySamples: Double = 0, inputGainDB: Double = 0, noise: BackgroundNoise? = nil,
                clips: Bool = true, clockOffsetPPM: Double = 0) {
        precondition(latencySamples >= 0, "latency must be >= 0")
        self.latencySamples = latencySamples
        self.inputGainDB = inputGainDB
        self.noise = noise
        self.clips = clips
        self.clockOffsetPPM = clockOffsetPPM
    }

    /// An ideal, latency-free interface.
    public static let ideal = AudioInterface()
}

// MARK: - System

/// A deterministic, hardware-free stand-in for "loudspeaker + room + microphone + audio interface".
///
/// Pass a playback buffer through ``process(_:sampleRate:)`` to get the "recorded" signal, and
/// compare a measurement of it with the analytic ``trueResponse(on:sampleRate:components:correction:preampDB:)``.
/// All randomness (tail, noise) derives from `seed`, so equal systems give bit-identical output.
public struct SimulatedSystem: Codable, Equatable, Sendable {
    /// The loudspeaker (or headphone driver).
    public var loudspeaker: Loudspeaker
    /// The room (``Room/anechoic`` for headphones / free field).
    public var room: Room
    /// The measurement microphone.
    public var microphone: Microphone
    /// The audio interface.
    public var interface: AudioInterface
    /// Master seed for every random component.
    public var seed: UInt64

    /// Creates a system. Defaults are all ideal (output == input).
    public init(loudspeaker: Loudspeaker = .ideal, room: Room = .anechoic, microphone: Microphone = .ideal,
                interface: AudioInterface = .ideal, seed: UInt64 = 1) {
        self.loudspeaker = loudspeaker
        self.room = room
        self.microphone = microphone
        self.interface = interface
        self.seed = seed
    }

    /// The same speaker, mic and interface measured at another listening position: reflection
    /// delays (±30 %·`variation`) and gains (±25 %·`variation`) and mode gains (±3 dB·`variation`)
    /// are perturbed deterministically, and the seed (hence the tail and noise) changes.
    /// Index 0 returns the system unchanged.
    public func atPosition(_ index: Int, variation: Double = 1) -> SimulatedSystem {
        guard index != 0 else { return self }
        var rng = SimRNG(seed: SimRNG.mix(seed, 0x9051_7105 &+ UInt64(truncatingIfNeeded: index)))
        var s = self
        s.seed = rng.next()
        s.room.reflections = room.reflections.map { r in
            var r = r
            r.delayMs *= 1 + 0.3 * variation * rng.symmetric()
            r.gain *= 1 + 0.25 * variation * rng.symmetric()
            return r
        }
        s.room.modes = room.modes.map { m in
            var m = m
            m.gainDB += 3 * variation * rng.symmetric()
            return m
        }
        return s
    }
}
