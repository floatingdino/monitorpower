import Foundation
import MPCore

// MonitorPower's own target curves (T78): computed from the physical models in `AcousticModels.swift`, with every
// parameter traceable to a published measurement of ears, loudspeakers or rooms (docs/targets.md). They carry no
// third-party curve data, so MonitorPower can ship, change and license them freely.

// MARK: - Loudspeakers in a room

/// What a loudspeaker that is flat on axis, with the smoothly rising directivity of a good two-way design, measures
/// at the listening position of a typical room: the sum of its direct sound and the room's reflected energy (see
/// ``RoomModel``). This is the steady-state response a calibration microphone sees when the speaker is "right", so
/// it is the response to correct towards.
public struct ListeningRoomTargetModel: Codable, Equatable, Hashable, Sendable {
    /// Listening distance, m.
    public var distance: Double
    public var room: RoomModel
    public var speaker: LoudspeakerDirectivityModel

    public init(distance: Double, room: RoomModel, speaker: LoudspeakerDirectivityModel = .typicalTwoWay) {
        self.distance = distance; self.room = room; self.speaker = speaker
    }

    /// A desk or console: monitors ~1 m away, small treated room, speakers near the wall behind and the desk/floor.
    public static let nearField = ListeningRoomTargetModel(
        distance: 1.0,
        room: RoomModel(volume: 40, midReverbTime: 0.3, lowReverbTime: 0.3, reverbTransitionHz: 150,
                        boundaryDistances: [0.4]))

    /// A living room or larger control room: speakers ~2.7 m away, typical furnished room, speakers ~0.7 m from the
    /// wall behind and ~0.9 m above the floor.
    public static let farField = ListeningRoomTargetModel(
        distance: 2.7,
        room: RoomModel(volume: 50, midReverbTime: 0.4, lowReverbTime: 0.55, reverbTransitionHz: 150,
                        boundaryDistances: [0.7]))

    /// Direct and reflected energy at `frequency` (relative, linear).
    public func energy(frequency: Double) -> (direct: Double, reflected: Double) {
        room.energy(frequency: frequency, distance: distance, speaker: speaker)
    }

    /// Level at the microphone, dB (un-normalised).
    public func level(frequency: Double) -> Double {
        let e = energy(frequency: frequency)
        return 10 * log10(e.direct + e.reflected)
    }
}

// MARK: - The eardrum

/// The sound pressure at the eardrum (drum reference point, DRP) for a given sound field, from a rigid-sphere head,
/// an average pinna/concha and an average open ear canal. Headphone measurement rigs measure at (a simulator of) the
/// DRP, so a headphone that reproduces one of these responses produces the same eardrum pressure as that sound field.
public struct EardrumModel: Codable, Equatable, Hashable, Sendable {
    /// The sound field the listener is in.
    public enum Field: Codable, Equatable, Hashable, Sendable {
        /// Sound arriving equally from all directions (Theile 1986's reference for neutral headphones).
        case diffuse
        /// A single plane wave from straight ahead.
        case frontal
        /// A stereo pair at ±30° in a room: each speaker's direct sound from its own direction (power sum of the
        /// near and far ear), plus the room's reflected sound as a diffuse field.
        case loudspeakersInRoom(ListeningRoomTargetModel)
    }

    public var field: Field
    public var headRadius: Double
    /// Angle of the ear canal entrance from straight ahead on the sphere, degrees (≈100°: slightly behind centre).
    public var earAngle: Double
    public var pinna: PinnaModel
    public var canal: EarCanalModel
    /// Relative spread of ear size across the listener population (±, as a fraction). The level is the power average
    /// over five listeners whose head radius, pinna and canal are all scaled by 1 ± this; 0 models one average ear.
    /// Averaging people, not frequencies, is what makes a population target smooth above ~8 kHz, where a single
    /// ear's canal and pinna resonances are sharp and differ most between people (±5 dB in the published data).
    public var populationSpread: Double

