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

        --compensate-preamp <profile> is for measurements taken with that profile live (e.g. \
        re-measured through the correction engine): its preamp lowered the measured level, so \
        −preamp dB is added back before levels are checked (reported as targetOffsetDB). It does \
        not apply the profile's filters (that is --profile).
        """)

    @OptionGroup var global: GlobalOptions
    @Option(help: "Measurement JSON (or a response table file).") var measurement: String
    @Option(help: "Target id or target file.") var target: String
    @Option(help: "Band to check, lo:hi in Hz (default: the measurement's range within 20:20000).") var band: FrequencyBand?
    @Option(help: "Allowed maximum deviation per octave band, dB.") var tolerance: Double = 3
    @Option(help: "Allowed RMS deviation per octave band, dB (optional).") var rmsTolerance: Double?
    @Option(help: "Smoothing before comparing: N (1/N octave), variable, none.") var smoothing: SmoothingArgument = .init(.fractionalOctave(6))
    @Option(help: "Level-alignment band, lo:hi (default 200:2000, clipped to the checked band).") var align: FrequencyBand?
    @Option(help: "Apply this stored profile (name/id) or .mpprofile file to the measurement first.") var profile: String?
    @Option(help: "Which profile channel to apply: left | right.") var channel: AudioChannel = .left
    @Option(help: "The measurement was taken with this profile (name/id/.mpprofile) live: add back its preamp before checking levels.")
    var compensatePreamp: String?

    func validate() throws {
        guard tolerance > 0 else { throw ValidationError("--tolerance must be > 0 dB") }
        if let r = rmsTolerance, r <= 0 { throw ValidationError("--rms-tolerance must be > 0 dB") }
    }

    struct Band: Encodable {
        var centerFrequency: Double
        var rmsDB: Double
        var maxAbsDB: Double
        var meanDB: Double
        var pass: Bool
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
    }

    /// Pure comparison used by the command (and tests).
    static func compare(response: FrequencyResponse, target: FrequencyResponse, band requested: FrequencyBand?,
                        align: FrequencyBand?, smoothing: FitSmoothing, tolerance: Double,
                        rmsTolerance: Double?) throws -> (Output, FrequencyResponse) {
        guard let range = response.range else { throw CLIError.failure("Empty measurement") }
        let req = requested?.range ?? 20...20_000
        let lo = max(req.lowerBound, range.lowerBound), hi = min(req.upperBound, range.upperBound)
        guard hi > lo * 1.01 else { throw CLIError.usage("The band does not overlap the measurement (\(Fmt.hz(range.lowerBound))–\(Fmt.hz(range.upperBound)) Hz)") }
        let smoothed = response.smoothed(smoothing.smoothing)
        let t = target.resampled(to: smoothed.frequencies, extrapolation: .hold) ?? target
        var aLo = max(align?.low ?? 200, lo), aHi = min(align?.high ?? 2000, hi)
        if aHi <= aLo * 1.01 { aLo = lo; aHi = hi }
        let offset = (smoothed.meanLevel(in: aLo...aHi) ?? 0) - (t.meanLevel(in: aLo...aHi) ?? 0)
        let aligned = t.offset(by: offset)
        let stats = ErrorStats.compute(response: smoothed, target: aligned, band: lo...hi)
        let bands = stats.octaveBands.map { b in
            Band(centerFrequency: b.centerFrequency, rmsDB: b.rmsDB, maxAbsDB: b.maxAbsDB, meanDB: b.meanDB,
                 pass: b.maxAbsDB <= tolerance && (rmsTolerance.map { b.rmsDB <= $0 } ?? true))
        }
        let out = Output(pass: !bands.isEmpty && bands.allSatisfy(\.pass), target: "", bandMin: lo, bandMax: hi,
                         toleranceDB: tolerance, rmsToleranceDB: rmsTolerance, targetOffsetDB: offset,
                         rmsDB: stats.rmsDB, maxAbsDB: stats.maxAbsDB, maxAbsFrequency: stats.maxAbsFrequency,
                         bands: bands, appliedProfile: nil, preampCompensation: nil)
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
        var (out, _) = try Self.compare(response: response, target: curve.response(on: response.frequencies),
                                        band: band, align: align, smoothing: smoothing.value,
                                        tolerance: tolerance, rmsTolerance: rmsTolerance)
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
                [Fmt.hz($0.centerFrequency), Fmt.num($0.rmsDB), Fmt.num($0.maxAbsDB), Fmt.db($0.meanDB, 2), $0.pass ? "pass" : "FAIL"]
            }))
            lines.append("Overall: RMS \(Fmt.num(out.rmsDB)) dB, max \(Fmt.num(out.maxAbsDB)) dB at \(Fmt.hz(out.maxAbsFrequency)) Hz → "
                         + (out.pass ? "PASS" : "FAIL"))
            return lines.joined(separator: "\n")
        }
        if !out.pass { throw ExitCode(MPCalExit.verificationFailed) }
    }
}

extension AudioChannel: ExpressibleByArgument {}
