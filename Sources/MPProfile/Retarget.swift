import Foundation
import MPCore

// T28: switch a profile's target curve without recalibrating.
//
// A measured profile keeps its raw (mic-corrected, pre-target) measurement per channel in `measurements`
// and, in `fitRecipe`, what is needed to fit it again: mode (single / separate L/R / linked L/R), the final
// fit configuration (opaque JSON of MPFit's `FitConfig`; MPProfile does not depend on MPFit), preset, sample
// rate and usable range. `Profile.retargeted(to:refit:using:)` refits the stored measurement to another
// target through an injected fitter (MPAppKit and mpcal pass one built on `MPFit.CalibrationFit`, the same
// function the calibration ran), and caches each target's result in `targetFits` so switching back is
// instant. The active target is `targetID`.

/// How a profile's correction was fitted, stored so the measurement can be refitted to another target.
public struct FitRecipe: Codable, Equatable, Sendable {
    /// How the measurements became a correction (mirrors `MPFit.CalibrationFit.Mode`).
    public enum Mode: String, Codable, CaseIterable, Sendable {
        case single, separate, linked
    }

    /// Where the recipe came from.
    public enum Origin: String, Codable, CaseIterable, Sendable {
        /// Written by a calibration (wizard, `mpcal fit`): refits reproduce a fresh fit exactly.
        case calibration
        /// An AutoEq raw measurement: headphone preset, like `mpcal profile autoeq import --refit-target`.
        case autoEq = "autoeq"
        /// Reconstructed for a profile saved before T28 (preset defaults, the fit settings were not kept).
        case inferred
        /// No measurement: an estimate from the filters and the target they were made for.
        case filterResponse = "filter-response"
    }

    public var origin: Origin
    public var mode: Mode
    /// Preset name (`room`, `headphone`, `generic`), used when `config` is nil.
    public var preset: String?
    /// The final `MPFit.FitConfig` the calibration used (band already clamped), as JSON. nil = `preset`'s
    /// defaults at `sampleRate`, band restricted to the usable range.
    public var config: JSONValue?
    /// Sample rate the filters are designed for, Hz.
    public var sampleRate: Double
    /// The measurement's usable (trustworthy) range, Hz, if known.
    public var usableRangeMin: Double?
    public var usableRangeMax: Double?
    /// Left/right modes: level-match the channels, and the band whose mean level is matched.
    public var levelMatch: Bool
    public var levelMatchBandMin: Double
    public var levelMatchBandMax: Double
    /// `MeasurementSnapshot.id`s that are fitted: `[measurement]` (single) or `[left, right]`.
    public var measurementIDs: [UUID]

    public init(origin: Origin = .calibration, mode: Mode, preset: String? = nil, config: JSONValue? = nil,
                sampleRate: Double = 48_000, usableRange: ClosedRange<Double>? = nil, levelMatch: Bool = true,
                levelMatchBand: ClosedRange<Double> = 300...3000, measurementIDs: [UUID]) {
        self.origin = origin; self.mode = mode; self.preset = preset; self.config = config
        self.sampleRate = sampleRate
        usableRangeMin = usableRange?.lowerBound; usableRangeMax = usableRange?.upperBound
        self.levelMatch = levelMatch
        levelMatchBandMin = levelMatchBand.lowerBound; levelMatchBandMax = levelMatchBand.upperBound
        self.measurementIDs = measurementIDs
    }

    /// The usable range, if both ends are known and ordered.
    public var usableRange: ClosedRange<Double>? {
        guard let lo = usableRangeMin, let hi = usableRangeMax, hi > lo else { return nil }
        return lo...hi
    }

    /// The level-match band.
    public var levelMatchBand: ClosedRange<Double> { levelMatchBandMin...max(levelMatchBandMin, levelMatchBandMax) }

    private enum CodingKeys: String, CodingKey {
        case origin, mode, preset, config, sampleRate, usableRangeMin, usableRangeMax, levelMatch, levelMatchBandMin,
             levelMatchBandMax, measurementIDs
    }

