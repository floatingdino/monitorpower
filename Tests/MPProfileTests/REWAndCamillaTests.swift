import XCTest
import MPCore
@testable import MPProfile

let rewFixture = """
Filter Settings file

Room EQ V5.31.3
Dated: Nov 29, 2026 10:12:44 AM

Notes:Left speaker, MLP

Equaliser: Generic
Average 1
Filter  1: ON  PK       Fc   105.0 Hz  Gain  -3.10 dB  Q  1.410
Filter  2: ON  PK       Fc   48.50 Hz  Gain  -7.20 dB  Q  6.000
Filter  3: ON  LS       Fc   80.00 Hz  Gain   4.00 dB  Q  0.707
Filter  4: ON  HSC      Fc    8000 Hz  Gain  -2.50 dB  Q  0.700
Filter  5: OFF PK       Fc    1200 Hz  Gain   1.00 dB  Q  2.000
Filter  6: ON  HPQ      Fc   20.00 Hz  Q  0.500
Filter  7: None
Filter  8: OFF None
"""

final class REWFilterCodecTests: XCTestCase {
    func testImportFixture() throws {
        let r = try REWFilterCodec.parse(rewFixture)
        XCTAssertEqual(r.warnings, [])
        XCTAssertEqual(r.metadata["equaliser"], "Generic")
        XCTAssertEqual(r.metadata["notes"], "Left speaker, MLP")
        XCTAssertEqual(r.metadata["dated"], "Nov 29, 2026 10:12:44 AM")
        let f = r.eq.left.filters
        XCTAssertEqual(f.count, 6)
        XCTAssertEqual(f[0], PEQFilter(kind: .peaking, frequency: 105, gainDB: -3.1, q: 1.41))
        XCTAssertEqual(f[1], PEQFilter(kind: .peaking, frequency: 48.5, gainDB: -7.2, q: 6))
        // Plain LS with Q: corner frequency moved to centre (Equalizer APO convention).
        XCTAssertEqual(f[2].q, 0.707)
        XCTAssertGreaterThan(f[2].frequency, 80)
        XCTAssertEqual(f[3], PEQFilter(kind: .highShelf, frequency: 8000, gainDB: -2.5, q: 0.7))
        XCTAssertFalse(f[4].enabled)
        XCTAssertEqual(f[5], PEQFilter(kind: .highPass, frequency: 20, gainDB: 0, q: 0.5))
        XCTAssertEqual(r.eq.left.preampDB, 0)
    }

    func testNonGenericEqualiserRejectedWithLine() {
        let text = "Equaliser: Behringer DCX2496\nFilter 1: ON  PA   Fc   129.1Hz (  125 +2 )   Gain -18.5dB  BW/60  4.0\n"
        XCTAssertThrowsError(try REWFilterCodec.parse(text)) { e in
            XCTAssertEqual((e as? ProfileCodecError)?.line, 2)
            XCTAssertTrue((e as? ProfileCodecError)?.localizedDescription.contains("Generic") ?? false)
        }
    }

    func testExportLayoutMatchesREW() {
        let eq = EQSettings(preampDB: -3.5, filters: [
            PEQFilter(kind: .peaking, frequency: 105, gainDB: -3.1, q: 1.41),
            PEQFilter(kind: .highPass, frequency: 20, gainDB: 0, q: 0.5),
            PEQFilter(kind: .lowShelf, frequency: 1234.4, gainDB: 4, q: 12.5, enabled: false),
        ])
        let text = REWFilterCodec.export(eq, title: "Average 1", notes: "test", slotCount: 5)
        XCTAssertEqual(text, """
        Filter Settings file

        MonitorPower export

        Notes:test

        Equaliser: Generic
        Average 1
        Preamp: -3.50 dB
        Filter  1: ON  PK       Fc   105.0 Hz  Gain  -3.10 dB  Q  1.410
        Filter  2: ON  HPQ      Fc   20.00 Hz  Q  0.500
        Filter  3: OFF LSC      Fc    1234 Hz  Gain   4.00 dB  Q  12.50
        Filter  4: None
        Filter  5: None

        """)
    }

