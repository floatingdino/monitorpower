import Foundation
import MPCore
import MPCurves
import MPFit
import MPProfile

/// T28 glue between MPProfile's retarget model and MPFit (same as MPAppKit's `ProfileRetargeting`, which
/// mpcal can't import): recipe ↔ settings and the fitter `Profile.retargeted(to:refit:using:)` runs.
enum RetargetSupport {
    /// The recipe `fit` stores with a profile.
    static func recipe(settings: CalibrationFit.Settings, preset: String?, usableRange: ClosedRange<Double>?,
                       measurementIDs: [UUID]) -> FitRecipe {
        FitRecipe(origin: .calibration, mode: FitRecipe.Mode(rawValue: settings.mode.rawValue) ?? .single, preset: preset,
                  config: try? JSONValue(encoding: settings.config), sampleRate: settings.config.sampleRate,
                  usableRange: usableRange, levelMatch: settings.levelMatch, levelMatchBand: settings.levelMatchBand,
                  measurementIDs: measurementIDs)
    }

    /// The fit settings a recipe describes: its stored configuration, else its preset's defaults.
    static func settings(for recipe: FitRecipe) throws -> CalibrationFit.Settings {
        let mode = CalibrationFit.Mode(rawValue: recipe.mode.rawValue) ?? .single
        if let json = recipe.config {
            do {
                return CalibrationFit.Settings(mode: mode, config: try json.decode(as: FitConfig.self), levelMatch: recipe.levelMatch,
                                               levelMatchBand: recipe.levelMatchBand)
            } catch {
                throw CLIError.failure("The profile's stored fit settings can't be read: \(error.localizedDescription)", code: "parse-error")
            }
        }
        guard let s = CalibrationFit.Settings.defaults(mode: mode, preset: recipe.preset ?? "room", sampleRate: recipe.sampleRate,
                                                       usableRange: recipe.usableRange, levelMatch: recipe.levelMatch,
                                                       levelMatchBand: recipe.levelMatchBand) else {
            throw CLIError.failure("Unknown fit preset \"\(recipe.preset ?? "")\" in the profile", code: "parse-error")
        }
        return s
    }

    /// T48: `settings` with the fit band intersected with a target's correction limit; `settings` itself for no
    /// limit, nil when the limit leaves nothing of the band.
    static func limited(_ settings: CalibrationFit.Settings, to limit: TargetCorrectionLimit?) -> CalibrationFit.Settings? {
        guard let limit else { return settings }
        guard let band = limit.clamp(settings.config.fmin...settings.config.fmax) else { return nil }
        var s = settings
        s.config.fmin = band.lowerBound
        s.config.fmax = band.upperBound
        return s
    }

    /// The fitter for `Profile.retargeted(to:refit:using:)`.
    static func refit(_ plan: RefitPlan, _ target: RetargetTarget) throws -> RefitOutput {
        try refit(plan, target, limit: nil)
    }

    /// The fitter with a target's correction limit applied to the recipe's fit band (T48).
    static func refit(_ plan: RefitPlan, _ target: RetargetTarget, limit: TargetCorrectionLimit?) throws -> RefitOutput {
        guard let s = limited(try settings(for: plan.recipe), to: limit) else {
            throw CLIError.failure("The target's correction limit leaves nothing of the profile's fit band", code: "cannot-retarget")
        }
        let o = try CalibrationFit.run(s, left: plan.left, right: plan.right, target: target.response)
        return RefitOutput(left: EQSettings(preampDB: o.leftPreampDB, filters: o.left.filters),
                           right: EQSettings(preampDB: o.rightPreampDB, filters: o.right.filters),
                           predictedLeft: o.left.predicted, predictedRight: plan.right == nil ? nil : o.right.predicted,
                           rmsBeforeDB: o.left.before.rmsDB, rmsAfterDB: o.left.after.rmsDB, warnings: o.warnings)
    }

    static func target(_ curve: TargetCurve) -> RetargetTarget {
        RetargetTarget(id: curve.id, name: curve.displayName, response: { curve.response(on: $0) })
    }
}
