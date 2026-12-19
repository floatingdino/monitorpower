import ArgumentParser
import Foundation
import RTCore
import RTCurves
import RTFit
import RTProfile

/// Fit smoothing argument: `N` (1/N octave), `variable` or `none`.
struct SmoothingArgument: ExpressibleByArgument, Equatable {
    var value: FitSmoothing
    init(_ v: FitSmoothing) { value = v }
    /// How a default is shown in `--help` (the value you would type: `6`, `variable`, `none`).
    var defaultValueDescription: String {
        switch value {
        case .none: return "none"
        case .variable: return "variable"
        case .fractionalOctave(let n): return "\(n) (1/\(n) octave)"
        }
    }
    init?(argument: String) {
        switch argument.lowercased() {
        case "none", "0": value = .none
        case "variable", "var": value = .variable
        default:
            guard let n = Int(argument), n > 0, n <= 96 else { return nil }
            value = .fractionalOctave(n)
        }
    }
}

struct FitCommand: CalCommand {
    static let configuration = CommandConfiguration(
        commandName: "fit",
        abstract: "Fit parametric EQ that moves a measurement towards a target.",
        discussion: """
        Presets: room (loudspeakers: cut-biased, ≤ +3 dB boosts, gentle-only above a 300 Hz \
        transition, nulls and roll-offs never boosted) and headphone (peaking + shelves, ±12 dB, \
        20 Hz–16 kHz). Default: headphone for headphone targets, room otherwise. Individual options \
        override the preset. Prints filters, preamp, before/after error and warnings, the regions \
        left alone by design (roll-off, room nulls, outside the band, spans the boost limits left \
        short) with the error over the correctable band only, and a plain summary of the change.

        --save-profile stores a profile (with snapshots of the target and the measurement) in the \
        store; --export fmt:path (repeatable; eqapo, rew, camilladsp, rtprofile, fir-wav) writes \
        files directly. The measurement may also be a REW/AutoEq/CSV response table.

        The correction band is clamped to the measurement's usable range (where its effective SNR \
        is high enough, from the quality report; a note is printed when this narrows --fmin/--fmax) \
        so noise is never "corrected". --ignore-usable-range fits the full band anyway.

        Left/right: --measurement-left and --measurement-right (instead of --measurement) fit each \
        speaker on its own measurement and save one profile with per-channel EQ; --link averages \
        both and fits one linked correction instead. Either way the channels are level-matched in \
        --level-match-band (default 300:3000 Hz; --no-level-match to skip), the measured difference \
        is reported, and the preamps share one headroom figure so neither channel can clip. The \
        band is clamped to the intersection of both usable ranges.

        --phase also fits the opt-in phase correction (off unless asked for): the low-frequency excess phase \
        (20–500 Hz) that at least three sweep positions of a speaker agree on, as an all-pass FIR. It adds \
        latency (reported; at most 20 ms) and is stored in the profile; only .rtprofile and fir-wav exports \
        carry it. Pass the output of `average` so the positions it was made from can be read. When the \
        measurements cannot support it (one position, moving-mic or imported data, positions that disagree, \
        nothing worth correcting, more latency than allowed) the reason is printed and the EQ is fitted without it.
        """)

    enum Preset: String, ExpressibleByArgument, CaseIterable { case room, headphone, generic }

