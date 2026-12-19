import Foundation
import RTCore
import RTFit
import RTProfile

/// T80: `fit --phase` — collects the per-position sweep measurements behind a (usually averaged) measurement file,
/// runs `PhaseFitter` and turns the result into the profile's `PhaseCorrection`, or into the reason it was refused.
enum PhaseSupport {
    /// The `phase` object of `fit --json`.
    struct Output: Encodable, Equatable {
        /// False = refused; `reason` says why and the profile has no phase correction.
        var applied: Bool
        var reason: String?
        var latencyMS: Double?
        var bandMinHz: Double?
        var bandMaxHz: Double?
        /// Positions used (the smaller of left and right).
        var positions: Int?
        /// Agreement between the positions over the band, 0…1 (the lower of left and right).
        var agreement: Double?
        var maxCorrectionDeg: Double?
        var maxGroupDelayMS: Double?
        /// Magnitude error of the realised all-pass, dB.
        var rippleDB: Double?
        var perChannel: Bool?
    }

    /// One fitter input from a measurement file. The response before the (magnitude-only) mic calibration is used
    /// when the file has it: the minimum phase is derived from the magnitude, so both must describe the same chain.
    static func position(_ doc: MeasurementDocument) -> PhasePosition {
        var response = doc.uncalibratedResponse ?? doc.response
        if doc.method == "moving-mic" { response.phaseDeg = nil }
        return PhasePosition(response: response, usableRange: doc.quality?.usableClosedRange,
                             failed: doc.quality?.verdict.lowercased() == "fail")
    }

    /// The positions behind `doc`: the files an `average` was made from (looked up as written, then next to the
    /// averaged file), or `doc` itself. Throws a refusal when an input file is missing.
    static func positions(of doc: MeasurementDocument, path: String) throws -> [PhasePosition] {
        guard let inputs = doc.averagedFrom, !inputs.isEmpty else { return [position(doc)] }
        let dir = fileURL(path).deletingLastPathComponent()
        return try inputs.map { p in
            if let d = try? MeasurementDocument.load(p) { return position(d) }
            let beside = dir.appendingPathComponent((p as NSString).lastPathComponent).path
            if let d = try? MeasurementDocument.load(beside) { return position(d) }
            throw PhaseFitRefusal.noPhaseData("the averaged file's position measurement \(p) cannot be read")
        }
    }

    static func correction(from fit: PhaseFit) -> PhaseCorrection {
        func curve(_ c: PhaseChannelFit) -> PhaseCorrection.Curve {
            PhaseCorrection.Curve(frequencies: c.curve.frequencies, phaseDeg: c.curve.phaseDeg)
        }
        let lo = max(fit.left.bandMin, fit.right?.bandMin ?? fit.left.bandMin)
        let hi = min(fit.left.bandMax, fit.right?.bandMax ?? fit.left.bandMax)
        return PhaseCorrection(latencyMS: fit.latencyMS, left: curve(fit.left), right: fit.right.map(curve),
                               bandMinHz: fit.left.bandMin == fit.right?.bandMin ?? fit.left.bandMin ? fit.left.bandMin : lo,
                               bandMaxHz: hi, positions: min(fit.left.positions, fit.right?.positions ?? fit.left.positions))
    }

    /// Fits the correction for one measurement set (`right == nil`) or a left/right pair. Never throws: a refusal
    /// comes back as `(nil, output)` with the reason.
    static func fit(left: (MeasurementDocument, String), right: (MeasurementDocument, String)?,
                    sampleRate: Double) -> (PhaseCorrection?, Output) {
        var cfg = PhaseFitConfig()
        cfg.sampleRate = min(sampleRate, PhaseCorrection.maxSampleRate)
        do {
            let fit: PhaseFit
            if let right {
                let l: [PhasePosition], r: [PhasePosition]
                do { l = try positions(of: left.0, path: left.1) } catch let e as PhaseFitRefusal { throw PhaseFitRefusal.channel("Left", e) }
                do { r = try positions(of: right.0, path: right.1) } catch let e as PhaseFitRefusal { throw PhaseFitRefusal.channel("Right", e) }
                fit = try PhaseFitter.fit(left: l, right: r, config: cfg)
            } else {
                fit = try PhaseFitter.fit(positions: try positions(of: left.0, path: left.1), config: cfg)
            }
            let pc = correction(from: fit)
            let chans = [fit.left] + (fit.right.map { [$0] } ?? [])
            return (pc, Output(applied: true, reason: nil, latencyMS: fit.latencyMS, bandMinHz: pc.bandMinHz, bandMaxHz: pc.bandMaxHz,
                               positions: pc.positions, agreement: chans.map(\.meanCoherence).min(),
                               maxCorrectionDeg: chans.map(\.maxCorrectionDeg).max(),
                               maxGroupDelayMS: chans.map(\.maxGroupDelayMS).max(), rippleDB: fit.rippleDB,
                               perChannel: fit.right != nil))
        } catch {
            return (nil, Output(applied: false, reason: (error as? PhaseFitRefusal)?.description ?? "\(error)"))
        }
    }

    /// Text lines for the human output.
    static func lines(_ o: Output, sampleRate: Double) -> [String] {
        guard o.applied, let ms = o.latencyMS else {
            return ["Phase correction: not applied. \(o.reason ?? "")"]
        }
        var l = [String(format: "Phase correction: on, %.0f–%.0f Hz, adds %.1f ms of latency (up to %.0f° / %.1f ms of group delay removed, "
                        + "%d positions, agreement %.2f, all-pass ripple %.2f dB)%@",
                        o.bandMinHz ?? 0, o.bandMaxHz ?? 0, ms, o.maxCorrectionDeg ?? 0, o.maxGroupDelayMS ?? 0, o.positions ?? 0,
                        o.agreement ?? 0, o.rippleDB ?? 0, o.perChannel == true ? ", separate left/right curves" : "")]
        if sampleRate > PhaseCorrection.maxSampleRate {
            l.append(String(format: "warning: phase correction is not applied above %.0f kHz", PhaseCorrection.maxSampleRate / 1000))
        }
        return l
    }
}
