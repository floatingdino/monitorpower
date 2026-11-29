import Foundation

/// One parametric EQ band. Data model only; coefficient math lives in Biquad.
public struct PEQFilter: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case peaking, lowShelf, highShelf, lowPass, highPass
    }
    public var kind: Kind
    public var frequency: Double   // Hz
    public var gainDB: Double      // ignored for lowPass/highPass
    public var q: Double
    public var enabled: Bool

    public init(kind: Kind = .peaking, frequency: Double, gainDB: Double, q: Double, enabled: Bool = true) {
        self.kind = kind; self.frequency = frequency; self.gainDB = gainDB; self.q = q; self.enabled = enabled
    }
}