    @OptionGroup var global: GlobalOptions
    @Option(help: "Measurement JSON (or a response table file). Required unless --measurement-left/--measurement-right are given.")
    var measurement: String?
    @Option(help: "Left speaker's measurement (with --measurement-right): per-channel fit.") var measurementLeft: String?
    @Option(help: "Right speaker's measurement (with --measurement-left): per-channel fit.") var measurementRight: String?
    @Flag(help: "With --measurement-left/-right: average both and fit one linked correction instead of one per channel.")
    var link = false
    @Flag(help: "With --measurement-left/-right: don't level-match the channels.") var noLevelMatch = false
    @Option(help: "Band whose mean level is matched between left and right, lo:hi Hz.")
    var levelMatchBand: FrequencyBand = FrequencyBand(low: 300, high: 3000)
    @Option(help: "Target id (see `targets list`) or a target file.") var target: String
    @Option(help: "room | headphone | generic (default: from the target's category).") var preset: Preset?
    @Option(help: "Maximum number of filters.") var maxFilters: Int?
    @Option(help: "Maximum boost per filter, dB.") var maxBoost: Double?
    @Option(help: "Maximum cut per filter, dB (positive).") var maxCut: Double?
    @Option(help: "Lower edge of the correction band, Hz.") var fmin: Double?
    @Option(help: "Upper edge of the correction band, Hz.") var fmax: Double?
    @Option(help: "Minimum Q.") var minQ: Double?
    @Option(help: "Maximum Q.") var maxQ: Double?
    @Flag(inversion: .prefixedNo, help: "Let the fit use one broad tilt filter (pivot + total dB; off in every preset).")
    var tilt: Bool?
    @Option(help: "Measurement smoothing before fitting: N (1/N octave), variable, none.") var smoothing: SmoothingArgument?
    @Option(help: "Transition (Schroeder) frequency in Hz for the room preset, or 'none' to disable its limits.")
    var transition: String?
    @Option(help: "Sample rate the filters are designed for, Hz.") var sampleRate: Double = 48_000
    @Option(help: "Profile name (default: \"<target> fit\").") var name: String?
    @Option(help: "Profile kind: speakers, headphones, other (default from preset).") var kind: Profile.Kind?
    @Flag(help: "Save the result as a profile in the store.") var saveProfile = false
    @Option(help: "Write the result as <format>:<path> (eqapo, rew, camilladsp, rtprofile, fir-wav). Repeatable.")
    var export: [ExportSpec] = []
    @Option(help: "FIR length in taps for fir-wav exports.") var firLength: Int = 32_768
    @Flag(help: "Fit the full band even where the measurement's quality report says the SNR is too low.")
    var ignoreUsableRange = false
    @Flag(help: "Also fit the opt-in phase correction (low-frequency excess phase; adds latency). Needs ≥ 3 sweep positions per speaker: pass an `average` output.")
    var phase = false

    /// True for the left/right path.
    var isStereo: Bool { measurementLeft != nil || measurementRight != nil }

    func validate() throws {
        if isStereo {
            guard measurementLeft != nil, measurementRight != nil else {
                throw ValidationError("--measurement-left and --measurement-right go together")
            }
            guard measurement == nil else {
                throw ValidationError("Use either --measurement or --measurement-left/--measurement-right, not both")
            }
        } else {
            guard measurement != nil else { throw ValidationError("Missing expected argument '--measurement <measurement>'") }
            if link || noLevelMatch { throw ValidationError("--link and --no-level-match need --measurement-left/--measurement-right") }
        }
        if let m = maxFilters, !(1...64).contains(m) { throw ValidationError("--max-filters must be 1…64") }
        if let b = maxBoost, !(0...24).contains(b) { throw ValidationError("--max-boost must be 0…24 dB") }
        if let c = maxCut, !(0...40).contains(c) { throw ValidationError("--max-cut must be 0…40 dB (a positive magnitude)") }
        if let a = fmin, a <= 0 { throw ValidationError("--fmin must be > 0") }
        if let a = fmin, let b = fmax, b <= a { throw ValidationError("--fmax must be above --fmin") }
        if let a = minQ, a <= 0 { throw ValidationError("--min-q must be > 0") }
        if let a = minQ, let b = maxQ, b < a { throw ValidationError("--max-q must be ≥ --min-q") }
        if let t = transition, t.lowercased() != "none", (Double(t) ?? 0) <= 0 {
            throw ValidationError("--transition must be a frequency in Hz or 'none'")
        }
        guard sampleRate >= 8000, sampleRate <= 384_000 else { throw ValidationError("--sample-rate must be 8000…384000") }
        guard (64...1_048_576).contains(firLength) else { throw ValidationError("--fir-length must be 64…1048576") }
    }

    /// Preset implied by the options and target category.
    func effectivePreset(for target: TargetCurve) -> Preset {
        if let preset { return preset }
        switch target.category {
        case .headphoneOverEar, .headphoneInEar: return .headphone
        default: return .room
        }
    }

