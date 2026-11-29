import Accelerate
import Foundation
import MPCore

/// Overall measurement verdict, ordered pass < warn < fail.
///
/// Encoded as the string `"pass"`, `"warn"` or `"fail"` (since T20; `name`). Decoding also accepts
/// the old integer form (0/1/2) written before T20.
public enum QualityVerdict: Int, Sendable, Comparable, Codable, CaseIterable {
    /// Measurement is usable as is.
    case pass = 0
    /// Usable, but something is marginal (see issues).
    case warn = 1
    /// Should be repeated.
    case fail = 2
    /// Orders by severity.
    public static func < (a: QualityVerdict, b: QualityVerdict) -> Bool { a.rawValue < b.rawValue }

    /// Stable lowercase name used in JSON: "pass", "warn" or "fail".
    public var name: String {
        switch self { case .pass: "pass"; case .warn: "warn"; case .fail: "fail" }
    }

    /// The verdict named `name` (case-insensitive), or nil.
    public init?(name: String) {
        guard let v = Self.allCases.first(where: { $0.name == name.lowercased() }) else { return nil }
        self = v
    }

    /// Decodes `"pass"`/`"warn"`/`"fail"`, or the pre-T20 integers 0/1/2.
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) {
            guard let v = QualityVerdict(name: s) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unknown verdict \"\(s)\"")
            }
            self = v
        } else {
            let i = try c.decode(Int.self)
            guard let v = QualityVerdict(rawValue: i) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unknown verdict \(i)")
            }
            self = v
        }
    }

    /// Encodes the stable string name.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(name)
    }
}

/// Machine-readable kind of a quality issue.
public enum QualityIssueCode: String, Sendable, Codable {
    /// clipping: samples at full scale; nearClipping: peak above threshold; lowLevel: weak input;
    /// lowSNR: effective (post-deconvolution) SNR below threshold in some octave band;
    /// noNoiseEstimate: not enough silence to estimate the noise floor; sweepNotFound: no clear IR peak;
    /// dcOffset: DC offset / infrasonic drift in the silence (excluded from the noise floor);
    /// mainsHum: 50/60 Hz hum lines in the background noise;
    /// tonalNoise: other narrow lines in the background noise (fans, pumps, compressors…);
    /// lowFrequencyNoise: background noise concentrated below `QualityThresholds.lowBandLimitHz`;
    /// timingReferenceNotFound: the loopback timing-reference channel has no clear IR (T20).
    case clipping, nearClipping, lowLevel, lowSNR, noNoiseEstimate, sweepNotFound
    case dcOffset, mainsHum, tonalNoise, lowFrequencyNoise
    case timingReferenceNotFound
}

/// One quality finding with a human-readable message.
///
/// An issue whose `severity` is `.pass` is informational: it explains the data (e.g. a small DC
/// offset, where the background noise sits) without affecting the verdict.
public struct QualityIssue: Sendable, Equatable, Codable {
    /// How serious the finding is (`.pass` = informational note).
    public var severity: QualityVerdict
    /// Machine-readable kind.
    public var code: QualityIssueCode
    /// Human-readable explanation with a suggested fix.
    public var message: String

    /// Memberwise initialiser.
    public init(severity: QualityVerdict, code: QualityIssueCode, message: String) {
        self.severity = severity
        self.code = code
        self.message = message
    }
}

/// Signal-to-noise ratios in one octave band.
public struct BandSNR: Sendable, Equatable, Codable {
    /// Lowest value any SNR field takes. A value at the floor means the signal was not detectable
    /// above the noise in that band (formerly a −3000 dB sentinel could leak out).
    public static let floorDB: Double = -30
    /// Highest value any SNR field takes (noise-free input).
    public static let ceilingDB: Double = 200

    /// Nominal octave-band centre (Hz).
    public var centerFrequency: Double
    /// Raw per-bin SNR of the recorded sweep spectrum vs the background-noise spectrum in this band,
    /// dB, clamped to [`floorDB`, `ceilingDB`]. It ignores the gain of IR windowing, so it
    /// understates what the analysis resolves; see `effectiveSNRDB`.
    public var snrDB: Double
    /// SNR of the *reported* frequency response in this band after deconvolution and IR windowing,
    /// dB, clamped to [`floorDB`, `ceilingDB`]. This is what the verdict uses.
    ///
    /// Method: the deconvolved noise is the background noise filtered by the deconvolver's
    /// regularised 1/X(f) (X = sweep spectrum), so the windowed IR's noise power at f is
    /// Σw² · S(f) · ⟨|X|²/(|X|²+ε)²⟩(f) / repeats ≈ Σw² · S(f) / (|X(f)|² · repeats), where S is the
    /// in-band noise PSD measured in the silences and Σw² the energy of the IR window used for the
    /// response (per frequency for frequency-dependent windows). The signal is the windowed response
    /// power |H_w(f)|² minus that expected noise. Both are integrated over the band (linear
    /// frequency) and divided.
    /// Equivalent to `snrDB` plus the processing gain 10·log10(sweep samples / Σw²). Assumes the
    /// noise during the sweep resembles the noise in the silences.
    public var effectiveSNRDB: Double
    /// Background noise in this octave, dBFS (sine-referenced RMS), nil without a noise estimate.
    public var noiseDBFS: Double?
    /// Factor by which the sweep energy (duration × repeats, or level²) must grow for this band to
    /// reach `QualityThresholds.effectiveSNRWarnDB` (1 when already reached).
    public var sweepScaleForTarget: Double

    /// Memberwise initialiser.
    public init(centerFrequency: Double, snrDB: Double, effectiveSNRDB: Double, noiseDBFS: Double?,
                sweepScaleForTarget: Double) {
        self.centerFrequency = centerFrequency
        self.snrDB = snrDB
        self.effectiveSNRDB = effectiveSNRDB
        self.noiseDBFS = noiseDBFS
        self.sweepScaleForTarget = sweepScaleForTarget
    }
}

