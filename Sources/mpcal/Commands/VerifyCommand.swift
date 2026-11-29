import ArgumentParser
import Foundation
import MPCore
import MPFit
import MPProfile

struct VerifyCommand: CalCommand {
    static let configuration = CommandConfiguration(
        commandName: "verify",
        abstract: "Check a (corrected) measurement against a target, per octave band.",
        discussion: """
        Offline: compares the measurement as given. With --profile, the profile's EQ (filters, left \
        channel by default) is first applied to the measurement to predict the corrected response. \
        The target is level-aligned to the measurement (mean over --align, default 200 Hz–2 kHz), \
        the measurement is smoothed (--smoothing, default 1/6 octave), and each octave band passes \
        when its maximum deviation is within --tolerance (and its RMS within --rms-tolerance when \
        given). Exit status 4 when any band fails.

        The checked band is the requested --band (default 20:20000) intersected with the \
        measurement's usable range from its quality report (where the effective SNR is high \
        enough), like `fit`; a note is printed when this narrows it. Octave bands outside the \
        usable range are listed as "not assessed" and never fail. --ignore-usable-range checks the \
        whole requested band.

        --compensate-preamp <profile> is for measurements taken with that profile live (e.g. \
        re-measured through the correction engine): its preamp lowered the measured level, so \
        −preamp dB is added back before levels are checked (reported as targetOffsetDB). It does \
        not apply the profile's filters (that is --profile).
        """)

    @OptionGroup var global: GlobalOptions
    @Option(help: "Measurement JSON (or a response table file).") var measurement: String
    @Option(help: "Target id or target file.") var target: String
    @Option(help: "Band to check, lo:hi in Hz (default: the measurement's range within 20:20000, clamped to its usable range).") var band: FrequencyBand?
    @Option(help: "Allowed maximum deviation per octave band, dB.") var tolerance: Double = 3
    @Option(help: "Allowed RMS deviation per octave band, dB (optional).") var rmsTolerance: Double?
    @Option(help: "Smoothing before comparing: N (1/N octave), variable, none.") var smoothing: SmoothingArgument = .init(.fractionalOctave(6))
    @Option(help: "Level-alignment band, lo:hi (default 200:2000, clipped to the checked band).") var align: FrequencyBand?
    @Option(help: "Apply this stored profile (name/id) or .mpprofile file to the measurement first.") var profile: String?
    @Option(help: "Which profile channel to apply: left | right.") var channel: AudioChannel = .left
    @Option(help: "The measurement was taken with this profile (name/id/.mpprofile) live: add back its preamp before checking levels.")
    var compensatePreamp: String?
    @Flag(help: "Check the whole requested band even where the measurement's quality report says the SNR is too low.")
    var ignoreUsableRange = false

    func validate() throws {
        guard tolerance > 0 else { throw ValidationError("--tolerance must be > 0 dB") }
        if let r = rmsTolerance, r <= 0 { throw ValidationError("--rms-tolerance must be > 0 dB") }
    }

    struct Band: Encodable {
        var centerFrequency: Double
        var rmsDB: Double
        var maxAbsDB: Double
        var meanDB: Double
        /// False only for an assessed band out of tolerance (a not-assessed band never fails).
        var pass: Bool
        /// False when the octave lies outside the checked (usable) range.
        var assessed: Bool = true
        /// "pass", "fail" or "not-assessed".
        var status: String = "pass"
    }

    /// How the checked band was narrowed to the measurement's usable range.
    struct UsableClamp: Encodable, Equatable {
        var requestedMin: Double
        var requestedMax: Double
        var usableMin: Double
        var usableMax: Double
        var checkedMin: Double
        var checkedMax: Double
    }

    struct Output: Encodable {
        var pass: Bool
        var target: String
        var bandMin: Double
        var bandMax: Double
        var toleranceDB: Double
        var rmsToleranceDB: Double?
        var targetOffsetDB: Double
        var rmsDB: Double
        var maxAbsDB: Double
        var maxAbsFrequency: Double
        var bands: [Band]
        var appliedProfile: String?
        var preampCompensation: PreampCompensation?
        var usableRangeClamp: UsableClamp?
        /// Octave centres outside the checked range (listed, not judged).
        var notAssessedBands: [Double] = []
    }