    func testExportImportRoundTrip() throws {
        var p = sampleProfile()
        p.filters.append(PEQFilter(kind: .highShelf, frequency: 9876.5, gainDB: -1.234, q: 0.7071))
        let text = REWFilterCodec.export(p, date: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(text.contains("Dated: "))
        let back = try REWFilterCodec.parse(text).eq.left
        XCTAssertEqual(back.preampDB, p.preampDB, accuracy: 0.005)
        // REW precision: ~4 significant digits on Fc and Q, 2 decimals on gain.
        assertFiltersEqual(back.filters, p.filters, freqTol: 0.51, gainTol: 0.005, qTol: 0.0006)
        XCTAssertLessThan(maxResponseDifference(back, p.baseEQ), 0.02)
    }

    func testDetectFormat() {
        XCTAssertEqual(ProfileFormat.detect(rewFixture), .rewFilters)
        XCTAssertEqual(ProfileFormat.detect(autoEqFixture), .equalizerAPO)
        XCTAssertEqual(ProfileFormat.detect(CamillaDSPCodec.export(StereoEQ(linked: EQSettings()))), .camillaDSP)
        XCTAssertEqual(ProfileFormat.detect("{\"id\": 1}"), .native)
    }
}

/// Cross-checks the shelf mapping against an independent implementation of Equalizer APO's own
/// BiQuad (S form at a DCX2496-corrected frequency), as in BiQuad.cpp / BiQuadFilter.cpp.
final class ShelfEquivalenceTests: XCTestCase {
    func apoShelfMagnitude(low: Bool, fc: Double, gain: Double, s: Double, corner: Bool, at f: Double, fs: Double) -> Double {
        var freq = fc
        if corner { let k = pow(10, abs(gain) / 80 / s); freq = low ? fc * k : fc / k }
        let A = pow(10, gain / 40), w = 2 * Double.pi * freq / fs, sn = sin(w), cs = cos(w)
        let alpha = sn / 2 * ((A + 1 / A) * (1 / s - 1) + 2).squareRoot()
        let beta = 2 * A.squareRoot() * alpha
        let (b0, b1, b2, a0, a1, a2): (Double, Double, Double, Double, Double, Double) = low
            ? (A * ((A + 1) - (A - 1) * cs + beta), 2 * A * ((A - 1) - (A + 1) * cs), A * ((A + 1) - (A - 1) * cs - beta),
               (A + 1) + (A - 1) * cs + beta, -2 * ((A - 1) + (A + 1) * cs), (A + 1) + (A - 1) * cs - beta)
            : (A * ((A + 1) + (A - 1) * cs + beta), -2 * A * ((A - 1) + (A + 1) * cs), A * ((A + 1) + (A - 1) * cs - beta),
               (A + 1) - (A - 1) * cs + beta, 2 * ((A - 1) - (A + 1) * cs), (A + 1) - (A - 1) * cs - beta)
        return Biquad(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0).magnitudeDB(at: f, sampleRate: fs)
    }