/// Mains hum found in the background noise: tonal lines within ±max(½ bin, 0.5 %) of k·50 Hz or
/// k·60 Hz (k = 1…8), including the fundamental or at least two orders.
public struct MainsHum: Sendable, Equatable, Codable {
    /// Mains frequency (50 or 60 Hz).
    public var fundamental: Double
    /// Harmonic orders whose lines were detected (1 = fundamental).
    public var harmonicOrders: [Int]
    /// Combined level of the detected lines, dBFS (sine-referenced RMS).
    public var levelDBFS: Double
    /// Largest line prominence above the neighbouring noise, dB.
    public var maxProminenceDB: Double
    /// In-band noise floor with the hum lines notched out, dBFS (noise estimate only; the measured
    /// response is never notched).
    public var noiseFloorWithoutHumDBFS: Double
    /// Share of the in-band noise power carried by the hum lines (0…1).
    public var fractionOfInBandNoise: Double

    /// Frequencies of the detected lines, Hz.
    public var lineFrequencies: [Double] { harmonicOrders.map { Double($0) * fundamental } }
}

/// One narrow line in the background-noise spectrum.
public struct NoiseTone: Sendable, Equatable, Codable {
    /// Interpolated line frequency, Hz.
    public var frequency: Double
    /// Line level above the local noise, dBFS (sine-referenced RMS).
    public var levelDBFS: Double
    /// Height above the median of the neighbouring bins, dB.
    public var prominenceDB: Double
}

/// Tonal (narrow-band) content of the background noise between the sweep start and 2 kHz.
public struct TonalNoise: Sendable, Equatable, Codable {
    /// Detected lines, ascending frequency (at most 16, the strongest).
    public var tones: [NoiseTone]
    /// Fundamental of the harmonic series explaining at least 3 and at least half of the lines
    /// (e.g. ~27 Hz for a motor at 1620 rpm, 50/60 Hz for mains), nil if none.
    public var seriesFundamental: Double?
    /// Harmonic orders of `seriesFundamental` present among the lines.
    public var seriesOrders: [Int]
    /// Combined level of all lines, dBFS (sine-referenced RMS).
    public var levelDBFS: Double
    /// Share of the in-band noise power carried by the lines (0…1).
    public var fractionOfInBandNoise: Double
}

/// What it would take to bring weak bands up to an SNR target, computed from the measured data.
/// Effective SNR grows 1:1 (in dB) with sweep energy: doubling the duration, doubling the number of
/// repeats or raising the level 3 dB each add 3 dB (for stationary noise).
public struct SweepRecommendation: Sendable, Equatable, Codable {
    /// Effective SNR the recommendation aims for, dB.
    public var targetSNRDB: Double
    /// Octave bands (centres, Hz) brought to the target by the suggestion.
    public var bands: [Double]
    /// Bands that would need a sweep longer than `QualityThresholds.maxRecommendedSweepDuration`.
    public var unreachableBands: [Double]
    /// Required growth of sweep energy for `bands` (≥ 1).
    public var energyScale: Double
    /// Sweep duration achieving it with the current repeats and level, seconds.
    public var suggestedDuration: Double
    /// Number of repeats achieving it at the current duration and level.
    public var suggestedRepeats: Int
    /// Level increase achieving it at the current duration, dB (only if headroom allows).
    public var levelIncreaseDB: Double
    /// Energy growth needed to also reach the target in `unreachableBands` (nil when none).
    public var energyScaleForAllBands: Double?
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
    /// Raw per-band SNR (`BandSNR.snrDB`) considered marginal, dB.
    ///
    /// Since T19 the verdict uses the effective SNR (`effectiveSNRWarnDB` / `effectiveSNRFailDB`);
    /// the raw thresholds are kept for source compatibility and only named in messages.
    public var snrWarnDB: Double
    /// Raw per-band SNR considered too low, dB (informational since T19, see `snrWarnDB`).
    public var snrFailDB: Double
    /// Fail when the IR peak is less than this above the IR noise (dB).
    public var minIRPeakToNoiseDB: Double
    /// Warn when a band's effective SNR is below this, dB (also the target of `sweepScaleForTarget`).
    public var effectiveSNRWarnDB: Double
    /// A band whose effective SNR is below this is unreliable (excluded from `usableRange`), dB.
    /// Unreliable bands fail the measurement unless they all lie below `lowBandLimitHz`, in which
    /// case the verdict is warn.
    public var effectiveSNRFailDB: Double
    /// Bands centred below this may be unreliable without failing the measurement, Hz.
    public var lowBandLimitHz: Double
    /// |DC offset| in the silence above which an informational note is added (linear).
    public var dcOffsetNoteLevel: Double
    /// |DC offset| above which the note becomes a warning (headroom loss / faulty interface).
    public var dcOffsetWarnLevel: Double
    /// Minimum prominence of a 50/60 Hz line above neighbouring noise to count as hum, dB.
    public var humProminenceDB: Double
    /// Longest sweep the recommendation will suggest, seconds.
    public var maxRecommendedSweepDuration: Double
    /// Time skipped after the (last) sweep plus latency before the trailing silence is used as a
    /// noise sample, seconds (covers the high-frequency reverberant tail).
    public var trailingNoiseGuard: Double
    /// A harmonic distortion estimate counts only where the harmonic stands at least this far above
    /// the noise expected in its (windowed, deconvolved) IR segment, dB. Weaker points are flagged
    /// `HarmonicResponse.noiseLimited` and left out of THD (since T20). A value ≤ −100 disables
    /// the gate (every point counts, as before T20).
    public var harmonicMinSNRDB: Double

