import ArgumentParser
import Foundation
import MPCore
import MPCurves
import MPProfile

extension ProfileCommand {
    /// `mpcal profile retarget` (T28): switch a profile's target curve without recalibrating.
    struct Retarget: CalCommand {
        static let configuration = CommandConfiguration(
            commandName: "retarget",
            abstract: "Switch a profile's target curve without measuring again.",
            discussion: """
            Refits the measurement stored with the profile to the new target (no sweep): the same fit, \
            with the same settings, as a fresh `fit` of that measurement to that target. Separate and \
            linked left/right profiles are refitted per channel / from their average as they were made. \
            Each target's fit is kept with the profile (up to \(Profile.maxCachedTargetFits)), so switching \
            back to a target fitted before is instant (`profile show` lists them); --refit fits again anyway.

            AutoEq imports with a raw measurement are refitted with the headphone preset (as `autoeq import \
            --refit-target`). A profile without a measurement but with the target its filters were made for is \
            refitted from an estimate (target − filters). Imported EQ files without either can't be retargeted \
            (exit 1, code cannot-retarget). The target is an id (`targets list`), a target file, or the id of a \
            fit the profile already has (e.g. "original" for the filters it came with).
            """)
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Profile name or id.") var profile: String
        @Option(help: "Target id (see `targets list`), a target file, or the id of a fit the profile already has.") var target: String
        @Flag(help: "Fit again from the stored measurement even when a fit for this target is cached.") var refit = false
        @Flag(help: "Show the result without saving the profile.") var dryRun = false

        struct ChannelEQ: Encodable { var filters: [PEQFilter]; var preampDB: Double }

        struct Output: Encodable {
            var profile: ProfileCommand.Summary
            var target: String
            var targetName: String
            var previousTarget: String?
            var alreadyActive: Bool
            var fromCache: Bool
            /// measurement | measurement-defaults | filter-response (nil when nothing was fitted).
            var basis: String?
            var saved: Bool
            var stereoLinked: Bool
            var left: ChannelEQ
            var right: ChannelEQ?
            /// Targets this profile can now switch to instantly (most recently used first).
            var instantTargets: [String]
            var warnings: [String]
        }

        func execute(_ io: CommandIO) throws {
            let ctx = context
            let store = ctx.profileStore
            let p = try ProfileSupport.resolve(profile, in: store)
            var result: (profile: Profile, report: RetargetReport)
            if !refit, let cached = p.switchedToCachedTarget(target) {
                result = cached
            } else {
                let curve = try ctx.targets.resolve(target)
                if !refit, let cached = p.switchedToCachedTarget(curve.id) {
                    result = cached
                } else {
                    do {
                        let limit = curve.correctionLimit   // T48: custom targets may limit the corrected range
                        result = try p.retargeted(to: RetargetSupport.target(curve), refit: refit,
                                                  using: { try RetargetSupport.refit($0, $1, limit: limit) })
                    } catch let e as RetargetError {
                        throw CLIError.failure(e.description, code: "cannot-retarget")
                    }
                }
            }
            var out = result.profile
            let r = result.report
            var saved = false
            if !dryRun && !r.alreadyActive {
                do { out = try store.save(out) } catch {
                    throw CLIError.failure("Cannot save profile: \(error.localizedDescription)", code: "io-error")
                }
                saved = true
            }
            r.warnings.forEach { io.warn($0) }
            let l = out.eq(for: .left), rt = out.eq(for: .right)
            let output = Output(profile: ProfileCommand.summary(out, table: store.loadAssignments().table),
                                target: r.targetID, targetName: r.targetName, previousTarget: r.previousTargetID,
                                alreadyActive: r.alreadyActive, fromCache: r.fromCache, basis: r.basis?.rawValue, saved: saved,
                                stereoLinked: out.isStereoLinked, left: ChannelEQ(filters: l.filters, preampDB: l.preampDB),
                                right: out.isStereoLinked ? nil : ChannelEQ(filters: rt.filters, preampDB: rt.preampDB),
                                instantTargets: out.instantTargetIDs, warnings: r.warnings)
            try io.emit(output) {
                var lines: [String] = []
                if r.alreadyActive {
                    lines.append("\"\(out.name)\" already uses \(r.targetName) [\(r.targetID)]; nothing changed (--refit to fit again)")
                } else {
                    let how = r.fromCache ? "instantly from the fit made before"
                        : "by refitting \(Self.describe(r.basis)) (no new sweep)"
                    lines.append("\"\(out.name)\": target \(r.previousTargetID ?? "none") → \(r.targetName) [\(r.targetID)], \(how)")
                }
                if out.isStereoLinked {
                    lines.append(ProfileSupport.filterRows(l.filters))
                    lines.append("Preamp: \(Fmt.db(l.preampDB, 2)) dB")
                } else {
                    for (ch, eq) in [("left", l), ("right", rt)] {
                        lines.append("\(ch) (preamp \(Fmt.db(eq.preampDB, 2)) dB):")
                        lines.append(ProfileSupport.filterRows(eq.filters))
                    }
                }
                for w in r.warnings { lines.append("warning: \(w)") }
                lines.append("Instant targets: " + out.instantTargetIDs.joined(separator: ", "))
                if dryRun && !r.alreadyActive { lines.append("Dry run: the profile was not saved.") }
                return lines.joined(separator: "\n")
            }
        }

        static func describe(_ b: RefitPlan.Basis?) -> String {
            switch b {
            case .measurement?: return "the stored measurement with the calibration's settings"
            case .measurementDefaults?: return "the stored measurement with preset defaults"
            case .filterResponse?: return "an estimate from the filters and their original target"
            case nil: return "the stored measurement"
            }
        }
    }
}
