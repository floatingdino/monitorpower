import Foundation
import MPCore
import MPCurves
import MPMeasure
import MPSim
import XCTest

/// T26: mic transfer calibration end to end on the simulator. A calibrated reference mic and a
/// coloured DUT measure the same simulated speaker in a room (modes + reflections, background
/// noise); the derived DUT calibration must match the DUT's realised colouration inside the
/// trustworthy range.
final class T26MicTransferSimTests: XCTestCase {
    static let fs = 48_000.0
    static let sweep = LogSweep(config: SweepConfig(startFrequency: 15, endFrequency: 22_000, duration: 2, sampleRate: fs,
                                                    amplitudeDBFS: -12, leadingSilence: 0.5, trailingSilence: 1.0))
    static let analysis = AnalysisConfig(pointsPerOctave: 48, minFrequency: 20, maxFrequency: 20_000, maxHarmonicOrder: 1)

    /// The reference mic's colouration (what its vendor cal file says).
    static let referenceColouration: FrequencyResponse = {
        let grid = FrequencyGrid.logSpaced(fmin: 10, fmax: 24_000, pointsPerOctave: 24)
        let r = FilterCascade.response(filters: [
            PEQFilter(kind: .peaking, frequency: 11_000, gainDB: 2, q: 2),
            PEQFilter(kind: .lowShelf, frequency: 30, gainDB: -1.5, q: 0.7),
        ], frequencies: grid, sampleRate: 192_000)
        return FrequencyResponse(frequencies: grid, magnitudeDB: r.magnitudeDB)
    }()

    static func system(mic: Microphone, room: Room = SimScenario.smallRoom, seed: UInt64 = 0x726) -> SimulatedSystem {
        SimulatedSystem(loudspeaker: SimScenario.bookshelfSpeaker, room: room, microphone: mic,
                        interface: AudioInterface(latencySamples: 480, noise: BackgroundNoise(colour: .pink, levelDBFS: -75)),
                        seed: seed)
    }

