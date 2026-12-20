import Foundation
import XCTest
@testable import MPCore

/// SB1: crossover sections and how the two sides sum.
final class SB1CrossoverTests: XCTestCase {
    let fs = 48_000.0
    let grid = FrequencyGrid.logSpaced(fmin: 10, fmax: 20_000, pointsPerOctave: 12)

    func testLinkwitzRileySidesAreMinus6dBAtTheCrossover() {
        for slope in [Crossover.Slope.lr2, .lr4, .lr8] {
            let x = Crossover(frequency: 90, slope: slope)
            let lo = 20 * log10(x.complexResponse(highPass: false, at: 90, sampleRate: fs).magnitude)
            let hi = 20 * log10(x.complexResponse(highPass: true, at: 90, sampleRate: fs).magnitude)
            XCTAssertEqual(lo, -6.02, accuracy: 0.05, "\(slope) low")
            XCTAssertEqual(hi, -6.02, accuracy: 0.05, "\(slope) high")
        }
    }

    func testLinkwitzRileySumsFlatWithTheDocumentedPolarity() {
        for slope in [Crossover.Slope.lr2, .lr4, .lr8] {
            let sum = Crossover(frequency: 80, slope: slope).summedResponse(on: grid, sampleRate: fs)
            for (f, m) in zip(sum.frequencies, sum.magnitudeDB) {
                XCTAssertEqual(m, 0, accuracy: 0.01, "\(slope) at \(f) Hz")
            }
        }
    }

    func testWrongPolarityCancelsAtTheCrossover() {
        // LR4 with the sub inverted: deep null at the crossover; LR2 in phase: the same.
        for (slope, sign) in [(Crossover.Slope.lr4, -1.0), (.lr2, 1.0)] {
            let x = Crossover(frequency: 100, slope: slope)
            let h = x.complexResponse(highPass: true, at: 100, sampleRate: fs)
                + x.complexResponse(highPass: false, at: 100, sampleRate: fs) * sign
            XCTAssertLessThan(20 * log10(h.magnitude), -40, "\(slope)")
        }
    }

    func testSlopesAreAsNamed() {
        for slope in Crossover.Slope.allCases {
            let x = Crossover(frequency: 100, slope: slope)
            // Two octaves out the asymptote dominates: per octave ≈ the nominal slope.
            let a = x.complexResponse(highPass: false, at: 800, sampleRate: fs).magnitude
            let b = x.complexResponse(highPass: false, at: 1_600, sampleRate: fs).magnitude
            XCTAssertEqual(20 * log10(a / b), Double(slope.dBPerOctave), accuracy: 1.0, "\(slope)")
        }
    }

    func testSectionsArePEQLowAndHighPasses() {
        let x = Crossover(frequency: 60, slope: .lr8)
        XCTAssertEqual(x.lowPassFilters.count, 4)
        XCTAssertTrue(x.lowPassFilters.allSatisfy { $0.kind == .lowPass && $0.frequency == 60 })
        XCTAssertTrue(x.highPassFilters.allSatisfy { $0.kind == .highPass && $0.frequency == 60 })
    }

    func testFrequencyIsClampedAndCodableIsLenient() throws {
        XCTAssertEqual(Crossover(frequency: 5).frequency, Crossover.frequencyRange.lowerBound)
        XCTAssertEqual(Crossover(frequency: .nan).frequency, Crossover.defaultFrequency)
        var x = Crossover(frequency: 100)
        x.frequency = 1_000
        XCTAssertEqual(x.frequency, Crossover.frequencyRange.upperBound)
        let round = try JSONDecoder().decode(Crossover.self, from: JSONEncoder().encode(Crossover(frequency: 70, slope: .lr2)))
        XCTAssertEqual(round, Crossover(frequency: 70, slope: .lr2))
        let odd = try JSONDecoder().decode(Crossover.self, from: Data(#"{"frequency": 400, "slope": "lr16"}"#.utf8))
        XCTAssertEqual(odd, Crossover(frequency: 250, slope: .lr4))
        let empty = try JSONDecoder().decode(Crossover.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, Crossover())
    }
}
