import Foundation
import RTCore
import RTEngine
import RTFit
import RTProfile

/// T35 glue between RTProfile's tone trims and RTFit: the headroom helper the composition uses
/// (`PEQFitter.preamp(for:sampleRate:)`, the same rule the fitter sets the preamp with) and the protected low
/// roll-off edge from a profile's stored measurement (`PEQFitter.regions(measurement:config:)`, T32).
public enum ToneTrimming {
    /// Sample rate a profile's filters are designed for (the recipe's, else 48 kHz).
    static func sampleRate(of p: Profile) -> Double { p.fitRecipe?.sampleRate ?? 48_000 }

    /// RTFit's headroom helper, memoised (the sweep part costs a few ms per call and the same fitted cascade is
    /// asked for again on every slider step).
    public static func headroom(sampleRate: Double) -> ToneTrimComposer.Headroom {
        { filters in HeadroomCache.shared.preamp(filters, sampleRate: sampleRate) }
    }

    /// The profile as the engine plays it and the exports write it: fitted EQ + trim shelves, preamp recomputed
    /// with RTFit's helper. Zero trims return the profile unchanged.
    public static func effective(_ p: Profile) -> Profile {
        p.trims.isZero ? p : p.applyingTrims(headroom: headroom(sampleRate: sampleRate(of: p)))
    }

    /// Makes `resolver` hand engines the effective profiles (main pair and per-pair lanes), with the listener's hearing
    /// layer (HL2) on top when `hearing` is given and active for the profile (`HearingLayering.rendered`). Call again
    /// whenever the hearing settings change: setting the transform re-applies the engine's profile live.
    public static func install(on resolver: ProfileResolver, hearing: HearingSettings? = nil) {
        HearingLayering.install(on: resolver, hearing: hearing)
    }

    /// Upper edge (Hz) of the protected low roll-off region of the profile's stored measurement(s) (the highest of
    /// left/right), nil when there is no measurement (imports: trims apply as they are) or no low protection.
    public static func protectionEdge(for p: Profile) -> Double? {
        guard let plan = try? p.refitPlan(), plan.basis != .filterResponse,
              let settings = try? ProfileRetargeting.settings(for: plan.recipe) else { return nil }
        let edges = [plan.left, plan.right].compactMap { $0 }.compactMap { m -> Double? in
            PEQFitter.regions(measurement: m, config: settings.config)
                .filter { $0.reason == .rolloffLow || $0.reason == .edgeGuardLow }
                .map(\.highHz).max()
        }
        return edges.max()
    }

    /// `trims` for profile `p` with the protection edge filled in from its measurement.
    public static func prepared(_ trims: ToneTrims, for p: Profile) -> ToneTrims {
        trims.isZero ? trims.withProtectionEdge(nil) : trims.withProtectionEdge(protectionEdge(for: p))
    }

    /// A plot-ready predicted response: raw measurement + effective EQ (filters only, like `AppModel.plot(for:)`).
    static func predicted(raw: FrequencyResponse, profile: Profile, channel: AudioChannel = .left) -> FrequencyResponse {
        let eq = FilterCascade.response(filters: profile.eq(for: channel).filters, frequencies: raw.frequencies,
                                        sampleRate: sampleRate(of: profile))
        return FrequencyResponse(frequencies: raw.frequencies, magnitudeDB: zip(raw.magnitudeDB, eq.magnitudeDB).map(+))
    }
}

/// Small thread-safe memo for `PEQFitter.preamp` (the engine calls the transform on its queue, the UI on the main
/// actor).
final class HeadroomCache: @unchecked Sendable {
    static let shared = HeadroomCache()
    private let lock = NSLock()
    private var entries: [String: Double] = [:]
    private var order: [String] = []
    private let capacity = 64

    func preamp(_ filters: [PEQFilter], sampleRate: Double) -> Double {
        let key = Self.key(filters, sampleRate)
        if let v = lock.withLock({ entries[key] }) { return v }
        let v = PEQFitter.preamp(for: filters, sampleRate: sampleRate)
        lock.withLock {
            if entries[key] == nil {
                entries[key] = v; order.append(key)
                if order.count > capacity { entries.removeValue(forKey: order.removeFirst()) }
            }
        }
        return v
    }

    static func key(_ filters: [PEQFilter], _ fs: Double) -> String {
        var s = "\(fs)"
        for f in filters where f.enabled { s += "|\(f.kind.rawValue),\(f.frequency),\(f.gainDB),\(f.q)" }
        return s
    }
}