    /// Defaults: clip 0.999, near-clip −1 dBFS, low level −40/−60 dBFS, raw SNR 30/10 dB, IR 25 dB,
    /// effective SNR warn 35 dB / fail 20 dB, low-band limit 100 Hz, DC note 1e-4 / warn 1e-2,
    /// hum prominence 10 dB, max recommended sweep 60 s, trailing guard 0.3 s, harmonic SNR 10 dB.
    public init(clipLevel: Double = 0.999, nearClipDBFS: Double = -1, lowLevelWarnDBFS: Double = -40,
                lowLevelFailDBFS: Double = -60, snrWarnDB: Double = 30, snrFailDB: Double = 10,
                minIRPeakToNoiseDB: Double = 25,
                effectiveSNRWarnDB: Double = 35, effectiveSNRFailDB: Double = 20,
                lowBandLimitHz: Double = 100, dcOffsetNoteLevel: Double = 1e-4,
                dcOffsetWarnLevel: Double = 1e-2, humProminenceDB: Double = 10,
                maxRecommendedSweepDuration: Double = 60, trailingNoiseGuard: Double = 0.3,
                harmonicMinSNRDB: Double = 10) {
        self.harmonicMinSNRDB = harmonicMinSNRDB
        self.clipLevel = clipLevel
        self.nearClipDBFS = nearClipDBFS
        self.lowLevelWarnDBFS = lowLevelWarnDBFS
        self.lowLevelFailDBFS = lowLevelFailDBFS
        self.snrWarnDB = snrWarnDB
        self.snrFailDB = snrFailDB
        self.minIRPeakToNoiseDB = minIRPeakToNoiseDB
        self.effectiveSNRWarnDB = effectiveSNRWarnDB
        self.effectiveSNRFailDB = effectiveSNRFailDB
        self.lowBandLimitHz = lowBandLimitHz
        self.dcOffsetNoteLevel = dcOffsetNoteLevel
        self.dcOffsetWarnLevel = dcOffsetWarnLevel
        self.humProminenceDB = humProminenceDB
        self.maxRecommendedSweepDuration = maxRecommendedSweepDuration
        self.trailingNoiseGuard = trailingNoiseGuard
    }

    private enum CodingKeys: String, CodingKey {
        case clipLevel, nearClipDBFS, lowLevelWarnDBFS, lowLevelFailDBFS, snrWarnDB, snrFailDB
        case minIRPeakToNoiseDB, effectiveSNRWarnDB, effectiveSNRFailDB, lowBandLimitHz
        case dcOffsetNoteLevel, dcOffsetWarnLevel, humProminenceDB, maxRecommendedSweepDuration
        case trailingNoiseGuard, harmonicMinSNRDB
    }

    /// Decodes; keys missing from older JSON take their defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = QualityThresholds()
        func v(_ k: CodingKeys, _ def: Double) throws -> Double { try c.decodeIfPresent(Double.self, forKey: k) ?? def }
        self.init(clipLevel: try v(.clipLevel, d.clipLevel), nearClipDBFS: try v(.nearClipDBFS, d.nearClipDBFS),
                  lowLevelWarnDBFS: try v(.lowLevelWarnDBFS, d.lowLevelWarnDBFS),
                  lowLevelFailDBFS: try v(.lowLevelFailDBFS, d.lowLevelFailDBFS),
                  snrWarnDB: try v(.snrWarnDB, d.snrWarnDB), snrFailDB: try v(.snrFailDB, d.snrFailDB),
                  minIRPeakToNoiseDB: try v(.minIRPeakToNoiseDB, d.minIRPeakToNoiseDB),
                  effectiveSNRWarnDB: try v(.effectiveSNRWarnDB, d.effectiveSNRWarnDB),
                  effectiveSNRFailDB: try v(.effectiveSNRFailDB, d.effectiveSNRFailDB),
                  lowBandLimitHz: try v(.lowBandLimitHz, d.lowBandLimitHz),
                  dcOffsetNoteLevel: try v(.dcOffsetNoteLevel, d.dcOffsetNoteLevel),
                  dcOffsetWarnLevel: try v(.dcOffsetWarnLevel, d.dcOffsetWarnLevel),
                  humProminenceDB: try v(.humProminenceDB, d.humProminenceDB),
                  maxRecommendedSweepDuration: try v(.maxRecommendedSweepDuration, d.maxRecommendedSweepDuration),
                  trailingNoiseGuard: try v(.trailingNoiseGuard, d.trailingNoiseGuard),
                  harmonicMinSNRDB: try v(.harmonicMinSNRDB, d.harmonicMinSNRDB))
    }
}

/// Quality checks returned with every measurement.
///
/// Codable with a stable JSON schema (T20): keys are the property names below; `verdict` and
/// issue severities are strings (`"pass"`/`"warn"`/`"fail"`, old integer form still decoded);
/// `usableRange` is `{"lowerBound": Hz, "upperBound": Hz}`; optional values are omitted when nil;
/// `schemaVersion` (currently 1) is written for readers and ignored on decode. Keys missing from
/// older or partial documents decode as nil / empty / 0, so decoding never depends on fields
/// added later.
public struct QualityReport: Sendable, Equatable, Codable {
    /// Version of the JSON layout written by `encode(to:)`.
    public static let schemaVersion = 1

    /// Worst severity among `issues` (pass when empty or only informational notes).
    public var verdict: QualityVerdict
    /// All findings, worst first. Issues with severity `.pass` are informational.
    public var issues: [QualityIssue]
    /// Samples at or above the clip level in the raw recording.
    public var clippedSampleCount: Int
    /// Peak level of the raw recording, dBFS.
    public var peakDBFS: Double
    /// RMS level of the recording over the (first) sweep, dBFS (sine-referenced: +3.01 dB).
    public var rmsDBFS: Double
    /// In-band background noise, dBFS (sine-referenced RMS, ≥ −200), nil without any silence.
    ///
    /// Changed in T19: previously the broadband RMS of the leading silence (now `rawNoiseFloorDBFS`).
    /// Now measured over the leading silence *and* the trailing silence (after the sweep, latency and
    /// `trailingNoiseGuard`), with DC and linear drift removed per analysis frame, and restricted to
    /// the deconvolution passband: from the sweep start frequency up to
    /// min(Nyquist, f2 · 2^transitionOctaves) — the noise that can actually reach the IR.
    public var noiseFloorDBFS: Double?
    /// SNR per octave band within the analysis band (empty when no noise estimate).
    public var bandSNR: [BandSNR]
    /// IR peak relative to the RMS of the deconvolved noise tail, dB (nil if no tail).
    public var irPeakToNoiseDB: Double?