    func testImportedShelvesReproduceEqualizerAPO() throws {
        let fs = 48_000.0
        let cases: [(String, Bool, Double, Double, Double, Bool)] = [
            ("ON LS Fc 300 Hz Gain 5.0 dB", true, 300, 5, 0.9, false),
            ("ON LS 6dB Fc 50 Hz Gain 7.2 dB", true, 50, 7.2, 0.5, true),
            ("ON HS 12dB Fc 500 Hz Gain -5 dB", false, 500, -5, 1.0, true),
            ("ON HSC 9 dB Fc 4000 Hz Gain 3 dB", false, 4000, 3, 0.75, false),
        ]
        for (line, low, fc, g, s, corner) in cases {
            let f = try EqualizerAPOCodec.parse("Filter: " + line).eq.left.filters[0]
            for freq in testGrid {
                let ours = f.biquad(sampleRate: fs).magnitudeDB(at: freq, sampleRate: fs)
                let apo = apoShelfMagnitude(low: low, fc: fc, gain: g, s: s, corner: corner, at: freq, fs: fs)
                XCTAssertEqual(ours, apo, accuracy: 1e-9, "\(line) @ \(freq) Hz")
            }
        }
    }
}

let camillaFixture = """
---
title: "Living room"   # comment
description: null
devices:
  samplerate: 44100
  chunksize: 1024
filters:
  preamp: { type: Gain, parameters: { gain: -6.1, scale: dB } }
  peq1:   { type: Biquad, parameters: { type: Peaking,  freq: 1928, gain: 3.5, q: 1.28 } }
  ls1:
    type: Biquad
    parameters:
      type: Lowshelf
      freq: 105
      gain: 6.4
      slope: 12
  hp:
    parameters:
      q: 0.707
      freq: 25
      type: Highpass
    type: Biquad
  bw:
    type: Biquad
    parameters:
      type: Peaking
      freq: 3000
      gain: -2
      bandwidth: 0.7
  fir:
    type: Conv
    parameters: { type: Wav, filename: /path/fir.wav, channel: 0 }
  right_only:
    type: Biquad
    parameters: {type: Highshelf, freq: 8000, gain: -1.5, q: 0.7}
mixers:
  mono:
    channels: {in: 2, out: 2}
pipeline:
- type: Filter
  channels: [0, 1]
  names: [preamp, ls1, peq1, hp, bw, fir]
- type: Filter
  channels: [1]
  names:
    - right_only
- type: Filter
  bypassed: true
  names:
  - peq1
- type: Mixer
  name: mono
"""

final class CamillaDSPCodecTests: XCTestCase {
    func testImportFixture() throws {
        let r = try CamillaDSPCodec.parse(camillaFixture)
        XCTAssertEqual(r.metadata["title"], "Living room")
        XCTAssertNil(r.metadata["description"])
        XCTAssertFalse(r.eq.isLinked)
        XCTAssertEqual(r.eq.left.preampDB, -6.1)
        let l = r.eq.left.filters
        XCTAssertEqual(l.map(\.kind), [.lowShelf, .peaking, .highPass, .peaking, .peaking])
        XCTAssertEqual(l[0].q, ShelfConversion.q(fromSlope: 1, gainDB: 6.4)!, accuracy: 1e-12)
        XCTAssertEqual(l[1], PEQFilter(kind: .peaking, frequency: 1928, gainDB: 3.5, q: 1.28))
        XCTAssertEqual(l[2], PEQFilter(kind: .highPass, frequency: 25, gainDB: 0, q: 0.707))
        // Bandwidth converted at devices.samplerate (44.1 kHz).
        let w0 = 2 * Double.pi * 3000 / 44_100
        XCTAssertEqual(l[3].q, 1 / (2 * sinh(log(2) / 2 * 0.7 * w0 / sin(w0))), accuracy: 1e-12)
        XCTAssertFalse(l[4].enabled, "bypassed step yields disabled filter")
        XCTAssertEqual(r.eq.right.filters.count, 6)
        XCTAssertEqual(r.eq.right.filters[4], PEQFilter(kind: .highShelf, frequency: 8000, gainDB: -1.5, q: 0.7))
        let msgs = r.warnings.map(\.message).joined(separator: "\n")
        XCTAssertTrue(msgs.contains("Conv"), msgs)
        XCTAssertTrue(msgs.contains("Mixer"), msgs)
    }

    func testExportLinked() {
        let eq = EQSettings(preampDB: -6.2, filters: [
            PEQFilter(kind: .peaking, frequency: 105, gainDB: -3.1, q: 1.41),
            PEQFilter(kind: .highPass, frequency: 20, gainDB: 0, q: 0.7071),
            PEQFilter(kind: .lowShelf, frequency: 80, gainDB: 3, q: 0.7, enabled: false),
        ])
        XCTAssertEqual(CamillaDSPCodec.export(StereoEQ(linked: eq), title: "Desk \"near\""), """
        title: "Desk \\"near\\""
        filters:
          mp_preamp:
            type: Gain
            parameters:
              gain: -6.2
              scale: dB
          mp_1:
            type: Biquad
            parameters:
              type: Peaking
              freq: 105
              gain: -3.1
              q: 1.41
          mp_2:
            type: Biquad
            parameters:
              type: Highpass
              freq: 20
              q: 0.7071
          mp_3:
            type: Biquad
            parameters:
              type: Lowshelf
              freq: 80
              gain: 3
              q: 0.7
        pipeline:
          - type: Filter
            channels: [0, 1]
            names:
              - mp_preamp
              - mp_1
              - mp_2
          - type: Filter
            channels: [0, 1]
            bypassed: true
            names:
              - mp_3

        """)
    }

