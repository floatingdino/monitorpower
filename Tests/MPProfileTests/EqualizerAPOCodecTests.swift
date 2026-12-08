import XCTest
import MPCore
@testable import MPProfile

/// Verbatim AutoEq result (results/kr0mka/in-ear/GK G1/GK G1 ParametricEQ.txt).
let autoEqFixture = """
Preamp: -6.3 dB
Filter 1: ON LSC Fc 105 Hz Gain 6.9 dB Q 0.70
Filter 2: ON PK Fc 252 Hz Gain -5.3 dB Q 0.23
Filter 3: ON PK Fc 6757 Hz Gain 7.1 dB Q 0.59
Filter 4: ON PK Fc 4324 Hz Gain -10.1 dB Q 4.01
Filter 5: ON PK Fc 897 Hz Gain 4.4 dB Q 0.97
Filter 6: ON HSC Fc 10000 Hz Gain 4.0 dB Q 0.70
Filter 7: ON PK Fc 8029 Hz Gain -1.4 dB Q 1.15
Filter 8: ON PK Fc 5582 Hz Gain 1.4 dB Q 5.47
Filter 9: ON PK Fc 295 Hz Gain -0.2 dB Q 1.96
Filter 10: ON PK Fc 145 Hz Gain 0.2 dB Q 1.89

"""

final class EqualizerAPOCodecTests: XCTestCase {
    func testAutoEqFixture() throws {
        let r = try EqualizerAPOCodec.parse(autoEqFixture)
        XCTAssertTrue(r.eq.isLinked)
        XCTAssertEqual(r.warnings, [])
        XCTAssertEqual(r.eq.left.preampDB, -6.3, accuracy: 1e-12)
        XCTAssertEqual(r.eq.left.filters.count, 10)
        XCTAssertEqual(r.eq.left.filters[0], PEQFilter(kind: .lowShelf, frequency: 105, gainDB: 6.9, q: 0.70))
        XCTAssertEqual(r.eq.left.filters[3], PEQFilter(kind: .peaking, frequency: 4324, gainDB: -10.1, q: 4.01))
        XCTAssertEqual(r.eq.left.filters[5], PEQFilter(kind: .highShelf, frequency: 10_000, gainDB: 4.0, q: 0.70))
        let p = r.makeProfile(name: "GK G1", source: .importedAutoEq)
        XCTAssertEqual(p.filters.count, 10)
        XCTAssertEqual(p.source, .importedAutoEq)
    }

    func testTolerantSyntax() throws {
        let text = """
        # My headphones   \r
          preamp:   -6,2   dB   # comment
        Filter: ON  pk  Fc 105,5 Hz  Gain -3,1 dB  Q 1,41
        Filter1:ON PK Fc1000Hz Gain+2dB Q2
        Filter 3: OFF PEQ Fc 2 kHz Gain 1.0 dB BW Oct 1.0
        Filter 4: None
        Filter 5: OFF None
        Filter 6: ON Modal Fc 100 Hz Gain 3.0 dB Q 5.41 T60 target 100 ms
        Filter 7: ON LP Fc 18000 Hz
        Filter 8: ON HPQ Fc 20.0 Hz Q 0.500
        Filter 9: ON PK Fc 1.000 Hz Gain -1 dB Q 1
        """
        let r = try EqualizerAPOCodec.parse(text)
        let f = r.eq.left.filters
        XCTAssertEqual(r.eq.left.preampDB, -6.2, accuracy: 1e-12)
        XCTAssertEqual(f.count, 7)
        XCTAssertEqual(f[0], PEQFilter(kind: .peaking, frequency: 105.5, gainDB: -3.1, q: 1.41))
        XCTAssertEqual(f[1], PEQFilter(kind: .peaking, frequency: 1000, gainDB: 2, q: 2))
        XCTAssertEqual(f[2].frequency, 2000); XCTAssertFalse(f[2].enabled)
        // BW 1 oct ≈ Q 1.414 (analog); digital conversion at 48 kHz/2 kHz is slightly lower.
        XCTAssertEqual(f[2].q, 1.41, accuracy: 0.02)
        XCTAssertEqual(f[3].kind, .peaking); XCTAssertEqual(f[3].q, 5.41)
        XCTAssertEqual(f[4].kind, .lowPass); XCTAssertEqual(f[4].q, 1 / 2.0.squareRoot(), accuracy: 1e-12)
        XCTAssertEqual(f[5], PEQFilter(kind: .highPass, frequency: 20, gainDB: 0, q: 0.5))
        XCTAssertEqual(f[6].frequency, 1000, "Equalizer APO reads '1.000' as a thousands separator")
    }