    public init(field: Field, headRadius: Double = RigidSphereHead.defaultRadius, earAngle: Double = 100,
                pinna: PinnaModel = .average, canal: EarCanalModel = .average, populationSpread: Double = 0.12) {
        self.field = field; self.headRadius = headRadius; self.earAngle = earAngle
        self.pinna = pinna; self.canal = canal; self.populationSpread = populationSpread
    }

    /// This model for a listener whose ears and head are `scale` times the average size.
    func scaled(by scale: Double) -> EardrumModel {
        var m = self
        m.headRadius *= scale
        m.pinna.modes = pinna.modes.map { .init(frequency: $0.frequency / scale, q: $0.q, gain: $0.gain) }
        m.canal.length *= scale
        m.canal.radius *= scale
        m.canal.eardrumVolume *= scale * scale * scale
        m.populationSpread = 0
        return m
    }

    /// Head (sphere) level for the field, dB, before the pinna and canal. For `.loudspeakersInRoom` it is the
    /// level of the whole field (direct + reflected) at the head surface, so the room's spectrum is included.
    public func headLevel(frequency f: Double) -> Double {
        switch field {
        case .diffuse:
            return RigidSphereHead.diffuseFieldLevel(frequency: f, radius: headRadius)
        case .frontal:
            return RigidSphereHead.level(frequency: f, incidenceDegrees: earAngle, radius: headRadius)
        case .loudspeakersInRoom(let room):
            let e = room.energy(frequency: f)
            let near = pow(RigidSphereHead.pressure(frequency: f, incidenceDegrees: earAngle - 30, radius: headRadius).magnitude, 2)
            let far = pow(RigidSphereHead.pressure(frequency: f, incidenceDegrees: earAngle + 30, radius: headRadius).magnitude, 2)
            let diffuse = pow(10, RigidSphereHead.diffuseFieldLevel(frequency: f, radius: headRadius) / 10)
            return 10 * log10(e.direct * (near + far) / 2 + e.reflected * diffuse)
        }
    }

    /// Level at the eardrum, dB (un-normalised), averaged over the population (see ``populationSpread``).
    public func level(frequency f: Double) -> Double {
        guard populationSpread > 0 else { return singleEarLevel(frequency: f) }
        let scales = [-1.0, -0.5, 0, 0.5, 1].map { 1 + $0 * populationSpread }
        let power = scales.map { pow(10, scaled(by: $0).singleEarLevel(frequency: f) / 10) }.reduce(0, +) / Double(scales.count)
        return 10 * log10(power)
    }

    /// How the field's sound is shaped on its way to the eardrum, stage by stage, as cumulative levels (dB, re the
    /// free field without a listener), each averaged over the population like ``level(frequency:)``: the head alone,
    /// head + outer ear (at the blocked ear-canal entrance), and head + outer ear + ear canal (at the eardrum).
    /// Used to explain why a headphone that sounds neutral does not measure flat (T80).
    public func buildUp(frequency f: Double) -> (head: Double, outerEar: Double, eardrum: Double) {
        let scales = populationSpread > 0 ? [-1.0, -0.5, 0, 0.5, 1].map { 1 + $0 * populationSpread } : [1.0]
        var sums = (0.0, 0.0, 0.0)
        for s in scales {
            let m = populationSpread > 0 ? scaled(by: s) : self
            let head = m.headLevel(frequency: f)
            let outer = head + m.pinna.level(frequency: f)
            let drum = outer + m.canal.level(frequency: f)
            sums.0 += pow(10, head / 10); sums.1 += pow(10, outer / 10); sums.2 += pow(10, drum / 10)
        }
        let n = Double(scales.count)
        return (10 * log10(sums.0 / n), 10 * log10(sums.1 / n), 10 * log10(sums.2 / n))
    }

    /// Level at the eardrum of one listener with exactly these dimensions, dB.
    public func singleEarLevel(frequency f: Double) -> Double {
        headLevel(frequency: f) + pinna.level(frequency: f) + canal.level(frequency: f)
    }
}

// MARK: - Headphone targets