    func testExportWithDevicesAndPerChannelRoundTrip() throws {
        var p = sampleProfile()
        p.channelOverrides = ChannelOverrides(right: EQSettings(preampDB: -2, filters: [
            PEQFilter(kind: .highShelf, frequency: 7777.77777, gainDB: -2.34567, q: 0.712345)]))
        let yaml = CamillaDSPCodec.export(p, devices: .init(sampleRate: 96_000, playbackDevice: "Scarlett 2i4 USB"))
        XCTAssertTrue(yaml.contains("  samplerate: 96000"))
        XCTAssertTrue(yaml.contains("    device: \"Scarlett 2i4 USB\""))
        XCTAssertTrue(yaml.contains("channels: [0]") && yaml.contains("channels: [1]"))
        let back = try CamillaDSPCodec.parse(yaml)
        XCTAssertEqual(back.metadata["title"], p.name)
        for ch in AudioChannel.allCases {
            XCTAssertEqual(back.eq[ch].preampDB, p.eq(for: ch).preampDB, accuracy: 0.00005)
            assertFiltersEqual(back.eq[ch].filters, p.eq(for: ch).filters, freqTol: 0.00005, gainTol: 0.00005, qTol: 0.00005)
        }
    }

    func testEmptyEQExportIsValidYAML() throws {
        let yaml = CamillaDSPCodec.export(StereoEQ(linked: EQSettings()))
        XCTAssertEqual(yaml, "filters: {}\npipeline: []\n")
        XCTAssertThrowsError(try CamillaDSPCodec.parse(yaml)) { XCTAssertEqual($0 as? ProfileCodecError, .noEQData) }
    }

    func testFiltersOnlyExportWithoutPipeline() throws {
        let r = try CamillaDSPCodec.parse("filters:\n  a:\n    type: Biquad\n    parameters: {type: Peaking, freq: 100, gain: -3, q: 2}\n")
        XCTAssertTrue(r.eq.isLinked)
        XCTAssertEqual(r.eq.left.filters.count, 1)
        XCTAssertEqual(r.warnings.count, 1)
    }

    func testMalformedYAMLErrors() {
        func expect(_ y: String, line: Int?, contains needle: String, file: StaticString = #filePath, l: UInt = #line) {
            XCTAssertThrowsError(try CamillaDSPCodec.parse(y), file: file, line: l) { e in
                guard let ce = e as? ProfileCodecError else { return XCTFail("\(e)", file: file, line: l) }
                XCTAssertEqual(ce.line, line, "\(ce)", file: file, line: l)
                XCTAssertTrue(ce.localizedDescription.contains(needle), ce.localizedDescription, file: file, line: l)
            }
        }
        expect("filters:\n  a:\n    type: Biquad\n    parameters: {type: Peaking, freq: 100, gain: -3}\n", line: 2, contains: "'q' or 'bandwidth'")
        expect("filters:\n  a:\n    type: Biquad\n    parameters: {type: Peaking, freq: abc, gain: -3, q: 1}\n", line: 2, contains: "not a number")
        expect("filters:\n  a:\n    type: Biquad\n      parameters: {}\n", line: 4, contains: "indentation")
        expect("filters:\n\ta: 1\n", line: 2, contains: "tab")
        expect("filters:\n  a: { type: Gain, parameters: { gain: -3 }\n", line: 2, contains: "unterminated '{'")
        expect("filters:\n  a: {type: Gain, parameters: {gain: 1}}\npipeline:\n  - type: Filter\n    names: [b]\n", line: 4, contains: "undefined filter 'b'")
        expect("just a string\n", line: 1, contains: "key: value")
        expect("- a\n- b\n", line: nil, contains: "not a mapping")
    }
}
