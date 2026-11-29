import Foundation

/// Library defects and design limits found by T10, and which conformance cases they break.
/// Every listed case runs under a *strict* `XCTExpectFailure`: when a fix lands, the case starts
/// passing, the expectation fails, and the entry must be removed here. See docs/conformance.md.
enum KnownIssues {
    static let D1 = "D1 (MPFit RolloffProtection): boosts at/below the speaker's −3 dB LF corner. The protected region ends where the 1/3-oct deficit vs target drops below threshold/2, so a room mode or the target's own level masks the roll-off, and filter skirts of boosts placed just above the region are not constrained."
    static let D1b = "D1b (MPFit RolloffProtection): misfires on the target's bass shelf. The trigger is (target − measurement) at the band edge, so a full-range speaker with the Harman-style target is treated as 'rolling off' up to 116–145 Hz and the shelf is never realised."
    static let D2 = "D2 (MPFit preamp): the preamp only bounds the steady-state cascade gain (+0.5 dB margin); high-Q boosts beside deep cuts ring and a full-scale sweep exceeds 0 dBFS."
    static let D3 = "D3 (MPMeasure verdict → fit band, integration): a noise-limited measurement passes the gate with 'warn' and is fitted over the full band; the LF part is noise, so the prediction and the verification disagree there (and the −6 dB preamp makes the verification sweep fail the gate)."
    static let D4 = "D4 (MPFit FitResult.predicted): predicted = smooth(measurement) + correction; with narrow filters on high-Q modes this differs from smooth(measurement + correction), which is what a re-measurement shows (1.5 dB at the 32 Hz mode)."

    /// Case id → defects that make it fail.
    static let byCase: [String: [String]] = [
        // Harman-style shelf never realised (protection misfire), incl. the 5" monitor 80–127 Hz.
        "idealFlat/room.harman-style": [D1b],
        "driftingClock/room.harman-style": [D1b],
        "brightSpeaker/room.harman-style": [D1b],
        "colouredMic/room.harman-style": [D1b],
        "distortingSpeaker/room.harman-style": [D1b],
        "smallMonitorRoom/room.harman-style": [D1b],
        // Boost at/below the −3 dB corner.
        "bookshelfSmallRoom/flat": [D1],
        "bookshelfSmallRoom/room.bk-1974": [D1],
        "brightSpeaker/flat": [D1],
        "brightSpeaker/room.bk-1974": [D1],
        "colouredMic/flat": [D1],
        "colouredMic/room.bk-1974": [D1],
        "colouredMic/flat/calibrated": [D1],
        "distortingSpeaker/flat": [D1],
        "distortingSpeaker/room.bk-1974": [D1],
        "brightSpeakerDrift20ppm/flat": [D1],
        "brightSpeakerDrift100ppm/flat": [D1],
        "spatial5/bookshelfSmallRoom/flat": [D1],
        "spatial5/bookshelfSmallRoom/room.bk-1974": [D1],
        // Prediction vs re-measurement at the 32 Hz Q12 mode.
        "boomySubwooferRoom/flat": [D4],
        "boomySubwooferRoom/room.harman-style": [D4, D1],
        // Noise-limited LF accepted with 'warn' and fitted.
        "noisyEnvironment/flat": [D3, D1],
        "noisyEnvironment/room.harman-style": [D3, D1b],
        "noisyEnvironment/room.bk-1974": [D3, D1],
    ]

    static func diagnosis(for id: String) -> String? {
        guard let ds = byCase[id], !ds.isEmpty else { return nil }
        return ds.joined(separator: " | ")
    }
}
