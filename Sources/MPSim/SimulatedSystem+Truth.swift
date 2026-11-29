import Foundation
import MPCore

/// Which parts of the chain ``SimulatedSystem/trueResponse(on:sampleRate:components:correction:preampDB:)``
/// includes.
public struct ResponseComponents: OptionSet, Hashable, Sendable {
    /// Raw option bits.
    public let rawValue: Int
    /// Creates a set from raw bits.
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Speaker roll-offs, resonances and sensitivity.
    public static let loudspeaker = ResponseComponents(rawValue: 1 << 0)
    /// Room modes.
    public static let roomModes = ResponseComponents(rawValue: 1 << 1)
    /// Discrete early reflections.
    public static let reflections = ResponseComponents(rawValue: 1 << 2)
    /// Diffuse reverberant tail (a random, seed-specific response; usually excluded when comparing
    /// with a gated measurement).
    public static let reverberantTail = ResponseComponents(rawValue: 1 << 3)
    /// Microphone colouration (the realised minimum-phase FIR).
    public static let microphoneColouration = ResponseComponents(rawValue: 1 << 4)
    /// Microphone sensitivity and interface input gain.
    public static let captureGain = ResponseComponents(rawValue: 1 << 5)

    /// The whole linear chain.
    public static let all: ResponseComponents = [.loudspeaker, .roomModes, .reflections, .reverberantTail,
                                                 .microphoneColouration, .captureGain]
    /// Everything except the diffuse tail: what a gated measurement should see.
    public static let early: ResponseComponents = all.subtracting(.reverberantTail)
    /// Everything except the mic colouration (what a mic-calibrated measurement should see).
    public static let withoutMicrophone: ResponseComponents = all.subtracting(.microphoneColouration)
    /// `early` minus the mic colouration.
    public static let earlyWithoutMicrophone: ResponseComponents = early.subtracting(.microphoneColouration)
    /// The loudspeaker alone, anechoic, as a perfect mic would see it.
    public static let anechoicSpeaker: ResponseComponents = [.loudspeaker]
}

public extension SimulatedSystem {
    /// Ground-truth linear response of the chain on `frequencies` at `sampleRate`.
    ///
    /// Computed analytically from the same realisations `process` uses (biquad responses, exact
    /// DTFT of the room and mic FIRs), so it is exact for the linear part. Not included: bulk
    /// latency (phase is relative to t = 0 of the direct sound), the fractional-delay interpolator
    /// (flat to ≈ 0.45·fs), clock-offset smearing, the nonlinearity's small fundamental gain
    /// change, noise and clipping.
    ///
    /// - Parameters:
    ///   - components: which parts of the chain to include (default `.all`).
    ///   - correction: correction EQ inserted before the speaker (as in
    ///     ``process(_:sampleRate:through:preampDB:)``), included in the result.
    ///   - preampDB: broadband gain of the correction.
    func trueResponse(on frequencies: [Double], sampleRate: Double,
                      components: ResponseComponents = .all,
                      correction: [PEQFilter] = [], preampDB: Double = 0) -> FrequencyResponse {
        let fs = sampleRate
        var h = frequencies.map { _ in Complex(re: 1, im: 0) }
        func multiply(_ z: [Complex]) { for i in h.indices { h[i] = h[i] * z[i] } }
        func multiply(sections: [Biquad]) {
            for s in sections { for (i, f) in frequencies.enumerated() { h[i] = h[i] * s.response(at: f, sampleRate: fs) } }
        }
        var gainDB = 0.0
        if !correction.isEmpty || preampDB != 0 {
            multiply(sections: correction.filter(\.enabled).map { Biquad(filter: $0, sampleRate: fs) })
            gainDB += preampDB
        }
        if components.contains(.loudspeaker) {
            multiply(sections: speakerSections(sampleRate: fs))
            gainDB += loudspeaker.sensitivityDB
        }
        if components.contains(.roomModes) { multiply(sections: modeSections(sampleRate: fs)) }
        let refl = components.contains(.reflections), tail = components.contains(.reverberantTail)
        if refl || tail {
            let fir = roomFIR(sampleRate: fs, reflections: refl, tail: tail)
            if fir != [1] { multiply(SimDSP.dtft(fir, at: frequencies, sampleRate: fs)) }
        }
        if components.contains(.microphoneColouration), let m = micFIR(sampleRate: fs) {
            multiply(SimDSP.dtft(m, at: frequencies, sampleRate: fs))
        }
        if components.contains(.captureGain) { gainDB += microphone.sensitivityDB + interface.inputGainDB }
        return FrequencyResponse(frequencies: frequencies,
                                 magnitudeDB: h.map { 20 * log10(max($0.magnitude, 1e-300)) + gainDB },
                                 phaseDeg: h.map { $0.phase * 180 / Double.pi })
    }
}
