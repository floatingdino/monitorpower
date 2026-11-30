import Foundation
import MPCore

/// What kind of playback system a target is meant for.
public enum TargetCategory: String, Codable, Sendable, CaseIterable {
    /// Loudspeakers measured in a room (in-room steady-state response).
    case room
    /// Over-ear / on-ear headphones.
    case headphoneOverEar = "headphone-over-ear"
    /// In-ear monitors / earbuds.
    case headphoneInEar = "headphone-in-ear"
    /// Cinema / dubbing-stage curves (e.g. the X-curve).
    case cinema
    /// User-imported or user-built curves.
    case custom
}

/// Parameters of the generic room target:
/// `level(f) = shelf(f) + tilt · log2(f / pivot) − Σ rollOff_i(f)`.
///
/// - The bass shelf is a smooth logistic in log-frequency, `gain / (1 + (f / corner)²)`:
///   it is `gain` dB well below the corner, exactly `gain / 2` at the corner and falls
///   ~12 dB/octave (in dB-of-shelf terms) above it.
/// - The tilt is exactly linear in log-frequency and is 0 dB at `tiltPivotHz`.
/// - Each roll-off adds `dBPerOctave · log2(f / cornerHz)` of attenuation above its corner
///   (and nothing below it); roll-offs are cumulative, so two segments give a two-slope knee.
public struct RoomTargetParameters: Codable, Equatable, Hashable, Sendable {
    /// One high-frequency roll-off segment.
    public struct RollOff: Codable, Equatable, Hashable, Sendable {
        /// Frequency (Hz) above which this segment attenuates.
        public var cornerHz: Double
        /// Additional attenuation per octave above `cornerHz` (positive = more cut).
        public var dBPerOctave: Double

        /// Creates a roll-off segment.
        public init(cornerHz: Double, dBPerOctave: Double) {
            self.cornerHz = cornerHz
            self.dBPerOctave = dBPerOctave
        }
    }

    /// Low-shelf boost in dB (applies well below `bassShelfCornerHz`). 0 disables the shelf.
    public var bassShelfGainDB: Double
    /// Half-gain frequency of the bass shelf, Hz.
    public var bassShelfCornerHz: Double
    /// Linear-in-log-frequency tilt, dB per octave (negative = downward slope).
    public var tiltDBPerOctave: Double
    /// Frequency (Hz) where the tilt contributes 0 dB.
    public var tiltPivotHz: Double
    /// Optional high-frequency roll-off segments (empty = none).
    public var highRollOffs: [RollOff]

    /// Creates room-target parameters. Defaults give a flat curve.
    public init(
        bassShelfGainDB: Double = 0,
        bassShelfCornerHz: Double = 100,
        tiltDBPerOctave: Double = 0,
        tiltPivotHz: Double = 1000,
        highRollOffs: [RollOff] = []
    ) {
        self.bassShelfGainDB = bassShelfGainDB
        self.bassShelfCornerHz = bassShelfCornerHz
        self.tiltDBPerOctave = tiltDBPerOctave
        self.tiltPivotHz = tiltPivotHz
        self.highRollOffs = highRollOffs
    }

    /// Contribution of the bass shelf alone at `frequency` (Hz), in dB.
    public func shelfLevel(at frequency: Double) -> Double {
        guard bassShelfGainDB != 0, bassShelfCornerHz > 0 else { return 0 }
        let r = frequency / bassShelfCornerHz
        return bassShelfGainDB / (1 + r * r)
    }

    /// Target level in dB at `frequency` (Hz, > 0).
    public func level(at frequency: Double) -> Double {
        precondition(frequency > 0, "frequency must be > 0")
        var db = shelfLevel(at: frequency)
        if tiltDBPerOctave != 0 { db += tiltDBPerOctave * log2(frequency / tiltPivotHz) }
        for r in highRollOffs where frequency > r.cornerHz {
            db -= r.dBPerOctave * log2(frequency / r.cornerHz)
        }
        return db
    }
}

/// A target frequency response that measurements are fitted towards.
///
/// Targets are relative: only the shape matters, absolute level is normalised by the fitter.
/// A target can be evaluated on any frequency grid with ``response(on:)``.
public struct TargetCurve: Identifiable, Codable, Equatable, Sendable {
    /// How the curve's level is computed.
    public enum Shape: Codable, Equatable, Sendable {
        /// 0 dB at every frequency.
        case flat
        /// Generated from parameters (bass shelf + tilt + roll-offs).
        case parametric(RoomTargetParameters)
        /// Tabulated points, linearly interpolated in log-frequency and held flat at the end
        /// values outside the tabulated range. Phase, if any, is ignored.
        case tabulated(FrequencyResponse)
    }

    /// Stable identifier, e.g. `"headphone.harman-oe-2018"`.
    public var id: String
    /// Human-readable name for pickers.
    public var displayName: String
    /// Intended playback system.
    public var category: TargetCategory
    /// One or two sentences describing the curve.
    public var description: String
    /// Source / attribution / licence note.
    public var attribution: String
    /// True when the curve only approximates a published curve (not digitised data).
    public var isApproximation: Bool
    /// How the level is computed.
    public var shape: Shape
    /// T48: optional "limit correction to" range. Fits to this target only correct inside it (the fit band is
    /// intersected with it); absent from the JSON when nil.
    public var correctionLimit: TargetCorrectionLimit?
    /// T48: the editor nodes a custom target was made from (the curve itself is `shape`, sampled from them), so
    /// it reopens in the target editor exactly. nil for built-in and imported curves; absent from the JSON when nil.
    public var editorData: TargetEditorData?

    /// Creates a target curve.
    public init(
        id: String,
        displayName: String,
        category: TargetCategory,
        description: String = "",
        attribution: String = "",
        isApproximation: Bool = false,
        shape: Shape,
        correctionLimit: TargetCorrectionLimit? = nil,
        editorData: TargetEditorData? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.category = category
        self.description = description
        self.attribution = attribution
        self.isApproximation = isApproximation
        self.shape = shape
        self.correctionLimit = correctionLimit
        self.editorData = editorData
    }

    /// Target level in dB at a single frequency (Hz, > 0).
    public func level(at frequency: Double) -> Double {
        switch shape {
        case .flat: return 0
        case .parametric(let p): return p.level(at: frequency)
        case .tabulated(let r): return LogInterpolation.magnitude(of: r, at: frequency)
        }
    }

    /// Evaluates the target on `frequencies` (Hz, ascending, > 0). The result has no phase.
    public func response(on frequencies: [Double]) -> FrequencyResponse {
        precondition(frequencies.allSatisfy { $0 > 0 }, "frequencies must be > 0")
        let mags: [Double]
        switch shape {
        case .flat:
            mags = Array(repeating: 0, count: frequencies.count)
        case .parametric(let p):
            mags = frequencies.map { p.level(at: $0) }
        case .tabulated(let r):
            mags = LogInterpolation.magnitudes(of: r, on: frequencies)
        }
        return FrequencyResponse(frequencies: frequencies, magnitudeDB: mags)
    }
}
