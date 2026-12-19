import MPCurves
import MPProfile
import XCTest
@testable import MPAppKit

/// T80: the targets explainer behind the ⓘ button next to target pickers.
final class T80TargetPrimerTests: XCTestCase {
    func testTopicFollowsContext() {
        XCTAssertEqual(TargetPrimer.Topic(kind: .headphones), .headphones)
        XCTAssertEqual(TargetPrimer.Topic(kind: .speakers), .speakers)
        XCTAssertEqual(TargetPrimer.Topic(kind: nil), .all)
        XCTAssertEqual(TargetPrimer.Topic(category: .headphoneInEar), .headphones)
        XCTAssertEqual(TargetPrimer.Topic(category: .cinema), .speakers)
        XCTAssertEqual(TargetPrimer.Topic(category: .custom), .all)
    }

    func testEveryTopicHasEverySectionOnceAndLeadsWithItsOwn() {
        for topic in TargetPrimer.Topic.allCases {
            let ids = TargetPrimer.sections(for: topic).map(\.id)
            XCTAssertEqual(ids.count, Set(ids).count, "\(topic): no repeats")
            XCTAssertEqual(Set(ids).count, 6, "\(topic): every section")
            XCTAssertEqual(ids.first, .whatIsATarget)
            XCTAssertEqual(ids.last, .choosing)
        }
        XCTAssertEqual(TargetPrimer.sections(for: .headphones)[1].id, .earGain)
        XCTAssertEqual(TargetPrimer.sections(for: .speakers)[1].id, .speakers)
        XCTAssertEqual(TargetPrimer.sections(for: .headphones).filter(\.showsEarGainChart).count, 1)
    }

    /// The explainer names targets that exist, and no retired ones.
    func testNamesMatchTheLibrary() {
        let text = TargetPrimer.sections(for: .all).flatMap(\.paragraphs).joined(separator: " ")
        for name in ["MP Near-Field", "MP Far-Field", "MP Over-Ear", "MP In-Ear", "MP Over-Ear Flat (Diffuse)",
                     "MP Over-Ear Flat (Room)", "MP In-Ear Flat"] {
            XCTAssertTrue(text.contains(name), name)
            XCTAssertTrue(TargetCurve.builtIns.contains { $0.displayName == name }, "a built-in is called \(name)")
        }
        XCTAssertFalse(text.contains("Harman"))
    }

    /// The chart's numbers agree with what the text claims: ear-canal resonance ≈ 2.7 kHz, +12–15 dB at 2–5 kHz.
    func testEarGainChartMatchesTheText() throws {
        let s = TargetPrimer.earGainSeries
        XCTAssertEqual(s.map(\.id), [.head, .outerEar, .eardrum])
        let drum = try XCTUnwrap(s.last).points
        let head = try XCTUnwrap(s.first).points
        let peak = try XCTUnwrap(drum.max { $0.db < $1.db })
        XCTAssertEqual(peak.frequency, 2_800, accuracy: 600)
        XCTAssertEqual(peak.db, 14, accuracy: 3)
        XCTAssertEqual(drum.first?.db ?? 99, 0, accuracy: 0.5, "no ear gain in the bass")
        XCTAssertLessThanOrEqual(head.map(\.db).max() ?? 99, 3.2, "the head alone adds at most 3 dB")
        XCTAssertTrue(drum.allSatisfy { TargetPrimer.earGainRange.contains($0.db) }, "fits the chart")
        XCTAssertTrue(TargetPrimer.earGainSummary.contains("kHz"), TargetPrimer.earGainSummary)
    }
}