    /// Pure comparison used by the command (and tests).
    /// `usable` (the measurement's usable range, nil = no clamp) narrows the judged band; octaves outside
    /// it are reported as not assessed.
    static func compare(response: FrequencyResponse, target: FrequencyResponse, band requested: FrequencyBand?,
                        align: FrequencyBand?, smoothing: FitSmoothing, tolerance: Double,
                        rmsTolerance: Double?, usable: ClosedRange<Double>? = nil) throws -> (Output, FrequencyResponse) {
        guard let range = response.range else { throw CLIError.failure("Empty measurement") }
        let req = requested?.range ?? 20...20_000
        let fullLo = max(req.lowerBound, range.lowerBound), fullHi = min(req.upperBound, range.upperBound)
        guard fullHi > fullLo * 1.01 else { throw CLIError.usage("The band does not overlap the measurement (\(Fmt.hz(range.lowerBound))–\(Fmt.hz(range.upperBound)) Hz)") }
        var lo = fullLo, hi = fullHi
        var clamp: UsableClamp?
        if let u = usable {
            let cLo = max(lo, u.lowerBound), cHi = min(hi, u.upperBound)
            guard cHi > cLo * 1.01 else {
                throw CLIError.failure("The measurement's usable range \(Fmt.hz(u.lowerBound))–\(Fmt.hz(u.upperBound)) Hz does not overlap "
                                       + "the band \(Fmt.hz(fullLo))–\(Fmt.hz(fullHi)) Hz; pass --ignore-usable-range to check it anyway",
                                       code: "unusable-measurement")
            }
            if cLo != lo || cHi != hi {
                clamp = UsableClamp(requestedMin: fullLo, requestedMax: fullHi, usableMin: u.lowerBound, usableMax: u.upperBound,
                                    checkedMin: cLo, checkedMax: cHi)
                lo = cLo; hi = cHi
            }
        }
        let smoothed = response.smoothed(smoothing.smoothing)
        let t = target.resampled(to: smoothed.frequencies, extrapolation: .hold) ?? target
        var aLo = max(align?.low ?? 200, lo), aHi = min(align?.high ?? 2000, hi)
        if aHi <= aLo * 1.01 { aLo = lo; aHi = hi }
        let offset = (smoothed.meanLevel(in: aLo...aHi) ?? 0) - (t.meanLevel(in: aLo...aHi) ?? 0)
        let aligned = t.offset(by: offset)
        let stats = ErrorStats.compute(response: smoothed, target: aligned, band: lo...hi)
        var bands = stats.octaveBands.map { b -> Band in
            let ok = b.maxAbsDB <= tolerance && (rmsTolerance.map { b.rmsDB <= $0 } ?? true)
            return Band(centerFrequency: b.centerFrequency, rmsDB: b.rmsDB, maxAbsDB: b.maxAbsDB, meanDB: b.meanDB,
                        pass: ok, assessed: true, status: ok ? "pass" : "fail")
        }
        var notAssessed: [Double] = []
        if clamp != nil {
            // Octaves of the requested band that the clamp left out: listed, never failed.
            let full = ErrorStats.compute(response: smoothed, target: aligned, band: fullLo...fullHi)
            let judged = Set(bands.map(\.centerFrequency))
            for b in full.octaveBands where !judged.contains(b.centerFrequency) {
                notAssessed.append(b.centerFrequency)
                bands.append(Band(centerFrequency: b.centerFrequency, rmsDB: b.rmsDB, maxAbsDB: b.maxAbsDB, meanDB: b.meanDB,
                                  pass: true, assessed: false, status: "not-assessed"))
            }
            bands.sort { $0.centerFrequency < $1.centerFrequency }
        }
        let assessed = bands.filter(\.assessed)
        var out = Output(pass: !assessed.isEmpty && assessed.allSatisfy(\.pass), target: "", bandMin: lo, bandMax: hi,
                         toleranceDB: tolerance, rmsToleranceDB: rmsTolerance, targetOffsetDB: offset,
                         rmsDB: stats.rmsDB, maxAbsDB: stats.maxAbsDB, maxAbsFrequency: stats.maxAbsFrequency,
                         bands: bands, appliedProfile: nil, preampCompensation: nil)
        out.usableRangeClamp = clamp
        out.notAssessedBands = notAssessed
        return (out, aligned)
    }

