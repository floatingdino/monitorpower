import Foundation
import RTCore
import RTFit
import RTMeasure
import RTProfile

/// T83: the wizard's opt-in phase correction — what the fitter made of the measured positions.
public enum PhaseCorrectionStatus: Equatable, Sendable {
    /// Fitted: goes into the saved profile. `agreement` is the positions' agreement over the band (0…1).
    case fitted(PhaseCorrection, agreement: Double, maxDegrees: Double)
    /// Refused: the reason, as shown. The profile is saved without a phase correction.
    case refused(String)

    public var correction: PhaseCorrection? {
        if case .fitted(let c, _, _) = self { return c }
        return nil
    }

    /// One line for the fit step.
    public var text: String {
        switch self {
        case let .fitted(c, agreement, deg):
            let band = c.bandMinHz.flatMap { lo in c.bandMaxHz.map { hi in String(format: "%.0f–%.0f Hz", lo, hi) } } ?? "the low end"
            return String(format: "Phase correction over %@: adds %.0f ms of latency to everything you play "
                          + "(up to %.0f° corrected, positions agree %.0f %%). Not checked by the verification sweep.",
                          band, c.latencyMS, deg, agreement * 100)
        case .refused(let reason):
            return "Phase correction left out. \(reason)"
        }
    }
}

public enum WizardPhaseFit {
    static func position(_ m: PositionMeasurement, movingMic: Bool) -> PhasePosition {
        // Before the magnitude-only mic calibration: magnitude and phase must describe the same chain.
        var response = m.uncalibrated
        if movingMic { response.phaseDeg = nil }
        return PhasePosition(response: response, usableRange: m.quality.usableRange, failed: m.quality.verdict == .fail)
    }

    /// Fits the correction from the wizard's positions (`right` nil = both speakers measured together or one
    /// speaker). Never throws: a refusal is a status.
    public static func fit(left: MeasurementOutcome, right: MeasurementOutcome?) -> PhaseCorrectionStatus {
        var cfg = PhaseFitConfig()
        cfg.sampleRate = min(left.sampleRate, PhaseCorrection.maxSampleRate)
        func positions(_ o: MeasurementOutcome) -> [PhasePosition] { o.positions.map { position($0, movingMic: o.movingMic != nil) } }
        func curve(_ c: PhaseChannelFit) -> PhaseCorrection.Curve { .init(frequencies: c.curve.frequencies, phaseDeg: c.curve.phaseDeg) }
        do {
            let fit = try right.map { try PhaseFitter.fit(left: positions(left), right: positions($0), config: cfg) }
                ?? PhaseFitter.fit(positions: positions(left), config: cfg)
            let chans = [fit.left] + (fit.right.map { [$0] } ?? [])
            let pc = PhaseCorrection(latencyMS: fit.latencyMS, left: curve(fit.left), right: fit.right.map(curve),
                                     bandMinHz: chans.map(\.bandMin).max(), bandMaxHz: chans.map(\.bandMax).min(),
                                     positions: chans.map(\.positions).min())
            return .fitted(pc, agreement: chans.map(\.meanCoherence).min() ?? 0, maxDegrees: chans.map(\.maxCorrectionDeg).max() ?? 0)
        } catch {
            return .refused((error as? PhaseFitRefusal)?.description ?? "\(error)")
        }
    }
}