/// A headphone target: an eardrum reference (``EardrumModel``) plus optional listener-preference adjustments — a
/// low shelf for the bass people prefer from headphones, and a gentle treble tilt.
public struct HeadphoneTargetModel: Codable, Equatable, Hashable, Sendable {
    public var reference: EardrumModel
    /// Low-shelf gain, dB (0 = none). Second-order shelf, half gain at `bassShelfHz`.
    public var bassShelfDB: Double
    public var bassShelfHz: Double
    /// Tilt above `trebleTiltPivotHz`, dB per octave (0 = none; negative = darker).
    public var trebleTiltDBPerOctave: Double
    public var trebleTiltPivotHz: Double

    public init(reference: EardrumModel, bassShelfDB: Double = 0, bassShelfHz: Double = 105,
                trebleTiltDBPerOctave: Double = 0, trebleTiltPivotHz: Double = 1_000) {
        self.reference = reference; self.bassShelfDB = bassShelfDB; self.bassShelfHz = bassShelfHz
        self.trebleTiltDBPerOctave = trebleTiltDBPerOctave; self.trebleTiltPivotHz = trebleTiltPivotHz
    }

    /// Level, dB (un-normalised).
    public func level(frequency f: Double) -> Double {
        var db = reference.level(frequency: f)
        if bassShelfDB != 0 {
            let r = f / bassShelfHz
            db += bassShelfDB / (1 + r * r)
        }
        if trebleTiltDBPerOctave != 0, f > trebleTiltPivotHz {
            db += trebleTiltDBPerOctave * log2(f / trebleTiltPivotHz)
        }
        return db
    }
}

// MARK: - Tabulation

/// Samples a model on the grid MonitorPower's own targets use (1/24 octave, 10 Hz–24 kHz), smoothed on power
/// with variable smoothing (1/48 octave below 100 Hz widening to 1/3 octave from 10 kHz) so the curve has no detail
/// finer than an ear or a fitter can use, and normalised to
/// 0 dB at 1 kHz like every other target.
public enum ModelledTargetSampler {
    /// The sampling grid, Hz.
    public static let grid: [Double] = {
        let lo = 10.0, hi = 24_000.0, perOctave = 24.0
        let n = Int((log2(hi / lo) * perOctave).rounded())
        return (0...n).map { lo * pow(2, Double($0) / perOctave) }
    }()

    public static func tabulate(_ level: (Double) -> Double) -> FrequencyResponse {
        let raw = FrequencyResponse(frequencies: grid, magnitudeDB: grid.map(level)).smoothed(.variable)
        let ref = LogInterpolation.magnitude(of: raw, at: 1_000)
        return FrequencyResponse(frequencies: raw.frequencies, magnitudeDB: raw.magnitudeDB.map { $0 - ref })
    }
}

// MARK: - The curves

extension TargetCurve {
    private static let ownAttribution = "MonitorPower original: computed from physical models of the room, head, "
        + "outer ear and ear canal (docs/targets.md). No third-party curve data."

    /// Near-field monitors (~1 m) in a small treated room.
    public static let monitorPowerNearField = TargetCurve(
        id: "room.mp-near-field",
        displayName: "MonitorPower near-field",
        category: .room,
        description: "What a neutral two-way monitor measures about 1 m away in a small, treated room: nearly flat, "
            + "a little boundary lift in the bass and a gentle fall in the treble as the room's share of the sound shrinks.",
        attribution: ownAttribution,
        shape: .tabulated(ModelledTargetSampler.tabulate(ListeningRoomTargetModel.nearField.level)))

    /// Far-field loudspeakers (~2.7 m) in a typical living room.
    public static let monitorPowerFarField = TargetCurve(
        id: "room.mp-far-field",
        displayName: "MonitorPower far-field",
        category: .room,
        description: "What a neutral loudspeaker measures from the sofa, about 2.7 m away in a furnished room: room "
            + "gain in the bass and a steady treble roll-off as reflected sound, which falls with the speaker's "
            + "rising directivity, dominates the microphone.",
        attribution: ownAttribution,
        shape: .tabulated(ModelledTargetSampler.tabulate(ListeningRoomTargetModel.farField.level)))