    /// Broadband RMS of the same silent samples including DC and drift, dBFS (the pre-T19 figure).
    public var rawNoiseFloorDBFS: Double?
    /// Mean of the silent samples (linear; full scale = 1).
    public var dcOffset: Double?
    /// Silence content that is neither DC nor in band (infrasonic drift, rumble below f1,
    /// anything above the passband), dBFS sine-referenced RMS.
    public var outOfBandNoiseDBFS: Double?
    /// Seconds of silence the noise estimate used (leading + trailing).
    public var noiseSampleSeconds: Double
    /// Share of the in-band noise power below `QualityThresholds.lowBandLimitHz` (0…1).
    public var lowFrequencyNoiseFraction: Double?
    /// Frequency below which 90 % of the in-band noise power lies, Hz.
    public var noise90PercentFrequency: Double?
    /// Mains hum found in the background noise, if any (lines on k·50 Hz or k·60 Hz).
    public var mainsHum: MainsHum?
    /// All narrow lines in the background noise (mains or not), if any.
    public var tonalNoise: TonalNoise?
    /// Effective SNR (see `BandSNR.effectiveSNRDB`) on the response's frequency grid, 1/3-octave
    /// smoothed, dB in `magnitudeDB`. nil without a noise estimate.
    public var effectiveSNR: FrequencyResponse?
    /// Longest contiguous frequency range whose (1/3-octave smoothed) effective SNR reaches
    /// `effectiveSNRFailDB` — the part of the response that can be trusted. nil if none (or when
    /// no noise estimate was possible).
    public var usableRange: ClosedRange<Double>?
    /// Octave bands (centres, Hz) whose effective SNR is below `effectiveSNRFailDB`.
    public var unreliableBands: [Double]
    /// Octave bands whose effective SNR is between the fail and warn thresholds.
    public var marginalBands: [Double]
    /// How to bring the weak bands up (nil when every band meets `effectiveSNRWarnDB`).
    public var recommendation: SweepRecommendation?

    /// Human-readable reasons for the verdict (all issues, including informational notes).
    public var reasons: [String] { issues.map(\.message) }

    /// Memberwise initialiser (every field after `rmsDBFS` defaults to "unknown"/empty).
    public init(verdict: QualityVerdict, issues: [QualityIssue], clippedSampleCount: Int, peakDBFS: Double,
                rmsDBFS: Double, noiseFloorDBFS: Double? = nil, bandSNR: [BandSNR] = [],
                irPeakToNoiseDB: Double? = nil, rawNoiseFloorDBFS: Double? = nil, dcOffset: Double? = nil,
                outOfBandNoiseDBFS: Double? = nil, noiseSampleSeconds: Double = 0,
                lowFrequencyNoiseFraction: Double? = nil, noise90PercentFrequency: Double? = nil,
                mainsHum: MainsHum? = nil, tonalNoise: TonalNoise? = nil, effectiveSNR: FrequencyResponse? = nil,
                usableRange: ClosedRange<Double>? = nil, unreliableBands: [Double] = [],
                marginalBands: [Double] = [], recommendation: SweepRecommendation? = nil) {
        self.verdict = verdict
        self.issues = issues
        self.clippedSampleCount = clippedSampleCount
        self.peakDBFS = peakDBFS
        self.rmsDBFS = rmsDBFS
        self.noiseFloorDBFS = noiseFloorDBFS
        self.bandSNR = bandSNR
        self.irPeakToNoiseDB = irPeakToNoiseDB
        self.rawNoiseFloorDBFS = rawNoiseFloorDBFS
        self.dcOffset = dcOffset
        self.outOfBandNoiseDBFS = outOfBandNoiseDBFS
        self.noiseSampleSeconds = noiseSampleSeconds
        self.lowFrequencyNoiseFraction = lowFrequencyNoiseFraction
        self.noise90PercentFrequency = noise90PercentFrequency
        self.mainsHum = mainsHum
        self.tonalNoise = tonalNoise
        self.effectiveSNR = effectiveSNR
        self.usableRange = usableRange
        self.unreliableBands = unreliableBands
        self.marginalBands = marginalBands
        self.recommendation = recommendation
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, verdict, issues, clippedSampleCount, peakDBFS, rmsDBFS, noiseFloorDBFS, bandSNR
        case irPeakToNoiseDB, rawNoiseFloorDBFS, dcOffset, outOfBandNoiseDBFS, noiseSampleSeconds
        case lowFrequencyNoiseFraction, noise90PercentFrequency, mainsHum, tonalNoise, effectiveSNR
        case usableRange, unreliableBands, marginalBands, recommendation
    }

    private struct Range: Codable, Equatable {
        var lowerBound: Double
        var upperBound: Double
    }