    /// Lenient decoding: missing fields take defaults, an unknown origin reads as `.inferred`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        origin = (try? c.decodeIfPresent(String.self, forKey: .origin)).flatMap { $0.flatMap(Origin.init(rawValue:)) } ?? .inferred
        let modeText = try c.decodeIfPresent(String.self, forKey: .mode) ?? Mode.single.rawValue
        guard let m = Mode(rawValue: modeText) else {
            throw DecodingError.dataCorruptedError(forKey: .mode, in: c, debugDescription: "Unknown fit mode \(modeText)")
        }
        mode = m
        preset = try c.decodeIfPresent(String.self, forKey: .preset)
        config = try c.decodeIfPresent(JSONValue.self, forKey: .config)
        sampleRate = try c.decodeIfPresent(Double.self, forKey: .sampleRate) ?? 48_000
        usableRangeMin = try c.decodeIfPresent(Double.self, forKey: .usableRangeMin)
        usableRangeMax = try c.decodeIfPresent(Double.self, forKey: .usableRangeMax)
        levelMatch = try c.decodeIfPresent(Bool.self, forKey: .levelMatch) ?? true
        levelMatchBandMin = try c.decodeIfPresent(Double.self, forKey: .levelMatchBandMin) ?? 300
        levelMatchBandMax = try c.decodeIfPresent(Double.self, forKey: .levelMatchBandMax) ?? 3000
        measurementIDs = try c.decodeIfPresent([UUID].self, forKey: .measurementIDs) ?? []
    }
}

/// A predicted corrected response for one stored measurement (`MeasurementSnapshot.predictedCorrected`).
public struct PredictedResponse: Codable, Equatable, Sendable {
    public var measurementID: UUID
    public var response: FrequencyResponse
    public init(measurementID: UUID, response: FrequencyResponse) { self.measurementID = measurementID; self.response = response }
}

/// One target's fitted correction, cached in `Profile.targetFits` so switching targets back and forth is
/// instant (and A/B between targets possible).
public struct TargetFit: Codable, Equatable, Sendable, Identifiable {
    public var id: String { targetID }
    /// Target curve id (MPCurves), or `Profile.originalTargetFitID` for the filters a profile came with
    /// when it had no target id (e.g. AutoEq's own filters).
    public var targetID: String
    /// Display name at fit time.
    public var targetName: String
    /// Snapshot of the target curve, so the fit stays meaningful if the target changes or is removed.
    public var targetCurve: FrequencyResponse?
    /// Left (or both channels') EQ.
    public var left: EQSettings
    /// Right EQ when it differs from `left`; nil = stereo-linked.
    public var right: EQSettings?
    /// Predicted corrected responses of the stored measurements with this EQ.
    public var predicted: [PredictedResponse]
    /// Weighted RMS error vs the target before/after correction (left channel), dB.
    public var rmsBeforeDB: Double?
    public var rmsAfterDB: Double?
    public var fittedAt: Date
    /// How it was obtained (nil: the profile's own calibration or import).
    public var origin: FitRecipe.Origin?
    /// True once the EQ was edited by hand after the fit (set when it is stashed on a switch).
    public var edited: Bool

    public init(targetID: String, targetName: String, targetCurve: FrequencyResponse?, left: EQSettings,
                right: EQSettings? = nil, predicted: [PredictedResponse] = [], rmsBeforeDB: Double? = nil,
                rmsAfterDB: Double? = nil, fittedAt: Date = Date(), origin: FitRecipe.Origin? = nil, edited: Bool = false) {
        self.targetID = targetID; self.targetName = targetName; self.targetCurve = targetCurve
        self.left = left; self.right = right == left ? nil : right; self.predicted = predicted
        self.rmsBeforeDB = rmsBeforeDB; self.rmsAfterDB = rmsAfterDB
        self.fittedAt = fittedAt.roundedToMilliseconds; self.origin = origin; self.edited = edited
    }

    /// Both channels' EQ.
    public var stereoEQ: StereoEQ { StereoEQ(left: left, right: right ?? left) }

