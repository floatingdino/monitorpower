import Foundation
import MPCore
import XCTest
@testable import MPProfile

/// T35: tone trims model, shelf responses, headroom recomposition, roll-off cap, Codable compatibility,
/// survival across retargets and export.
final class T35ToneTrimTests: XCTestCase {
    private let fitted = [PEQFilter(kind: .peaking, frequency: 60, gainDB: 4, q: 2),
                          PEQFilter(kind: .peaking, frequency: 300, gainDB: -5, q: 3),
                          PEQFilter(kind: .peaking, frequency: 3000, gainDB: 2, q: 1.5)]

    private func profile(trims: ToneTrims = .zero) -> Profile {
        var p = Profile(name: "Desk", kind: .speakers, filters: fitted, preampDB: -4.5,
                        createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        p.trims = trims
        return p
    }

    private let headroom = ToneTrimComposer.steadyStateHeadroom()

    private func gain(_ filters: [PEQFilter], at f: Double) -> Double {
        FilterCascade.response(filters: filters, frequencies: [f], sampleRate: 48_000).magnitudeDB[0]
    }

    // MARK: No-op

    func testZeroTrimsAreAnExactNoOp() throws {
        let p = profile()
        XCTAssertTrue(p.trims.isZero)
        XCTAssertEqual(p.applyingTrims(headroom: { _ in XCTFail("headroom not needed"); return 0 }), p)
        XCTAssertEqual(p.trimsAppliedForExport, p)
        XCTAssertTrue(p.trimShelves.filters.isEmpty)
        XCTAssertEqual(ToneTrimComposer.effective(p.baseEQ, shelves: [], headroom: headroom), p.baseEQ)
        // Exports are byte-identical to the plain EQ export.
        XCTAssertEqual(EqualizerAPOCodec.export(p, includeHeader: true), EqualizerAPOCodec.export(p.stereoEQ, header: p.name))
        XCTAssertFalse(EqualizerAPOCodec.export(p).contains("LSC"))
        // A stored edge with zero gains is still a no-op.
        var q = p; q.trims = ToneTrims(bassProtectionEdgeHz: 45)
        XCTAssertEqual(q.applyingTrims(headroom: headroom).stereoEQ, p.stereoEQ)
    }

    // MARK: Shelves

    func testShelfResponsesMatchExpectation() {
        let bass = ToneTrimComposer.shelves(for: ToneTrims(bassDB: 6)).filters
        XCTAssertEqual(bass, [PEQFilter(kind: .lowShelf, frequency: 160, gainDB: 6, q: 0.71)])
        XCTAssertEqual(gain(bass, at: 20), 6, accuracy: 0.3)
        XCTAssertEqual(gain(bass, at: 160), 3, accuracy: 0.05, "half the gain at the corner")
        XCTAssertEqual(gain(bass, at: 1000), 0, accuracy: 0.2)
        XCTAssertLessThan(abs(gain(bass, at: 5000)), 0.01)

        let treble = ToneTrimComposer.shelves(for: ToneTrims(trebleDB: -3)).filters
        XCTAssertEqual(treble, [PEQFilter(kind: .highShelf, frequency: 2500, gainDB: -3, q: 0.71)])
        XCTAssertEqual(gain(treble, at: 2500), -1.5, accuracy: 0.05)
        XCTAssertEqual(gain(treble, at: 16_000), -3, accuracy: 0.15)
        XCTAssertLessThan(abs(gain(treble, at: 200)), 0.05)

        let both = ToneTrimComposer.shelves(for: ToneTrims(bassDB: -2, trebleDB: 1.5))
        XCTAssertEqual(both.filters.map(\.kind), [.lowShelf, .highShelf])
        XCTAssertFalse(both.bassLimitedByRolloff)
        XCTAssertNil(both.note)
    }

    func testRangesAreClamped() {
        XCTAssertEqual(ToneTrims(bassDB: 9, trebleDB: -7), ToneTrims(bassDB: 6, trebleDB: -3))
        var t = ToneTrims()
        t.bassDB = -20; t.trebleDB = .nan
        XCTAssertEqual(t.bassDB, -6)
        XCTAssertEqual(t.trebleDB, 0)
    }

    // MARK: Headroom

    func testPreampIsRecomputedSoTheResultNeverClipsMoreThanBefore() {
        let grid = FrequencyGrid.logSpaced(fmin: 2, fmax: 0.499 * 48_000, pointsPerOctave: 48)
        func peak(_ eq: EQSettings) -> Double { eq.response(on: grid).magnitudeDB.max()! }
        let p = profile()
        let before = peak(p.baseEQ)

        let boosted = profile(trims: ToneTrims(bassDB: 6, trebleDB: 3)).applyingTrims(headroom: headroom)
        XCTAssertEqual(boosted.filters.count, fitted.count + 2)
        XCTAssertEqual(Array(boosted.filters.prefix(3)), fitted, "fitted filters first, unchanged")
        XCTAssertLessThan(boosted.preampDB, p.preampDB, "the boost costs headroom")
        XCTAssertLessThanOrEqual(peak(boosted.baseEQ), before + 1e-6)
        XCTAssertEqual(peak(boosted.baseEQ), before, accuracy: 0.05, "lowered by exactly the extra peak")
        XCTAssertTrue(boosted.trims.isZero, "baked copy carries no trims (idempotent)")
        XCTAssertEqual(boosted.applyingTrims(headroom: headroom), boosted)

        let cut = profile(trims: ToneTrims(bassDB: -6, trebleDB: -3)).applyingTrims(headroom: headroom)
        XCTAssertEqual(cut.preampDB, p.preampDB, "a cut never raises the preamp")
        XCTAssertLessThanOrEqual(peak(cut.baseEQ), before + 1e-6)

        // Explicit formula with an injected helper.
        let eq = ToneTrimComposer.effective(EQSettings(preampDB: -2, filters: fitted), shelves: [PEQFilter(kind: .lowShelf, frequency: 105, gainDB: 3, q: 0.71)],
                                            headroom: { $0.count == 3 ? -4 : -6.5 })
        XCTAssertEqual(eq.preampDB, -4.5, accuracy: 1e-12)
    }

    func testOverridesGetTheShelvesToo() {
        var p = profile(trims: ToneTrims(trebleDB: 2))
        p.channelOverrides = ChannelOverrides(right: EQSettings(preampDB: -1, filters: [PEQFilter(frequency: 500, gainDB: -2, q: 1)]))
        let e = p.applyingTrims(headroom: headroom)
        XCTAssertEqual(e.eq(for: .left).filters.last?.kind, .highShelf)
        XCTAssertEqual(e.eq(for: .right).filters.map(\.kind), [.peaking, .highShelf])
        XCTAssertFalse(e.isStereoLinked)
    }

    func testTiltTrimIsOneTiltFilterAfterTheShelves() throws {
        let tilt = ToneTrimComposer.shelves(for: ToneTrims(tiltDB: 4)).filters
        XCTAssertEqual(tilt, [PEQFilter(kind: .tilt, frequency: 1000, gainDB: 4, q: 0.4)])
        XCTAssertEqual(gain(tilt, at: 1000), 0, accuracy: 0.05, "0 dB at the pivot")
        XCTAssertEqual(gain(tilt, at: 20), -2, accuracy: 0.2)
        XCTAssertEqual(gain(tilt, at: 18_000), 2, accuracy: 0.2)
        XCTAssertEqual(gain(ToneTrimComposer.shelves(for: ToneTrims(tiltDB: -6)).filters, at: 30), 3, accuracy: 0.2, "negative = warmer")

        let all = ToneTrimComposer.shelves(for: ToneTrims(bassDB: 2, trebleDB: -1, tiltDB: -3))
        XCTAssertEqual(all.filters.map(\.kind), [.lowShelf, .highShelf, .tilt])

        XCTAssertFalse(ToneTrims(tiltDB: 0.5).isZero)
        XCTAssertEqual(ToneTrims(tiltDB: 9).tiltDB, 6)
        XCTAssertEqual(ToneTrims(tiltDB: -9).tiltDB, -6)
        XCTAssertEqual(ToneTrims(tiltDB: 2).withProtectionEdge(50).tiltDB, 2)

        // Round trip; a zero tilt writes no key, so profiles without one are unchanged on disk.
        let t = ToneTrims(bassDB: 1, tiltDB: -2.5)
        let data = try JSONEncoder().encode(t)
        XCTAssertEqual(try JSONDecoder().decode(ToneTrims.self, from: data), t)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(ToneTrims(bassDB: 1)), as: UTF8.self).contains("tiltDB"))