    /// The FitConfig after applying preset and overrides.
    func fitConfig(preset: Preset) -> FitConfig {
        var c: FitConfig
        switch preset {
        case .room: c = .room
        case .headphone: c = .headphone
        case .generic: c = FitConfig()
        }
        if let v = maxFilters { c.maxFilters = v }
        if let v = maxBoost { c.maxBoostDB = v }
        if let v = maxCut { c.maxCutDB = v }
        if let v = fmin { c.fmin = v }
        if let v = fmax { c.fmax = v }
        if let v = minQ { c.minQ = v }
        if let v = maxQ { c.maxQ = v }
        if let t = tilt {
            c.allowedKinds.removeAll { $0 == .tilt }
            if t { c.allowedKinds.append(.tilt) }
        }
        if let v = smoothing { c.smoothing = v.value }
        if let t = transition {
            if t.lowercased() == "none" { c.transition = nil } else if let f = Double(t) {
                if c.transition != nil { c.transition!.frequency = f } else { c.transition = TransitionLimits(frequency: f) }
            }
        }
        if c.fmax > sampleRate / 2 { c.fmax = sampleRate / 2 * 0.95 }
        c.sampleRate = sampleRate
        return c
    }

    /// How the fit band was narrowed to the measurement's usable range.
    struct BandClamp: Encodable, Equatable {
        var requestedMin: Double
        var requestedMax: Double
        var usableMin: Double
        var usableMax: Double
        var fittedMin: Double
        var fittedMax: Double
    }

    /// Narrows `config.fmin/fmax` to `usable` (existing FitConfig fields only). Returns the clamp
    /// when the band changed, nil otherwise. Throws when the two do not overlap.
    static func clamp(_ config: inout FitConfig, to usable: ClosedRange<Double>) throws -> BandClamp? {
        let lo = max(config.fmin, usable.lowerBound), hi = min(config.fmax, usable.upperBound)
        guard hi > lo * 1.05 else {
            throw CLIError.failure("The measurement's usable range \(Fmt.hz(usable.lowerBound))–\(Fmt.hz(usable.upperBound)) Hz "
                                   + "does not overlap the fit band \(Fmt.hz(config.fmin))–\(Fmt.hz(config.fmax)) Hz; "
                                   + "re-measure (longer sweep, less noise) or pass --ignore-usable-range",
                                   code: "unusable-measurement")
        }
        guard lo != config.fmin || hi != config.fmax else { return nil }
        let c = BandClamp(requestedMin: config.fmin, requestedMax: config.fmax, usableMin: usable.lowerBound,
                          usableMax: usable.upperBound, fittedMin: lo, fittedMax: hi)
        config.fmin = lo
        config.fmax = hi
        return c
    }

    struct Output: Encodable {
        var target: String
        var preset: String
        var config: FitConfig
        var usableRangeClamp: BandClamp?
        var filters: [PEQFilter]
        var preampDB: Double
        var maxCascadeGainDB: Double
        var bandMin: Double
        var bandMax: Double
        var targetOffsetDB: Double
        var before: ErrorStats
        var after: ErrorStats
        var warnings: [String]
        var profileID: UUID?
        var exports: [String]
        /// Left/right details (per-channel path only).
        var stereo: StereoOutput?
        /// T32: regions the fitter left alone by design (left channel on the left/right path).
        var regions: [FitRegion] = []
        /// T32: `before`/`after` over the correctable band only (band minus `regions`).
        var correctableBefore: ErrorStats? = nil
        var correctableAfter: ErrorStats? = nil
        /// T32: plain-language change summary.
        var summary: ChangeSummary? = nil
        /// T80: present only with --phase.
        var phase: PhaseSupport.Output? = nil
    }

    /// Per-channel result of the left/right path.
    struct ChannelOutput: Encodable {
        var channel: String
        var measurement: String
        var filters: [PEQFilter]
        var preampDB: Double
        var fitPreampDB: Double
        var levelTrimDB: Double
        var bandMin: Double
        var bandMax: Double
        var before: ErrorStats
        var after: ErrorStats
        var regions: [FitRegion] = []
        var correctableBefore: ErrorStats? = nil
        var correctableAfter: ErrorStats? = nil
        var summary: ChangeSummary? = nil
    }

    struct StereoOutput: Encodable {
        var mode: String
        var linked: Bool
        var levelMatch: Bool
        var levelMatchBandMin: Double
        var levelMatchBandMax: Double
        /// Mean level left − right over the level-match band, as measured, dB.
        var measuredLevelDifferenceDB: Double
        /// After correction, before the trim, dB.
        var correctedLevelDifferenceDB: Double
        var sharedHeadroomDB: Double
        var left: ChannelOutput
        var right: ChannelOutput
    }

