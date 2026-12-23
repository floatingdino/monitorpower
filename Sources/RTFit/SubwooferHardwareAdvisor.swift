import Foundation
import RTCore

/// SB11: where to set a subwoofer's own low-pass, volume and phase switch when it plays from the same output as the
/// main speakers, so Roomtone has no crossover to apply (`docs/subwoofers.md`).
///
/// From a measurement of the main speakers alone and one of the subwoofer alone (its low-pass fully open, its phase
/// switch at 0°), every low-pass frequency, volume change and polarity the hardware offers is tried on a model of the
/// sub's low-pass, and the combination whose predicted sum with the mains lies closest to the target is the advice:
/// the setting that leaves the least for the EQ to do.
///
/// With phase on a shared time base (both measurements taken with the loopback timing reference) the sum is complex
/// and the phase switch is part of the advice. Without it the magnitudes are added (the speakers taken to be in
/// phase), and the phase switch is left to the listener.
///
/// ``identify(mains:sub:combined:options:)`` runs the same search against a measurement of both playing together, to
/// read back where the knobs actually are: dial markings are rough, so the advice is reached in a few sweeps.
public enum SubwooferHardwareAdvisor {
    /// One position of the subwoofer's controls.
    public struct Setting: Equatable, Sendable {
        /// Low-pass (crossover) frequency, Hz.
        public var lowPassHz: Double
        /// Volume relative to where it was when the sub was measured, dB.
        public var gainDB: Double
        /// Phase switch at 180°.
        public var inverted: Bool

        public init(lowPassHz: Double, gainDB: Double, inverted: Bool) {
            self.lowPassHz = lowPassHz; self.gainDB = gainDB; self.inverted = inverted
        }
    }

    public struct Options: Equatable, Sendable {
        /// The sub's low-pass: ``Crossover/Slope/bw2`` (12 dB/oct) or ``Crossover/Slope/lr4`` (24 dB/oct).
        public var slope: Crossover.Slope
        /// Range of the sub's low-pass knob, Hz, and the search step.
        public var lowPassRange: ClosedRange<Double>
        public var lowPassStepHz: Double
        /// Volume changes tried, dB, and the search step.
        public var gainRange: ClosedRange<Double>
        public var gainStepDB: Double
        /// Top of the band the sum is judged over, Hz (the bottom is where the sub's own response gives out).
        public var bandMax: Double
        /// Band over which the target is level-aligned to the mains, Hz.
        public var referenceBand: ClosedRange<Double>
        public var sampleRate: Double

        public init(slope: Crossover.Slope = .lr4, lowPassRange: ClosedRange<Double> = 40...200, lowPassStepHz: Double = 5,
                    gainRange: ClosedRange<Double> = -20...10, gainStepDB: Double = 0.5, bandMax: Double = 300,
                    referenceBand: ClosedRange<Double> = 300...2000, sampleRate: Double = 48_000) {
            self.slope = slope; self.lowPassRange = lowPassRange; self.lowPassStepHz = max(1, lowPassStepHz)
            self.gainRange = gainRange; self.gainStepDB = max(0.1, gainStepDB); self.bandMax = bandMax
            self.referenceBand = referenceBand; self.sampleRate = sampleRate
        }
    }

    public struct Advice: Equatable, Sendable {
        public var setting: Setting
        /// False when the measurements share no time base: `setting.inverted` is then not advice (try both).
        public var polarityKnown: Bool
        /// RMS deviation of the predicted sum from the target over `band`, dB, at the advised setting.
        public var errorDB: Double
        /// The same with the controls left where they were (low-pass open, volume unchanged, 0°).
        public var currentErrorDB: Double
        /// Band the sum was judged over, Hz.
        public var band: ClosedRange<Double>
        /// Predicted mains + sub at the advised setting, dB.
        public var predicted: FrequencyResponse
        /// The sub alone at the advised setting, dB.
        public var subBranch: FrequencyResponse
        /// The target on `predicted`'s frequencies, level-aligned to the mains.
        public var target: FrequencyResponse
        public var warnings: [String]
    }

    /// Where the controls are, read from a measurement of mains and sub together.
    public struct Reading: Equatable, Sendable {
        public var setting: Setting
        /// False when the measurements share no time base (`setting.inverted` is then meaningless).
        public var polarityKnown: Bool
        /// RMS difference between the model at `setting` and the measurement, dB (how well the model explains it).
        public var residualDB: Double
        /// The model at `setting`, dB.
        public var modelled: FrequencyResponse
    }

