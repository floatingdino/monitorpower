import Foundation
import RTCore
import XCTest
@testable import RTFit

/// SB11: advice for a subwoofer's own low-pass, volume and phase switch, and reading the controls back.
final class SB11HardwareAdvisorTests: XCTestCase {
    let fs = 48_000.0
    let grid = FrequencyGrid.logSpaced(fmin: 15, fmax: 4_000, pointsPerOctave: 48)
    let flat: ([Double]) -> FrequencyResponse = { FrequencyResponse(frequencies: $0, magnitudeDB: $0.map { _ in 0 }) }

    private func complex(_ filters: [PEQFilter], gainDB: Double = 0, delayMS: Double = 0, inverted: Bool = false) -> [Complex] {
        grid.map { f in
            let w = -2 * Double.pi * f * delayMS / 1000
            let h = FilterCascade.complexResponse(filters: filters, preampDB: gainDB, at: f, sampleRate: fs) * Complex(re: cos(w), im: sin(w))
            return inverted ? h * -1 : h
        }
    }
    private func response(_ c: [Complex], phase: Bool = true) -> FrequencyResponse {
        FrequencyResponse(frequencies: grid, magnitudeDB: c.map { 20 * log10($0.magnitude) }, phaseDeg: phase ? c.map { $0.phase * 180 / .pi } : nil)
    }
    /// Main speakers that give out below 70 Hz; a sub that reaches 25 Hz, 6 dB too loud and 1 ms late.
    private var mains: [Complex] { complex([PEQFilter(kind: .highPass, frequency: 70, gainDB: 0, q: 0.7071)]) }
    private var sub: [Complex] { complex([PEQFilter(kind: .highPass, frequency: 25, gainDB: 0, q: 0.7071)], gainDB: 6, delayMS: 1) }

    func testAdviceBringsTheSumCloserToTheTargetThanTheOpenSub() throws {
        let a = try SubwooferHardwareAdvisor.advise(mains: response(mains), sub: response(sub), target: flat)
        XCTAssertTrue(a.polarityKnown)
        XCTAssertLessThan(a.setting.gainDB, 0, "the sub was 6 dB hot: \(a.setting)")
        XCTAssertLessThan(a.setting.lowPassHz, 120, "\(a.setting)")
        XCTAssertLessThan(a.errorDB, 1.5)
        XCTAssertGreaterThan(a.currentErrorDB, a.errorDB + 2)
        XCTAssertLessThanOrEqual(a.band.lowerBound, 30, "judged down to where the sub gives out")
        XCTAssertEqual(a.band.upperBound, 300, accuracy: 1)
        XCTAssertEqual(a.predicted.frequencies, a.target.frequencies)
    }

    func testReadsBackAKnownSetting() throws {
        let known = SubwooferHardwareAdvisor.Setting(lowPassHz: 90, gainDB: -3, inverted: true)
        let x = Crossover(frequency: known.lowPassHz, slope: .lr4)
        let g = -pow(10, known.gainDB / 20)
        let both = grid.indices.map { mains[$0] + sub[$0] * x.complexResponse(highPass: false, at: grid[$0], sampleRate: fs) * g }
        let r = try SubwooferHardwareAdvisor.identify(mains: response(mains), sub: response(sub), combined: response(both, phase: false))
        XCTAssertEqual(r.setting, known)
        XCTAssertLessThan(r.residualDB, 0.05)

        // The wrong slope still lands near, with a residual that says the model is off.
        let other = try SubwooferHardwareAdvisor.identify(mains: response(mains), sub: response(sub), combined: response(both, phase: false),
                                                           options: .init(slope: .bw2))
        XCTAssertTrue(other.setting.inverted)
        XCTAssertGreaterThan(other.residualDB, r.residualDB)
    }

    func testWithoutPhaseThePolarityIsLeftOpen() throws {
        let a = try SubwooferHardwareAdvisor.advise(mains: response(mains, phase: false), sub: response(sub, phase: false), target: flat)
        XCTAssertFalse(a.polarityKnown)
        XCTAssertFalse(a.setting.inverted)
        XCTAssertTrue(a.warnings.contains { $0.contains("phase switch") }, "\(a.warnings)")
        XCTAssertEqual(a.setting.gainDB, -6, accuracy: 3)
    }

    func testTheTargetShapeMovesTheAdvice() throws {
        let shelf: ([Double]) -> FrequencyResponse = { f in
            FilterCascade.response(filters: [PEQFilter(kind: .lowShelf, frequency: 100, gainDB: 6, q: 0.7)], frequencies: f, sampleRate: 48_000)
        }
        let plain = try SubwooferHardwareAdvisor.advise(mains: response(mains), sub: response(sub), target: flat)
        let bassy = try SubwooferHardwareAdvisor.advise(mains: response(mains), sub: response(sub), target: shelf)
        XCTAssertGreaterThan(bassy.setting.gainDB, plain.setting.gainDB + 2, "a bass shelf in the target asks for a louder sub")
    }

    func testRefusesMeasurementsThatMissTheBass() {
        let high = FrequencyResponse(frequencies: [100, 1_000], magnitudeDB: [0, 0])
        XCTAssertThrowsError(try SubwooferHardwareAdvisor.advise(mains: high, sub: response(sub), target: flat)) {
            XCTAssertEqual($0 as? SubwooferHardwareAdvisor.AdviceError, .noOverlap)
        }
    }
}