    /// Runs the fit and builds the (unsaved) profile.
    /// The profile stores the raw measurement and the fit recipe (T28), so it can be retargeted without refitting by hand.
    static func fit(measurement doc: MeasurementDocument, target: TargetCurve, config: FitConfig,
                    profileName: String, kind: Profile.Kind, preset: String? = nil,
                    usableRange: ClosedRange<Double>? = nil) -> (FitResult, Profile) {
        let freqs = doc.response.frequencies
        let targetResponse = target.response(on: freqs)
        // The same function `profile retarget` runs, so a retarget of the saved measurement equals this fit.
        let settings = CalibrationFit.Settings(mode: .single, config: config)
        // T48: a custom target's correction limit narrows the band of this run only (the recipe keeps the full band).
        let runSettings = RetargetSupport.limited(settings, to: target.correctionLimit) ?? settings
        let result = (try? CalibrationFit.run(runSettings, left: doc.response, right: nil, target: { target.response(on: $0) }))?.left
            ?? PEQFitter.fit(measurement: doc.response, target: targetResponse, config: runSettings.config)
        let snapshot = MeasurementSnapshot(label: doc.label ?? doc.source, date: doc.createdAt,
                                           raw: doc.response, predictedCorrected: result.predicted)
        let profile = Profile(name: profileName, kind: kind, filters: result.filters, preampDB: result.preampDB,
                              targetID: target.id, targetCurve: targetResponse, measurements: [snapshot],
                              notes: "Fitted to \(target.displayName) over \(Fmt.hz(result.bandMin))–\(Fmt.hz(result.bandMax)) Hz; "
                                + "RMS error \(Fmt.num(result.before.rmsDB, 2)) → \(Fmt.num(result.after.rmsDB, 2)) dB.",
                              source: .measured,
                              fitRecipe: RetargetSupport.recipe(settings: settings, preset: preset, usableRange: usableRange,
                                                                measurementIDs: [snapshot.id]))
        var p = profile
        p.stashActiveFit(name: target.displayName, now: doc.createdAt)
        return (result, p)
    }

    /// Builds the per-channel profile from a stereo fit.
    static func stereoProfile(left: MeasurementDocument, right: MeasurementDocument, target: TargetCurve,
                              result r: StereoFit.Result, profileName: String, kind: Profile.Kind,
                              settings: CalibrationFit.Settings? = nil, preset: String? = nil,
                              usableRange: ClosedRange<Double>? = nil) -> Profile {
        let targetResponse = target.response(on: left.response.frequencies)
        let snapL = MeasurementSnapshot(label: left.label ?? "Left speaker", date: left.createdAt, channel: .left,
                                        raw: left.response, predictedCorrected: r.left.predicted)
        let snapR = MeasurementSnapshot(label: right.label ?? "Right speaker", date: right.createdAt, channel: .right,
                                        raw: right.response, predictedCorrected: r.right.predicted)
        let modeText = r.mode == .linked ? "one linked correction from the L/R average" : "separate left/right corrections"
        var p = Profile(name: profileName, kind: kind, targetID: target.id, targetCurve: targetResponse,
                        measurements: [snapL, snapR],
                        notes: "Fitted to \(target.displayName), \(modeText); L−R level \(Fmt.db(r.measuredLevelDifferenceDB, 2)) dB measured "
                            + "(\(Fmt.hz(r.levelMatchBandMin))–\(Fmt.hz(r.levelMatchBandMax)) Hz), trims L \(Fmt.num(r.leftTrimDB, 2)) / R \(Fmt.num(r.rightTrimDB, 2)) dB.",
                        source: .measured)
        p.stereoEQ = StereoEQ(left: EQSettings(preampDB: r.leftPreampDB, filters: r.left.filters),
                              right: EQSettings(preampDB: r.rightPreampDB, filters: r.right.filters))
        if let settings {
            p.fitRecipe = RetargetSupport.recipe(settings: settings, preset: preset, usableRange: usableRange,
                                                 measurementIDs: [snapL.id, snapR.id])
        }
        p.stashActiveFit(name: target.displayName, now: left.createdAt)
        return p
    }

