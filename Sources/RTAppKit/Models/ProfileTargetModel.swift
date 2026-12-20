import Foundation
import RTCore
import RTCurves
import RTProfile

/// One entry of a profile's target picker (profile editor and the menu's Target submenu), T28.
public struct TargetChoice: Identifiable, Equatable, Sendable {
    /// Target id (or `Profile.originalTargetFitID`).
    public var id: String
    public var name: String
    /// The profile's active target.
    public var isActive: Bool
    /// A fit for it is cached: switching is instant.
    public var isInstant: Bool
    /// The cached fit was edited by hand.
    public var edited: Bool
    /// Selectable: instant, or refittable with the target in the library.
    public var isAvailable: Bool
}

extension AppModel {
    /// Library categories offered for a profile kind.
    static func targetCategories(for kind: Profile.Kind) -> [TargetCategory] {
        switch kind {
        case .headphones: return [.headphoneOverEar, .headphoneInEar, .custom]
        case .speakers: return [.room, .cinema, .custom]
        case .other: return TargetCategory.allCases
        }
    }

    /// Target choices for `profile`: its cached fits (instant) first, most recently used first, then the library
    /// targets that suit its kind (refit from the stored measurement, or unavailable when it can't be refitted).
    public func targetChoices(for profile: Profile) -> [TargetChoice] {
        let active = profile.activeTargetFitID
        let refittable = profile.refitUnavailableReason == nil
        var out: [TargetChoice] = []
        for id in profile.instantTargetIDs {
            let f = profile.cachedFit(for: id)
            let name = targets.curve(id: id)?.displayName ?? f?.targetName
                ?? (id == Profile.originalTargetFitID ? "Original filters" : id)
            out.append(TargetChoice(id: id, name: name, isActive: id == active, isInstant: true, edited: f?.edited ?? false,
                                    isAvailable: true))
        }
        if !out.contains(where: { $0.id == active }), let id = profile.targetID {
            out.insert(TargetChoice(id: id, name: targets.curve(id: id)?.displayName ?? TargetCurve.retiredBuiltIns[id]?.name ?? id, isActive: true, isInstant: true,
                                    edited: false, isAvailable: true), at: 0)
        }
        let seen = Set(out.map(\.id))
        for t in targets.targets(for: Self.targetCategories(for: profile.kind)) where !seen.contains(t.id) {
            out.append(TargetChoice(id: t.id, name: t.displayName, isActive: false, isInstant: false, edited: false,
                                    isAvailable: refittable))
        }
        return out
    }

    /// Switches the stored profile `id` to `targetID` without recalibrating and saves it: a cached fit is
    /// applied at once, otherwise the stored measurement is refitted off the main thread (`refit` forces that
    /// even when a fit is cached). Saving goes through the store, so a running engine picks the new EQ up with
    /// its usual glitch-free profile swap.
    @discardableResult
    public func retargetProfile(id: UUID, to targetID: String, refit: Bool = false) async throws -> RetargetReport {
        guard let start = profile(id: id) else { throw RetargetError.notRefittable("The profile no longer exists.") }
        let now = environment.now()
        let result: (profile: Profile, report: RetargetReport)
        if !refit, let switched = start.switchedToCachedTarget(targetID, now: now) {
            result = switched
        } else {
            guard let curve = targets.curve(id: targetID) else {
                throw RetargetError.notRefittable("The target “\(targetID)” is not in the library any more.")
            }
            result = try await Task.detached(priority: .userInitiated) {
                try ProfileRetargeting.retarget(start, to: curve, refit: refit, now: now)
            }.value
        }
        guard !result.report.alreadyActive else { return result.report }
        // The profile may have been changed (renamed, edited) while fitting: apply the fit to the latest copy.
        var toSave = result.profile
        if let latest = profile(id: id), latest != start, let fit = result.profile.cachedFit(for: targetID) {
            toSave = latest
            toSave.activateTargetFit(fit, now: now)
        }
        try save(toSave)
        return result.report
    }

    // MARK: Custom targets (T48)

    /// Profiles whose active target is `targetID`.
    public func profilesUsingTarget(_ targetID: String) -> [Profile] {
        profiles.filter { $0.targetID == targetID }
    }

    /// Profiles that only keep a cached fit for `targetID` (it stays switchable from its stored snapshot).
    public func profilesCachingTarget(_ targetID: String) -> [Profile] {
        profiles.filter { $0.targetID != targetID && $0.cachedFit(for: targetID) != nil }
    }

    /// Removes a custom target from the library (file to the Trash). Refused with `TargetLibraryError.inUse` while it
    /// is any profile's active target; profiles that only cached a fit for it keep that fit (its curve snapshot is
    /// stored with the profile), they just can't refit to it any more.
    public func removeTarget(id: String) throws {
        let users = profilesUsingTarget(id)
        if !users.isEmpty {
            throw TargetLibraryError.inUse(id: id, name: targets.curve(id: id)?.displayName ?? id, profiles: users.map(\.name))
        }
        try targets.remove(id: id, trash: environment.trash)
        reloadStoreState()
    }

    /// Saves an edited target as a user target (new when `id` is nil, else overwrites that user target) and refreshes
    /// the views that list targets.
    @discardableResult
    public func saveUserTarget(_ target: EditableTarget, name: String, id: String? = nil, sourceID: String? = nil,
                               sourceName: String? = nil) throws -> TargetCurve {
        let c = try targets.saveUserTarget(target, name: name, id: id, sourceID: sourceID, sourceName: sourceName)
        reloadStoreState()
        return c
    }

    /// Renames a custom target and refreshes the views.
    public func renameTarget(id: String, to name: String) throws {
        try targets.rename(id: id, to: name)
        reloadStoreState()
    }

    /// Duplicates a target as a new user target and refreshes the views.
    @discardableResult
    public func duplicateTarget(id: String) throws -> TargetCurve {
        let c = try targets.duplicate(id: id)
        reloadStoreState()
        return c
    }

    /// Menu action: retargets the active profile, reporting failures in the menu's error banner.
    public func retargetActiveProfile(to targetID: String) async {
        guard let p = activeProfile?.profile else { return }
        do { try await retargetProfile(id: p.id, to: targetID) } catch {
            self.error = UserFacingError(title: "Couldn't switch the target",
                                         message: (error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
    }
}