    static func measure(_ s: SimulatedSystem) throws -> MicTransferInput {
        let rec = s.process(sweep.playback, sampleRate: fs)
        let r = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep, config: analysis)
        return MicTransferInput(response: r.response, usableRange: r.quality.usableRange, effectiveSNR: r.quality.effectiveSNR)
    }

    /// The DUT's realised colouration (the simulator's minimum-phase mic FIR), 0 dB at 1 kHz.
    func truth(_ dut: SimulatedSystem, on grid: [Double]) -> FrequencyResponse {
        let t = dut.trueResponse(on: grid + [1000], sampleRate: Self.fs, components: [.microphoneColouration])
        let at1k = t.magnitudeDB.last!
        return FrequencyResponse(frequencies: grid, magnitudeDB: t.magnitudeDB.dropLast().map { $0 - at1k })
    }

    /// The reference cal as a vendor-style file (text → parser), as a user would load it.
    func referenceCalFile() throws -> MicCalibration {
        let text = MicCalibration(response: Self.referenceColouration, sensitivityDB: -38, sensitivityFrequencyHz: 1000).fileText()
        return try MicCalibration.parse(text)
    }

    func testSubstitutionInARoomRecoversTheDUTWithinTolerance() throws {
        let refSystem = Self.system(mic: Microphone(colouration: Self.referenceColouration, sensitivityDB: -3))
        let dutSystem = Self.system(mic: Microphone(colouration: SimScenario.colouredMicResponse, sensitivityDB: 2))
        let ref = try Self.measure(refSystem), dut = try Self.measure(dutSystem)
        let result = try MicTransferCalibrator.derive(dut: dut, reference: ref, referenceCalibration: try referenceCalFile(),
                                                      method: .substitution)
        let grid = result.calibration.response.frequencies
        let expected = truth(dutSystem, on: grid)
        var worst = 0.0, worstAt = 0.0
        for (i, f) in grid.enumerated() where result.trusted[i] {
            let e = abs(result.calibration.response.magnitudeDB[i] - expected.magnitudeDB[i])
            if e > worst { worst = e; worstAt = f }
        }
        XCTAssertLessThan(worst, 0.15, "worst error \(worst) dB at \(worstAt) Hz inside \(result.trustedRange)")
        // At this noise level the whole analysed band is trustworthy (the noisy test below shrinks it).
        XCTAssertLessThan(result.trustedRange.lowerBound, 80)
        XCTAssertGreaterThan(result.trustedRange.upperBound, 15_000)
        XCTAssertEqual(result.offsetDB, 5 + expectedAt1k(dutSystem) - expectedAt1k(refSystem), accuracy: 0.2,
                       "sensitivity difference (+5 dB) plus the colouration difference at 1 kHz")
        XCTAssertFalse(result.warnings.contains { $0.code == .reflectionRipple }, "identical positions: reflections cancel")
        XCTAssertFalse(result.warnings.contains { $0.code == .noQualityData })

        // Re-measuring with the derived file corrects the DUT to what the calibrated reference sees.
        let back = try MicCalibration.parse(result.calibration.fileText())
        let refCorrected = try referenceCalFile().apply(to: ref.response)
        let dutCorrected = back.apply(to: dut.response)
        for f in [100.0, 500, 2000, 7500, 12_000] {
            XCTAssertEqual(dutCorrected.magnitude(at: f)! - refCorrected.magnitude(at: f)!, result.offsetDB, accuracy: 0.35, "\(f) Hz")
        }
    }

    func testNoisierMeasurementShrinksTheTrustedRange() throws {
        var noisy = Self.system(mic: Microphone(colouration: SimScenario.colouredMicResponse))
        noisy.interface.noise = BackgroundNoise(colour: .pink, levelDBFS: -45)
        let ref = try Self.measure(Self.system(mic: Microphone(colouration: Self.referenceColouration)))
        let clean = try MicTransferCalibrator.derive(dut: try Self.measure(Self.system(mic: Microphone(colouration: SimScenario.colouredMicResponse))),
                                                     reference: ref, referenceCalibration: try referenceCalFile(), method: .substitution)
        let worse = try MicTransferCalibrator.derive(dut: try Self.measure(noisy), reference: ref,
                                                     referenceCalibration: try referenceCalFile(), method: .substitution)
        XCTAssertGreaterThan(worse.trustedRange.lowerBound, clean.trustedRange.lowerBound)
        XCTAssertTrue(worse.flaggedFrequencies.count > clean.flaggedFrequencies.count)
        let edge = worse.calibration.deviation(at: worse.trustedRange.lowerBound)
        XCTAssertEqual(worse.calibration.deviation(at: 20), edge, accuracy: 1e-9, "held flat below the trusted range")
    }

    func testSideBySideWithDifferentReflectionsIsFlagged() throws {
        // The second capsule sits a little further from the desk: its reflections arrive differently.
        var room = SimScenario.smallRoom
        room.reflections = room.reflections.map { Reflection(delayMs: $0.delayMs * 1.35, gain: $0.gain, absorptionCutoffHz: $0.absorptionCutoffHz) }
        let ref = try Self.measure(Self.system(mic: Microphone(colouration: Self.referenceColouration), room: room))
        let dut = try Self.measure(Self.system(mic: Microphone(colouration: SimScenario.colouredMicResponse)))
        let r = try MicTransferCalibrator.derive(dut: dut, reference: ref, referenceCalibration: try referenceCalFile(), method: .sideBySide)
        XCTAssertTrue(r.warnings.contains { $0.code == .reflectionRipple }, "\(r.warnings) ripple \(r.reflectionRippleDB ?? -1)")
    }

    private func expectedAt1k(_ s: SimulatedSystem) -> Double {
        s.trueResponse(on: [1000], sampleRate: Self.fs, components: [.microphoneColouration]).magnitudeDB[0]
    }
}