    /// Left/right path of `execute`.
    private func executeStereo(_ io: CommandIO, leftPath: String, rightPath: String) throws {
        let ctx = context
        let left = try MeasurementDocument.load(leftPath)
        let right = try MeasurementDocument.load(rightPath)
        let curve = try ctx.targets.resolve(target)
        let p = effectivePreset(for: curve)
        var cfg = fitConfig(preset: p)
        var clamp: BandClamp?
        var usableRange: ClosedRange<Double>?
        if !ignoreUsableRange {
            let ranges = [left.quality?.usableClosedRange, right.quality?.usableClosedRange].compactMap { $0 }
            if let first = ranges.first {
                let lo = ranges.map(\.lowerBound).max() ?? first.lowerBound, hi = ranges.map(\.upperBound).min() ?? first.upperBound
                guard hi > lo else {
                    throw CLIError.failure("The left and right usable ranges don't overlap; re-measure or pass --ignore-usable-range",
                                           code: "unusable-measurement")
                }
                usableRange = lo...hi
                clamp = try Self.clamp(&cfg, to: lo...hi)
                if let c = clamp {
                    io.note("Fit band clamped to both measurements' usable range: \(Fmt.hz(c.requestedMin))–\(Fmt.hz(c.requestedMax)) Hz → "
                            + "\(Fmt.hz(c.fittedMin))–\(Fmt.hz(c.fittedMax)) Hz (--ignore-usable-range to fit the full band)")
                }
            }
        }
        let settings = CalibrationFit.Settings(mode: link ? .linked : .separate, config: cfg, levelMatch: !noLevelMatch,
                                               levelMatchBand: levelMatchBand.range)
        let options = settings.stereoOptions
        // The same function `profile retarget` runs (T28).
        guard let r = try CalibrationFit.run(RetargetSupport.limited(settings, to: curve.correctionLimit) ?? settings,   // T48
                                             left: left.response, right: right.response,
                                             target: { curve.response(on: $0) }).stereo else {
            throw CLIError.failure("Left/right fit failed")
        }
        let defaultKind: Profile.Kind = p == .headphone ? .headphones : (p == .room ? .speakers : .other)
        var profile = Self.stereoProfile(left: left, right: right, target: curve, result: r,
                                         profileName: name ?? "\(curve.displayName) L/R fit", kind: kind ?? defaultKind,
                                         settings: settings, preset: p.rawValue,
                                         usableRange: ignoreUsableRange ? nil : usableRange)
        var phaseOut: PhaseSupport.Output?
        if phase {
            let (pc, o) = PhaseSupport.fit(left: (left, leftPath), right: (right, rightPath), sampleRate: sampleRate)
            profile.phaseCorrection = pc
            phaseOut = o
        }
        var savedID: UUID?
        if saveProfile {
            do { profile = try ctx.profileStore.save(profile) } catch {
                throw CLIError.failure("Cannot save profile: \(error.localizedDescription)", code: "io-error")
            }
            savedID = profile.id
            HistorySupport.recordFit(profile: profile, documents: [left, right], context: ctx, io: io)   // T37
        }
        var exported: [String] = []
        for spec in export {
            let w = try ProfileSupport.export(profile, format: spec.format, to: fileURL(spec.path),
                                              sampleRate: sampleRate, firLength: firLength)
            w.forEach { io.warn($0) }
            exported.append("\(spec.format.rawValue):\(spec.path)")
        }
        func channel(_ name: String, _ path: String, _ f: FitResult, _ pre: Double, _ trim: Double) -> ChannelOutput {
            ChannelOutput(channel: name, measurement: path, filters: f.filters, preampDB: pre, fitPreampDB: f.preampDB,
                          levelTrimDB: trim, bandMin: f.bandMin, bandMax: f.bandMax, before: f.before, after: f.after,
                          regions: f.leftAloneRegions, correctableBefore: f.correctableBeforeStats,
                          correctableAfter: f.correctableAfterStats, summary: f.summary ?? ChangeSummary.make(for: f))
        }
        let stereo = StereoOutput(mode: r.mode.rawValue, linked: profile.isStereoLinked, levelMatch: options.levelMatch,
                                  levelMatchBandMin: r.levelMatchBandMin, levelMatchBandMax: r.levelMatchBandMax,
                                  measuredLevelDifferenceDB: r.measuredLevelDifferenceDB,
                                  correctedLevelDifferenceDB: r.correctedLevelDifferenceDB, sharedHeadroomDB: r.sharedHeadroomDB,
                                  left: channel("left", leftPath, r.left, r.leftPreampDB, r.leftTrimDB),
                                  right: channel("right", rightPath, r.right, r.rightPreampDB, r.rightTrimDB))
        var out = Output(target: curve.id, preset: p.rawValue, config: cfg, usableRangeClamp: clamp, filters: r.left.filters,
                         preampDB: r.leftPreampDB, maxCascadeGainDB: r.left.maxCascadeGainDB,
                         bandMin: r.left.bandMin, bandMax: r.left.bandMax, targetOffsetDB: r.left.targetOffsetDB,
                         before: r.left.before, after: r.left.after, warnings: r.warnings,
                         profileID: savedID, exports: exported, stereo: stereo)
        out.addHonestScoring(r.left)
        out.phase = phaseOut
        try io.emit(out) {
            var lines = ["Fit to \(curve.displayName) [\(curve.id)], preset \(p.rawValue), "
                         + (r.mode == .linked ? "one linked correction from the left/right average" : "separate left/right corrections")
                         + ", band \(Fmt.hz(r.left.bandMin))–\(Fmt.hz(r.left.bandMax)) Hz" + (clamp != nil ? " (clamped to the usable range)" : ""),
                         "Level L − R (\(Fmt.hz(r.levelMatchBandMin))–\(Fmt.hz(r.levelMatchBandMax)) Hz): measured \(Fmt.db(r.measuredLevelDifferenceDB, 2)) dB, "
                         + "after correction \(Fmt.db(r.correctedLevelDifferenceDB, 2)) dB"
                         + (options.levelMatch ? "; matched by trimming \(r.leftTrimDB > r.rightTrimDB ? "left" : "right") \(Fmt.num(max(r.leftTrimDB, r.rightTrimDB), 2)) dB"
                            : " (not level-matched)")]
            let channels: [(String, FitResult, Double)] = r.mode == .linked
                ? [("Both (linked)", r.left, r.leftPreampDB)] : [("Left", r.left, r.leftPreampDB), ("Right", r.right, r.rightPreampDB)]
            for (label, f, pre) in channels {
                lines.append("\(label):")
                lines.append(ProfileSupport.filterRows(f.filters))
                lines += Self.scoringLines(f, indent: "  ")
            }
            lines.append("Preamp: left \(Fmt.db(r.leftPreampDB, 2)) dB, right \(Fmt.db(r.rightPreampDB, 2)) dB (shared headroom \(Fmt.db(r.sharedHeadroomDB, 2)) dB)")
            for w in r.warnings { lines.append("warning: \(w)") }
            if let phaseOut { lines += PhaseSupport.lines(phaseOut, sampleRate: sampleRate) }
            if let savedID { lines.append("Saved profile \"\(profile.name)\" (\(savedID.uuidString))") }
            for e in exported { lines.append("Exported \(e)") }
            return lines.joined(separator: "\n")
        }
    }