    public enum AdviceError: Error, Equatable, CustomStringConvertible {
        /// The measurements don't both cover the bass.
        case noOverlap
        public var description: String { "the measurements don't both cover the bass (below about 300 Hz)" }
    }

    /// The advice for `mains` and `sub` against `target` (a function of frequency, any level).
    public static func advise(mains: FrequencyResponse, sub: FrequencyResponse, target: ([Double]) -> FrequencyResponse,
                              options: Options = Options()) throws -> Advice {
        let m = try Model(mains: mains, sub: sub, options: options)
        let t = target(m.grid).magnitudeDB
        // The target sits where the mains do above the bass, as the fit will place it.
        let refGrid = FrequencyGrid.logSpaced(fmin: options.referenceBand.lowerBound, fmax: options.referenceBand.upperBound, pointsPerOctave: 12)
        let refTarget = target(refGrid).magnitudeDB
        let diffs = zip(refGrid, refTarget).compactMap { f, tv in mains.magnitude(at: f, extrapolation: .none).map { $0 - tv } }
        let offset = diffs.isEmpty ? (zip(m.mainsDB, t).map(-).reduce(0, +) / Double(m.grid.count)) : diffs.reduce(0, +) / Double(diffs.count)
        let wanted = t.map { $0 + offset }

        let best = m.search(gainRange: options.gainRange) { rms($0, wanted) }
        let open = Setting(lowPassHz: options.lowPassRange.upperBound, gainDB: 0, inverted: false)
        var warnings: [String] = []
        if best.setting.gainDB <= options.gainRange.lowerBound || best.setting.gainDB >= options.gainRange.upperBound {
            warnings.append(String(format: "The volume change is at the end of the %+.0f…%+.0f dB range tried: the subwoofer is far too %@ as it is.",
                                   options.gainRange.lowerBound, options.gainRange.upperBound, best.setting.gainDB < 0 ? "loud" : "quiet"))
        }
        if best.setting.lowPassHz <= options.lowPassRange.lowerBound {
            warnings.append("The low-pass is at the bottom of its range: the main speakers already reach low, so the subwoofer only fills in underneath.")
        } else if best.setting.lowPassHz >= options.lowPassRange.upperBound {
            warnings.append("The low-pass is at the top of its range: the main speakers give out early and the subwoofer is asked to play high.")
        }
        if !m.timed {
            warnings.append("Without a shared timing reference the phase switch can't be worked out: try 0° and 180° and keep the one with more bass around \(Int(best.setting.lowPassHz)) Hz.")
        }
        return Advice(setting: best.setting, polarityKnown: m.timed, errorDB: best.score,
                      currentErrorDB: rms(m.sumDB(open, lowPassOpen: true), wanted), band: m.grid.first!...m.grid.last!,
                      predicted: FrequencyResponse(frequencies: m.grid, magnitudeDB: m.sumDB(best.setting)),
                      subBranch: FrequencyResponse(frequencies: m.grid, magnitudeDB: m.subDB(best.setting)),
                      target: FrequencyResponse(frequencies: m.grid, magnitudeDB: wanted), warnings: warnings)
    }

    /// Reads the controls' position from `combined`, a measurement of mains and sub playing together, given the same
    /// `mains` and `sub` measurements the advice was made from.
    public static func identify(mains: FrequencyResponse, sub: FrequencyResponse, combined: FrequencyResponse,
                                options: Options = Options()) throws -> Reading {
        let m = try Model(mains: mains, sub: sub, options: options)
        guard let c = combined.resampled(to: m.grid, extrapolation: .none)?.magnitudeDB else { throw AdviceError.noOverlap }
        // The knob may be well away from the advice: look a little wider than the advice does.
        let wide = (options.gainRange.lowerBound - 10)...(options.gainRange.upperBound + 10)
        let best = m.search(gainRange: wide) { rms($0, c) }
        return Reading(setting: best.setting, polarityKnown: m.timed, residualDB: best.score,
                       modelled: FrequencyResponse(frequencies: m.grid, magnitudeDB: m.sumDB(best.setting)))
    }

    private static func rms(_ a: [Double], _ b: [Double]) -> Double {
        (zip(a, b).map { ($0 - $1) * ($0 - $1) }.reduce(0, +) / Double(max(1, a.count))).squareRoot()
    }

    /// Mains and sub on the judged band, and the sub's low-pass at every knob position.
    private struct Model {
        let grid: [Double]
        let mains: [Complex], sub: [Complex]
        let mainsDB: [Double]
        let timed: Bool
        let lowPasses: [(hz: Double, h: [Complex])]
        let options: Options

