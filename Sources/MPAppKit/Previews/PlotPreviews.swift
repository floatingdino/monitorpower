import Foundation
import MPCore
import MPFit
import SwiftUI

/// Offscreen previews of the response plot (T40 series styles and smoothing; T56 redesign): a verification plot whose
/// Predicted and Verified curves lie on top of each other, a device already close to its target (the case that used to
/// be unreadable: measured within ±1.5 dB, shown as a difference view), a rough room (level view with regions left
/// alone), and the compact menu-bar plot — each in light and dark.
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

    /// A Harman-like room target (bass shelf, gentle treble tilt).
    static func sampleTarget(_ f: [Double]) -> FrequencyResponse {
        FrequencyResponse(frequencies: f, magnitudeDB: f.map { x in
            5 / (1 + pow(x / 105, 2)) - 1.1 * log2(max(x, 20) / 1000) / 3 * 1.6
        })
    }

    /// A good near-field monitor: within about ±1.5 dB of the target, small low-frequency ripple, top-octave droop.
    static func nearTarget() -> (raw: FrequencyResponse, target: FrequencyResponse, predicted: FrequencyResponse) {
        let f = FrequencyGrid.logSpaced(fmin: 15, fmax: 24_000, pointsPerOctave: 96)
        let t = sampleTarget(f)
        func bump(_ x: Double, _ f0: Double, _ db: Double, _ w: Double) -> Double { let o = log2(x / f0); return db * exp(-o * o / (2 * w * w)) }
        let raw = FrequencyResponse(frequencies: f, magnitudeDB: zip(f, t.magnitudeDB).map { x, tt in
            tt + bump(x, 70, 1.4, 0.35) + bump(x, 180, -1.2, 0.25) + bump(x, 3_000, 0.9, 0.6) + 0.45 * sin(19 * log(x))
                - 2.5 * max(0, log2(x / 14_000)) - 6 * max(0, log2(38 / x))
        })
        let pred = FrequencyResponse(frequencies: f, magnitudeDB: zip(f, t.magnitudeDB).map { x, tt in
            tt + 0.25 * sin(19 * log(x)) + bump(x, 3_000, 0.3, 0.6) - 2.5 * max(0, log2(x / 15_000)) - 6 * max(0, log2(38 / x))
        })
        return (raw, t, pred)
    }

    /// A rough room: big bass mode, a null, treble lift; the prediction after EQ; regions left alone.
    static func roughRoom() -> PlotModel {
        let f = FrequencyGrid.logSpaced(fmin: 15, fmax: 24_000, pointsPerOctave: 96)
        let t = sampleTarget(f)
        func bump(_ x: Double, _ f0: Double, _ db: Double, _ w: Double) -> Double { let o = log2(x / f0); return db * exp(-o * o / (2 * w * w)) }
        let raw = FrequencyResponse(frequencies: f, magnitudeDB: zip(f, t.magnitudeDB).map { x, tt in
            tt + bump(x, 48, 9, 0.18) + bump(x, 125, -11, 0.06) + bump(x, 260, 4, 0.2) + bump(x, 2_600, 3, 0.5)
                + 1.6 * sin(23 * log(x)) - 4 * max(0, log2(x / 12_000)) - 10 * max(0, log2(35 / x))
        })
        let pred = FrequencyResponse(frequencies: f, magnitudeDB: zip(f, t.magnitudeDB).map { x, tt in
            tt + bump(x, 125, -9, 0.05) + 0.6 * sin(23 * log(x)) - 3 * max(0, log2(x / 14_000)) - 10 * max(0, log2(35 / x))
        })
        return PlotModel.response(raw: raw, target: t, predicted: pred, usableRange: 30...18_000)
            .withRegions([FitRegion(reason: .null, lowHz: 112, highHz: 140, frequencyHz: 125, depthDB: -11), FitRegion(reason: .rolloffLow, lowHz: 20, highHz: 34)])
    }

    static func views() -> [(name: String, view: AnyView, dark: Bool)] {
        let raw = sampleRaw()
        let target = FrequencyResponse(frequencies: raw.frequencies, magnitudeDB: raw.frequencies.map { -1.2 * log2($0 / 1000) / 3 })
        let corrected = FrequencyResponse(frequencies: raw.frequencies,
                                          magnitudeDB: zip(raw.frequencies, target.magnitudeDB).map { f, t in t + 0.6 * sin(17 * log(f)) })
        let verify = PlotModel.response(raw: nil, target: target, predicted: corrected, verification: corrected, usableRange: 35...18_000)
        let measured = PlotModel.response(raw: raw, target: target, predicted: nil, usableRange: 35...20_000)
        let near = nearTarget()
        let nearPlot = PlotModel.response(raw: near.raw, target: near.target, predicted: near.predicted, usableRange: 30...20_000)
        let rough = roughRoom()
        func card(_ m: PlotModel, _ smoothing: DisplaySmoothing, mode: PlotViewMode = .automatic) -> AnyView {
            let prefs = PlotDisplayPreferences(store: nil)
            prefs.smoothing = smoothing
            prefs.viewMode = mode
            return AnyView(ResponsePlotView(model: m).environment(prefs).padding(12))
        }
        func compact(_ m: PlotModel) -> AnyView {
            AnyView(ResponsePlotView(model: m, compact: true).frame(height: 140).padding(12).frame(maxHeight: .infinity, alignment: .top))
        }
        // T74: the hover crosshair at a fixed point (`previewHover`), full size and compact (with the live overlay, as
        // in the menu-bar popover), and near the top-right corner so the readout flips inside the plot.
        func hovered(_ m: PlotModel, at h: (Double, Double), mode: PlotViewMode = .automatic) -> AnyView {
            let prefs = PlotDisplayPreferences(store: nil)
            prefs.smoothing = .sixthOctave
            prefs.viewMode = mode
            var v = ResponsePlotView(model: m)
            v.previewHover = (h.0, h.1)
            return AnyView(v.environment(prefs).padding(12))
        }
        func compactHovered(_ m: PlotModel, at h: (Double, Double)) -> AnyView {
            var v = ResponsePlotView(model: m, compact: true, liveSpectrum: LiveSpectrumFeed(source: MonitorPreviews.source(running: true)))
            v.previewHover = (h.0, h.1)
            return AnyView(v.frame(height: 160).padding(12).frame(maxHeight: .infinity, alignment: .top))
        }
        return [
            ("plot-verify-overlap", card(verify, .sixthOctave), false),
            ("plot-verify-overlap-dark", card(verify, .sixthOctave), true),
            ("plot-psychoacoustic", card(measured, .psychoacoustic), false),
            ("plot-unsmoothed-dark", card(measured, .none), true),
            ("plot-near-target", card(nearPlot, .sixthOctave), false),
            ("plot-near-target-dark", card(nearPlot, .sixthOctave), true),
            ("plot-near-target-level", card(nearPlot, .sixthOctave, mode: .level), false),
            ("plot-rough-room", card(rough, .sixthOctave), false),
            ("plot-rough-room-dark", card(rough, .sixthOctave), true),
        ] + [
            ("plot-compact-near-target", compact(nearPlot), false),
            ("plot-compact-near-target-dark", compact(nearPlot), true),
            ("plot-compact-rough-room", compact(rough), false),
            ("plot-compact-rough-room-dark", compact(rough), true),
        ] + [
            ("plot-crosshair-level", hovered(rough, at: (1250, 2), mode: .level), false),
            ("plot-crosshair-diff-dark", hovered(nearPlot, at: (63, 1.2)), true),
            ("plot-compact-crosshair", compactHovered(rough, at: (63, 4)), false),
            ("plot-compact-crosshair-edge-dark", compactHovered(rough, at: (14_000, 18)), true),
        ]
    }

    /// Sizes: full plots 700 × 360, compact ones the menu-bar popover's width.
    static func size(for name: String) -> CGSize {
        if name.hasPrefix("plot-live-large") { return CGSize(width: 700, height: 380) }
        return name.hasPrefix("plot-compact") || name.hasPrefix("plot-live") ? CGSize(width: 340, height: 186) : CGSize(width: 700, height: 380)
    }

    /// T56 overlay: the compact (popover) plot with the live spectrum behind its curves, near-target and rough room,
    /// light and dark; `-diff` variants let the overlay follow the difference view (kept for comparison).
    static func liveOverlayViews() -> [(name: String, view: AnyView, dark: Bool)] {
        let near = nearTarget()
        let nearPlot = PlotModel.response(raw: near.raw, target: near.target, predicted: near.predicted, usableRange: 30...20_000)
        let rough = roughRoom()
        let feed = LiveSpectrumFeed(source: MonitorPreviews.source(running: true))
        func compact(_ m: PlotModel, diff: Bool = false) -> AnyView {
            var v = ResponsePlotView(model: m, compact: true, liveSpectrum: feed)
            v.overlayAllowsDeviation = diff
            return AnyView(v.frame(height: 160).padding(12).frame(maxHeight: .infinity, alignment: .top))
        }
        func large(_ m: PlotModel) -> AnyView {
            AnyView(ResponsePlotView(model: m, liveSpectrum: feed).padding(12))
        }
        var out: [(String, AnyView, Bool)] = []
        for dark in [false, true] {
            let s = dark ? "-dark" : ""
            out += [("plot-live-near-target" + s, compact(nearPlot), dark), ("plot-live-rough-room" + s, compact(rough), dark)]
        }
        out += [("plot-live-near-target-diff", compact(nearPlot, diff: true), false),
                ("plot-live-rough-room-diff", compact(rough, diff: true), false),
                ("plot-live-large-rough-room", large(rough), false)]
        return out
    }
}