    private enum CodingKeys: String, CodingKey {
        case targetID, targetName, targetCurve, left, right, predicted, rmsBeforeDB, rmsAfterDB, fittedAt, origin, edited
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        targetID = try c.decode(String.self, forKey: .targetID)
        targetName = try c.decodeIfPresent(String.self, forKey: .targetName) ?? targetID
        targetCurve = try c.decodeIfPresent(FrequencyResponse.self, forKey: .targetCurve)
        left = try c.decode(EQSettings.self, forKey: .left)
        right = try c.decodeIfPresent(EQSettings.self, forKey: .right)
        predicted = try c.decodeIfPresent([PredictedResponse].self, forKey: .predicted) ?? []
        rmsBeforeDB = try c.decodeIfPresent(Double.self, forKey: .rmsBeforeDB)
        rmsAfterDB = try c.decodeIfPresent(Double.self, forKey: .rmsAfterDB)
        fittedAt = try c.decodeIfPresent(Date.self, forKey: .fittedAt) ?? Date(timeIntervalSince1970: 0)
        origin = (try? c.decodeIfPresent(String.self, forKey: .origin)).flatMap { $0.flatMap(FitRecipe.Origin.init(rawValue:)) }
        edited = try c.decodeIfPresent(Bool.self, forKey: .edited) ?? false
    }
}

/// What a refit uses: the measurement(s) to fit and how. Built by `Profile.refitPlan()`.
public struct RefitPlan: Sendable {
    /// Plain-language basis of the refit.
    public enum Basis: String, Codable, Sendable {
        /// The stored measurement with the calibration's own settings (exact).
        case measurement
        /// The stored measurement with preset defaults (an AutoEq import, or a profile saved before T28).
        case measurementDefaults = "measurement-defaults"
        /// No measurement: estimated as (original target − filters), refitted with preset defaults.
        case filterResponse = "filter-response"
    }
    public var basis: Basis
    public var recipe: FitRecipe
    /// The (left / only) response to fit.
    public var left: FrequencyResponse
    /// The right response (left/right modes).
    public var right: FrequencyResponse?
    /// Snapshot ids the predicted curves belong to (empty for `.filterResponse`).
    public var leftMeasurementID: UUID?
    public var rightMeasurementID: UUID?

    /// One sentence for the UI / CLI.
    public var summary: String {
        switch basis {
        case .measurement:
            switch recipe.mode {
            case .single: return "Refits the stored measurement with the calibration's settings."
            case .separate: return "Refits the stored left and right measurements separately with the calibration's settings."
            case .linked: return "Refits the stored left/right average with the calibration's settings."
            }
        case .measurementDefaults:
            return recipe.origin == .autoEq
                ? "Refits AutoEq's raw measurement with the headphone preset."
                : "Refits the stored measurement with the \(recipe.preset ?? "room") preset's defaults (this profile predates stored fit settings)."
        case .filterResponse:
            return "No measurement is stored: estimates it from the filters and the target they were made for, then refits."
        }
    }
}

/// The result of an injected fitter (see `ProfileRefitter`).
public struct RefitOutput: Sendable {
    public var left: EQSettings
    /// Right EQ (equal to `left` for single fits).
    public var right: EQSettings
    public var predictedLeft: FrequencyResponse?
    public var predictedRight: FrequencyResponse?
    public var rmsBeforeDB: Double?
    public var rmsAfterDB: Double?
    public var warnings: [String]

    public init(left: EQSettings, right: EQSettings? = nil, predictedLeft: FrequencyResponse? = nil,
                predictedRight: FrequencyResponse? = nil, rmsBeforeDB: Double? = nil, rmsAfterDB: Double? = nil,
                warnings: [String] = []) {
        self.left = left; self.right = right ?? left; self.predictedLeft = predictedLeft; self.predictedRight = predictedRight
        self.rmsBeforeDB = rmsBeforeDB; self.rmsAfterDB = rmsAfterDB; self.warnings = warnings
    }
}

/// A target to retarget to: id, display name and the curve as a function of frequency.
public struct RetargetTarget: Sendable {
    public var id: String
    public var name: String
    public var response: @Sendable ([Double]) -> FrequencyResponse

    public init(id: String, name: String, response: @escaping @Sendable ([Double]) -> FrequencyResponse) {
        self.id = id; self.name = name; self.response = response
    }
}

/// Fits a plan to a target (MPAppKit / mpcal: `MPFit.CalibrationFit`).
public typealias ProfileRefitter = (RefitPlan, RetargetTarget) throws -> RefitOutput