    func testBandwidthConversionMatchesEqualizerAPODigitalFormula() throws {
        // Equalizer APO's BW biquad: alpha = sin(w0)·sinh(ln2/2·BW·w0/sin(w0)). Our Q must give the same alpha.
        let fs = 44_100.0, fc = 5000.0, bw = 0.5
        let r = try EqualizerAPOCodec.parse("Filter 1: ON PEQ Fc 5000 Hz Gain 4 dB BW Oct 0.5", options: .init(sampleRate: fs))
        let w0 = 2 * Double.pi * fc / fs
        let alphaAPO = sin(w0) * sinh(log(2) / 2 * bw * w0 / sin(w0))
        XCTAssertEqual(sin(w0) / (2 * r.eq.left.filters[0].q), alphaAPO, accuracy: 1e-12)
    }

    func testShelfConventions() throws {
        let text = """
        Filter 1: ON LSC Fc 300 Hz Gain 5.0 dB Q 0.6473
        Filter 2: ON LSC 10.8 dB Fc 300 Hz Gain 5.0 dB
        Filter 3: ON LS Fc 300 Hz Gain 5.0 dB
        Filter 4: ON HS 12dB Fc 500 Hz Gain 5.0 dB
        Filter 5: ON LS 6dB Fc 50.0 Hz Gain 7.2 dB
        Filter 6: ON HS Fc 1000 Hz Gain -3.0 dB Q 0.7
        """
        let f = try EqualizerAPOCodec.parse(text).eq.left.filters
        // 1: Q form, centre frequency: taken as-is.
        XCTAssertEqual(f[0], PEQFilter(kind: .lowShelf, frequency: 300, gainDB: 5, q: 0.6473))
        // 2: slope 10.8 dB → S = 0.9 → cookbook Q at 5 dB (≈ 0.6694), centre frequency.
        XCTAssertEqual(f[1].frequency, 300)
        let a: Double = pow(10, 5.0 / 40)
        let v: Double = (a + 1 / a) * (1 / 0.9 - 1) + 2
        XCTAssertEqual(f[1].q, 1 / v.squareRoot(), accuracy: 1e-12)
        XCTAssertEqual(f[1].q, 0.6694, accuracy: 0.0001)
        // 3: plain LS without width → Equalizer APO default S = 0.9, centre frequency (same filter as 1/2).
        XCTAssertEqual(f[2].q, f[1].q, accuracy: 1e-12)
        XCTAssertEqual(f[2].frequency, 300)
        // 4: HS 12dB → S = 1, corner frequency moved down to centre: 500 / 10^(5/80).
        XCTAssertEqual(f[3].q, ShelfConversion.q(fromSlope: 1, gainDB: 5)!, accuracy: 1e-12)
        XCTAssertEqual(f[3].frequency, 500 / pow(10, 5.0 / 80), accuracy: 1e-9)
        // 5: LS 6dB → S = 0.5, corner moved up.
        XCTAssertEqual(f[4].frequency, 50 * pow(10, 7.2 / 80 / 0.5), accuracy: 1e-9)
        // 6: HS with Q → corner frequency, S derived from Q.
        let s = ShelfConversion.slope(fromQ: 0.7, gainDB: -3)
        XCTAssertEqual(f[5].q, 0.7)
        XCTAssertEqual(f[5].frequency, 1000 / pow(10, 3.0 / 80 / s), accuracy: 1e-9)
        // "HSC 6 dB … Gain -6": S = 0.5 → Q ≈ 0.4926, centre frequency kept.
        let g = try EqualizerAPOCodec.parse("Filter: ON HSC 6 dB Fc 100 Hz Gain -6.0 dB").eq.left.filters[0]
        XCTAssertEqual(g.q, 0.4926, accuracy: 0.0001)
        XCTAssertEqual(g.frequency, 100)
    }