    /// Decodes the schema described on the type (tolerates missing keys).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let issues = try c.decodeIfPresent([QualityIssue].self, forKey: .issues) ?? []
        let verdict = try c.decodeIfPresent(QualityVerdict.self, forKey: .verdict)
            ?? issues.map(\.severity).max() ?? .pass
        var usable: ClosedRange<Double>? = nil
        if let r = try c.decodeIfPresent(Range.self, forKey: .usableRange), r.lowerBound <= r.upperBound {
            usable = r.lowerBound...r.upperBound
        }
        self.init(verdict: verdict, issues: issues,
                  clippedSampleCount: try c.decodeIfPresent(Int.self, forKey: .clippedSampleCount) ?? 0,
                  peakDBFS: try c.decodeIfPresent(Double.self, forKey: .peakDBFS) ?? 0,
                  rmsDBFS: try c.decodeIfPresent(Double.self, forKey: .rmsDBFS) ?? 0,
                  noiseFloorDBFS: try c.decodeIfPresent(Double.self, forKey: .noiseFloorDBFS),
                  bandSNR: try c.decodeIfPresent([BandSNR].self, forKey: .bandSNR) ?? [],
                  irPeakToNoiseDB: try c.decodeIfPresent(Double.self, forKey: .irPeakToNoiseDB),
                  rawNoiseFloorDBFS: try c.decodeIfPresent(Double.self, forKey: .rawNoiseFloorDBFS),
                  dcOffset: try c.decodeIfPresent(Double.self, forKey: .dcOffset),
                  outOfBandNoiseDBFS: try c.decodeIfPresent(Double.self, forKey: .outOfBandNoiseDBFS),
                  noiseSampleSeconds: try c.decodeIfPresent(Double.self, forKey: .noiseSampleSeconds) ?? 0,
                  lowFrequencyNoiseFraction: try c.decodeIfPresent(Double.self, forKey: .lowFrequencyNoiseFraction),
                  noise90PercentFrequency: try c.decodeIfPresent(Double.self, forKey: .noise90PercentFrequency),
                  mainsHum: try c.decodeIfPresent(MainsHum.self, forKey: .mainsHum),
                  tonalNoise: try c.decodeIfPresent(TonalNoise.self, forKey: .tonalNoise),
                  effectiveSNR: try c.decodeIfPresent(FrequencyResponse.self, forKey: .effectiveSNR),
                  usableRange: usable,
                  unreliableBands: try c.decodeIfPresent([Double].self, forKey: .unreliableBands) ?? [],
                  marginalBands: try c.decodeIfPresent([Double].self, forKey: .marginalBands) ?? [],
                  recommendation: try c.decodeIfPresent(SweepRecommendation.self, forKey: .recommendation))
    }

    /// Encodes the schema described on the type.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.schemaVersion, forKey: .schemaVersion)
        try c.encode(verdict, forKey: .verdict)
        try c.encode(issues, forKey: .issues)
        try c.encode(clippedSampleCount, forKey: .clippedSampleCount)
        try c.encode(peakDBFS, forKey: .peakDBFS)
        try c.encode(rmsDBFS, forKey: .rmsDBFS)
        try c.encodeIfPresent(noiseFloorDBFS, forKey: .noiseFloorDBFS)
        try c.encode(bandSNR, forKey: .bandSNR)
        try c.encodeIfPresent(irPeakToNoiseDB, forKey: .irPeakToNoiseDB)
        try c.encodeIfPresent(rawNoiseFloorDBFS, forKey: .rawNoiseFloorDBFS)
        try c.encodeIfPresent(dcOffset, forKey: .dcOffset)
        try c.encodeIfPresent(outOfBandNoiseDBFS, forKey: .outOfBandNoiseDBFS)
        try c.encode(noiseSampleSeconds, forKey: .noiseSampleSeconds)
        try c.encodeIfPresent(lowFrequencyNoiseFraction, forKey: .lowFrequencyNoiseFraction)
        try c.encodeIfPresent(noise90PercentFrequency, forKey: .noise90PercentFrequency)
        try c.encodeIfPresent(mainsHum, forKey: .mainsHum)
        try c.encodeIfPresent(tonalNoise, forKey: .tonalNoise)
        try c.encodeIfPresent(effectiveSNR, forKey: .effectiveSNR)
        try c.encodeIfPresent(usableRange.map { Range(lowerBound: $0.lowerBound, upperBound: $0.upperBound) },
                              forKey: .usableRange)
        try c.encode(unreliableBands, forKey: .unreliableBands)
        try c.encode(marginalBands, forKey: .marginalBands)
        try c.encodeIfPresent(recommendation, forKey: .recommendation)
    }
}

/// Per-frequency inputs for the effective-SNR estimate.
struct GatedResponseInfo {
    /// Frequencies (the response grid).
    var frequencies: [Double]
    /// |H_w(f)|² of the windowed response, linear, without level offset.
    var power: [Double]
    /// Σw² of the IR window used at each frequency, samples.
    var windowEnergy: [Double]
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

    static func clampSNR(_ x: Double) -> Double { min(BandSNR.ceilingDB, max(BandSNR.floorDB, x)) }

    static func fmtHz(_ f: Double) -> String {
        f >= 1000 ? String(format: "%g kHz", (f / 100).rounded() / 10) : String(format: "%g Hz", (f * 100).rounded() / 100)
    }

    static func fmtDuration(_ s: Double) -> String { s < 10 ? String(format: "%.1f s", s) : String(format: "%.0f s", s) }

    /// The silent parts of a recording and the background-noise estimate made from them.
    struct SilenceNoise {
        var lead: Int
        var leadSeg: ArraySlice<Double>
        var trailSeg: ArraySlice<Double>
        var segments: [ArraySlice<Double>]
        var noiseSeconds: Double
        var noise: NoiseEstimate?
    }

    /// Leading silence (minus a few ms of interface start-up) and the trailing silence after the
    /// last sweep + latency + guard, and the noise estimate from them.
    static func silenceNoise(raw: [Double], sweep: LogSweep, latency: Int, thresholds t: QualityThresholds) -> SilenceNoise {
        let fs = sweep.sampleRate
        let reps = sweep.config.repeats
        let lead = min(sweep.leadingSamples, raw.count)
        let skip = min(lead / 8, Int(0.005 * fs))
        let leadSeg = raw[skip..<lead]
        let trailStart = sweep.leadingSamples + (reps - 1) * sweep.periodSamples + sweep.sweepSamples
            + max(0, latency) + Int(t.trailingNoiseGuard * fs)
        let trailSeg: ArraySlice<Double> = raw.count - trailStart >= 1024 ? raw[trailStart...] : []
        let segments = [leadSeg, trailSeg].filter { !$0.isEmpty }
        let noiseSeconds = Double(segments.reduce(0) { $0 + $1.count }) / fs
        let noise = NoiseEstimate.estimate(segments: segments, sampleRate: fs,
                                           leadSeconds: Double(leadSeg.count) / fs,
                                           trailSeconds: Double(trailSeg.count) / fs)
        return SilenceNoise(lead: lead, leadSeg: leadSeg, trailSeg: trailSeg, segments: segments,
                            noiseSeconds: noiseSeconds, noise: noise)
    }

