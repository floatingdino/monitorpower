import Foundation
import MPProfile

// T35: per-profile bass/treble/tilt trims from the menu and the profile editor. A change is saved to the profile at once;
// the store observer makes the resolver re-resolve, and the engine crossfades (20 ms) to the effective program
// (fitted EQ + trim shelves, `ToneTrimming.effective`), so sliders apply live without a refit or a restart.

extension AppModel {
    /// Slider step (dB) for every trim.
    public static let toneTrimStep = 0.5

    /// Sets the trims of profile `id` (clamped, snapped to `toneTrimStep`, roll-off protection edge from its stored
    /// measurement) and saves it. Returns the saved profile, nil when it doesn't exist or saving failed (`error` set).
    @discardableResult
    public func setTrims(_ trims: ToneTrims, forProfile id: UUID) -> Profile? {
        guard var p = profile(id: id) else { return nil }
        let snapped = ToneTrims(bassDB: Self.snap(trims.bassDB), trebleDB: Self.snap(trims.trebleDB),
                                tiltDB: Self.snap(trims.tiltDB))
        let t = ToneTrimming.prepared(snapped, for: p)
        guard t != p.trims else { return p }
        p.trims = t
        do { return try save(p) } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't save the tone trims")
            return nil
        }
    }

    /// Puts every trim of profile `id` back to 0 (the fitted correction alone).
    @discardableResult
    public func resetTrims(forProfile id: UUID) -> Profile? { setTrims(.zero, forProfile: id) }

    /// Changes one trim of the profile active on the current output (the menu sliders).
    public func setActiveTrim(bass: Double? = nil, treble: Double? = nil, tilt: Double? = nil) {
        guard let p = activeProfile?.profile else { return }
        var t = p.trims
        if let bass { t.bassDB = bass }
        if let treble { t.trebleDB = treble }
        if let tilt { t.tiltDB = tilt }
        setTrims(t, forProfile: p.id)
    }

    static func snap(_ v: Double) -> Double { (v / toneTrimStep).rounded() * toneTrimStep }
}

extension ProfileManagerModel {
    /// Trims of the selected profile.
    public var selectedTrims: ToneTrims { draft?.trims ?? .zero }

    /// Changes one trim of the selected profile: saved and applied at once, independent of the draft's Save (the
    /// draft's own trims follow, so a later Save keeps them).
    public func setTrim(bass: Double? = nil, treble: Double? = nil, tilt: Double? = nil) {
        var t = selectedTrims
        if let bass { t.bassDB = bass }
        if let treble { t.trebleDB = treble }
        if let tilt { t.tiltDB = tilt }
        applyTrims(t)
    }

    /// Every trim of the selected profile back to 0.
    public func resetTrims() { applyTrims(.zero) }

    /// The roll-off note for the selected profile's trims, if the bass boost was limited.
    public var trimNote: String? { draft?.trimShelves.note }
}
