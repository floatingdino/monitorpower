import Foundation
import MPCore
import XCTest
@testable import MPProfile

/// T43: per-channel alignment model, Codable compatibility, codec import/export, arrival-time suggestion.
final class T43ChannelAlignmentProfileTests: XCTestCase {
    private let filters = [PEQFilter(kind: .peaking, frequency: 60, gainDB: -6, q: 3),
                           PEQFilter(kind: .highShelf, frequency: 6_000, gainDB: 2, q: 0.7)]

    private func profile(_ a: ChannelAlignment = .none) -> Profile {
        var p = Profile(name: "Desk", kind: .speakers, filters: filters, preampDB: -4,
                        createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        p.alignment = a
        return p
    }

    private let sample = ChannelAlignment(left: ChannelTrim(levelDB: -1.5, delayMS: 0.42),
                                          right: ChannelTrim(levelDB: 0.5, inverted: true))

    // MARK: Codable

    func testOldJSONDecodesWithNoAlignmentAndNeutralIsNotWritten() throws {
        let old = """
        {"schemaVersion":1,"id":"\(UUID().uuidString)","name":"Old","kind":"speakers","filters":[],"preampDB":-3,
         "measurements":[],"notes":"","createdAt":"2026-01-01T00:00:00Z","modifiedAt":"2026-01-01T00:00:00Z",
         "source":"manual","pluginChain":[]}
        """
        let p = try ProfileJSON.decoder().decode(Profile.self, from: Data(old.utf8))
        XCTAssertEqual(p.alignment, .none)
        XCTAssertTrue(p.unknownFields.isEmpty)
        let text = String(data: try ProfileJSON.encoder().encode(profile()), encoding: .utf8)!
        XCTAssertFalse(text.contains("alignment"), "neutral alignment is not written")
    }

    func testAlignmentRoundTripsAndDecodesLeniently() throws {
        let p = profile(sample)
        let data = try ProfileJSON.encoder().encode(p)
        let back = try ProfileJSON.decoder().decode(Profile.self, from: data)
        XCTAssertEqual(back.alignment, sample)
        XCTAssertEqual(back, p)
        // Only one channel, out-of-range values: neutral other channel, clamped values.
        let partial = try JSONDecoder().decode(ChannelAlignment.self, from: Data(#"{"right":{"delayMS":25,"levelDB":-9}}"#.utf8))
        XCTAssertEqual(partial.left, .neutral)
        XCTAssertEqual(partial.right, ChannelTrim(levelDB: -6, delayMS: 10))
    }

    // MARK: Composition

    func testLevelsFoldIntoPreampsWithHeadroomOffset() {
        let p = profile(sample).alignmentLevelsFolded
        XCTAssertEqual(p.eq(for: .left).preampDB, -4 - 1.5 - 0.5, accuracy: 1e-12)
        XCTAssertEqual(p.eq(for: .right).preampDB, -4, accuracy: 1e-12)
        XCTAssertFalse(p.alignment.hasLevel)
        XCTAssertEqual(p.alignment.left.delayMS, 0.42)
        XCTAssertTrue(p.alignment.right.inverted)
        // No level: exact no-op.
        let q = profile(ChannelAlignment(left: ChannelTrim(delayMS: 2)))
        XCTAssertEqual(q.alignmentLevelsFolded, q)
        // Trims (T35) keep the alignment.
        var t = profile(sample); t.trims = ToneTrims(trebleDB: 2)
        XCTAssertEqual(t.trimsAppliedForExport.alignment, sample)
    }

    // MARK: Equalizer APO

    func testEqualizerAPOExportAndRoundTrip() throws {
        let p = profile(sample)
        let text = EqualizerAPOCodec.export(p)
        XCTAssertTrue(text.contains("Channel: L\nDelay: 0.42 ms\nChannel: all"), text)
        XCTAssertTrue(text.contains("Copy: R=-1*R"), text)
        XCTAssertTrue(text.contains("Preamp: -6 dB"), text)   // left: −4 − 1.5 − 0.5
        let back = try EqualizerAPOCodec.parse(text)
        XCTAssertEqual(back.alignment.left.delayMS, 0.42, accuracy: 1e-9)
        XCTAssertEqual(back.alignment.right.delayMS, 0)
        XCTAssertFalse(back.alignment.left.inverted)
        XCTAssertTrue(back.alignment.right.inverted)
        XCTAssertEqual(back.eq.left.preampDB, -6, accuracy: 1e-9)
        XCTAssertEqual(back.eq.right.preampDB, -4, accuracy: 1e-9)
        XCTAssertTrue(back.warnings.isEmpty, "\(back.warnings)")
        // The imported profile plays the same per channel: gains folded, alignment delay/polarity identical.
        let imported = back.makeProfile(name: "x")
        XCTAssertEqual(imported.alignment, p.alignmentLevelsFolded.alignment)
        // Neutral: output identical to the pre-T43 text.
        XCTAssertEqual(EqualizerAPOCodec.export(profile()), EqualizerAPOCodec.export(profile().stereoEQ))
    }

    func testEqualizerAPODelayAndCopyImportVariants() throws {
        let text = """
        Preamp: -3 dB
        Filter 1: ON PK Fc 100 Hz Gain -2 dB Q 1
        Channel: R
        Delay: 48 samples
        Delay: 0,5 ms
        Channel: all
        Delay: 20 ms
        Copy: L=-L
        Copy: L=0.5*L+0.5*R
        """
        let r = try EqualizerAPOCodec.parse(text, options: ImportOptions(sampleRate: 48_000))
        XCTAssertEqual(r.alignment.right.delayMS, 10, "1 + 0.5 + 20 ms clamped to 10")
        XCTAssertEqual(r.alignment.left.delayMS, 10)
        XCTAssertTrue(r.alignment.left.inverted)
        XCTAssertFalse(r.alignment.right.inverted)
        XCTAssertTrue(r.warnings.contains { $0.message.contains("Copy other than") })
        XCTAssertTrue(r.warnings.contains { $0.message.contains("clamped") })
        XCTAssertThrowsError(try EqualizerAPOCodec.parse("Delay: soon"))
        XCTAssertEqual(EQTextParser.polarityCopy("L=-1*L R=-1.0*R"), [.left, .right])
        XCTAssertNil(EQTextParser.polarityCopy("L=R"))
    }

    // MARK: CamillaDSP

    func testCamillaDSPExportAndRoundTrip() throws {
        let p = profile(sample)
        let yaml = CamillaDSPCodec.export(p)
        XCTAssertTrue(yaml.contains("type: Delay"), yaml)
        XCTAssertTrue(yaml.contains("inverted: true"), yaml)
        let back = try CamillaDSPCodec.parse(yaml)
        XCTAssertTrue(back.warnings.isEmpty, "\(back.warnings)")
        XCTAssertEqual(back.alignment.left.delayMS, 0.42, accuracy: 1e-9)
        XCTAssertTrue(back.alignment.right.inverted)
        XCTAssertFalse(back.alignment.left.inverted)
        XCTAssertEqual(back.eq.left.preampDB, -6, accuracy: 1e-9)
        XCTAssertEqual(back.eq.right.preampDB, -4, accuracy: 1e-9)
        XCTAssertEqual(back.eq.left.filters.count, filters.count)
        // Linked EQ + identical alignment stays one step on both channels.
        let both = profile(ChannelAlignment(left: ChannelTrim(delayMS: 1), right: ChannelTrim(delayMS: 1)))
        let y2 = CamillaDSPCodec.export(both)
        XCTAssertTrue(y2.contains("mp_delay:") && y2.contains("channels: [0, 1]"), y2)
        XCTAssertEqual(try CamillaDSPCodec.parse(y2).alignment, both.alignment)
        // Neutral: identical to the pre-T43 export.
        let plain = profile()
        XCTAssertEqual(CamillaDSPCodec.export(plain),
                       CamillaDSPCodec.export(plain.stereoEQ, title: "Desk", description: "MonitorPower profile \(plain.id.uuidString)"))
    }

    func testCamillaDSPDelayUnitsAndNegativeLinearGain() throws {
        let yaml = """
        filters:
          d1:
            type: Delay
            parameters:
              delay: 96
              unit: samples
          d2:
            type: Delay
            parameters:
              delay: 343
              unit: mm
          g:
            type: Gain
            parameters:
              gain: -0.5
              scale: linear
        pipeline:
          - type: Filter
            channels: [0]
            names:
              - d1
              - g
          - type: Filter
            channels: [1]
            names:
              - d2
        """
        let r = try CamillaDSPCodec.parse(yaml, options: ImportOptions(sampleRate: 96_000))
        XCTAssertEqual(r.alignment.left.delayMS, 1, accuracy: 1e-9)
        XCTAssertEqual(r.alignment.right.delayMS, 1, accuracy: 1e-9)
        XCTAssertTrue(r.alignment.left.inverted)
        XCTAssertEqual(r.eq.left.preampDB, 20 * log10(0.5), accuracy: 1e-9)
    }

    // MARK: Formats that cannot carry it

    func testREWWarnsAndFIRBakesAlignment() throws {
        let p = profile(sample)
        XCTAssertNotNil(REWFilterCodec.alignmentWarning(for: p))
        XCTAssertTrue(REWFilterCodec.alignmentWarning(for: p)!.contains("delay"))
        XCTAssertNil(REWFilterCodec.alignmentWarning(for: profile(ChannelAlignment(left: ChannelTrim(levelDB: -2)))),
                     "levels are folded into the preamp, nothing lost")
        let parts = REWFilterCodec.exportPerChannel(p)
        XCTAssertEqual(parts.count, 2, "different folded preamps → per-channel files")
        XCTAssertTrue(parts[0].text.contains("Preamp: -6.00 dB"), parts[0].text)
        // FIR: delay as leading zeros (whole samples), polarity as sign.
        let dir = try makeTempDir()
        let url = dir.appendingPathComponent("fir.wav")
        try FIRExport.writeImpulseWAV(for: profile(ChannelAlignment(left: ChannelTrim(delayMS: 1), right: ChannelTrim(inverted: true))),
                                      sampleRate: 48_000, length: 4_096, to: url)
        let wav = try WAV.read(url: url)
        XCTAssertEqual(wav.channels.count, 2)
        let plain = try FIRExport.impulseResponse(of: profile().eq(for: .left), sampleRate: 48_000, length: 4_096)
        XCTAssertEqual(Array(wav.channels[0][..<48]), [Float](repeating: 0, count: 48))
        XCTAssertEqual(Array(wav.channels[0][48...]), Array(plain[..<(4_096 - 48)]))
        XCTAssertEqual(wav.channels[1], plain.map { -$0 })
    }

    // MARK: Arrival-time suggestion (wizard prefill)

    func testArrivalSuggestionDelaysTheNearerSpeaker() throws {
        // Left speaker arrives at 5.00 ms, right at 5.42 ms (14.4 cm further) → delay left by 0.42 ms.
        let l = 0.005, r = 0.00542
        let s = try XCTUnwrap(ArrivalAlignment.suggest(leftArrivalSeconds: l, rightArrivalSeconds: r))
        XCTAssertEqual(s.channel, .left)
        XCTAssertEqual(s.delayMS, 0.42, accuracy: 1e-9)
        XCTAssertEqual(s.distanceCM, 14.406, accuracy: 1e-6)
        XCTAssertTrue(s.reliable)
        XCTAssertEqual(s.label, "Align arrival times: delay left by 0.42 ms (14 cm nearer)")
        let a = s.applied(to: ChannelAlignment(left: ChannelTrim(levelDB: -1), right: ChannelTrim(delayMS: 3, inverted: true)))
        XCTAssertEqual(a.left.levelDB, -1)
        XCTAssertEqual(a.left.delayMS, 0.42, accuracy: 1e-9)
        XCTAssertEqual(a.right, ChannelTrim(inverted: true), "other delay reset, polarity kept")
        // Right nearer.
        XCTAssertEqual(ArrivalAlignment.suggest(leftArrivalSeconds: 0.009, rightArrivalSeconds: 0.006)?.channel, .right)
        // Already aligned / missing.
        XCTAssertNil(ArrivalAlignment.suggest(leftArrivalSeconds: 0.006, rightArrivalSeconds: 0.006 + 1e-6))
        XCTAssertNil(ArrivalAlignment.suggest(leftArrivalSeconds: nil, rightArrivalSeconds: 0.006))
        // Unreliable cases.
        XCTAssertFalse(ArrivalAlignment.suggest(leftArrivalSeconds: 0.002, rightArrivalSeconds: 0.004, measurementsTrusted: false)!.reliable)
        XCTAssertFalse(ArrivalAlignment.suggest(leftArrivalSeconds: -0.001, rightArrivalSeconds: 0.004)!.reliable)
        let far = ArrivalAlignment.suggest(leftArrivalSeconds: 0.002, rightArrivalSeconds: 0.0145)!
        XCTAssertFalse(far.reliable)
        XCTAssertEqual(far.delayMS, 10, "clamped")
        XCTAssertNotNil(far.caveat)
    }
}
