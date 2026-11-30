import Foundation
import MPCore
import MPCurves
import MPFit
import MPProfile

/// T28 glue between MPProfile's retarget model and MPFit: the fitter `Profile.retargeted(to:refit:using:)`
/// runs (`MPFit.CalibrationFit`, the same function the wizard's fit runs), recipe ↔ settings conversion and
/// targets from `TargetCurve`. `mpcal` has the same glue in `Support/Retarget.swift` (it can't import MPAppKit).
public enum ProfileRetargeting {
    /// Why stored fit settings could not be used.
    public struct SettingsError: Error, LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    /// The recipe a calibration stores: its final settings, preset, sample rate, usable range and fitted snapshots.
    public static func recipe(settings: CalibrationFit.Settings, preset: String?, usableRange: ClosedRange<Double>?,
                              measurementIDs: [UUID]) -> FitRecipe {
        FitRecipe(origin: .calibration, mode: FitRecipe.Mode(rawValue: settings.mode.rawValue) ?? .single, preset: preset,
                  config: try? JSONValue(encoding: settings.config), sampleRate: settings.config.sampleRate,
                  usableRange: usableRange, levelMatch: settings.levelMatch, levelMatchBand: settings.levelMatchBand,
                  measurementIDs: measurementIDs)
    }

    /// The fit settings a recipe describes: its stored configuration, else its preset's defaults.
    public static func settings(for recipe: FitRecipe) throws -> CalibrationFit.Settings {
        let mode = CalibrationFit.Mode(rawValue: recipe.mode.rawValue) ?? .single
        if let json = recipe.config {
            do {
                let cfg = try json.decode(as: FitConfig.self)
                return CalibrationFit.Settings(mode: mode, config: cfg, levelMatch: recipe.levelMatch, levelMatchBand: recipe.levelMatchBand)
            } catch {
                throw SettingsError(message: "The profile's stored fit settings can't be read (\(error.localizedDescription))")
            }
        }
        guard let s = CalibrationFit.Settings.defaults(mode: mode, preset: recipe.preset ?? "room", sampleRate: recipe.sampleRate,
                                                       usableRange: recipe.usableRange, levelMatch: recipe.levelMatch,
                                                       levelMatchBand: recipe.levelMatchBand) else {
            throw SettingsError(message: "Unknown fit preset “\(recipe.preset ?? "")”")
        }
        return s
    }

    /// T48: `settings` with the fit band intersected with a target's "limit correction to" range (unchanged for nil).
    public static func settings(_ settings: CalibrationFit.Settings, limitedTo limit: TargetCorrectionLimit?) throws -> CalibrationFit.Settings {
        guard let limit else { return settings }
        guard let band = limit.clamp(settings.config.fmin...settings.config.fmax) else {
            throw SettingsError(message: "The target's correction limit \(Fmt.range(limit.range)) leaves nothing of the fit band "
                                + "\(Fmt.range(settings.config.fmin...settings.config.fmax)).")
        }
        var s = settings
        s.config.fmin = band.lowerBound
        s.config.fmax = band.upperBound
        return s
    }

    /// The fitter for `Profile.retargeted(to:refit:using:)`.
    public static func refit(_ plan: RefitPlan, _ target: RetargetTarget) throws -> RefitOutput {
        try refit(plan, target, limit: nil)
    }

    /// The fitter with a target's correction limit applied to the recipe's fit band (T48).
    public static func refit(_ plan: RefitPlan, _ target: RetargetTarget, limit: TargetCorrectionLimit?) throws -> RefitOutput {
        let s = try settings(settings(for: plan.recipe), limitedTo: limit)
        let o = try CalibrationFit.run(s, left: plan.left, right: plan.right, target: target.response)
        return RefitOutput(left: EQSettings(preampDB: o.leftPreampDB, filters: o.left.filters),
                           right: EQSettings(preampDB: o.rightPreampDB, filters: o.right.filters),
                           predictedLeft: o.left.predicted, predictedRight: plan.right == nil ? nil : o.right.predicted,
                           rmsBeforeDB: o.left.before.rmsDB, rmsAfterDB: o.left.after.rmsDB, warnings: o.warnings)
    }

    /// Retargets `profile` to `curve` (cached fit when available unless `refit`).
    public static func retarget(_ profile: Profile, to curve: TargetCurve, refit: Bool = false,
                                now: Date = Date()) throws -> (profile: Profile, report: RetargetReport) {
        let limit = curve.correctionLimit
        return try profile.retargeted(to: RetargetTarget(curve), refit: refit, using: { try Self.refit($0, $1, limit: limit) }, now: now)
    }
}

extension RetargetTarget {
    /// A retarget target from an MPCurves target.
    public init(_ curve: TargetCurve) {
        self.init(id: curve.id, name: curve.displayName, response: { curve.response(on: $0) })
    }
}