    func testSlopeQConversionInverse() {
        for g in [-12.0, -3, 0.5, 6, 15] {
            for s in [0.3, 0.5, 0.9, 1.0] {
                let q = ShelfConversion.q(fromSlope: s, gainDB: g)!
                XCTAssertEqual(ShelfConversion.slope(fromQ: q, gainDB: g), s, accuracy: 1e-9)
            }
        }
        XCTAssertNil(ShelfConversion.q(fromSlope: 10, gainDB: 12), "too steep for the gain")
    }

    func testChannelSections() throws {
        let text = """
        Preamp: -3 dB
        Channel: L
        Filter 1: ON PK Fc 100 Hz Gain -2 dB Q 1
        Channel: R
        Preamp: -1 dB
        Filter 1: ON PK Fc 200 Hz Gain -4 dB Q 2
        Channel: C LFE
        Filter 1: ON PK Fc 50 Hz Gain -4 dB Q 2
        Channel: all
        Filter 2: ON HSC Fc 8000 Hz Gain 2 dB Q 0.7
        """
        let r = try EqualizerAPOCodec.parse(text)
        XCTAssertFalse(r.eq.isLinked)
        XCTAssertEqual(r.eq.left.preampDB, -3)
        XCTAssertEqual(r.eq.right.preampDB, -4)
        XCTAssertEqual(r.eq.left.filters.map(\.frequency), [100, 8000])
        XCTAssertEqual(r.eq.right.filters.map(\.frequency), [200, 8000])
        XCTAssertEqual(r.warnings.compactMap(\.line), [7, 8])
    }

    func testUnsupportedTypesAndCommandsWarn() throws {
        let text = """
        Device: Scarlett 2i4
        GraphicEQ: 20 0.0; 25 -1.75
        Filter 1: ON NO Fc 800 Hz
        Filter 2: ON AP Fc 900 Hz Q 0.707
        Filter 3: ON PK Fc 50 Hz Gain -10 dB Q 2.5
        some stray text
        """
        let r = try EqualizerAPOCodec.parse(text)
        XCTAssertEqual(r.eq.left.filters.count, 1)
        XCTAssertEqual(r.warnings.compactMap(\.line), [1, 2, 3, 4, 6])
        XCTAssertTrue(r.warnings[2].message.contains("NO"))
    }

    func testMalformedInputErrorsWithLineNumbers() {
        func expectError(_ text: String, line: Int, contains needle: String, file: StaticString = #filePath, l: UInt = #line) {
            XCTAssertThrowsError(try EqualizerAPOCodec.parse(text), file: file, line: l) { e in
                guard let ce = e as? ProfileCodecError else { return XCTFail("\(e)", file: file, line: l) }
                XCTAssertEqual(ce.line, line, "\(ce)", file: file, line: l)
                XCTAssertTrue(ce.localizedDescription.contains(needle), ce.localizedDescription, file: file, line: l)
            }
        }
        expectError("Preamp: -6 dB\nFilter 1: ON PK Gain -3 dB Q 1", line: 2, contains: "Fc")
        expectError("Filter 1: ON PK Fc 100 Hz Q 1", line: 1, contains: "Gain")
        expectError("\n\nFilter 1: ON PK Fc 100 Hz Gain 2 dB", line: 3, contains: "Q")
        expectError("Preamp: loud", line: 1, contains: "Preamp")
        expectError("Filter 1: ON PK Fc 1.2.3 Hz Gain 1 dB Q 1", line: 1, contains: "Fc")
        expectError("Filter 1: ON PK Fc 0 Hz Gain 1 dB Q 1", line: 1, contains: "Fc")
        expectError("Filter 1: ON PK Fc 100 Hz Gain 1 dB Q -1", line: 1, contains: "Q")
        expectError("Filter 1: PK Fc 100 Hz Gain 1 dB Q 1", line: 1, contains: "ON|OFF")
        XCTAssertThrowsError(try EqualizerAPOCodec.parse("# nothing here\n\n")) {
            XCTAssertEqual($0 as? ProfileCodecError, .noEQData)
        }
    }