/// What `Profile.retargeted(to:refit:using:now:)` did.
public struct RetargetReport: Codable, Equatable, Sendable {
    public var targetID: String
    public var targetName: String
    public var previousTargetID: String?
    /// The target was already active; nothing changed.
    public var alreadyActive: Bool
    /// Taken from the cache (no fit ran).
    public var fromCache: Bool
    /// Basis of the refit (nil when nothing was fitted).
    public var basis: RefitPlan.Basis?
    public var warnings: [String]
}

/// Why a profile cannot be retargeted.
public enum RetargetError: Error, Equatable, LocalizedError, CustomStringConvertible {
    /// No stored measurement and nothing to estimate one from.
    case notRefittable(String)
    /// The fitter failed.
    case fitFailed(String)

    public var description: String {
        switch self {
        case .notRefittable(let s), .fitFailed(let s): return s
        }
    }
    public var errorDescription: String? { description }
}

extension Profile {
    /// Most target fits kept per profile (least recently used dropped first, never the active one).
    public static let maxCachedTargetFits = 8
    /// `TargetFit.targetID` for the filters a profile had without a target id (e.g. AutoEq's own filters).
    public static let originalTargetFitID = "original"
    /// Unknown-field key where the wizard stores the worst position's quality report (read for `usableRange`).
    static let measurementQualityFieldKey = "measurementQuality"

    /// Cache key of the active correction: `targetID`, or `originalTargetFitID` when there is none.
    public var activeTargetFitID: String { targetID ?? Profile.originalTargetFitID }

    /// The cached fit for `targetID`, if any.
    public func cachedFit(for targetID: String) -> TargetFit? { targetFits.first { $0.targetID == targetID } }

    /// Target ids that can be switched to without fitting (cached fits; includes the active one).
    public var instantTargetIDs: [String] {
        var ids = targetFits.map(\.targetID)
        if !ids.contains(activeTargetFitID), canStashActiveFit { ids.insert(activeTargetFitID, at: 0) }
        return ids
    }

    /// True when the active correction is worth keeping in the cache (it has filters or a target).
    var canStashActiveFit: Bool { targetID != nil || !filters.isEmpty || !isStereoLinked }

    // MARK: Refit plan

    /// Why this profile cannot be refitted, or nil when it can.
    public var refitUnavailableReason: String? {
        do { _ = try refitPlan(); return nil } catch { return (error as? RetargetError)?.description ?? "\(error)" }
    }

    /// What a refit would fit, and how. Throws `RetargetError.notRefittable` when there is neither a stored
    /// measurement nor a record of the target the filters were made for.
    public func refitPlan() throws -> RefitPlan {
        let recipe = fitRecipe ?? inferredRecipe()
        guard let recipe else {
            if let plan = filterResponsePlan() { return plan }
            let why = source == .measured
                ? "“\(name)” has no stored measurement"
                : "“\(name)” was \(source == .manual ? "made by hand" : "imported") without a measurement or the target its filters were made for"
            throw RetargetError.notRefittable(why + ", so it can't be refitted to another target. "
                + "Measure it (Measure… in the app, or `mpcal fit --save-profile`) to switch targets without recalibrating later.")
        }
        func snapshot(_ id: UUID?) -> MeasurementSnapshot? { id.flatMap { i in measurements.first { $0.id == i } } }
        let basis: RefitPlan.Basis = recipe.origin == .calibration && recipe.config != nil ? .measurement : .measurementDefaults
        switch recipe.mode {
        case .single:
            guard let m = snapshot(recipe.measurementIDs.first) else {
                throw RetargetError.notRefittable("“\(name)”: the stored measurement the fit refers to is missing, so it can't be refitted.")
            }
            return RefitPlan(basis: basis, recipe: recipe, left: m.raw, right: nil, leftMeasurementID: m.id, rightMeasurementID: nil)
        case .separate, .linked:
            guard recipe.measurementIDs.count >= 2, let l = snapshot(recipe.measurementIDs[0]), let r = snapshot(recipe.measurementIDs[1]) else {
                throw RetargetError.notRefittable("“\(name)”: the stored left/right measurements the fit refers to are missing, so it can't be refitted.")
            }
            return RefitPlan(basis: basis, recipe: recipe, left: l.raw, right: r.raw, leftMeasurementID: l.id, rightMeasurementID: r.id)
        }
    }

