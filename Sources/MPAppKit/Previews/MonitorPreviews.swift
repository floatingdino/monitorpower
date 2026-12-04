import Foundation
import MPEngine
import SwiftUI

/// Offscreen previews of the live spectrum and the output monitor (T56), large (Options window) and compact (menu-bar
/// popover), light and dark: idle, normal music, and the limiter catching peaks. Fixed data (synthetic spectra, invented
/// engine status); ballistics and peak hold are pre-run so the still frame looks like a moment of playback.
@MainActor
enum MonitorPreviews {
    final class Counter { var frames = 0 }

    static func status(running: Bool, peak: Double, rms: Double, limited: Int) -> EngineStatus {
        guard running else { return .stopped }
        var s = EngineStatus(phase: .running, output: OutputIdentity(uid: "preview.interface", name: "Studio Interface 2i4"),
                             sampleRate: 48_000, cycles: 120_000, callbackLoad: 0.0042, limitedFrames: limited,
                             bufferFrames: 256, addedLatencyFrames: 512 + 96, outputPeakDBFS: peak, outputRMSDBFS: rms,
                             effectsActive: true, effectsLatencyFrames: 96)
        s.levelMatchedBypass = true
        // T75: loudness of stereo music at this RMS (channel sum ≈ +3 dB); LUFS-I a little under the momentary value.
        s.outputLoudness = OutputLoudness(momentaryLUFS: rms + 3.4, shortTermLUFS: rms + 2.9, integratedLUFS: rms + 1.6,
                                          integrationSeconds: 154)
        s.outputTruePeakDBTP = peak + 0.4   // T76: inter-sample peaks a little over the sample peak
        return s
    }

    /// A source with a fixed status; `limiting` makes the limiter counter climb on every poll.
    static func source(running: Bool, peak: Double = -14.2, rms: Double = -23.5, level: Double = -24, limiting: Bool = false,
                       reference: PlotTrace? = nil) -> LiveMonitorSource {
        let c = Counter()
        return LiveMonitorSource(
            isRunning: { running },
            status: {
                if limiting { c.frames += 480 }
                return status(running: running, peak: peak, rms: rms, limited: c.frames)
            },
            spectrum: { b in running ? .synthetic(bandsPerOctave: b, time: 0, levelDB: level) : nil },
            reference: { reference })
    }

    /// Ballistics that have seen a second of drifting music, so the peak-hold line sits above the curve.
    static func warmBallistics(bandsPerOctave: Int, level: Double) -> SpectrumBallistics {
        let b = SpectrumBallistics()
        let t0 = Date()
        for i in 0..<40 {
            let t = Double(i) / 30
            b.update(.synthetic(bandsPerOctave: bandsPerOctave, time: 1.3 - t + (i < 12 ? 0.8 : 0), levelDB: level + (i < 12 ? 3 : 0)),
                     at: t0.addingTimeInterval(t - 1.4))
        }
        return b
    }

    static func tracker(peakHold: Double, limiting: Bool) -> OutputMeterTracker {
        let t = OutputMeterTracker()
        let now = Date()
        t.update(peakDBFS: peakHold, limitedFrames: 0, running: true, at: now.addingTimeInterval(-0.6))
        t.update(peakDBFS: peakHold - 2, limitedFrames: limiting ? 480 : 0, running: true, at: now.addingTimeInterval(-0.3))
        return t
    }

    static func render(save: (String, AnyView, CGSize, Bool) -> Void) -> [String] {
        let near = PlotPreviews.nearTarget()
        let target = PlotModel.response(raw: near.raw, target: near.target, predicted: near.predicted).target
        for dark in [false, true] {
            let sfx = dark ? "-dark" : ""
            // RTA large + compact.
            let rtaLarge = LiveSpectrumView(source: source(running: true, reference: target), compact: false,
                                            ballistics: warmBallistics(bandsPerOctave: 12, level: -30))
            save("rta-large" + sfx, AnyView(rtaLarge.frame(height: 240).padding(16).frame(maxHeight: .infinity, alignment: .top)),
                 CGSize(width: 700, height: 272), dark)
            let rtaCompact = LiveSpectrumView(source: source(running: true), compact: true,
                                              ballistics: warmBallistics(bandsPerOctave: 6, level: -24))
            save("rta-compact" + sfx, AnyView(rtaCompact.frame(height: 90).padding(12).frame(maxHeight: .infinity, alignment: .top)),
                 CGSize(width: 340, height: 114), dark)
            // Output monitor: compact (popover) idle / normal / limiting, large normal / limiting.
            let compactSize = CGSize(width: 340, height: 150)
            func compactCard(_ v: OutputMonitorView) -> AnyView { AnyView(v.padding(12).frame(maxHeight: .infinity, alignment: .top)) }
            save("monitor-compact-idle" + sfx, compactCard(OutputMonitorView(source: source(running: false), compact: true)), compactSize, dark)
            save("monitor-compact" + sfx, compactCard(OutputMonitorView(
                source: source(running: true), compact: true,
                tracker: tracker(peakHold: -10.6, limiting: false), spectrumBallistics: warmBallistics(bandsPerOctave: 6, level: -24))),
                 compactSize, dark)
            save("monitor-compact-limiting" + sfx, compactCard(OutputMonitorView(
                source: source(running: true, peak: -0.6, rms: -7.8, level: -10, limiting: true), compact: true,
                tracker: tracker(peakHold: -0.2, limiting: true), spectrumBallistics: warmBallistics(bandsPerOctave: 6, level: -10))),
                 compactSize, dark)
            let largeSize = CGSize(width: 700, height: 420)
            func largeCard(_ v: OutputMonitorView) -> AnyView { AnyView(v.padding(16).frame(maxHeight: .infinity, alignment: .top)) }
            save("monitor-large" + sfx, largeCard(OutputMonitorView(
                source: source(running: true, reference: target), compact: false,
                tracker: tracker(peakHold: -10.6, limiting: false), spectrumBallistics: warmBallistics(bandsPerOctave: 12, level: -30))),
                 largeSize, dark)
            save("monitor-large-limiting" + sfx, largeCard(OutputMonitorView(
                source: source(running: true, peak: -0.6, rms: -7.8, level: -14, limiting: true, reference: target), compact: false,
                tracker: tracker(peakHold: -0.2, limiting: true), spectrumBallistics: warmBallistics(bandsPerOctave: 12, level: -14))),
                 largeSize, dark)
            save("monitor-large-idle" + sfx, largeCard(OutputMonitorView(source: source(running: false), compact: false)), largeSize, dark)
        }
        return []
    }
}
