import Foundation
import MPCore

/// A named, storable simulation scenario.
public struct SimScenario: Codable, Equatable, Sendable {
    /// What kind of playback system the scenario represents.
    public enum Kind: String, Codable, Sendable {
        /// Loudspeaker(s) in a room, measured with a room mic.
        case room
        /// Loudspeaker in free field (no room).
        case anechoic
        /// Headphone on a coupler / ear simulator (no room).
        case headphone
    }

    /// Stable identifier (lowerCamelCase).
    public var name: String
    /// One-line description.
    public var summary: String
    /// Kind of system.
    public var kind: Kind
    /// The system itself.
    public var system: SimulatedSystem

    /// Creates a scenario.
    public init(name: String, summary: String, kind: Kind, system: SimulatedSystem) {
        self.name = name; self.summary = summary; self.kind = kind; self.system = system
    }

    /// `count` measurement positions of this scenario (index 0 = the scenario itself), with
    /// perturbed reflections/modes and distinct seeds (see ``SimulatedSystem/atPosition(_:variation:)``),
    /// named `"<name>@<index>"`.
    public func positions(count: Int, variation: Double = 1) -> [SimScenario] {
        (0..<count).map { i in
            SimScenario(name: "\(name)@\(i)", summary: summary + " (position \(i))", kind: kind,
                        system: system.atPosition(i, variation: variation))
        }
    }

    /// Looks up a scenario from ``all`` by name.
    public static func named(_ name: String) -> SimScenario? { all.first { $0.name == name } }

    /// Every built-in scenario.
    public static var all: [SimScenario] {
        [idealFlat, bookshelfSmallRoom, boomySubwooferRoom, brightSpeaker, noisyEnvironment,
         clippingInterface, colouredMic, distortingSpeaker, driftingClock, closedBackHeadphone,
         openBackHeadphone]
    }

    // MARK: Building blocks

    /// Typical 2-way bookshelf speaker (ported, ~55 Hz corner).
    public static let bookshelfSpeaker = Loudspeaker(
        lowFrequencyRollOff: RollOff(frequency: 55, order: 4),
        highFrequencyRollOff: RollOff(frequency: 22_000, order: 2),
        resonances: [
            PEQFilter(kind: .peaking, frequency: 120, gainDB: 2, q: 1.0),       // baffle/port bump
            PEQFilter(kind: .peaking, frequency: 2_200, gainDB: -2.5, q: 2.5),  // crossover dip
            PEQFilter(kind: .peaking, frequency: 4_500, gainDB: 2.0, q: 4),     // tweeter resonance
            PEQFilter(kind: .highShelf, frequency: 10_000, gainDB: -1.5, q: 0.7),
        ],
        sensitivityDB: -3)

    /// Small listening room (≈ 4 × 3.5 × 2.5 m): modes, desk/floor/wall/ceiling reflections, tail.
    public static let smallRoom = Room(
        modes: [
            RoomMode(frequency: 43, q: 8, gainDB: 8),
            RoomMode(frequency: 57, q: 6, gainDB: -6),
            RoomMode(frequency: 86, q: 10, gainDB: 7),
            RoomMode(frequency: 112, q: 7, gainDB: -5),
            RoomMode(frequency: 140, q: 9, gainDB: 4),
        ],
        reflections: [
            Reflection(delayMs: 1.1, gain: 0.35, absorptionCutoffHz: 6_000),  // desk
            Reflection(delayMs: 3.4, gain: 0.45),                            // floor
            Reflection(delayMs: 5.8, gain: 0.35, absorptionCutoffHz: 9_000),  // side wall
            Reflection(delayMs: 7.3, gain: 0.3, absorptionCutoffHz: 4_000),   // ceiling
            Reflection(delayMs: 11.5, gain: 0.25, absorptionCutoffHz: 3_000), // back wall
        ],
        tail: ReverberantTail(rt60: 0.35, levelDB: -12, predelayMs: 14))

    // MARK: Scenarios

    /// Everything ideal except a 256-sample latency: output = delayed input.
    public static let idealFlat = SimScenario(
        name: "idealFlat", summary: "Ideal flat speaker, no room, flat mic, 256-sample latency",
        kind: .anechoic,
        system: SimulatedSystem(interface: AudioInterface(latencySamples: 256), seed: 1))

