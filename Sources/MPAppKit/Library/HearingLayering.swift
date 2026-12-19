import Foundation
import MPCore
import MPEngine
import MPProfile

/// HL2 glue between MPProfile's hearing layer (`HearingLayer`, `Profile.applyingHearing`) and the app: the render
/// transform the engines play (tone trims, then the hearing layer, preamp recomputed with MPFit's headroom helper) and
/// a memo of the solved filter banks.
///
/// The hearing layer is personal, not a property of the device: it is only ever added here, on the way to the engine.
/// `ToneTrimming.effective` (what the exports and the profile editor use) never includes it.
public enum HearingLayering {
    /// The layer's filters for a profile of `kind` at `sampleRate` (`HearingLayer.filters(for:kind:sampleRate:)`),
    /// memoised: the bank solve takes a few ms and the engine asks again on every resolve.
    public static func filters(for settings: HearingSettings, kind: Profile.Kind,
                               sampleRate: Double = HearingLayer.defaultSampleRate) -> HearingFilters {
        guard settings.isActive(for: kind) else { return .none }
        return FilterCache.shared.filters(settings, kind: kind, sampleRate: sampleRate)
    }

    /// The hearing layer (only) on a profile that already has its trims composed, preamp lowered with MPFit's headroom
    /// helper. Unchanged when `hearing` is nil or not active for the profile's kind.
    public static func applying(_ hearing: HearingSettings?, to p: Profile) -> Profile {
        guard let hearing, hearing.isActive(for: p.kind) else { return p }
        let fs = ToneTrimming.sampleRate(of: p)
        let f = filters(for: hearing, kind: p.kind, sampleRate: fs)
        return f.isEmpty ? p : p.applyingHearing(f, headroom: ToneTrimming.headroom(sampleRate: fs))
    }

    /// The profile as the engine plays it: fitted EQ → tone trims (`ToneTrimming.effective`) → hearing layer, the
    /// preamp recomputed after each step (never raised). Not for exports.
    public static func rendered(_ p: Profile, hearing: HearingSettings?) -> Profile {
        applying(hearing, to: ToneTrimming.effective(p))
    }

    /// Whether the layer changes what `profile` plays: a profile is resolved, the layer is switched on and covers its
    /// kind, and it builds at least one filter (an audiogram within normal hearing builds none).
    public static func changes(_ profile: Profile?, hearing: HearingSettings?) -> Bool {
        guard let profile, let hearing, hearing.isActive(for: profile.kind) else { return false }
        return !filters(for: hearing, kind: profile.kind, sampleRate: ToneTrimming.sampleRate(of: profile)).isEmpty
    }

    /// Makes `resolver` hand engines `rendered(_:hearing:)` profiles (main pair and per-pair lanes). Setting the
    /// transform again re-applies the attached engine's profile, so calling this after every settings change updates
    /// the sound live.
    public static func install(on resolver: ProfileResolver, hearing: HearingSettings?) {
        resolver.renderTransform = { rendered($0, hearing: hearing) }
    }

    /// Thread-safe memo of solved banks (the engine calls the transform on its queue, the UI on the main actor).
    final class FilterCache: @unchecked Sendable {
        static let shared = FilterCache()
        private struct Key: Hashable {
            var settings: HearingSettings
            var perEar: Bool
            var sampleRate: Double
        }
        private let lock = NSLock()
        private var entries: [Key: HearingFilters] = [:]
        private var order: [Key] = []
        private let capacity = 16

        func filters(_ s: HearingSettings, kind: Profile.Kind, sampleRate: Double) -> HearingFilters {
            // Only what the layer depends on: `enabled` and `applyToSpeakers` are scope, checked by the caller.
            var norm = s
            norm.enabled = true
            norm.applyToSpeakers = true
            if norm.sameForBothEars { norm.right = norm.left }
            if norm.notch?.enabled == false { norm.notch = nil }
            let perEar = kind == .headphones
            let key = Key(settings: norm, perEar: perEar, sampleRate: sampleRate)
            if let v = lock.withLock({ entries[key] }) { return v }
            let v = HearingLayer.filters(for: norm, kind: perEar ? .headphones : .speakers, sampleRate: sampleRate)
            lock.withLock {
                if entries[key] == nil {
                    entries[key] = v; order.append(key)
                    if order.count > capacity { entries.removeValue(forKey: order.removeFirst()) }
                }
            }
            return v
        }
    }
}
