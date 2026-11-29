import Foundation

/// Library defects and design limits found by T10/T21, and which conformance cases they break.
/// Every listed case runs under a *strict* `XCTExpectFailure`: when a fix lands, the case starts
/// passing, the expectation fails, and the entry must be removed here. See docs/conformance.md.
///
/// Resolved by T21 (entries removed): D1 (boost at/below the corner), D1b (protection triggered by
/// the target's shelf), D2 (sweep clipping despite the preamp), D3 (fit band / verification SNR,
/// harness side), D4 (prediction smoothing order).
enum KnownIssues {
    static let D5 = "D5 (fitter limit, MPFit): boomySubwooferRoom + Harman-style. The sub's anechoic −3 dB corner is 22 Hz, but in the room the measured response is +2…+3 dB above the passband at 20–25 Hz (room gain), so no measurement-based detector sees a roll-off; only the `.room` preset's edge guard (no data below the 20 Hz band edge ⇒ no realised boost up to 22.4 Hz, then the 18 dB/oct ramp) keeps C4 (≈ 0 dB at ≤ 22 Hz, was +4.9 dB). The resulting 10-filter solution leaves the 48 Hz mode 3.2 dB above the target (limit 3.0; tight-band RMS 1.45 dB, 1.56 dB with the pre-T20 libraries): a near miss of the non-convex greedy fitter with the 6 dB boost cap, not a protection failure."
    static let D6 = "D6 (design limit, MPFit RolloffProtection hard margin + ramp): conservative corner. In noisyEnvironment (the bookshelf speaker + room under pink noise) the measured −3 dB corner is 63 Hz (true 53 Hz; the room's dips in the knee keep the in-room trend ≥ 3 dB down longer), so boosts are held at 0 dB up to 67 Hz and the 18 dB/oct ramp allows only ≈ +1.2 dB at 70 Hz, where the Harman-style target asks ≈ +4.8 dB and judging already applies (true −1 dB point 64 Hz): tight band 4.8 dB @ 70 Hz > 3 dB, RMS 1.62 > 1.5. The noiseless bookshelfSmallRoom/harman passes; the fit band is clamped to usableRange (33 Hz–20 kHz) and the prediction agrees (D3 fixed)."

    /// Case id → defects that make it fail.
    static let byCase: [String: [String]] = [
        "boomySubwooferRoom/room.harman-style": [D5],
        "noisyEnvironment/room.harman-style": [D6],
    ]

    static func diagnosis(for id: String) -> String? {
        guard let ds = byCase[id], !ds.isEmpty else { return nil }
        return ds.joined(separator: " | ")
    }
}