    /// Preset the kind implies: headphones → `headphone`, otherwise `room`.
    var defaultPreset: String { kind == .headphones ? "headphone" : "room" }

    /// A recipe for a profile with measurements but none stored (AutoEq import with curves, or a profile saved
    /// before T28). nil without measurements.
    func inferredRecipe() -> FitRecipe? {
        guard !measurements.isEmpty else { return nil }
        if source == .importedAutoEq {
            return FitRecipe(origin: .autoEq, mode: .single, preset: "headphone", measurementIDs: [measurements[0].id])
        }
        let usable = storedUsableRange
        if let l = measurements.first(where: { $0.channel == .left }), let r = measurements.first(where: { $0.channel == .right }) {
            let linked = eq(for: .left).filters == eq(for: .right).filters
            return FitRecipe(origin: .inferred, mode: linked ? .linked : .separate, preset: defaultPreset,
                             usableRange: usable, measurementIDs: [l.id, r.id])
        }
        return FitRecipe(origin: .inferred, mode: .single, preset: defaultPreset, usableRange: usable,
                         measurementIDs: [measurements[0].id])
    }

    /// The usable range from the wizard's stored quality report (`{"usableRange": {"lowerBound", "upperBound"}}`).
    var storedUsableRange: ClosedRange<Double>? {
        guard case .object(let q)? = unknownFields[Profile.measurementQualityFieldKey],
              case .object(let r)? = q["usableRange"],
              case .number(let lo)? = r["lowerBound"], case .number(let hi)? = r["upperBound"], hi > lo, lo > 0 else { return nil }
        return lo...hi
    }

    /// No measurement but the target the filters were made for: the implied measurement is
    /// target − filters (preamp excluded) per channel.
    func filterResponsePlan() -> RefitPlan? {
        guard measurements.isEmpty, let t = targetCurve, t.count >= 2, !filters.isEmpty || !isStereoLinked else { return nil }
        func implied(_ ch: AudioChannel) -> FrequencyResponse {
            let eq = FilterCascade.response(filters: eq(for: ch).filters, frequencies: t.frequencies, sampleRate: 48_000)
            return FrequencyResponse(frequencies: t.frequencies, magnitudeDB: zip(t.magnitudeDB, eq.magnitudeDB).map(-))
        }
        let linked = eq(for: .left).filters == eq(for: .right).filters
        let recipe = FitRecipe(origin: .filterResponse, mode: linked ? .single : .separate, preset: defaultPreset,
                               levelMatch: false, measurementIDs: [])
        return RefitPlan(basis: .filterResponse, recipe: recipe, left: implied(.left), right: linked ? nil : implied(.right))
    }

    // MARK: Switching

    /// Stores the active correction in `targetFits` under `activeTargetFitID` (marking it edited when it
    /// differs from what was cached there). `name` names a new entry (default: the cached name or the id).
    public mutating func stashActiveFit(name: String? = nil, now: Date = Date()) {
        guard canStashActiveFit else { return }
        let id = activeTargetFitID
        let eqNow = stereoEQ
        let ids = Set(fitRecipe?.measurementIDs ?? measurements.map(\.id))
        let predicted = measurements.filter { ids.contains($0.id) }.compactMap { m in
            m.predictedCorrected.map { PredictedResponse(measurementID: m.id, response: $0) }
        }
        if let i = targetFits.firstIndex(where: { $0.targetID == id }) {
            var f = targetFits[i]
            if f.stereoEQ != eqNow { f.edited = true; f.left = eqNow.left; f.right = eqNow.isLinked ? nil : eqNow.right }
            if let name { f.targetName = name }
            if let t = targetCurve { f.targetCurve = t }
            if !predicted.isEmpty { f.predicted = predicted }
            targetFits[i] = f
        } else {
            let fallbackName = id == Profile.originalTargetFitID
                ? (source == .importedAutoEq ? "AutoEq's own filters" : "Original filters") : id
            targetFits.insert(TargetFit(targetID: id, targetName: name ?? fallbackName, targetCurve: targetCurve,
                                        left: eqNow.left, right: eqNow.right, predicted: predicted, fittedAt: now,
                                        origin: nil), at: 0)
        }
    }

