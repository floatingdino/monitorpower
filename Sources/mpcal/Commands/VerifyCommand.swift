import ArgumentParser
import Foundation
import MPCore
import MPCurves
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

        Honest scoring (T32): regions the fitter deliberately leaves alone (the speaker's roll-off, \
        narrow room nulls, parts outside the correction band, and (T51) spans its boost limits left \
        below the target) are not judged. Octaves at least a third correctable are judged on their \
        correctable part; the others are listed as "left alone by design" (or "left short by design") \
        with the reason and never fail. --regions auto (default) takes the regions from the fit of \
        --profile's (or --compensate-preamp's) stored measurement; room, headphone or generic detect \
        them on the given measurement with that preset (without a fit, so no boost-limited spans); \
        none judges every octave.
        """)

    enum RegionSource: String, ExpressibleByArgument, CaseIterable { case auto, none, room, headphone, generic }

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
    @Option(help: "Regions left alone by design, not judged: auto (from the profile's fit), none, room, headphone, generic (detected on the measurement).")
    var regions: RegionSource = .auto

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
        /// "pass", "fail", "not-assessed" or "left-alone".
        var status: String = "pass"
        /// T32: true when the octave lies (mostly) in a region the fitter leaves alone by design: listed, never failed.
        var leftAlone: Bool = false
        /// Why it was left alone (machine-readable) and the one-line explanation.
        var leftAloneReason: FitRegion.Reason? = nil
        var leftAloneExplanation: String? = nil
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
        /// T32: regions left alone by design (not judged) and where they came from.
        var regions: [FitRegion] = []
        var regionsSource: String? = nil
        /// T32: error over the correctable band only (checked band minus `regions`).
        var correctable: ErrorStats? = nil
        /// T32: octave centres left alone by design (listed, not judged).
        var leftAloneBands: [Double] = []
        /// T32: plain-language verdict.
        var summary: String = ""
    }

    /// Pure comparison used by the command (and tests).
    /// `usable` (the measurement's usable range, nil = no clamp) narrows the judged band; octaves outside
    /// it are reported as not assessed.
    static func compare(response: FrequencyResponse, target: FrequencyResponse, band requested: FrequencyBand?,
                        align: FrequencyBand?, smoothing: FitSmoothing, tolerance: Double,
                        rmsTolerance: Double?, usable: ClosedRange<Double>? = nil,
                        regions: [FitRegion] = []) throws -> (Output, FrequencyResponse) {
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
        let correctable = ErrorStats.compute(response: smoothed, target: aligned, band: lo...hi, excluding: regions)
        var bands = stats.octaveBands.map { full -> Band in
            var b = full
            if let c = correctable.octaveBands.first(where: { $0.centerFrequency == full.centerFrequency }) {
                b = c
            } else {
                let oLo = max(full.centerFrequency / 2.0.squareRoot(), lo), oHi = min(full.centerFrequency * 2.0.squareRoot(), hi)
                if let r = FitRegion.dominant(in: oLo...oHi, among: regions) {
                    return Band(centerFrequency: b.centerFrequency, rmsDB: b.rmsDB, maxAbsDB: b.maxAbsDB, meanDB: b.meanDB,
                                pass: true, assessed: true, status: "left-alone", leftAlone: true,
                                leftAloneReason: r.reason, leftAloneExplanation: r.explanation)
                }
            }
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
        let assessed = bands.filter { $0.assessed && !$0.leftAlone }
        var out = Output(pass: !assessed.isEmpty && assessed.allSatisfy(\.pass), target: "", bandMin: lo, bandMax: hi,
                         toleranceDB: tolerance, rmsToleranceDB: rmsTolerance, targetOffsetDB: offset,
                         rmsDB: stats.rmsDB, maxAbsDB: stats.maxAbsDB, maxAbsFrequency: stats.maxAbsFrequency,
                         bands: bands, appliedProfile: nil, preampCompensation: nil)
        out.usableRangeClamp = clamp
        out.notAssessedBands = notAssessed
        out.regions = regions
        out.correctable = correctable
        out.leftAloneBands = bands.filter(\.leftAlone).map(\.centerFrequency)
        out.summary = summary(out)
        return (out, aligned)
    }

    /// Plain-language verdict (pure): what passed or failed, and what was left alone and why.
    static func summary(_ out: Output) -> String {
        let tol = Fmt.num(out.toleranceDB, 1)
        let failed = out.bands.filter { $0.assessed && !$0.leftAlone && !$0.pass }.map(\.centerFrequency)
        var s = failed.isEmpty
            ? "Pass: within ±\(tol) dB of the target in every \(out.regions.isEmpty ? "assessed" : "corrected") octave"
            : "Fail: \(failed.map(FitRegion.hz).joined(separator: ", ")) deviate\(failed.count == 1 ? "s" : "") more than ±\(tol) dB"
        var seen = Set<String>()
        let alone = out.bands.filter(\.leftAlone).compactMap { b -> String? in
            guard let r = out.regions.first(where: { $0.reason == b.leftAloneReason && $0.explanation == b.leftAloneExplanation }) else { return nil }
            let key = "\(r.reason.rawValue)\(r.lowHz)"
            guard seen.insert(key).inserted else { return nil }
            return "\(r.label) (\(r.shortReason))"
        }
        if !alone.isEmpty { s += "; left alone by design: " + alone.joined(separator: ", ") }
        if !out.notAssessedBands.isEmpty { s += "; \(out.notAssessedBands.count) octave(s) too noisy to assess" }
        return s + "."
    }

    /// The regions to leave out of the verdict (T32) and where they came from.
    func resolveRegions(raw: FrequencyResponse, usable: ClosedRange<Double>?, curve: TargetCurve,
                        profiles: [Profile]) throws -> (regions: [FitRegion], source: String?) {
        switch regions {
        case .none:
            return ([], nil)
        case .room, .headphone, .generic:
            guard var cfg = FitConfig.preset(named: regions.rawValue) else { return ([], nil) }
            if let u = usable { cfg = cfg.restricted(to: u) }
            return (PEQFitter.regions(measurement: raw, config: cfg), "detected on the measurement (\(regions.rawValue) preset)")
        case .auto:
            for p in profiles {
                guard let plan = try? p.refitPlan(), plan.basis != .filterResponse else { continue }
                let settings = try RetargetSupport.settings(for: plan.recipe)
                let o = try CalibrationFit.run(settings, left: plan.left, right: plan.right, target: { curve.response(on: $0) })
                let f = channel == .right ? o.right : o.left
                return (f.leftAloneRegions, "the fit of profile \"\(p.name)\" (\(channel.rawValue))")
            }
            return ([], nil)
        }
    }

    func execute(_ io: CommandIO) throws {
        let ctx = context
        let doc = try MeasurementDocument.load(measurement)
        let curve = try ctx.targets.resolve(target)
        var response = doc.response
        var applied: String?
        var compensation: PreampCompensation?
        var profiles: [Profile] = []
        let raw = doc.response
        if let ref = compensatePreamp {
            let p = try ProfileSupport.resolveOrLoad(ref, in: ctx.profileStore)
            profiles.append(p)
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
            profiles.insert(p, at: 0)
            let eq = p.eq(for: channel)
            let corr = FilterCascade.response(filters: eq.filters, frequencies: response.frequencies, sampleRate: 48_000)
            response = FrequencyResponse(frequencies: response.frequencies,
                                         magnitudeDB: zip(response.magnitudeDB, corr.magnitudeDB).map(+))
            applied = "\(p.name) (\(p.id.uuidString), \(channel.rawValue))"
        }
        let usable = ignoreUsableRange ? nil : doc.quality?.usableClosedRange
        let left = try resolveRegions(raw: raw, usable: usable, curve: curve, profiles: profiles)
        var (out, _) = try Self.compare(response: response, target: curve.response(on: response.frequencies),
                                        band: band, align: align, smoothing: smoothing.value,
                                        tolerance: tolerance, rmsTolerance: rmsTolerance, usable: usable,
                                        regions: left.regions)
        out.regionsSource = left.source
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
            lines.append(Fmt.table(["OCTAVE", "RMS dB", "MAX dB", "MEAN dB", "RESULT"], out.bands.map { b -> [String] in
                if !b.assessed { return [Fmt.hz(b.centerFrequency), "-", "-", "-", "not assessed (outside usable range)"] }
                if b.leftAlone {
                    let r = out.regions.first { $0.reason == b.leftAloneReason && $0.explanation == b.leftAloneExplanation }
                        ?? out.regions.first { $0.reason == b.leftAloneReason }
                    let why = r?.shortReason ?? b.leftAloneReason?.rawValue ?? ""
                    return [Fmt.hz(b.centerFrequency), "-", "-", "-", "\(r?.verdictPhrase ?? "left alone by design") (\(why))"]
                }
                return [Fmt.hz(b.centerFrequency), Fmt.num(b.rmsDB), Fmt.num(b.maxAbsDB), Fmt.db(b.meanDB, 2), b.pass ? "pass" : "FAIL"]
            }))
            if !out.regions.isEmpty {
                lines.append("Left alone by design (from \(out.regionsSource ?? "the fit")):")
                for r in out.regions { lines.append("  \(Fmt.hz(r.lowHz))–\(Fmt.hz(r.highHz)) Hz [\(r.reason.rawValue)]: \(r.explanation)") }
                if let c = out.correctable {
                    lines.append("Correctable band: RMS \(Fmt.num(c.rmsDB)) dB, max \(Fmt.num(c.maxAbsDB)) dB at \(Fmt.hz(c.maxAbsFrequency)) Hz")
                }
            }
            lines.append("Overall: RMS \(Fmt.num(out.rmsDB)) dB, max \(Fmt.num(out.maxAbsDB)) dB at \(Fmt.hz(out.maxAbsFrequency)) Hz"
                         + (out.regions.isEmpty ? "" : " (full band)") + " → " + (out.pass ? "PASS" : "FAIL"))
            lines.append("Summary: \(out.summary)")
            return lines.joined(separator: "\n")
        }
        if !out.pass { throw ExitCode(MPCalExit.verificationFailed) }
    }
}

extension AudioChannel: ExpressibleByArgument {}