        init(mains: FrequencyResponse, sub: FrequencyResponse, options: Options) throws {
            self.options = options
            let top = options.bandMax
            let lo = max(20, mains.frequencies.first ?? .infinity, sub.frequencies.first ?? .infinity)
            guard lo < 45, (mains.frequencies.last ?? 0) >= top, (sub.frequencies.last ?? 0) >= top else { throw AdviceError.noOverlap }
            // The band starts where the sub's own response gives out: 6 dB under its level in the 40–80 Hz octave.
            // Below that nothing on the dials helps, and counting it would only argue for more volume.
            let full = FrequencyGrid.logSpaced(fmin: lo, fmax: top, pointsPerOctave: 24)
            let s = sub.resampled(to: full)!
            let passband = full.indices.filter { full[$0] >= 40 && full[$0] <= 80 }.map { s.magnitudeDB[$0] }
            let level = passband.reduce(0, +) / Double(max(1, passband.count))
            var first = full.firstIndex { $0 >= 40 } ?? 0
            while first > 0, s.magnitudeDB[first - 1] >= level - 6 { first -= 1 }
            let g = Array(full[first...])
            let useTimed = mains.phaseDeg != nil && sub.phaseDeg != nil
            func complex(_ r: FrequencyResponse) -> [Complex] {
                let x = r.resampled(to: g)!
                return g.indices.map { k in
                    let a = pow(10, x.magnitudeDB[k] / 20), p = useTimed ? (x.phaseDeg?[k] ?? 0) * .pi / 180 : 0
                    return Complex(re: a * cos(p), im: a * sin(p))
                }
            }
            let cm = complex(mains)
            var lps: [(hz: Double, h: [Complex])] = []
            var f = options.lowPassRange.lowerBound
            let fs = options.sampleRate, slope = options.slope
            while f <= options.lowPassRange.upperBound + 1e-9 {
                let x = Crossover(frequency: f, slope: slope)
                lps.append((f, g.map { useTimed ? x.complexResponse(highPass: false, at: $0, sampleRate: fs)
                                               : Complex(re: x.complexResponse(highPass: false, at: $0, sampleRate: fs).magnitude, im: 0) }))
                f += options.lowPassStepHz
            }
            grid = g; timed = useTimed
            self.mains = cm; self.sub = complex(sub)
            mainsDB = cm.map { 20 * log10(max(1e-12, $0.magnitude)) }
            lowPasses = lps
        }

        private func lowPass(_ hz: Double) -> [Complex] {
            lowPasses.min { abs($0.hz - hz) < abs($1.hz - hz) }!.h
        }

        /// The sub alone at `s`, dB.
        func subDB(_ s: Setting) -> [Double] {
            let lp = lowPass(s.lowPassHz)
            return grid.indices.map { 20 * log10(max(1e-12, (sub[$0] * lp[$0]).magnitude)) + s.gainDB }
        }

        /// Mains + sub at `s`, dB (`lowPassOpen`: the sub as measured, no low-pass).
        func sumDB(_ s: Setting, lowPassOpen: Bool = false) -> [Double] {
            sumDB(lowPass: lowPassOpen ? nil : lowPass(s.lowPassHz), gain: pow(10, s.gainDB / 20) * (timed && s.inverted ? -1 : 1))
        }

        private func sumDB(lowPass lp: [Complex]?, gain: Double) -> [Double] {
            grid.indices.map { k in
                let branch = lp.map { sub[k] * $0[k] } ?? sub[k]
                return 20 * log10(max(1e-12, (mains[k] + branch * gain).magnitude))
            }
        }

        /// The setting with the lowest `score` of its predicted sum (ties: the smaller volume change).
        func search(gainRange: ClosedRange<Double>, score: ([Double]) -> Double) -> (setting: Setting, score: Double) {
            var best: (setting: Setting, score: Double)?
            let steps = Int(((gainRange.upperBound - gainRange.lowerBound) / options.gainStepDB).rounded())
            for lp in lowPasses {
                for inverted in timed ? [false, true] : [false] {
                    for n in 0...steps {
                        let g = gainRange.lowerBound + Double(n) * options.gainStepDB
                        let v = score(sumDB(lowPass: lp.h, gain: pow(10, g / 20) * (inverted ? -1 : 1)))
                        if best == nil || v < best!.score - 1e-9 || (abs(v - best!.score) <= 1e-9 && abs(g) < abs(best!.setting.gainDB)) {
                            best = (Setting(lowPassHz: lp.hz, gainDB: g, inverted: inverted), v)
                        }
                    }
                }
            }
            return best!
        }
    }
}