    /// Bookshelf speaker on a desk in a small room.
    public static let bookshelfSmallRoom = SimScenario(
        name: "bookshelfSmallRoom", summary: "Bookshelf speaker in a small room with modes, reflections and tail",
        kind: .room,
        system: SimulatedSystem(
            loudspeaker: bookshelfSpeaker, room: smallRoom,
            microphone: Microphone(sensitivityDB: -2, selfNoiseDBFS: -110),
            interface: AudioInterface(latencySamples: 1234, inputGainDB: 0,
                                      noise: BackgroundNoise(colour: .pink, levelDBFS: -95)),
            seed: 0xB00C))

    /// Full-range system with subwoofer in a room with strong low modes and a longer decay.
    public static let boomySubwooferRoom = SimScenario(
        name: "boomySubwooferRoom", summary: "Speaker + sub (25 Hz corner) in a boomy room with strong low modes",
        kind: .room,
        system: SimulatedSystem(
            loudspeaker: Loudspeaker(lowFrequencyRollOff: RollOff(frequency: 25, order: 4),
                                     highFrequencyRollOff: RollOff(frequency: 21_000, order: 2),
                                     resonances: [PEQFilter(kind: .lowShelf, frequency: 80, gainDB: 3, q: 0.7)],
                                     sensitivityDB: -6),
            room: Room(
                modes: [
                    RoomMode(frequency: 32, q: 12, gainDB: 11),
                    RoomMode(frequency: 48, q: 10, gainDB: 9),
                    RoomMode(frequency: 63, q: 14, gainDB: 12),
                    RoomMode(frequency: 74, q: 8, gainDB: -10),
                    RoomMode(frequency: 98, q: 10, gainDB: 6),
                ],
                reflections: [
                    Reflection(delayMs: 2.8, gain: 0.5),
                    Reflection(delayMs: 6.1, gain: 0.4, absorptionCutoffHz: 5_000),
                    Reflection(delayMs: 9.7, gain: 0.35, absorptionCutoffHz: 3_000),
                ],
                tail: ReverberantTail(rt60: 0.6, levelDB: -9, predelayMs: 18)),
            microphone: Microphone(selfNoiseDBFS: -110),
            interface: AudioInterface(latencySamples: 480,
                                      noise: BackgroundNoise(colour: .pink, levelDBFS: -95)),
            seed: 0x50B))

    /// A bright, slightly forward speaker measured anechoically.
    public static let brightSpeaker = SimScenario(
        name: "brightSpeaker", summary: "Bright speaker (HF shelf, presence peak), anechoic",
        kind: .anechoic,
        system: SimulatedSystem(
            loudspeaker: Loudspeaker(lowFrequencyRollOff: RollOff(frequency: 45, order: 2, q: 0.8),
                                     resonances: [
                                        PEQFilter(kind: .peaking, frequency: 1_500, gainDB: -2, q: 1.5),
                                        PEQFilter(kind: .peaking, frequency: 3_200, gainDB: 3.5, q: 2),
                                        PEQFilter(kind: .highShelf, frequency: 6_000, gainDB: 4, q: 0.7),
                                     ]),
            interface: AudioInterface(latencySamples: 300),
            seed: 0xB1))

    /// Bookshelf room with loud pink background noise: MPMeasure should flag low SNR.
    public static let noisyEnvironment: SimScenario = {
        var s = bookshelfSmallRoom.system
        s.interface.noise = BackgroundNoise(colour: .pink, levelDBFS: -38)
        s.seed = 0x4015E
        return SimScenario(name: "noisyEnvironment",
                           summary: "Bookshelf room with loud pink background noise (−38 dBFS)",
                           kind: .room, system: s)
    }()

    /// Input gain far too high: the recording clips.
    public static let clippingInterface: SimScenario = {
        var s = bookshelfSmallRoom.system
        s.interface.inputGainDB = 24
        s.seed = 0xC11
        return SimScenario(name: "clippingInterface", summary: "Bookshelf room with +24 dB input gain (clips)",
                           kind: .room, system: s)
    }()

