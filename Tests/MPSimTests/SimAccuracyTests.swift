import MPCore
import MPMeasure
import XCTest
@testable import MPSim

/// Measured (through MPMeasure) vs analytic truth.
///
/// Tolerance policy (documented in the report and in each test):
/// - Anechoic / headphone scenarios: the default 500 ms gate contains the whole IR, so measured
///   and `.all` truth agree to a few hundredths of a dB over 30 Hz–18 kHz (MPMeasure droops above
///   ~18 kHz near the sweep end, see BACKLOG T02 outcomes).
/// - Room scenarios: the diffuse tail is a random, seed-specific response. A gated measurement
///   keeps part of it, so it legitimately differs from both `.early` (tail excluded) and `.all`
///   truth. With windowing `.none` and an IR longer than RT60, measured matches `.all` truth.
final class SimAccuracyTests: XCTestCase {
    let fs = SimTest.fs

    func report(_ name: String, _ d: ResponseDeviation) {
        print(String(format: "[MPSim] %@: rms %.3f dB, max %.3f dB @ %.0f Hz, mean %.3f dB",
                     name, d.rms, d.maxAbs, d.maxAbsFrequency, d.mean))
    }

    func testIdealFlatMatchesTruth() throws {
        let s = SimScenario.idealFlat.system
        let res = try SimTest.measure(s)
        let truth = s.trueResponse(on: res.response.frequencies, sampleRate: fs)
        // MPMeasure's sweep fade-in/band-edge taper costs ~0.3 dB at 20 Hz and its window droops
        // ~0.07 dB at 20 kHz, so compare over 30 Hz–18 kHz like the other tests.
        let d = SimTest.deviation(res.response, truth, band: 30...18_000)
        report("idealFlat", d)
        XCTAssertLessThan(d.maxAbs, 0.05)
        XCTAssertEqual(res.quality.verdict, .pass, res.quality.reasons.joined(separator: "; "))
    }

    func testAnechoicAndHeadphoneScenariosMatchTruth() throws {
        for sc in [SimScenario.brightSpeaker, .closedBackHeadphone, .openBackHeadphone] {
            let res = try SimTest.measure(sc.system)
            let truth = sc.system.trueResponse(on: res.response.frequencies, sampleRate: fs)
            let d = SimTest.deviation(res.response, truth, band: 30...18_000)
            report(sc.name, d)
            XCTAssertLessThan(d.maxAbs, 0.1, sc.name)
            XCTAssertLessThan(d.rms, 0.05, sc.name)
        }
    }

    func testBookshelfAnechoicSpeakerMatchesTruth() throws {
        // Speaker alone (4th-order 55 Hz HPF has a long IR, still well inside the 500 ms gate).
        let s = SimulatedSystem(loudspeaker: SimScenario.bookshelfSpeaker, seed: 3)
        let res = try SimTest.measure(s)
        let truth = s.trueResponse(on: res.response.frequencies, sampleRate: fs, components: .anechoicSpeaker)
        let d = SimTest.deviation(res.response, truth, band: 30...18_000)
        report("bookshelf anechoic", d)
        XCTAssertLessThan(d.maxAbs, 0.1)
    }

    func testRoomWithoutTailMatchesEarlyTruth() throws {
        // Modes + reflections, no tail, no noise.
        var s = SimScenario.bookshelfSmallRoom.system
        s.room.tail = nil
        s.interface.noise = nil
        s.microphone.selfNoiseDBFS = nil
        // Ungated (rectangular 1 s IR): exact over the whole band.
        let ungated = try SimTest.measure(s, config: SimTest.ungated)
        let truth = s.trueResponse(on: ungated.response.frequencies, sampleRate: fs, components: .early)
        let u = SimTest.deviation(ungated.response, truth, band: 30...18_000)
        report("room no tail, ungated", u)
        XCTAssertLessThan(u.maxAbs, 0.05)

        // Default 500 ms half-Hann gate: the taper smooths the high-Q modes (43 Hz, Q 8, +8 dB on
        // top of the 55 Hz 4th-order roll-off) by up to ~1 dB; above 150 Hz it is exact.
        let gated = try SimTest.measure(s)
        let g = SimTest.deviation(gated.response, truth, band: 150...18_000)
        let gLF = SimTest.deviation(gated.response, truth, band: 30...150)
        report("room no tail, gated 150-18k", g)
        report("room no tail, gated 30-150", gLF)
        XCTAssertLessThan(g.maxAbs, 0.05)
        XCTAssertLessThan(gLF.maxAbs, 1.0)
    }

