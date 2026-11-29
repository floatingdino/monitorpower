import Accelerate
import Foundation
import MPCore

/// Overall measurement verdict, ordered pass < warn < fail.
public enum QualityVerdict: Int, Sendable, Comparable, Codable {
    /// Measurement is usable as is.
    case pass = 0
    /// Usable, but something is marginal (see issues).
    case warn = 1
    /// Should be repeated.
    case fail = 2
    /// Orders by severity.
    public static func < (a: QualityVerdict, b: QualityVerdict) -> Bool { a.rawValue < b.rawValue }
}

/// Machine-readable kind of a quality issue.
public enum QualityIssueCode: String, Sendable, Codable {
    /// clipping: samples at full scale; nearClipping: peak above threshold; lowLevel: weak input;
    /// lowSNR: octave-band SNR below threshold; noNoiseEstimate: lead silence too short;
    /// sweepNotFound: no clear IR peak.
    case clipping, nearClipping, lowLevel, lowSNR, noNoiseEstimate, sweepNotFound
}

/// One quality finding with a human-readable message.
public struct QualityIssue: Sendable, Equatable, Codable {
    /// How serious the finding is.
    public var severity: QualityVerdict
    /// Machine-readable kind.
    public var code: QualityIssueCode
    /// Human-readable explanation with a suggested fix.
    public var message: String
}

/// Signal-to-noise ratio in one octave band.
public struct BandSNR: Sendable, Equatable, Codable {
    /// Nominal octave-band centre (Hz).
    public var centerFrequency: Double
    /// Estimated SNR in dB (capped at 200).
    public var snrDB: Double
}

/// Thresholds driving the pass/warn/fail verdict.
public struct QualityThresholds: Sendable, Equatable, Codable {
    /// |sample| at or above this (linear) counts as clipped.
    public var clipLevel: Double
    /// Warn when the recording peak exceeds this (dBFS).
    public var nearClipDBFS: Double
    /// Warn when the recording peak is below this (dBFS).
    public var lowLevelWarnDBFS: Double
    /// Fail when the recording peak is below this (dBFS).
    public var lowLevelFailDBFS: Double
    /// Warn when any octave band SNR is below this (dB).
    public var snrWarnDB: Double
    /// Fail when any octave band SNR is below this (dB).
    public var snrFailDB: Double
    /// Fail when the IR peak is less than this above the IR noise (dB).
    public var minIRPeakToNoiseDB: Double

    /// Defaults: clip 0.999, near-clip −1 dBFS, low level −40/−60 dBFS, SNR 30/10 dB, IR 25 dB.
    public init(clipLevel: Double = 0.999, nearClipDBFS: Double = -1, lowLevelWarnDBFS: Double = -40,
                lowLevelFailDBFS: Double = -60, snrWarnDB: Double = 30, snrFailDB: Double = 10,
                minIRPeakToNoiseDB: Double = 25) {
        self.clipLevel = clipLevel
        self.nearClipDBFS = nearClipDBFS
        self.lowLevelWarnDBFS = lowLevelWarnDBFS
        self.lowLevelFailDBFS = lowLevelFailDBFS
        self.snrWarnDB = snrWarnDB
        self.snrFailDB = snrFailDB
        self.minIRPeakToNoiseDB = minIRPeakToNoiseDB
    }
}

/// Quality checks returned with every measurement.
public struct QualityReport: Sendable, Equatable {
    /// Worst severity among `issues` (pass when empty).
    public var verdict: QualityVerdict
    /// All findings, worst first.
    public var issues: [QualityIssue]
    /// Samples at or above the clip level in the raw recording.
    public var clippedSampleCount: Int
    /// Peak level of the raw recording, dBFS.
    public var peakDBFS: Double
    /// RMS level of the recording over the (first) sweep, dBFS (sine-referenced: +3.01 dB).
    public var rmsDBFS: Double
    /// RMS level of the leading silence, dBFS (sine-referenced), nil when there is no lead.
    public var noiseFloorDBFS: Double?
    /// SNR per octave band within the analysis band (empty when no noise estimate).
    public var bandSNR: [BandSNR]
    /// IR peak relative to the RMS of the deconvolved noise tail, dB (nil if no tail).
    public var irPeakToNoiseDB: Double?

    /// Human-readable reasons for the verdict.
    public var reasons: [String] { issues.map(\.message) }
}

enum QualityAnalysis {
    /// Sine-referenced dBFS of an RMS value (full-scale sine = 0 dBFS).
    static func rmsDBFS(_ r: Double) -> Double { DSP.dB20(r * 2.0.squareRoot()) }

    static func octaveBands(in lo: Double, _ hi: Double, nyquist: Double) -> [(center: Double, lo: Double, hi: Double)] {
        (-5...4).compactMap { i -> (Double, Double, Double)? in
            let c = 1000 * pow(2, Double(i))
            guard c >= lo * 0.999, c <= hi * 1.001 else { return nil }
            let l = c / 2.0.squareRoot(), h = min(c * 2.0.squareRoot(), nyquist)
            return h > l ? (c, l, h) : nil
        }
    }