    /// T32 text lines: correctable-band error, full-band error, regions left alone, change summary.
    static func scoringLines(_ f: FitResult, indent: String) -> [String] {
        let cb = f.correctableBeforeStats, ca = f.correctableAfterStats
        var lines = ["\(indent)Error in the correctable band: RMS \(Fmt.num(cb.rmsDB)) → \(Fmt.num(ca.rmsDB)) dB, "
                     + "max \(Fmt.num(cb.maxAbsDB)) → \(Fmt.num(ca.maxAbsDB)) dB",
                     "\(indent)Error vs target: RMS \(Fmt.num(f.before.rmsDB)) → \(Fmt.num(f.after.rmsDB)) dB, "
                     + "max \(Fmt.num(f.before.maxAbsDB)) → \(Fmt.num(f.after.maxAbsDB)) dB (full band, incl. regions left alone)"]
        if !f.leftAloneRegions.isEmpty {
            lines.append("\(indent)Left alone by design:")
            for r in f.leftAloneRegions {
                lines.append("\(indent)  \(Fmt.hz(r.lowHz))–\(Fmt.hz(r.highHz)) Hz [\(r.reason.rawValue)]: \(r.explanation)")
            }
        }
        lines.append("\(indent)Summary: \((f.summary ?? ChangeSummary.make(for: f)).text)")
        return lines
    }