    func testRoomWithTailUngatedMatchesFullTruth() throws {
        // windowing .none + 1 s IR ≥ RT60: the measured response includes the whole tail.
        var s = SimScenario.bookshelfSmallRoom.system
        s.interface.noise = nil
        s.microphone.selfNoiseDBFS = nil
        let cfg = AnalysisConfig(windowing: .none, maxIRLength: 1.0)
        let res = try SimTest.measure(s, config: cfg)
        let truth = s.trueResponse(on: res.response.frequencies, sampleRate: fs, components: .all)
        let sm = SimTest.deviation(res.response, truth, band: 30...18_000, smoothing: 6)
        let raw = SimTest.deviation(res.response, truth, band: 30...18_000)
        report("room tail ungated vs all (raw)", raw)
        report("room tail ungated vs all (1/6 oct)", sm)
        XCTAssertLessThan(sm.maxAbs, 0.2)
        XCTAssertLessThan(raw.rms, 0.3)

        // With the default gate the tail is partly windowed away: it agrees only roughly with
        // either truth (documented, legitimately different).
        let gated = try SimTest.measure(s)
        let early = s.trueResponse(on: gated.response.frequencies, sampleRate: fs, components: .early)
        let g = SimTest.deviation(gated.response, early, band: 100...10_000, smoothing: 3)
        report("room tail gated vs early (1/3 oct)", g)
        XCTAssertLessThan(g.maxAbs, 2.0)
    }

    func testBoomyRoomLowFrequencyModesMatch() throws {
        var s = SimScenario.boomySubwooferRoom.system
        s.interface.noise = nil; s.microphone.selfNoiseDBFS = nil
        s.room.tail = nil
        let res = try SimTest.measure(s, config: SimTest.ungated)
        let truth = s.trueResponse(on: res.response.frequencies, sampleRate: fs, components: .early)
        let d = SimTest.deviation(res.response, truth, band: 20...300)
        report("boomy modes 20-300, ungated", d)
        XCTAssertLessThan(d.maxAbs, 0.1)  // worst at 30 Hz, near the sweep's lower band edge
        // With the default gate the Q 12–14 modes (decay τ ≈ 120 ms) are smoothed by up to ~3 dB.
        let gated = try SimTest.measure(s)
        let g = SimTest.deviation(gated.response, truth, band: 20...300)
        report("boomy modes 20-300, gated", g)
        XCTAssertLessThan(g.maxAbs, 3.5)
    }

    func testFullScenariosWithNoiseAndTailAgreeRoughlyWhenSmoothed() throws {
        // The realistic scenarios as shipped (tail + noise), default gate, 1/3-octave smoothing.
        for sc in [SimScenario.bookshelfSmallRoom, .boomySubwooferRoom] {
            let res = try SimTest.measure(sc.system)
            XCTAssertEqual(res.quality.verdict, .pass, "\(sc.name): " + res.quality.reasons.joined(separator: "; "))
            let truth = sc.system.trueResponse(on: res.response.frequencies, sampleRate: fs, components: .early)
            let d = SimTest.deviation(res.response, truth, band: 40...16_000, smoothing: 3)
            report("\(sc.name) gated vs early (1/3 oct)", d)
            XCTAssertLessThan(d.rms, 1.0, sc.name)
            XCTAssertLessThan(d.maxAbs, 3.0, sc.name)
        }
    }

    func testFractionalLatencyDoesNotColourResponse() throws {
        var s = SimScenario.brightSpeaker.system
        s.interface.latencySamples = 300.37
        let res = try SimTest.measure(s)
        let truth = s.trueResponse(on: res.response.frequencies, sampleRate: fs)
        let d = SimTest.deviation(res.response, truth, band: 30...18_000)
        report("fractional latency", d)
        XCTAssertLessThan(d.maxAbs, 0.05)
    }
}