    /// Welch PSD estimate (variance density per bin, normalised so that a rectangular M-sample
    /// FFT of the same noise has E|N_k|² = M · S(f_k)). Returns (S, segmentLength).
    static func welchPSD(_ x: ArraySlice<Double>) -> (psd: [Double], length: Int)? {
        var len = 8192
        while len > x.count && len > 256 { len /= 2 }
        guard x.count >= len, len >= 256 else { return nil }
        let w = (0..<len).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(len)) }
        let w2 = w.reduce(0) { $0 + $1 * $1 }
        var acc = [Double](repeating: 0, count: len / 2 + 1)
        var segs = 0
        var start = x.startIndex
        let hop = len / 2
        while start + len <= x.endIndex {
            var seg = Array(x[start..<start + len])
            vDSP_vmulD(seg, 1, w, 1, &seg, 1, vDSP_Length(len))
            let f = FFT.forward(real: seg)
            for k in 0...len / 2 { acc[k] += f.real[k] * f.real[k] + f.imag[k] * f.imag[k] }
            segs += 1
            start += hop
        }
        return (acc.map { $0 / (Double(segs) * w2) }, len)
    }

    static func evaluate(raw: [Double], averaged: [Double], sweep: LogSweep, latency: Int,
                         irPeakToNoiseDB: Double?, band: (Double, Double),
                         thresholds t: QualityThresholds) -> QualityReport {
        let fs = sweep.sampleRate
        var issues: [QualityIssue] = []

        // Level + clipping.
        let clipped = raw.reduce(0) { $0 + (abs($1) >= t.clipLevel ? 1 : 0) }
        let peakDB = DSP.dB20(DSP.peakAbs(raw))
        let s0 = min(raw.count, max(0, sweep.leadingSamples + latency))
        let s1 = min(raw.count, s0 + sweep.sweepSamples)
        let rmsDB = rmsDBFS(DSP.rms(raw[s0..<s1]))
        if clipped > 0 {
            issues.append(QualityIssue(severity: .fail, code: .clipping,
                message: "Input clipped: \(clipped) sample(s) at or above full scale. Reduce input gain or playback level."))
        } else if peakDB > t.nearClipDBFS {
            issues.append(QualityIssue(severity: .warn, code: .nearClipping,
                message: String(format: "Input peak %.1f dBFS is close to clipping.", peakDB)))
        }
        if peakDB < t.lowLevelFailDBFS {
            issues.append(QualityIssue(severity: .fail, code: .lowLevel,
                message: String(format: "Input level very low (peak %.1f dBFS). Check mic, routing and gain.", peakDB)))
        } else if peakDB < t.lowLevelWarnDBFS {
            issues.append(QualityIssue(severity: .warn, code: .lowLevel,
                message: String(format: "Input level low (peak %.1f dBFS). Increase gain for better SNR.", peakDB)))
        }

        // Noise floor + SNR per octave.
        let lead = min(sweep.leadingSamples, raw.count)
        var noiseDB: Double? = nil
        var bands: [BandSNR] = []
        if lead > 0 { noiseDB = rmsDBFS(DSP.rms(raw[0..<lead])) }
        if let welch = welchPSD(raw[0..<lead]) {
            let a0 = min(averaged.count, max(0, sweep.leadingSamples + latency))
            let a1 = min(averaged.count, a0 + sweep.sweepSamples + Int(0.05 * fs))
            let m = a1 - a0
            if m > 0 {
                let nf = FFT.nextPowerOfTwo(m)
                let seg = Array(averaged[a0..<a1]) + [Double](repeating: 0, count: nf - m)
                let Y = FFT.forward(real: seg)
                let reps = Double(sweep.config.repeats)
                for b in octaveBands(in: band.0, band.1, nyquist: fs / 2) {
                    let k0 = max(1, Int((b.lo / fs * Double(nf)).rounded(.up)))
                    let k1 = min(nf / 2, Int((b.hi / fs * Double(nf)).rounded(.down)))
                    guard k1 >= k0 else { continue }
                    var sy = 0.0, sn = 0.0
                    for k in k0...k1 {
                        sy += Y.real[k] * Y.real[k] + Y.imag[k] * Y.imag[k]
                        let wk = min(welch.psd.count - 1, Int((Double(k) / Double(nf) * Double(welch.length)).rounded()))
                        sn += Double(m) * welch.psd[wk] / reps
                    }
                    let sig = max(sy - sn, 1e-300)
                    let snr = sn > 0 ? min(200, DSP.dB10(sig / sn)) : 200
                    bands.append(BandSNR(centerFrequency: b.center, snrDB: snr))
                }
            }
        } else {
            issues.append(QualityIssue(severity: .warn, code: .noNoiseEstimate,
                message: "Leading silence too short to estimate the noise floor; SNR not checked."))
        }
        if let worst = bands.min(by: { $0.snrDB < $1.snrDB }) {
            let low = bands.filter { $0.snrDB < t.snrWarnDB }
                .map { String(format: "%g Hz (%.0f dB)", $0.centerFrequency, $0.snrDB) }
                .joined(separator: ", ")
            if worst.snrDB < t.snrFailDB {
                issues.append(QualityIssue(severity: .fail, code: .lowSNR,
                    message: "Signal-to-noise ratio too low in: \(low). Reduce background noise, raise level, or use more repeats."))
            } else if worst.snrDB < t.snrWarnDB {
                issues.append(QualityIssue(severity: .warn, code: .lowSNR,
                    message: "Marginal signal-to-noise ratio in: \(low)."))
            }
        }
        if let p = irPeakToNoiseDB, p < t.minIRPeakToNoiseDB {
            issues.append(QualityIssue(severity: .fail, code: .sweepNotFound,
                message: String(format: "No clear impulse response found (peak only %.1f dB above noise). Was the sweep captured?", p)))
        }

        issues.sort { $0.severity > $1.severity }
        return QualityReport(verdict: issues.first?.severity ?? .pass, issues: issues,
                             clippedSampleCount: clipped, peakDBFS: peakDB, rmsDBFS: rmsDB,
                             noiseFloorDBFS: noiseDB, bandSNR: bands, irPeakToNoiseDB: irPeakToNoiseDB)
    }
}
