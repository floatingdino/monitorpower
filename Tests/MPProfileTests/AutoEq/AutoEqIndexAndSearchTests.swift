import XCTest
@testable import MPProfile

final class AutoEqIndexParserTests: XCTestCase {
    func testParsesRealFormatIncludingOddNames() throws {
        let out = try AutoEqIndexParser.parse(AutoEqFixtures.index)
        XCTAssertEqual(out.entries.count, 17, "duplicate path dropped")
        XCTAssertEqual(out.skippedLines, 3, "unterminated, path-traversal and absolute links skipped")

        let first = out.entries[0]
        XCTAssertEqual(first.name, "Acme Studio 100")
        XCTAssertEqual(first.source, "Zeta Labs")
        XCTAssertNil(first.rig)
        XCTAssertEqual(first.formFactor, .overEar)
        XCTAssertEqual(first.pathComponents, ["Zeta Labs", "over-ear", "Acme Studio 100"])

        let crin = try AutoEqFixtures.entry("Acme Studio 100", source: "crinacle")
        XCTAssertEqual(crin.rig, "GRAS 43AG-7")
        XCTAssertEqual(crin.sourceDescription, "crinacle · GRAS 43AG-7 · over-ear")

        let bravo = try AutoEqFixtures.entry("Bravo X-200 (ANC On)", source: "HypetheSonics")
        XCTAssertEqual(bravo.pathComponents.last, "Bravo X-200 (ANC On)", "balanced parentheses in link target")
        XCTAssertEqual(bravo.rig, "GRAS RA0045")
        XCTAssertEqual(bravo.formFactor, .inEar)

        let celo = try AutoEqFixtures.entry("Ćelo Tödi", source: "Zeta Labs")
        XCTAssertEqual(celo.fileStem, "Ćelo Tödi", "percent-decoded UTF-8")

        let delta = try AutoEqFixtures.entry("Delta & Echo Q+1", source: "crinacle")
        XCTAssertEqual(delta.pathComponents, ["crinacle", "EARS + 711 over-ear", "Delta & Echo Q+1"])
        XCTAssertEqual(delta.rig, "EARS + 711")

        let rt = try AutoEqFixtures.entry("Foxtrot WH-900XM2", source: "Rtings")
        XCTAssertEqual(rt.rig, "Bruel & Kjaer 5128")

        let golf = try XCTUnwrap(out.entries.first { $0.source == "Zeta Labs" && $0.formFactor == .earbud })
        XCTAssertEqual(golf.name, "Golf Bud", "zero-width space stripped from display name")
        XCTAssertEqual(golf.fileStem, "Golf Bud\u{200B}", "…but kept in the path")

        let hotel = try XCTUnwrap(out.entries.first { $0.source == "Ted's Squig Hoard" })
        XCTAssertEqual(hotel.name, "Hotel O'Neil, Mk 2 (Harman curve)")

        // Unbalanced parentheses in real names: the whole target up to ") by " is the path.
        XCTAssertEqual(try AutoEqFixtures.entry("Kilo Nine on-off)", source: "Zeta Labs").fileStem, "Kilo Nine on-off)")
        XCTAssertEqual(try AutoEqFixtures.entry("Lima Two (foam tips", source: "Zeta Labs").fileStem, "Lima Two (foam tips")
        XCTAssertEqual(try AutoEqFixtures.entry("Mike Three (plugin off))", source: "oratory1990").fileStem,
                       "Mike Three (plugin off))")
    }

    func testRejectsGarbage() {
        XCTAssertThrowsError(try AutoEqIndexParser.parse("<html><body>Rate limited</body></html>")) {
            guard case AutoEqError.malformedIndex = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try AutoEqIndexParser.parse("- [x](./../y/z) by q\n- [y](./a)\n"))
    }

    func testToleratesCRLFAndMissingBySuffix() throws {
        let text = "# Index\r\n- [A B](./src/in-ear/A%20B)\r\n- [C](./src/Weird%20Rig/C) by src on Weird Rig\r\n"
        let out = try AutoEqIndexParser.parse(text)
        XCTAssertEqual(out.entries.map(\.name), ["A B", "C"])
        XCTAssertEqual(out.entries[1].formFactor, .unknown)
        XCTAssertEqual(out.entries[1].rig, "Weird Rig")
    }

    func testEntryCodableRoundTripAndUnknownFormFactor() throws {
        let e = try AutoEqFixtures.entry("Delta & Echo Q+1", source: "crinacle")
        let back = try JSONDecoder().decode(AutoEqEntry.self, from: JSONEncoder().encode(e))
        XCTAssertEqual(back, e)
        let json = #"{"name":"X","source":"s","formFactor":"headband","pathComponents":["s","x","X"]}"#
        XCTAssertEqual(try JSONDecoder().decode(AutoEqEntry.self, from: Data(json.utf8)).formFactor, .unknown)
    }
}

final class AutoEqSearchTests: XCTestCase {
    private func index(_ pref: AutoEqSourcePreference = .default) throws -> AutoEqIndex {
        AutoEqIndex(commit: AutoEqFixtures.shaA, fetchedAt: Date(), entries: try AutoEqFixtures.entries(), preference: pref)
    }

