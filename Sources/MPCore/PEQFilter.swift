import Foundation

/// One parametric EQ band. Data model only; coefficient math lives in Biquad.
public struct PEQFilter: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case peaking, lowShelf, highShelf, lowPass, highPass
        /// T77: broad spectral tilt pivoting at `frequency`: −gainDB/2 below, +gainDB/2 above, 0 dB at the pivot
        /// (positive gain = brighter). `q` sets how broad the transition is (RBJ shelf Q; ≈ 0.4 is a gentle tilt).
        case tilt
    }
    public var kind: Kind
    public var frequency: Double   // Hz
    public var gainDB: Double      // ignored for lowPass/highPass; tilt: total low-to-high change
    public var q: Double
    public var enabled: Bool

    public init(kind: Kind = .peaking, frequency: Double, gainDB: Double, q: Double, enabled: Bool = true) {
        self.kind = kind; self.frequency = frequency; self.gainDB = gainDB; self.q = q; self.enabled = enabled
    }
}

public extension PEQFilter {
    /// T77: this tilt as one shelf plus a broadband gain with exactly the same response, for formats that have no
    /// tilt: a high shelf of +gainDB with −gainDB/2 when the tilt rises, a low shelf of −gainDB (a boost) with
    /// +gainDB/2 when it falls. The shelf is always a boost and the gain offset always ≤ 0, so the peak level of
    /// the decomposition is the tilt's own. Same pivot, Q and enabled state; a disabled tilt gives a disabled
    /// shelf and no offset. nil for every other kind.
    var tiltAsShelf: (shelf: PEQFilter, gainOffsetDB: Double)? {
        guard kind == .tilt else { return nil }
        let rising = gainDB >= 0
        let shelf = PEQFilter(kind: rising ? .highShelf : .lowShelf, frequency: frequency,
                              gainDB: abs(gainDB), q: q, enabled: enabled)
        return (shelf, enabled ? -abs(gainDB) / 2 : 0)
    }
}
