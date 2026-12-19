import Foundation
import MPCore

extension RoomTargetParameters {
    /// Approximation of the Harman in-room loudspeaker preference curve (Olive et al.):
    /// +4 dB bass shelf (corner 100 Hz) on a −0.8 dB/octave tilt pivoting at 1 kHz,
    /// ≈ +8.4 dB at 20 Hz and ≈ −3.5 dB at 20 kHz relative to 1 kHz. Not digitised from the publication.
    public static let harmanInRoomApprox = RoomTargetParameters(
        bassShelfGainDB: 4, bassShelfCornerHz: 100, tiltDBPerOctave: -0.8, tiltPivotHz: 1000)

    /// Approximation of the Brüel & Kjær 1974 house curve (B&K Technical Review / Application
    /// Note "Relevant loudspeaker tests…", 1974): flat through the bass and mids, falling
    /// 1 dB/octave above 1 kHz (≈ −4.3 dB at 20 kHz). Not digitised from the publication.
    public static let bk1974Approx = RoomTargetParameters(
        highRollOffs: [.init(cornerHz: 1000, dBPerOctave: 1)])

    /// SMPTE ST 202 X-curve (large room) as commonly described: flat to 2 kHz, −3 dB/octave
    /// from 2 kHz to 10 kHz, −6 dB/octave above 10 kHz. Implemented from that description,
    /// not from the standard's text.
    public static let xCurve = RoomTargetParameters(
        highRollOffs: [.init(cornerHz: 2000, dBPerOctave: 3), .init(cornerHz: 10000, dBPerOctave: 3)])
}

extension TargetCurve {
    /// 0 dB everywhere.
    public static let flat = TargetCurve(
        id: "flat", displayName: "Flat", category: .room,
        description: "0 dB at every frequency.",
        attribution: "—", shape: .flat)

    /// Harman-style in-room target (parametric approximation).
    public static let harmanInRoom = TargetCurve(
        id: "room.harman-style",
        displayName: "Harman-style in-room",
        category: .room,
        description: "Bass shelf plus gentle downward tilt approximating the Harman in-room loudspeaker preference curve. Adjust the shelf and tilt to taste.",
        attribution: "Parametric approximation after Olive et al. (Harman), AES 2013–2015. Not Harman data.",
        isApproximation: true,
        shape: .parametric(.harmanInRoomApprox))

    /// Brüel & Kjær 1974 house curve (parametric approximation).
    public static let bk1974 = TargetCurve(
        id: "room.bk-1974",
        displayName: "B&K 1974 house curve",
        category: .room,
        description: "Flat to 1 kHz then −1 dB/octave, approximating the Brüel & Kjær 1974 listening-room curve.",
        attribution: "Parametric approximation after Brüel & Kjær (1974). Not digitised data.",
        isApproximation: true,
        shape: .parametric(.bk1974Approx))

    /// SMPTE ST 202 X-curve for cinema (parametric).
    public static let xCurve = TargetCurve(
        id: "cinema.x-curve",
        displayName: "X-curve (SMPTE ST 202)",
        category: .cinema,
        description: "Flat to 2 kHz, −3 dB/octave to 10 kHz, −6 dB/octave above: the large-room cinema X-curve.",
        attribution: "After SMPTE ST 202 as commonly described; not checked against the standard text.",
        isApproximation: true,
        shape: .parametric(.xCurve))

    /// Harman over-ear 2018 headphone target (AutoEq digitisation, MIT).
    ///
    /// Stops the process if the bundled CSV is missing (a packaging bug); apps should use
    /// ``availableBuiltIns(main:)``, which never traps.
    public static let harmanOverEar2018 = headphoneSpecs[0].make(bundledTable(headphoneSpecs[0].file))

    /// Harman in-ear 2019 headphone target (AutoEq digitisation, MIT). Same caveat as ``harmanOverEar2018``.
    public static let harmanInEar2019 = headphoneSpecs[1].make(bundledTable(headphoneSpecs[1].file))

    /// Builds a custom parametric room target.
    public static func room(
        _ parameters: RoomTargetParameters,
        id: String,
        displayName: String,
        description: String = ""
    ) -> TargetCurve {
        TargetCurve(
            id: id, displayName: displayName, category: .room,
            description: description, attribution: "User-defined", shape: .parametric(parameters))
    }

    /// All built-in targets, in picker order: within each category MonitorPower's own (modelled) curves come first.
    public static let builtIns: [TargetCurve] = parametricBuiltIns + [.harmanOverEar2018, .harmanInEar2019]

    /// The built-ins that need no bundled data (everything but the two tabulated Harman headphone curves), in picker
    /// order; ``availableBuiltIns(main:)`` appends whichever of those it can load.
    static let parametricBuiltIns: [TargetCurve] = [
        .flat, .monitorPowerNearField, .monitorPowerFarField, .harmanInRoom, .bk1974, .xCurve,
        .monitorPowerOverEar, .monitorPowerDiffuseFieldOverEar, .monitorPowerRoomEquivalentOverEar,
        .monitorPowerInEar, .monitorPowerRoomEquivalentInEar,
    ]
}

/// Loads a bundled CSV via ``MPCurvesResources`` (works in `swift test`, `swift run` and inside a signed,
/// relocated `.app`). Bundled data is part of the build and covered by tests, so a failure here is a packaging bug.
private func bundledTable(_ name: String) -> FrequencyResponse {
    do {
        return try MPCurvesResources.table(name)
    } catch {
        preconditionFailure("MPCurves: \(error)")
    }
}
