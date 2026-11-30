import Foundation
import MPCore
import SwiftUI

/// Offscreen previews of the response plot's series styles and display smoothing (T40): a verification plot whose
/// Predicted and Verified curves lie exactly on top of each other (dashes and staggered markers keep them apart), in
/// light and dark, and a measured plot with psychoacoustic smoothing selected.
@MainActor
enum PlotPreviews {
    /// A deterministic in-room-like response: a bass peak, a room dip and some fine ripple.
    static func sampleRaw() -> FrequencyResponse {
        let f = FrequencyGrid.logSpaced(fmin: 15, fmax: 24_000, pointsPerOctave: 96)
        func bump(_ x: Double, _ f0: Double, _ db: Double, _ w: Double) -> Double { let o = log2(x / f0); return db * exp(-o * o / (2 * w * w)) }
        return FrequencyResponse(frequencies: f, magnitudeDB: f.map {
            bump($0, 50, 6, 0.15) + bump($0, 120, -7, 0.08) + 1.5 * sin(23 * log($0)) - 4 * max(0, log2($0 / 12_000))
        })
    }

    static func views() -> [(name: String, view: AnyView, dark: Bool)] {
        let raw = sampleRaw()
        let target = FrequencyResponse(frequencies: raw.frequencies, magnitudeDB: raw.frequencies.map { -1.2 * log2($0 / 1000) / 3 })
        let corrected = FrequencyResponse(frequencies: raw.frequencies,
                                          magnitudeDB: zip(raw.frequencies, target.magnitudeDB).map { f, t in t + 0.6 * sin(17 * log(f)) })
        let verify = PlotModel.response(raw: nil, target: target, predicted: corrected, verification: corrected, usableRange: 35...18_000)
        let measured = PlotModel.response(raw: raw, target: target, predicted: nil, usableRange: 35...20_000)
        func card(_ m: PlotModel, _ smoothing: DisplaySmoothing) -> AnyView {
            let prefs = PlotDisplayPreferences(store: nil)
            prefs.smoothing = smoothing
            return AnyView(ResponsePlotView(model: m).environment(prefs).padding(12))
        }
        return [
            ("plot-verify-overlap", card(verify, .sixthOctave), false),
            ("plot-verify-overlap-dark", card(verify, .sixthOctave), true),
            ("plot-psychoacoustic", card(measured, .psychoacoustic), false),
            ("plot-unsmoothed-dark", card(measured, .none), true),
        ]
    }
}