    func testGroupingAndDefaultSourceOrder() throws {
        let idx = try index()
        let acme = try XCTUnwrap(idx.models.first { $0.name == "Acme Studio 100" })
        XCTAssertEqual(acme.entries.map(\.source), ["oratory1990", "crinacle", "Rtings", "Zeta Labs"])
        XCTAssertEqual(acme.preferred.source, "oratory1990")
        XCTAssertEqual(idx.models.count, 13)

        let golf = try XCTUnwrap(idx.models.first { $0.id == "golf bud" })
        XCTAssertEqual(golf.entries.map(\.source), ["Zeta Labs", "Kazi"], "case/ZWSP variants grouped, index order")
        XCTAssertEqual(golf.name, "Golf Bud")
    }

    func testConfigurableSourcePreference() throws {
        let idx = try index(AutoEqSourcePreference(order: ["rtings", "Zeta Labs"]))
        let acme = try XCTUnwrap(idx.search("acme studio 100").first)
        XCTAssertEqual(acme.model.entries.map(\.source), ["Rtings", "Zeta Labs", "oratory1990", "crinacle"])
        let plain = try index(.indexOrder)
        XCTAssertEqual(plain.search("acme studio 100").first?.model.preferred.source, "Zeta Labs")
    }

    func testRankingExactPrefixWordSubstringFuzzy() throws {
        let idx = try index()
        let r = idx.search("Acme Studio 100")
        XCTAssertEqual(r.map(\.model.name), ["Acme Studio 100", "Acme Studio 1000", "Acme Studio 100 Pro"])
        XCTAssertEqual(r.map(\.match), [.exact, .prefix, .prefix])

        XCTAssertEqual(idx.search("studio").first?.match, .wordPrefix)
        XCTAssertEqual(idx.search("udio").first?.match, .substring)
        XCTAssertEqual(idx.search("acmee studio").first?.match, .fuzzy)
        XCTAssertEqual(idx.search("foxtort").first?.model.name, "Foxtrot WH-900XM2", "transposition")
        XCTAssertEqual(idx.search("foxtort").first?.match, .fuzzy)

        // Mixed: one query, results sorted by match quality.
        let mixed = idx.search("100")
        XCTAssertEqual(mixed.map(\.match), mixed.map(\.match).sorted(by: >))
        XCTAssertTrue(idx.search("zzzz").isEmpty)
        XCTAssertTrue(idx.search("  ").isEmpty)
        XCTAssertTrue(idx.search("ab").isEmpty, "no fuzzing for very short words")
    }

    func testCaseDiacriticAndPunctuationInsensitive() throws {
        let idx = try index()
        XCTAssertEqual(idx.search("CELO TODI").first?.match, .exact)
        XCTAssertEqual(idx.search("celo-todi").first?.model.name, "Ćelo Tödi")
        XCTAssertEqual(idx.search("tödi").first?.model.name, "Ćelo Tödi")
        XCTAssertEqual(idx.search("wh900").first?.model.name, "Foxtrot WH-900XM2")
        XCTAssertEqual(idx.search("wh900").first?.match, .wordPrefix)
        XCTAssertEqual(idx.search("xm2").first?.match, .wordPrefix, "letter run after digits is a word start")
        XCTAssertEqual(idx.search("delta echo q+1").first?.model.name, "Delta & Echo Q+1")
        XCTAssertEqual(idx.search("oneil").first?.model.name, "Hotel O'Neil, Mk 2 (Harman curve)")
        XCTAssertEqual(Set(idx.search("x200 anc").map(\.model.name)), ["Bravo X-200 (ANC On)", "Bravo X-200 (ANC Off)"])
    }

    func testFormFactorFilterAndLimit() throws {
        let idx = try index()
        XCTAssertEqual(idx.search("acme", formFactor: .inEar).map(\.model.name), ["Acme Studio 100 Pro"])
        XCTAssertEqual(idx.search("acme", limit: 2).count, 2)
        XCTAssertEqual(idx.search("golf", formFactor: .earbud).first?.model.entries.count, 2)
    }

    func testSearchIsFastOnThousandsOfEntries() throws {
        var entries: [AutoEqEntry] = []
        let brands = ["Acme", "Bravo", "Ćelo", "Delta", "Echo", "Foxtrot", "Golf", "Hotel", "India", "Juliett"]
        for i in 0..<9000 {
            let name = "\(brands[i % brands.count]) Model \(i / 3) \(["Pro", "Mk II", "(ANC On)"][i % 3])"
            entries.append(try XCTUnwrap(AutoEqEntry(name: name, pathComponents: ["src\(i % 7)", "over-ear", name])))
        }
        var start = Date()
        let idx = AutoEqIndex(commit: AutoEqFixtures.shaA, fetchedAt: Date(), entries: entries)
        print("AutoEq search: build \(Date().timeIntervalSince(start)) s for \(entries.count) entries")
        start = Date()
        for q in ["delta model 12", "foxtrto", "mk ii", "anc", "zzzzzz", "celo 2999"] { _ = idx.search(q) }
        let perQuery = Date().timeIntervalSince(start) / 6
        print("AutoEq search: \(perQuery) s per query")
        XCTAssertLessThan(perQuery, 0.5, "per query (debug build ~0.1 s, release < 1 ms)")
        XCTAssertEqual(idx.search("Acme Model 0 Pro").first?.match, .exact)
        XCTAssertEqual(idx.search("Acme Model 0 Pro").first?.model.name, "Acme Model 0 Pro")
    }
}