    /// A cheap, coloured measurement mic (LF roll-off, presence and air peaks).
    public static let colouredMicResponse: FrequencyResponse = {
        let grid = FrequencyGrid.logSpaced(fmin: 10, fmax: 24_000, pointsPerOctave: 24)
        let r = FilterCascade.response(filters: [
            PEQFilter(kind: .lowShelf, frequency: 60, gainDB: -4, q: 0.7),
            PEQFilter(kind: .peaking, frequency: 7_500, gainDB: 3, q: 1.2),
            PEQFilter(kind: .highShelf, frequency: 14_000, gainDB: 2.5, q: 0.7),
        ], frequencies: grid, sampleRate: 192_000)
        return FrequencyResponse(frequencies: grid, magnitudeDB: r.magnitudeDB)
    }()

    /// Bright speaker measured with the coloured mic: tests mic calibration.
    public static let colouredMic = SimScenario(
        name: "colouredMic", summary: "Bright speaker, anechoic, measured with a coloured mic",
        kind: .anechoic,
        system: SimulatedSystem(loudspeaker: brightSpeaker.system.loudspeaker,
                                microphone: Microphone(colouration: colouredMicResponse, sensitivityDB: -4),
                                interface: AudioInterface(latencySamples: 300), seed: 0xC0))

    /// Bookshelf speaker with audible harmonic distortion, anechoic.
    public static let distortingSpeaker = SimScenario(
        name: "distortingSpeaker", summary: "Bookshelf speaker with 3 % H2 and 1 % H3 at 0.5 FS, anechoic",
        kind: .anechoic,
        system: SimulatedSystem(
            loudspeaker: { var l = bookshelfSpeaker
                l.nonlinearity = Nonlinearity(secondHarmonicPercent: 3, thirdHarmonicPercent: 1, referenceAmplitude: 0.5)
                return l }(),
            interface: AudioInterface(latencySamples: 300), seed: 0xD15))

    /// Separate playback/capture clocks 20 ppm apart, fractional latency.
    public static let driftingClock = SimScenario(
        name: "driftingClock", summary: "Ideal chain with a 20 ppm capture clock offset and 700.5-sample latency",
        kind: .anechoic,
        system: SimulatedSystem(interface: AudioInterface(latencySamples: 700.5, clockOffsetPPM: 20), seed: 0xD71F))

    /// Closed-back headphone on an ear simulator: elevated bass, ear-gain peak, treble dips.
    public static let closedBackHeadphone = SimScenario(
        name: "closedBackHeadphone", summary: "Closed-back headphone: bass shelf, broad presence peak, 6 kHz dip",
        kind: .headphone,
        system: SimulatedSystem(
            loudspeaker: Loudspeaker(
                lowFrequencyRollOff: RollOff(frequency: 12, order: 2),
                highFrequencyRollOff: RollOff(frequency: 19_000, order: 2),
                resonances: [
                    PEQFilter(kind: .lowShelf, frequency: 120, gainDB: 5, q: 0.6),
                    PEQFilter(kind: .peaking, frequency: 2_800, gainDB: 7, q: 1.0),
                    PEQFilter(kind: .peaking, frequency: 6_000, gainDB: -6, q: 2.5),
                    PEQFilter(kind: .peaking, frequency: 9_500, gainDB: 4, q: 3),
                ],
                sensitivityDB: -10),
            microphone: Microphone(selfNoiseDBFS: -115),
            interface: AudioInterface(latencySamples: 128,
                                      noise: BackgroundNoise(colour: .white, levelDBFS: -105)),
            seed: 0x4EAD))

    /// Open-back headphone: rolled-off sub-bass, smooth mids, treble peak.
    public static let openBackHeadphone = SimScenario(
        name: "openBackHeadphone", summary: "Open-back headphone: sub-bass roll-off, treble peak at 8 kHz",
        kind: .headphone,
        system: SimulatedSystem(
            loudspeaker: Loudspeaker(
                lowFrequencyRollOff: RollOff(frequency: 40, order: 2, q: 0.6),
                highFrequencyRollOff: RollOff(frequency: 20_000, order: 2),
                resonances: [
                    PEQFilter(kind: .peaking, frequency: 3_000, gainDB: 5, q: 0.9),
                    PEQFilter(kind: .peaking, frequency: 8_000, gainDB: 5, q: 2),
                    PEQFilter(kind: .peaking, frequency: 1_000, gainDB: -1.5, q: 1),
                ],
                sensitivityDB: -8),
            microphone: Microphone(selfNoiseDBFS: -115),
            interface: AudioInterface(latencySamples: 128),
            seed: 0x0BE4))
}