    static func evaluate(raw: [Double], averaged: [Double], sweep: LogSweep, latency: Int,
                         irPeakToNoiseDB: Double?, band: (Double, Double), gated: GatedResponseInfo,
                         deconvolution: DeconvolutionConfig, thresholds t: QualityThresholds,
                         silence: SilenceNoise? = nil) -> QualityReport {
        let transitionOctaves = deconvolution.transitionOctaves
        let fs = sweep.sampleRate
        let reps = sweep.config.repeats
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

        // Silent segments and the noise estimate from them.
        let sn = silence ?? silenceNoise(raw: raw, sweep: sweep, latency: latency, thresholds: t)
        let lead = sn.lead, segments = sn.segments, noiseSeconds = sn.noiseSeconds, noise = sn.noise

        let f1 = sweep.config.startFrequency
        let nfHi = min(fs / 2, sweep.config.endFrequency * pow(2, max(0, transitionOctaves)))
        var noiseDB: Double? = nil, rawNoiseDB: Double? = nil, dc: Double? = nil, oobDB: Double? = nil
        var lfFrac: Double? = nil, n90: Double? = nil, hum: MainsHum? = nil, tonal: TonalNoise? = nil
        var bands: [BandSNR] = []
        var effCurve: FrequencyResponse? = nil
        var usable: ClosedRange<Double>? = nil

        if !segments.isEmpty {
            // Fallback figures from plain sample statistics (used when frames do not fit).
            let all = segments.flatMap { Array($0) }
            let m = all.reduce(0, +) / Double(all.count)
            let r = DSP.rms(all[...])
            dc = m
            rawNoiseDB = max(-200, rmsDBFS(r))
            noiseDB = max(-200, rmsDBFS((max(0, r * r - m * m)).squareRoot()))
        }

        if let noise {
            let inBand = noise.variance(from: f1, to: nfHi)
            noiseDB = max(-200, rmsDBFS(inBand.squareRoot()))
            let ac = max(0, noise.rawRMS * noise.rawRMS - noise.dc * noise.dc)
            oobDB = max(-200, rmsDBFS(max(0, ac - inBand).squareRoot()))
            if inBand > 0 {
                lfFrac = min(1, noise.variance(from: f1, to: t.lowBandLimitHz) / inBand)
                n90 = noise.cumulativeFrequency(fraction: 0.9, from: f1, to: nfHi)
            }
            // Finer frames (≥ 2× resolution where the silences allow) for line detection.
            // Line detection needs averaging (≥ 8 frames) or single-periodogram noise peaks pass
            // the prominence test; use the finest resolution that still allows it.
            if let toneEst = NoiseEstimate.estimate(segments: segments, sampleRate: fs, maxLength: 32768,
                                                    minFrames: 8, minLength: 2048,
                                                    leadSeconds: noise.leadSeconds, trailSeconds: noise.trailSeconds) {
                (tonal, hum) = toneEst.analyzeTones(prominenceDB: t.humProminenceDB, bandLow: f1, bandHigh: nfHi)
            }

            // Raw per-band SNR: recorded sweep spectrum vs noise spectrum (no windowing gain).
            let a0 = min(averaged.count, max(0, sweep.leadingSamples + latency))
            let a1 = min(averaged.count, a0 + sweep.sweepSamples + Int(0.05 * fs))
            let mlen = a1 - a0
            let octaves = octaveBands(in: band.0, band.1, nyquist: fs / 2)
            var rawSNR: [Double: Double] = [:]
            if mlen > 0 {
                let nf = FFT.nextPowerOfTwo(mlen)
                let seg = Array(averaged[a0..<a1]) + [Double](repeating: 0, count: nf - mlen)
                let Y = FFT.forward(real: seg)
                for b in octaves {
                    let k0 = max(1, Int((b.lo / fs * Double(nf)).rounded(.up)))
                    let k1 = min(nf / 2, Int((b.hi / fs * Double(nf)).rounded(.down)))
                    guard k1 >= k0 else { continue }
                    var sy = 0.0, sn = 0.0
                    for k in k0...k1 {
                        sy += Y.real[k] * Y.real[k] + Y.imag[k] * Y.imag[k]
                        sn += Double(mlen) * noise.psd[noise.bin(Double(k) / Double(nf) * fs)] / Double(reps)
                    }
                    rawSNR[b.center] = sn > 0 ? clampSNR(DSP.dB10(max(sy - sn, 0) / sn)) : BandSNR.ceilingDB
                }
            }

            // Effective SNR per grid frequency: |H_w|² vs Σw²·S/(|X|²·reps).
            let G = DeconvolutionNoiseGain(excitation: sweep.excitation, sampleRate: fs,
                                           band: sweep.config.startFrequency...sweep.config.endFrequency,
                                           config: deconvolution)
            let g = gated.frequencies
            var ps = gated.power, pn = [Double](repeating: 0, count: g.count)
            for i in g.indices {
                let s = noise.density(at: g[i], halfWidthOctaves: 1.0 / 24)
                pn[i] = gated.windowEnergy[i] * s * G.gain(at: g[i]) / Double(reps)
            }
            ps = ps.map { $0.isFinite ? $0 : 0 }
            var df = [Double](repeating: 0, count: g.count)
            for i in g.indices {
                let lo = i > 0 ? 0.5 * (g[i] + g[i - 1]) : g[i]
                let hi = i < g.count - 1 ? 0.5 * (g[i] + g[i + 1]) : g[i]
                df[i] = max(hi - lo, 1e-9)
            }
            // The measured |H_w|² contains the noise itself: subtract its expectation.
            func ratioDB(_ num: Double, _ den: Double) -> Double {
                den > 0 ? (den.isFinite ? clampSNR(DSP.dB10(max(num - den, 0) / den)) : BandSNR.floorDB) : BandSNR.ceilingDB
            }
            for b in octaves {
                var num = 0.0, den = 0.0, any = false
                for i in g.indices where g[i] >= b.lo && g[i] < b.hi {
                    num += ps[i] * df[i]; den += pn[i] * df[i]; any = true
                }
                guard any || rawSNR[b.center] != nil else { continue }
                let eff = any ? ratioDB(num, den) : (rawSNR[b.center] ?? BandSNR.floorDB)
                let deficit = max(0, t.effectiveSNRWarnDB - eff)
                bands.append(BandSNR(centerFrequency: b.center, snrDB: rawSNR[b.center] ?? eff,
                                     effectiveSNRDB: eff,
                                     noiseDBFS: max(-200, rmsDBFS(noise.variance(from: b.lo, to: b.hi).squareRoot())),
                                     sweepScaleForTarget: pow(10, deficit / 10)))
            }

            // 1/3-octave smoothed effective SNR curve and usable range.
            if !g.isEmpty {
                var eff = [Double](repeating: 0, count: g.count)
                let r = pow(2, 1.0 / 6)
                var lo = 0, hi = 0
                for i in g.indices {
                    while g[lo] < g[i] / r { lo += 1 }
                    while hi + 1 < g.count && g[hi + 1] <= g[i] * r { hi += 1 }
                    var num = 0.0, den = 0.0
                    for j in lo...hi { num += ps[j] * df[j]; den += pn[j] * df[j] }
                    eff[i] = ratioDB(num, den)
                }
                effCurve = FrequencyResponse(frequencies: g, magnitudeDB: eff)
                var bestRun: (Int, Int)? = nil, start: Int? = nil
                for i in 0...g.count {
                    let ok = i < g.count && eff[i] >= t.effectiveSNRFailDB
                    if ok, start == nil { start = i }
                    if !ok, let s = start {
                        if bestRun == nil || i - 1 - s > bestRun!.1 - bestRun!.0 { bestRun = (s, i - 1) }
                        start = nil
                    }
                }
                if let b = bestRun { usable = g[b.0]...g[b.1] }
            }
        } else if !segments.isEmpty || lead == 0 {
            issues.append(QualityIssue(severity: .warn, code: .noNoiseEstimate,
                message: "Not enough silence before/after the sweep to estimate the noise spectrum; SNR not checked. Use ≥ 0.1 s leading silence."))
        } else {
            issues.append(QualityIssue(severity: .warn, code: .noNoiseEstimate,
                message: "Leading silence too short to estimate the noise floor; SNR not checked."))
        }

        // Per-band verdict.
        let unreliable = bands.filter { $0.effectiveSNRDB < t.effectiveSNRFailDB }
        let marginal = bands.filter { $0.effectiveSNRDB >= t.effectiveSNRFailDB && $0.effectiveSNRDB < t.effectiveSNRWarnDB }
        let lowOnly = unreliable.allSatisfy { $0.centerFrequency < t.lowBandLimitHz }
        let recommendation = recommend(unreliable: unreliable, marginal: marginal, sweep: sweep,
                                       peakDBFS: peakDB, thresholds: t)
        let rangeText = usable.map { " Trustworthy range ≈ \(fmtHz($0.lowerBound))–\(fmtHz($0.upperBound))." } ?? " No part of the response is trustworthy."
        let adviceText = recommendation.map { advice($0, sweep: sweep) } ?? ""
        func list(_ b: [BandSNR]) -> String {
            b.map { String(format: "%@ (%.0f dB)", fmtHz($0.centerFrequency), $0.effectiveSNRDB) }.joined(separator: ", ")
        }
        if !unreliable.isEmpty {
            let what = lowOnly ? "Only the lowest band(s) are unreliable" : "Measurement unreliable"
            issues.append(QualityIssue(severity: lowOnly ? .warn : .fail, code: .lowSNR,
                message: String(format: "%@: effective SNR below %.0f dB in %@.", what, t.effectiveSNRFailDB, list(unreliable))
                    + rangeText + adviceText))
        }
        if !marginal.isEmpty {
            issues.append(QualityIssue(severity: .warn, code: .lowSNR,
                message: String(format: "Marginal effective SNR (below %.0f dB) in %@.", t.effectiveSNRWarnDB, list(marginal))
                    + (unreliable.isEmpty ? adviceText : "")))
        }
        if let p = irPeakToNoiseDB, p < t.minIRPeakToNoiseDB {
            issues.append(QualityIssue(severity: .fail, code: .sweepNotFound,
                message: String(format: "No clear impulse response found (peak only %.1f dB above noise). Was the sweep captured?", p)))
        }

        // Explanations of the noise.
        // DC counts when above the note level and statistically significant (not just the random
        // mean of loud noise); drift counts when out-of-band content dwarfs the in-band noise.
        let dcSignificant: Bool = {
            guard let dc, let noise else { return dc.map { abs($0) >= t.dcOffsetNoteLevel } ?? false }
            let ac = max(0, noise.rawRMS * noise.rawRMS - dc * dc).squareRoot()
            return abs(dc) >= t.dcOffsetNoteLevel && abs(dc) >= 5 * ac / Double(noise.sampleCount).squareRoot()
        }()
        let driftDominates: Bool = {
            guard let oobDB, let noiseDB else { return false }
            return oobDB > -90 && oobDB - noiseDB >= 10
        }()
        if let dc, dcSignificant || driftDominates {
            let warn = abs(dc) >= t.dcOffsetWarnLevel
            var msg = String(format: "Silence contains DC offset %.1e (%.0f dBFS)", dc, DSP.dB20(abs(dc)))
            if let oobDB { msg += String(format: " and out-of-band content (infrasonic drift, sub-%@ rumble) at %.0f dBFS", fmtHz(f1), oobDB) }
            if let rawNoiseDB, let noiseDB {
                msg += String(format: ". Excluded from the noise floor (broadband %.0f dBFS vs %.0f dBFS in band)", rawNoiseDB, noiseDB)
            }
            msg += warn ? ". Large enough to cost headroom: check the interface/mic (DC-coupled input, faulty cable or preamp)."
                        : ". Harmless for the analysis (the deconvolution rejects DC)."
            issues.append(QualityIssue(severity: warn ? .warn : .pass, code: .dcOffset, message: msg))
        }
        let weak = Set((unreliable + marginal).map(\.centerFrequency))
        func bandOf(_ f: Double) -> Double? {
            bands.first { f >= $0.centerFrequency / 2.0.squareRoot() && f < $0.centerFrequency * 2.0.squareRoot() }?.centerFrequency
        }
        if let hum {
            let affected = hum.lineFrequencies.compactMap(bandOf).filter(weak.contains)
            let matters = !affected.isEmpty && hum.fractionOfInBandNoise >= 0.05
            let lines = hum.lineFrequencies.map { String(format: "%g", $0) }.joined(separator: ", ")
            var msg = String(format: "Mains hum at %g Hz (lines at %@ Hz, %.0f dBFS, %.0f%% of in-band noise; floor without hum %.0f dBFS).",
                             hum.fundamental, lines, hum.levelDBFS, 100 * hum.fractionOfInBandNoise, hum.noiseFloorWithoutHumDBFS)
            msg += matters ? " It degrades \(Set(affected).sorted().map(fmtHz).joined(separator: ", ")): check for ground loops (balanced cables, one power strip for interface/amp/speakers, no mic cable alongside mains leads)."
                           : " Not limiting this measurement."
            issues.append(QualityIssue(severity: matters ? .warn : .pass, code: .mainsHum, message: msg))
        }
        if let tonal, !tonal.tones.isEmpty {
            let humSet = Set((hum?.lineFrequencies ?? []).map { Int($0.rounded()) })
            let others = tonal.tones.filter { tone in !humSet.contains { abs(Double($0) - tone.frequency) <= max(1.5, 0.006 * tone.frequency) } }
            if !others.isEmpty {
                let affected = Set(others.compactMap { bandOf($0.frequency) }.filter(weak.contains))
                let otherPower = others.reduce(0) { $0 + pow(10, $1.levelDBFS / 10) / 2 }
                let inBandPower = noiseDB.map { pow(10, $0 / 10) / 2 } ?? 0
                let frac = inBandPower > 0 ? min(1, otherPower / inBandPower) : 0
                let matters = !affected.isEmpty && frac >= 0.05
                let shown = others.prefix(8).map { String(format: "%.1f", $0.frequency) }.joined(separator: ", ")
                var msg = "Tonal background noise at \(shown)\(others.count > 8 ? ", …" : "") Hz"
                if let f0 = tonal.seriesFundamental, hum == nil {
                    msg += String(format: " — a harmonic series of %.2f Hz (%.0f rpm), i.e. rotating machinery (fan, pump, compressor, HVAC), not mains", f0, 60 * f0)
                }
                msg += String(format: "; lines incl. skirts ≈ %.0f%% of in-band noise.", 100 * frac)
                msg += matters ? " It degrades \(affected.sorted().map(fmtHz).joined(separator: ", ")); switch the source off while measuring if possible."
                               : " Not limiting this measurement."
                issues.append(QualityIssue(severity: matters ? .warn : .pass, code: .tonalNoise, message: msg))
            }
        }
        if let lfFrac, lfFrac >= 0.8, unreliable.contains(where: { $0.centerFrequency < t.lowBandLimitHz })
            || marginal.contains(where: { $0.centerFrequency < t.lowBandLimitHz }) {
            var msg = String(format: "%.0f%% of the in-band background noise lies below %@", 100 * lfFrac, fmtHz(t.lowBandLimitHz))
            if let n90 { msg += String(format: " (90%% below %@)", fmtHz(n90)) }
            msg += ": low-frequency rumble (HVAC, traffic, building vibration, wind) rather than electronics. Higher bands are clean; LF needs more sweep energy or a quieter time."
            issues.append(QualityIssue(severity: .pass, code: .lowFrequencyNoise, message: msg))
        }

        issues.sort { $0.severity > $1.severity }
        return QualityReport(verdict: issues.first?.severity ?? .pass, issues: issues,
                             clippedSampleCount: clipped, peakDBFS: peakDB, rmsDBFS: rmsDB,
                             noiseFloorDBFS: noiseDB, bandSNR: bands, irPeakToNoiseDB: irPeakToNoiseDB,
                             rawNoiseFloorDBFS: rawNoiseDB, dcOffset: dc, outOfBandNoiseDBFS: oobDB,
                             noiseSampleSeconds: noiseSeconds, lowFrequencyNoiseFraction: lfFrac,
                             noise90PercentFrequency: n90, mainsHum: hum, tonalNoise: tonal, effectiveSNR: effCurve,
                             usableRange: usable, unreliableBands: unreliable.map(\.centerFrequency),
                             marginalBands: marginal.map(\.centerFrequency), recommendation: recommendation)
    }