    func execute(_ io: CommandIO) throws {
        if let l = measurementLeft, let r = measurementRight { return try executeStereo(io, leftPath: l, rightPath: r) }
        guard let measurement else { throw CLIError.usage("Missing --measurement") }
        let ctx = context
        let doc = try MeasurementDocument.load(measurement)
        let curve = try ctx.targets.resolve(target)
        let p = effectivePreset(for: curve)
        var cfg = fitConfig(preset: p)
        var clamp: BandClamp?
        if !ignoreUsableRange, let usable = doc.quality?.usableClosedRange {
            clamp = try Self.clamp(&cfg, to: usable)
            if let c = clamp {
                io.note("Fit band clamped to the measurement's usable range: \(Fmt.hz(c.requestedMin))–\(Fmt.hz(c.requestedMax)) Hz → "
                        + "\(Fmt.hz(c.fittedMin))–\(Fmt.hz(c.fittedMax)) Hz (usable \(Fmt.hz(c.usableMin))–\(Fmt.hz(c.usableMax)) Hz; "
                        + "--ignore-usable-range to fit the full band)")
            }
        } else if ignoreUsableRange, let usable = doc.quality?.usableClosedRange,
                  usable.lowerBound > cfg.fmin || usable.upperBound < cfg.fmax {
            io.warn("fitting \(Fmt.hz(cfg.fmin))–\(Fmt.hz(cfg.fmax)) Hz although only \(Fmt.hz(usable.lowerBound))–\(Fmt.hz(usable.upperBound)) Hz is usable")
        }
        let defaultKind: Profile.Kind = p == .headphone ? .headphones : (p == .room ? .speakers : .other)
        let fitted = Self.fit(measurement: doc, target: curve, config: cfg,
                              profileName: name ?? "\(curve.displayName) fit", kind: kind ?? defaultKind,
                              preset: p.rawValue, usableRange: doc.quality?.usableClosedRange)
        let result = fitted.0
        var profile = fitted.1
        var phaseOut: PhaseSupport.Output?
        if phase {
            let (pc, o) = PhaseSupport.fit(left: (doc, measurement), right: nil, sampleRate: sampleRate)
            profile.phaseCorrection = pc
            phaseOut = o
        }
        var savedID: UUID?
        if saveProfile {
            do { profile = try ctx.profileStore.save(profile) } catch {
                throw CLIError.failure("Cannot save profile: \(error.localizedDescription)", code: "io-error")
            }
            savedID = profile.id
            HistorySupport.recordFit(profile: profile, documents: [doc], context: ctx, io: io)   // T37
        }
        var exported: [String] = []
        for spec in export {
            let w = try ProfileSupport.export(profile, format: spec.format, to: fileURL(spec.path),
                                              sampleRate: sampleRate, firLength: firLength)
            w.forEach { io.warn($0) }
            exported.append("\(spec.format.rawValue):\(spec.path)")
        }
        var out = Output(target: curve.id, preset: p.rawValue, config: cfg, usableRangeClamp: clamp, filters: result.filters,
                         preampDB: result.preampDB, maxCascadeGainDB: result.maxCascadeGainDB,
                         bandMin: result.bandMin, bandMax: result.bandMax, targetOffsetDB: result.targetOffsetDB,
                         before: result.before, after: result.after, warnings: result.warnings,
                         profileID: savedID, exports: exported, stereo: nil)
        out.addHonestScoring(result)
        out.phase = phaseOut
        try io.emit(out) {
            var lines = ["Fit to \(curve.displayName) [\(curve.id)], preset \(p.rawValue), band \(Fmt.hz(result.bandMin))–\(Fmt.hz(result.bandMax)) Hz"
                            + (clamp != nil ? " (clamped to the usable range)" : ""),
                         ProfileSupport.filterRows(result.filters),
                         "Preamp: \(Fmt.db(result.preampDB, 2)) dB (cascade peak \(Fmt.db(result.maxCascadeGainDB, 2)) dB at \(Fmt.hz(result.maxCascadeGainFrequency)) Hz)"]
                + Self.scoringLines(result, indent: "")
            for w in result.warnings { lines.append("warning: \(w)") }
            if let phaseOut { lines += PhaseSupport.lines(phaseOut, sampleRate: sampleRate) }
            if let savedID { lines.append("Saved profile \"\(profile.name)\" (\(savedID.uuidString))") }
            for e in exported { lines.append("Exported \(e)") }
            return lines.joined(separator: "\n")
        }
    }
}

extension FitCommand.Output {
    /// Fills the T32 fields from a fit.
    mutating func addHonestScoring(_ f: FitResult) {
        regions = f.leftAloneRegions
        correctableBefore = f.correctableBeforeStats
        correctableAfter = f.correctableAfterStats
        summary = f.summary ?? ChangeSummary.make(for: f)
    }
}