    func execute(_ io: CommandIO) throws {
        let ctx = context
        let doc = try MeasurementDocument.load(measurement)
        let curve = try ctx.targets.resolve(target)
        var response = doc.response
        var applied: String?
        var compensation: PreampCompensation?
        if let ref = compensatePreamp {
            let p = try ProfileSupport.resolveOrLoad(ref, in: ctx.profileStore)
            let pre = p.eq(for: channel).preampDB
            compensation = PreampCompensation(profile: "\(p.name) (\(p.id.uuidString))", preampDB: pre,
                                              responseOffsetDB: -pre, sweepBoostDB: nil)
            if doc.preampCompensation != nil {
                io.warn("the measurement already has preamp compensation applied (\(doc.preampCompensation!.profile)); compensating again")
            }
            response = response.offset(by: -pre)
        }
        if let profile {
            let p = try ProfileSupport.resolveOrLoad(profile, in: ctx.profileStore)
            let eq = p.eq(for: channel)
            let corr = FilterCascade.response(filters: eq.filters, frequencies: response.frequencies, sampleRate: 48_000)
            response = FrequencyResponse(frequencies: response.frequencies,
                                         magnitudeDB: zip(response.magnitudeDB, corr.magnitudeDB).map(+))
            applied = "\(p.name) (\(p.id.uuidString), \(channel.rawValue))"
        }
        let usable = ignoreUsableRange ? nil : doc.quality?.usableClosedRange
        var (out, _) = try Self.compare(response: response, target: curve.response(on: response.frequencies),
                                        band: band, align: align, smoothing: smoothing.value,
                                        tolerance: tolerance, rmsTolerance: rmsTolerance, usable: usable)
        if let c = out.usableRangeClamp {
            io.note("Checked band clamped to the measurement's usable range: \(Fmt.hz(c.requestedMin))–\(Fmt.hz(c.requestedMax)) Hz → "
                    + "\(Fmt.hz(c.checkedMin))–\(Fmt.hz(c.checkedMax)) Hz (usable \(Fmt.hz(c.usableMin))–\(Fmt.hz(c.usableMax)) Hz; "
                    + "--ignore-usable-range to check the full band)")
        } else if ignoreUsableRange, let u = doc.quality?.usableClosedRange, u.lowerBound > out.bandMin || u.upperBound < out.bandMax {
            io.warn("checking \(Fmt.hz(out.bandMin))–\(Fmt.hz(out.bandMax)) Hz although only \(Fmt.hz(u.lowerBound))–\(Fmt.hz(u.upperBound)) Hz is usable")
        }
        out.target = curve.id
        out.appliedProfile = applied
        out.preampCompensation = compensation
        try io.emit(out) {
            var lines = ["Verify against \(curve.displayName) [\(curve.id)], \(Fmt.hz(out.bandMin))–\(Fmt.hz(out.bandMax)) Hz, "
                         + "tolerance ±\(Fmt.num(tolerance, 1)) dB" + (rmsTolerance.map { ", RMS ≤ \(Fmt.num($0, 1)) dB" } ?? "")]
            if let applied { lines.append("Applied profile: \(applied)") }
            if let c = compensation {
                lines.append("Preamp compensated: \(Fmt.db(c.preampDB, 2)) dB of \(c.profile) (response +\(Fmt.num(c.responseOffsetDB, 2)) dB); "
                             + "level vs target \(Fmt.db(out.targetOffsetDB, 2)) dB")
            }
            lines.append(Fmt.table(["OCTAVE", "RMS dB", "MAX dB", "MEAN dB", "RESULT"], out.bands.map {
                $0.assessed
                    ? [Fmt.hz($0.centerFrequency), Fmt.num($0.rmsDB), Fmt.num($0.maxAbsDB), Fmt.db($0.meanDB, 2), $0.pass ? "pass" : "FAIL"]
                    : [Fmt.hz($0.centerFrequency), "-", "-", "-", "not assessed (outside usable range)"]
            }))
            lines.append("Overall: RMS \(Fmt.num(out.rmsDB)) dB, max \(Fmt.num(out.maxAbsDB)) dB at \(Fmt.hz(out.maxAbsFrequency)) Hz → "
                         + (out.pass ? "PASS" : "FAIL"))
            return lines.joined(separator: "\n")
        }
        if !out.pass { throw ExitCode(MPCalExit.verificationFailed) }
    }
}

extension AudioChannel: ExpressibleByArgument {}