    /// Model behind ``monitorPowerOverEar``.
    public static let overEarModel = HeadphoneTargetModel(
        reference: EardrumModel(field: .loudspeakersInRoom(.farField)), bassShelfDB: 1.5, bassShelfHz: 105)

    /// Model behind ``monitorPowerInEar``.
    public static let inEarModel = HeadphoneTargetModel(
        reference: EardrumModel(field: .loudspeakersInRoom(.farField)), bassShelfDB: 4, bassShelfHz: 105)

    /// Model behind the diffuse-field "perceptually flat" targets.
    public static let diffuseFieldModel = HeadphoneTargetModel(reference: EardrumModel(field: .diffuse))

    /// Model behind the room-equivalent "perceptually flat" targets.
    public static let roomEquivalentModel = HeadphoneTargetModel(reference: EardrumModel(field: .loudspeakersInRoom(.farField)))

    /// Over-ear headphones, tuned for listening pleasure.
    public static let monitorPowerOverEar = TargetCurve(
        id: "headphone.mp-over-ear",
        displayName: "MonitorPower over-ear",
        category: .headphoneOverEar,
        description: "Speakers-in-a-room at the eardrum, plus the modest extra bass most listeners prefer from "
            + "over-ear headphones.",
        attribution: ownAttribution,
        shape: .tabulated(ModelledTargetSampler.tabulate(overEarModel.level)))

    /// In-ear monitors, tuned for listening pleasure.
    public static let monitorPowerInEar = TargetCurve(
        id: "headphone.mp-in-ear",
        displayName: "MonitorPower in-ear",
        category: .headphoneInEar,
        description: "Speakers-in-a-room at the eardrum, plus the larger bass lift listeners prefer from sealed in-ear "
            + "monitors.",
        attribution: ownAttribution,
        shape: .tabulated(ModelledTargetSampler.tabulate(inEarModel.level)))

    /// Perceptually flat over-ear headphones: diffuse field.
    public static let monitorPowerDiffuseFieldOverEar = TargetCurve(
        id: "headphone.mp-flat-diffuse",
        displayName: "MonitorPower perceptually flat (diffuse field)",
        category: .headphoneOverEar,
        description: "The eardrum response to sound arriving equally from every direction: the classic reference for a "
            + "neutral, uncoloured headphone. No preference adjustments.",
        attribution: ownAttribution,
        shape: .tabulated(ModelledTargetSampler.tabulate(diffuseFieldModel.level)))

    /// Perceptually flat over-ear headphones: room-equivalent.
    public static let monitorPowerRoomEquivalentOverEar = TargetCurve(
        id: "headphone.mp-flat-room",
        displayName: "MonitorPower perceptually flat (speakers in a room)",
        category: .headphoneOverEar,
        description: "The eardrum response to a neutral stereo pair in a typical room — sounds like well-calibrated "
            + "speakers. No preference adjustments.",
        attribution: ownAttribution,
        shape: .tabulated(ModelledTargetSampler.tabulate(roomEquivalentModel.level)))

    /// Perceptually flat in-ear monitors: room-equivalent (same eardrum pressure as the over-ear version).
    public static let monitorPowerRoomEquivalentInEar = TargetCurve(
        id: "headphone.mp-flat-room-in-ear",
        displayName: "MonitorPower perceptually flat in-ear (speakers in a room)",
        category: .headphoneInEar,
        description: "The eardrum response to a neutral stereo pair in a typical room, for in-ear monitors. No "
            + "preference adjustments.",
        attribution: ownAttribution,
        shape: .tabulated(ModelledTargetSampler.tabulate(roomEquivalentModel.level)))

    /// All MonitorPower-original targets, in picker order.
    public static let monitorPowerOriginals: [TargetCurve] = [
        .monitorPowerNearField, .monitorPowerFarField,
        .monitorPowerOverEar, .monitorPowerDiffuseFieldOverEar, .monitorPowerRoomEquivalentOverEar,
        .monitorPowerInEar, .monitorPowerRoomEquivalentInEar,
    ]
}