        // A darker tilt boosts the lows by 3 dB; the preamp takes exactly that, so nothing ends up louder.
        let p = profile(trims: ToneTrims(tiltDB: -6))
        let eff = p.applyingTrims(headroom: headroom)
        XCTAssertEqual(eff.baseEQ.filters.last?.kind, .tilt)
        XCTAssertLessThan(eff.preampDB, p.preampDB)
        XCTAssertTrue(eff.trims.isZero)
    }

    // MARK: Roll-off protection

    func testBassBoostIsKeptOutOfTheProtectedRolloff() {
        let edge = 45.0
        let s = ToneTrimComposer.shelves(for: ToneTrims(bassDB: 6, bassProtectionEdgeHz: edge))
        XCTAssertTrue(s.bassLimitedByRolloff)
        XCTAssertEqual(s.filters.count, 2)
        XCTAssertEqual(s.filters[1].kind, .lowShelf)
        XCTAssertEqual(s.filters[1].gainDB, -6)
        XCTAssertGreaterThanOrEqual(s.filters[1].frequency, edge)
        let below = FrequencyGrid.logSpaced(fmin: 5, fmax: edge, pointsPerOctave: 48)
        let maxBelow = below.map { gain(s.filters, at: $0) }.max()!
        XCTAssertLessThanOrEqual(maxBelow, ToneTrims.rolloffAllowanceDB + 0.01, "≤ 1 dB inside the roll-off region")
        XCTAssertGreaterThan(s.deliveredBassDB, 2, "still a real boost above the roll-off")
        XCTAssertLessThan(s.deliveredBassDB, 6)
        XCTAssertTrue(s.note?.contains("45 Hz") == true, s.note ?? "")
        // Unprotected: full shelf.
        XCTAssertGreaterThan(gain(ToneTrimComposer.shelves(for: ToneTrims(bassDB: 6)).filters, at: 30), 5.5)

        // Roll-off above the bass corner: nothing of the boost survives.
        let high = ToneTrimComposer.shelves(for: ToneTrims(bassDB: 4, trebleDB: 1, bassProtectionEdgeHz: 200))
        XCTAssertEqual(high.filters.map(\.kind), [.highShelf])
        XCTAssertEqual(high.deliveredBassDB, 0)
        XCTAssertTrue(high.bassLimitedByRolloff)

        // Cuts are never limited; tiny boosts that stay under the allowance are not either.
        XCTAssertFalse(ToneTrimComposer.shelves(for: ToneTrims(bassDB: -6, bassProtectionEdgeHz: edge)).bassLimitedByRolloff)
        XCTAssertFalse(ToneTrimComposer.shelves(for: ToneTrims(bassDB: 0.5, bassProtectionEdgeHz: edge)).bassLimitedByRolloff)
    }

    // MARK: Codable

    func testOldJSONDecodesWithZeroTrimsAndTrimsRoundTrip() throws {
        let plain = profile()
        let data = try ProfileJSON.encoder().encode(plain)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\"trims\""), "zero trims are not written")
        let old = try ProfileJSON.decoder().decode(Profile.self, from: data)
        XCTAssertEqual(old.trims, .zero)
        XCTAssertEqual(old, plain)

        let legacy = #"{"schemaVersion":1,"id":"0D1B6C0E-6F0B-4C55-9E57-3E1C5D2C1A11","name":"Old","filters":[],"preampDB":-1}"#
        XCTAssertEqual(try ProfileJSON.decoder().decode(Profile.self, from: Data(legacy.utf8)).trims, .zero)

        let trimmed = profile(trims: ToneTrims(bassDB: 2.5, trebleDB: -1, bassProtectionEdgeHz: 42))
        let back = try ProfileJSON.decoder().decode(Profile.self, from: ProfileJSON.encoder().encode(trimmed))
        XCTAssertEqual(back.trims, trimmed.trims)
        XCTAssertTrue(back.unknownFields.isEmpty)

        let wild = #"{"id":"0D1B6C0E-6F0B-4C55-9E57-3E1C5D2C1A11","trims":{"bassDB":12,"trebleDB":-9}}"#
        XCTAssertEqual(try ProfileJSON.decoder().decode(Profile.self, from: Data(wild.utf8)).trims, ToneTrims(bassDB: 6, trebleDB: -3))
        // Native export keeps trims as trims.
        XCTAssertEqual(try NativeProfileCodec.parse(NativeProfileCodec.export(trimmed)).trims, trimmed.trims)
    }

    // MARK: Retarget

    func testTrimsSurviveRetargetAndCachedSwitches() throws {
        let f = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 6)
        let flat = FrequencyResponse(frequencies: f, magnitudeDB: f.map { _ in 0 })
        let snap = MeasurementSnapshot(label: "MLP", raw: flat)
        var p = Profile(name: "Desk", filters: fitted, preampDB: -4.5, targetID: "a", measurements: [snap], source: .measured,
                        fitRecipe: FitRecipe(mode: .single, preset: "room", measurementIDs: [snap.id]))
        p.stashActiveFit(name: "A")
        p.trims = ToneTrims(bassDB: 3, trebleDB: -1)
        let target = RetargetTarget(id: "b", name: "B", response: { fr in FrequencyResponse(frequencies: fr, magnitudeDB: fr.map { _ in 2 }) })
        let fitter: ProfileRefitter = { plan, _ in
            RefitOutput(left: EQSettings(preampDB: -1, filters: [PEQFilter(frequency: 900, gainDB: 1, q: 1)]))
        }
        let r = try p.retargeted(to: target, using: fitter).profile
        XCTAssertEqual(r.targetID, "b")
        XCTAssertEqual(r.filters, [PEQFilter(frequency: 900, gainDB: 1, q: 1)], "the fit replaced the filters…")
        XCTAssertEqual(r.trims, p.trims, "…and kept the trims")
        XCTAssertFalse(r.targetFits.flatMap { $0.left.filters }.contains { $0.kind == .lowShelf }, "trims never enter a fit")
        let back = try XCTUnwrap(r.switchedToCachedTarget("a")).profile
        XCTAssertEqual(back.filters, fitted)
        XCTAssertEqual(back.trims, p.trims)
        XCTAssertEqual(back.applyingTrims(headroom: headroom).filters.count, fitted.count + 2)
    }

    // MARK: Export

    func testExportsContainTheShelvesAndTheRecomputedPreamp() throws {
        let p = profile(trims: ToneTrims(bassDB: 4, trebleDB: -2))
        let eff = p.trimsAppliedForExport
        XCTAssertLessThan(eff.preampDB, p.preampDB)
        let apo = EqualizerAPOCodec.export(p)
        XCTAssertTrue(apo.contains("Filter 4: ON LSC Fc 160 Hz Gain 4 dB Q 0.71"), apo)
        XCTAssertTrue(apo.contains("Filter 5: ON HSC Fc 2500 Hz Gain -2 dB Q 0.71"), apo)
        XCTAssertTrue(apo.contains("Preamp: \(NumberFormat.trimmed(eff.preampDB, maxDecimals: 2)) dB"), apo)
        XCTAssertFalse(apo.contains("Preamp: -4.5 dB"))

        let rew = REWFilterCodec.export(p)
        XCTAssertTrue(rew.contains("LSC") && rew.contains("HSC"), rew)

        let yaml = CamillaDSPCodec.export(p)
        XCTAssertTrue(yaml.contains("Lowshelf") && yaml.contains("Highshelf"), yaml)
        let reimported = try CamillaDSPCodec.parse(yaml)
        XCTAssertLessThan(maxResponseDifference(reimported.eq.left, eff.baseEQ), 0.01)

        let parsed = try EqualizerAPOCodec.parse(apo)
        XCTAssertLessThan(maxResponseDifference(parsed.eq.left, eff.baseEQ), 0.01)

        // FIR impulse includes the trims.
        let dir = try makeTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("t.wav")
        try FIRExport.writeImpulseWAV(for: p, sampleRate: 48_000, length: 4096, to: url)
        let expected = try FIRExport.impulseResponse(of: eff.baseEQ, sampleRate: 48_000, length: 4096)
        let wav = try WAV.read(url: url)
        XCTAssertEqual(wav.channels[0].count, expected.count)
        XCTAssertEqual(zip(wav.channels[0], expected).map { abs($0 - $1) }.max()!, 0, accuracy: 1e-6)
    }
}