    /// Unreliable bands are brought to the fail threshold (usable); with none, marginal bands are
    /// brought to the warn threshold.
    static func recommend(unreliable: [BandSNR], marginal: [BandSNR], sweep: LogSweep, peakDBFS: Double,
                          thresholds t: QualityThresholds) -> SweepRecommendation? {
        let (target, weak) = unreliable.isEmpty ? (t.effectiveSNRWarnDB, marginal) : (t.effectiveSNRFailDB, unreliable)
        guard !weak.isEmpty else { return nil }
        let T = sweep.duration, reps = Double(sweep.config.repeats)
        let scaleOf: (BandSNR) -> Double = { pow(10, max(0, target - $0.effectiveSNRDB) / 10) }
        // Energy scale reachable with one sweep up to the max duration (keeping the repeats).
        let maxScale = max(1, t.maxRecommendedSweepDuration / T)
        let reachable = weak.filter { scaleOf($0) <= maxScale }
        let unreachable = weak.filter { scaleOf($0) > maxScale }
        let scale = reachable.map(scaleOf).max() ?? 1
        return SweepRecommendation(targetSNRDB: target, bands: reachable.map(\.centerFrequency),
                                   unreachableBands: unreachable.map(\.centerFrequency),
                                   energyScale: scale,
                                   suggestedDuration: (T * scale * 2).rounded(.up) / 2,
                                   suggestedRepeats: Int((reps * scale - 1e-9).rounded(.up)),
                                   levelIncreaseDB: 10 * log10(scale),
                                   energyScaleForAllBands: unreachable.isEmpty ? nil : weak.map(scaleOf).max())
    }

    static func advice(_ r: SweepRecommendation, sweep: LogSweep) -> String {
        var s = ""
        let T = sweep.duration
        if !r.bands.isEmpty, r.energyScale > 1 {
            s += String(format: " To reach %.0f dB in %@: ×%.1f sweep energy — a %@ sweep, or %d repeats of %@, or +%.1f dB level if headroom allows.",
                        r.targetSNRDB, r.bands.map(fmtHz).joined(separator: ", "), r.energyScale,
                        fmtDuration(r.suggestedDuration), r.suggestedRepeats, fmtDuration(T), r.levelIncreaseDB)
        }
        if !r.unreachableBands.isEmpty, let all = r.energyScaleForAllBands {
            let need = all > 100 ? "more than ×100 the sweep energy" : String(format: "×%.0f (a %@ sweep)", all, fmtDuration(T * all))
            s += " \(r.unreachableBands.map(fmtHz).joined(separator: ", ")) would need \(need): reduce the background noise there instead (or accept the band as unreliable)."
        }
        return s
    }
}