    func testExportFormat() {
        let eq = EQSettings(preampDB: -6.2, filters: [
            PEQFilter(kind: .peaking, frequency: 105, gainDB: -3.1, q: 1.41),
            PEQFilter(kind: .lowShelf, frequency: 105, gainDB: 6.9, q: 0.7),
            PEQFilter(kind: .highPass, frequency: 20, gainDB: 0, q: 1 / 2.0.squareRoot(), enabled: false),
        ])
        XCTAssertEqual(EqualizerAPOCodec.export(eq), """
        Preamp: -6.2 dB
        Filter 1: ON PK Fc 105 Hz Gain -3.1 dB Q 1.41
        Filter 2: ON LSC Fc 105 Hz Gain 6.9 dB Q 0.7
        Filter 3: OFF HPQ Fc 20 Hz Q 0.707

        """)
    }

    func testExportImportRoundTrip() throws {
        let original = try EqualizerAPOCodec.parse(autoEqFixture).eq
        let again = try EqualizerAPOCodec.parse(EqualizerAPOCodec.export(original)).eq
        XCTAssertEqual(again, original)

        // Arbitrary-precision values survive within formatting precision (Fc/gain 0.005, Q 0.0005).
        var p = sampleProfile()
        p.channelOverrides = ChannelOverrides(right: EQSettings(preampDB: -1.234, filters: [
            PEQFilter(kind: .highShelf, frequency: 7777.777, gainDB: -2.3456, q: 0.71234),
            PEQFilter(kind: .lowPass, frequency: 15_000.4, gainDB: 0, q: 0.5412),
        ]))
        let text = EqualizerAPOCodec.export(p, includeHeader: true)
        XCTAssertTrue(text.hasPrefix("# Living room\nChannel: L\n"))
        let back = try EqualizerAPOCodec.parse(text).eq
        for ch in AudioChannel.allCases {
            XCTAssertEqual(back[ch].preampDB, p.eq(for: ch).preampDB, accuracy: 0.005)
            assertFiltersEqual(back[ch].filters, p.eq(for: ch).filters)
            XCTAssertLessThan(maxResponseDifference(back[ch], p.eq(for: ch)), 0.01)
        }
    }

    func testRandomisedRoundTrip() throws {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<50 {
            let kinds = PEQFilter.Kind.allCases
            let filters = (0..<8).map { _ in
                PEQFilter(kind: kinds.randomElement(using: &rng)!, frequency: Double.random(in: 20...20_000, using: &rng),
                          gainDB: Double.random(in: -15...15, using: &rng), q: Double.random(in: 0.3...10, using: &rng),
                          enabled: Bool.random(using: &rng))
            }
            let eq = EQSettings(preampDB: Double.random(in: -12...0, using: &rng), filters: filters)
            let back = try EqualizerAPOCodec.parse(EqualizerAPOCodec.export(eq)).eq.left
            // T77: tilts are written (and so read back) as their equivalent shelf + preamp.
            let written = eq.tiltsAsShelves
            assertFiltersEqual(back.filters, written.filters)
            XCTAssertEqual(back.preampDB, written.preampDB, accuracy: 0.005)
        }
    }
}