    /// Makes `fit` the active correction: stashes the current one, applies `fit`'s EQ, target and predicted
    /// curves, moves it to the front of the cache and trims the cache.
    public mutating func activateTargetFit(_ fit: TargetFit, now: Date = Date()) {
        stashActiveFit(now: now)
        stereoEQ = fit.stereoEQ
        targetID = fit.targetID == Profile.originalTargetFitID ? nil : fit.targetID
        if let t = fit.targetCurve { targetCurve = t }
        for p in fit.predicted {
            if let i = measurements.firstIndex(where: { $0.id == p.measurementID }) { measurements[i].predictedCorrected = p.response }
        }
        targetFits.removeAll { $0.targetID == fit.targetID }
        targetFits.insert(fit, at: 0)
        if targetFits.count > Profile.maxCachedTargetFits { targetFits = Array(targetFits.prefix(Profile.maxCachedTargetFits)) }
        touch(now)
    }

    /// Switches to the cached fit for `targetID`. Returns false (unchanged) when none is cached.
    @discardableResult
    public mutating func activateCachedTarget(_ targetID: String, now: Date = Date()) -> Bool {
        guard targetID != activeTargetFitID else { return true }
        guard let f = cachedFit(for: targetID) else { return false }
        activateTargetFit(f, now: now)
        return true
    }

    /// This profile switched to its cached fit for `targetID` (instant, no fit), or nil when none is cached.
    /// Already active: unchanged, with `alreadyActive` set.
    public func switchedToCachedTarget(_ targetID: String, now: Date = Date()) -> (profile: Profile, report: RetargetReport)? {
        let previous = self.targetID
        if targetID == activeTargetFitID {
            let name = cachedFit(for: targetID)?.targetName ?? targetID
            return (self, RetargetReport(targetID: targetID, targetName: name, previousTargetID: previous,
                                         alreadyActive: true, fromCache: true, basis: nil, warnings: []))
        }
        guard let cached = cachedFit(for: targetID) else { return nil }
        var p = self
        p.activateTargetFit(cached, now: now)
        return (p, RetargetReport(targetID: targetID, targetName: cached.targetName, previousTargetID: previous,
                                  alreadyActive: false, fromCache: true, basis: nil, warnings: []))
    }

    /// The pure retarget: this profile with `target` active. Uses the cached fit when there is one (unless
    /// `refit`), else refits the stored measurement (`refitPlan()`) with `fitter` — no sweep. The result is
    /// the same as a fresh calibration fit of the same measurement to `target`.
    public func retargeted(to target: RetargetTarget, refit: Bool = false, using fitter: ProfileRefitter,
                           now: Date = Date()) throws -> (profile: Profile, report: RetargetReport) {
        let previous = targetID
        if target.id == activeTargetFitID && !refit {
            return (self, RetargetReport(targetID: target.id, targetName: target.name, previousTargetID: previous,
                                         alreadyActive: true, fromCache: false, basis: nil, warnings: []))
        }
        if !refit, let switched = switchedToCachedTarget(target.id, now: now) { return switched }
        var p = self
        let plan = try refitPlan()
        let out: RefitOutput
        do { out = try fitter(plan, target) } catch let e as RetargetError { throw e } catch {
            throw RetargetError.fitFailed("Refitting “\(name)” to \(target.name) failed: \(error.localizedDescription)")
        }
        var predicted: [PredictedResponse] = []
        if let id = plan.leftMeasurementID, let r = out.predictedLeft { predicted.append(PredictedResponse(measurementID: id, response: r)) }
        if let id = plan.rightMeasurementID, let r = out.predictedRight ?? out.predictedLeft {
            predicted.append(PredictedResponse(measurementID: id, response: r))
        }
        let fit = TargetFit(targetID: target.id, targetName: target.name, targetCurve: target.response(plan.left.frequencies),
                            left: out.left, right: out.right, predicted: predicted, rmsBeforeDB: out.rmsBeforeDB,
                            rmsAfterDB: out.rmsAfterDB, fittedAt: now, origin: plan.recipe.origin)
        // (A forced refit of the active target replaces its cache entry: activation drops the stashed one.)
        p.activateTargetFit(fit, now: now)
        return (p, RetargetReport(targetID: target.id, targetName: target.name, previousTargetID: previous,
                                  alreadyActive: false, fromCache: false, basis: plan.basis, warnings: out.warnings))
    }
}
