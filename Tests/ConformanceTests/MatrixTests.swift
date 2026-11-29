import MPCore
import MPCurves
import MPFit
import MPMeasure
import MPSim
import XCTest

/// Scenario × target matrix. Each case runs the full loop (see `Harness`) and checks every
/// criterion in `Conformance` (see docs/conformance.md).
final class MatrixTests: XCTestCase {
    /// Diagnoses of library defects / design limits that make specific cases fail. Keys are case ids.
    static var knownIssues: [String: String] { KnownIssues.byCase.compactMapValues { $0.isEmpty ? nil : $0.joined(separator: " | ") } }

    /// Runs `cases` in parallel, then records and asserts each outcome on the test thread.
    func runCases(_ cases: [Conformance.Case], file: StaticString = #filePath, line: UInt = #line) {
        let cases = cases.map { c -> Conformance.Case in
            var c = c
            if c.knownIssue == nil { c.knownIssue = Self.knownIssues[c.id] }
            return c
        }
        for (c, r) in zip(cases, Conformance.runAll(cases)) {
            switch r {
            case .success(let o):
                ConformanceReport.shared.record(o)
                Conformance.assertOutcome(o, knownIssue: c.knownIssue, file: file, line: line)
            case .failure(let e):
                XCTFail("\(c.id): pipeline threw \(e)", file: file, line: line)
            }
        }
    }

    static func expectation(for s: SimScenario) -> Conformance.Expectation {
        switch s.name {
        case "clippingInterface": return .refuse
        case "noisyEnvironment": return .convergeOrRefuse
        default: return .converge
        }
    }

    func testSpeakerScenariosRoomPreset() throws {
        var cases: [Conformance.Case] = []
        for s in ConformanceScenarios.speakerScenarios {
            for t in ConformanceScenarios.roomTargets {
                cases.append(Conformance.Case(id: "\(s.name)/\(t.id)", scenario: s, target: t, preset: .room,
                                              bands: .room, tolerance: .room, expectation: Self.expectation(for: s)))
            }
        }
        runCases(cases)
    }

    func testHeadphoneScenariosHeadphonePreset() throws {
        var cases: [Conformance.Case] = []
        for s in ConformanceScenarios.headphoneScenarios {
            for t in ConformanceScenarios.headphoneTargets {
                cases.append(Conformance.Case(id: "\(s.name)/\(t.id)", scenario: s, target: t, preset: .headphone,
                                              bands: .headphone, tolerance: .headphone))
            }
        }
        runCases(cases)
    }
}
