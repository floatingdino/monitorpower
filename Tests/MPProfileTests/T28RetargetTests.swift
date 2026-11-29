import Foundation
import MPCore
import XCTest
@testable import MPProfile

/// T28: stored fit recipe + target-fit cache, migration of older profiles, the refit plan per profile kind and
/// the pure retarget with an injected fitter.
final class T28RetargetTests: XCTestCase {
    private let f = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 6)
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func response(_ db: Double) -> FrequencyResponse {
        FrequencyResponse(frequencies: f, magnitudeDB: f.map { _ in db })
    }

    private func target(_ id: String, _ db: Double) -> RetargetTarget {
        RetargetTarget(id: id, name: id.uppercased(), response: { fr in FrequencyResponse(frequencies: fr, magnitudeDB: fr.map { _ in db }) })
    }

    /// A measured single-channel profile fitted to "a".
    private func measured() -> Profile {
        let snap = MeasurementSnapshot(label: "MLP", date: t0, raw: response(3), predictedCorrected: response(0))
        var p = Profile(name: "Desk", kind: .speakers, filters: [PEQFilter(kind: .peaking, frequency: 100, gainDB: -3, q: 2)],
                        preampDB: -1, targetID: "a", targetCurve: response(0), measurements: [snap], createdAt: t0,
                        source: .measured,
                        fitRecipe: FitRecipe(mode: .single, preset: "room", config: .object(["fmin": .number(20)]),
                                             sampleRate: 48_000, usableRange: 40...16_000, measurementIDs: [snap.id]))
        p.stashActiveFit(name: "A", now: t0)
        return p
    }

    /// Fake fitter: one peaking filter whose gain encodes target level − measurement level, per channel.
    private final class Counter: @unchecked Sendable { var calls = 0; var plans: [RefitPlan] = [] }
    private func fitter(_ c: Counter) -> ProfileRefitter {
        { plan, target in
            c.calls += 1; c.plans.append(plan)
            func eq(_ m: FrequencyResponse) -> EQSettings {
                let g = target.response([1000]).magnitudeDB[0] - (m.magnitude(at: 1000) ?? 0)
                return EQSettings(preampDB: -abs(g), filters: [PEQFilter(kind: .peaking, frequency: 1000, gainDB: g, q: 1)])
            }
            let l = eq(plan.left)
            return RefitOutput(left: l, right: plan.right.map(eq), predictedLeft: target.response(plan.left.frequencies),
                               predictedRight: plan.right.map { target.response($0.frequencies) }, rmsBeforeDB: 3, rmsAfterDB: 0.5,
                               warnings: ["note"])
        }
    }

    // MARK: Codable / migration

    func testRecipeAndTargetFitsRoundTrip() throws {
        var p = measured()
        let c = Counter()
        p = try p.retargeted(to: target("b", 6), using: fitter(c), now: t0).profile
        let data = try ProfileJSON.encoder().encode(p)
        let back = try ProfileJSON.decoder().decode(Profile.self, from: data)
        XCTAssertEqual(back, p)
        XCTAssertEqual(back.targetFits.map(\.targetID), ["b", "a"])
        XCTAssertNotNil(back.fitRecipe?.config)
        XCTAssertTrue(back.unknownFields.isEmpty)
    }

    func testOlderProfileDecodesWithoutRecipeOrCache() throws {
        let json = """
        {"schemaVersion":1,"id":"\(UUID().uuidString)","name":"Old","kind":"speakers","filters":[],"preampDB":0,
         "measurements":[],"notes":"","createdAt":"2026-01-01T00:00:00.000Z","source":"manual","pluginChain":[]}
        """
        let p = try ProfileJSON.decoder().decode(Profile.self, from: Data(json.utf8))
        XCTAssertNil(p.fitRecipe)
        XCTAssertTrue(p.targetFits.isEmpty)
        let out = String(decoding: try ProfileJSON.encoder().encode(p), as: UTF8.self)
        XCTAssertFalse(out.contains("targetFits"), "an empty cache is not written")
        XCTAssertFalse(out.contains("fitRecipe"))
    }

    func testLenientRecipeDecodingAndCorruptCacheRejected() throws {
        let r = try JSONDecoder().decode(FitRecipe.self, from: Data(#"{"mode":"separate","origin":"from-the-future"}"#.utf8))
        XCTAssertEqual(r.origin, .inferred)
        XCTAssertEqual(r.mode, .separate)
        XCTAssertEqual(r.sampleRate, 48_000)
        XCTAssertEqual(r.levelMatchBand, 300...3000)
        XCTAssertThrowsError(try JSONDecoder().decode(FitRecipe.self, from: Data(#"{"mode":"weird"}"#.utf8)))

        var p = measured()
        p.targetFits[0].targetCurve = FrequencyResponse(frequencies: [100, 1000], magnitudeDB: [0, 0])
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: ProfileJSON.encoder().encode(p)) as? [String: Any])
        var fits = try XCTUnwrap(obj["targetFits"] as? [[String: Any]])
        fits[0]["targetCurve"] = ["frequencies": [100, 1000], "magnitudeDB": [0]]
        obj["targetFits"] = fits
        XCTAssertThrowsError(try ProfileJSON.decoder().decode(Profile.self, from: JSONSerialization.data(withJSONObject: obj)))
    }

    // MARK: Refit plan

    func testPlanForCalibratedProfiles() throws {
        let p = measured()
        let plan = try p.refitPlan()
        XCTAssertEqual(plan.basis, .measurement)
        XCTAssertEqual(plan.left, p.measurements[0].raw)
        XCTAssertNil(plan.right)
        XCTAssertNil(p.refitUnavailableReason)

        let l = MeasurementSnapshot(channel: .left, raw: response(1)), r = MeasurementSnapshot(channel: .right, raw: response(2))
        let lr = Profile(name: "LR", measurements: [l, r], source: .measured,
                         fitRecipe: FitRecipe(mode: .separate, config: .object([:]), measurementIDs: [l.id, r.id]))
        let lp = try lr.refitPlan()
        XCTAssertEqual(lp.left, l.raw); XCTAssertEqual(lp.right, r.raw)
        XCTAssertEqual(lp.leftMeasurementID, l.id); XCTAssertEqual(lp.rightMeasurementID, r.id)

        var broken = lr
        broken.measurements.removeLast()
        XCTAssertThrowsError(try broken.refitPlan()) { e in
            XCTAssertTrue("\(e)".contains("missing"), "\(e)")
        }
    }

    func testPlanInferredForProfilesSavedBeforeT28() throws {
        // Single measurement, usable range from the wizard's stored quality report, preset from the kind.
        var p = Profile(name: "Old", kind: .speakers, filters: [PEQFilter(kind: .peaking, frequency: 80, gainDB: -4, q: 3)],
                        targetID: "flat", measurements: [MeasurementSnapshot(raw: response(0))], source: .measured)
        p.unknownFields["measurementQuality"] = .object(["usableRange": .object(["lowerBound": .number(45), "upperBound": .number(12_000)])])
        let plan = try p.refitPlan()
        XCTAssertEqual(plan.basis, .measurementDefaults)
        XCTAssertEqual(plan.recipe.origin, .inferred)
        XCTAssertEqual(plan.recipe.mode, .single)
        XCTAssertEqual(plan.recipe.preset, "room")
        XCTAssertEqual(plan.recipe.usableRange, 45...12_000)
        XCTAssertTrue(plan.summary.contains("predates"), plan.summary)

        // Left/right: separate when the channels' filters differ, linked when equal.
        let l = MeasurementSnapshot(channel: .left, raw: response(1)), r = MeasurementSnapshot(channel: .right, raw: response(2))
        var lr = Profile(name: "LR", kind: .headphones, measurements: [l, r], source: .measured)
        lr.stereoEQ = StereoEQ(left: EQSettings(filters: [PEQFilter(kind: .peaking, frequency: 100, gainDB: -2, q: 1)]),
                               right: EQSettings(filters: [PEQFilter(kind: .peaking, frequency: 200, gainDB: -2, q: 1)]))
        XCTAssertEqual(try lr.refitPlan().recipe.mode, .separate)
        XCTAssertEqual(try lr.refitPlan().recipe.preset, "headphone")
        lr.stereoEQ = StereoEQ(left: EQSettings(preampDB: -1, filters: []), right: EQSettings(preampDB: -2, filters: []))
        XCTAssertEqual(try lr.refitPlan().recipe.mode, .linked)

        // AutoEq import with a raw curve: headphone preset, like `--refit-target`.
        let ae = Profile(name: "AE", kind: .headphones, measurements: [MeasurementSnapshot(raw: response(0))], source: .importedAutoEq)
        XCTAssertEqual(try ae.refitPlan().recipe.origin, .autoEq)
        XCTAssertEqual(try ae.refitPlan().recipe.preset, "headphone")
        XCTAssertTrue(try ae.refitPlan().summary.contains("AutoEq"))
    }

    func testPlanFromFilterResponseAndRefusal() throws {
        let filters = [PEQFilter(kind: .peaking, frequency: 1000, gainDB: -6, q: 1)]
        let p = Profile(name: "Imported", kind: .headphones, filters: filters, targetCurve: response(2), source: .importedFile)
        let plan = try p.refitPlan()
        XCTAssertEqual(plan.basis, .filterResponse)
        // implied measurement = target − filters
        XCTAssertEqual(try XCTUnwrap(plan.left.magnitude(at: 1000)), 8, accuracy: 0.05)
        XCTAssertEqual(try XCTUnwrap(plan.left.magnitude(at: 20)), 2, accuracy: 0.05)
        XCTAssertNil(plan.right)
        XCTAssertNil(plan.leftMeasurementID)

        let bare = Profile(name: "EQ file", filters: filters, source: .importedFile)
        XCTAssertThrowsError(try bare.refitPlan()) { e in
            guard case RetargetError.notRefittable(let msg) = e else { return XCTFail("\(e)") }
            XCTAssertTrue(msg.contains("can't be refitted"), msg)
            XCTAssertTrue(msg.contains("Measure"), msg)
        }
        XCTAssertNotNil(bare.refitUnavailableReason)
        XCTAssertThrowsError(try bare.retargeted(to: target("b", 0), using: fitter(Counter())))
    }

    // MARK: Retarget

    func testRetargetRefitsCachesAndSwitchesBackInstantly() throws {
        let c = Counter()
        let p0 = measured()
        XCTAssertEqual(p0.instantTargetIDs, ["a"])
        let (p1, r1) = try p0.retargeted(to: target("b", 6), using: fitter(c), now: t0.addingTimeInterval(10))
        XCTAssertEqual(c.calls, 1)
        XCTAssertFalse(r1.fromCache); XCTAssertEqual(r1.basis, .measurement); XCTAssertEqual(r1.previousTargetID, "a")
        XCTAssertEqual(r1.warnings, ["note"])
        XCTAssertEqual(p1.targetID, "b")
        XCTAssertEqual(p1.filters.first?.gainDB, 3, "6 − 3")
        XCTAssertEqual(p1.targetCurve, response(6))
        XCTAssertEqual(p1.measurements[0].predictedCorrected, response(6))
        XCTAssertEqual(p1.instantTargetIDs, ["b", "a"])
        XCTAssertEqual(p1.modifiedAt, t0.addingTimeInterval(10))

        // Back to "a": instant, the original EQ and predicted curve come back.
        let (p2, r2) = try p1.retargeted(to: target("a", 0), using: fitter(c))
        XCTAssertEqual(c.calls, 1, "no fit")
        XCTAssertTrue(r2.fromCache)
        XCTAssertEqual(p2.stereoEQ, p0.stereoEQ)
        XCTAssertEqual(p2.targetCurve, p0.targetCurve)
        XCTAssertEqual(p2.measurements[0].predictedCorrected, p0.measurements[0].predictedCorrected)
        // A/B again: instant.
        let (p3, r3) = try p2.retargeted(to: target("b", 6), using: fitter(c))
        XCTAssertTrue(r3.fromCache); XCTAssertEqual(c.calls, 1)
        XCTAssertEqual(p3.stereoEQ, p1.stereoEQ)
        // Already active: unchanged.
        let (p4, r4) = try p3.retargeted(to: target("b", 6), using: fitter(c))
        XCTAssertTrue(r4.alreadyActive); XCTAssertEqual(p4, p3)
        // --refit replaces the cached fit of the active target.
        let (p5, r5) = try p3.retargeted(to: target("b", 9), refit: true, using: fitter(c))
        XCTAssertEqual(c.calls, 2); XCTAssertFalse(r5.fromCache)
        XCTAssertEqual(p5.filters.first?.gainDB, 6)
        XCTAssertEqual(p5.targetFits.filter { $0.targetID == "b" }.count, 1)
        XCTAssertEqual(p5.cachedFit(for: "b")?.left.filters.first?.gainDB, 6)
    }

    func testStereoRefitKeepsPerChannelEQAndPredictions() throws {
        let l = MeasurementSnapshot(channel: .left, raw: response(1)), r = MeasurementSnapshot(channel: .right, raw: response(2))
        let p = Profile(name: "LR", targetID: "a", measurements: [l, r], source: .measured,
                        fitRecipe: FitRecipe(mode: .separate, config: .object([:]), measurementIDs: [l.id, r.id]))
        let c = Counter()
        let out = try p.retargeted(to: target("b", 5), using: fitter(c)).profile
        XCTAssertFalse(out.isStereoLinked)
        XCTAssertEqual(out.eq(for: .left).filters.first?.gainDB, 4)
        XCTAssertEqual(out.eq(for: .right).filters.first?.gainDB, 3)
        XCTAssertEqual(out.measurements.map(\.predictedCorrected), [response(5), response(5)])
        XCTAssertEqual(c.plans.first?.right, r.raw)
    }

    func testHandEditsAreKeptWhenSwitchingAwayAndBack() throws {
        let c = Counter()
        var p = measured()
        p.filters.append(PEQFilter(kind: .peaking, frequency: 5000, gainDB: 1, q: 1))   // edited after the fit
        let edited = p.stereoEQ
        p = try p.retargeted(to: target("b", 6), using: fitter(c)).profile
        XCTAssertEqual(p.cachedFit(for: "a")?.edited, true)
        XCTAssertEqual(p.cachedFit(for: "b")?.edited, false)
        p = try p.retargeted(to: target("a", 0), using: fitter(c)).profile
        XCTAssertEqual(p.stereoEQ, edited)
    }

    func testOriginalFiltersWithoutTargetIDAreKeptAsAFit() throws {
        let raw = MeasurementSnapshot(raw: response(0))
        let own = [PEQFilter(kind: .peaking, frequency: 3000, gainDB: -5, q: 2)]
        let p = Profile(name: "AE", kind: .headphones, filters: own, measurements: [raw], source: .importedAutoEq)
        let c = Counter()
        let b = try p.retargeted(to: target("b", 2), using: fitter(c)).profile
        XCTAssertEqual(b.targetID, "b")
        XCTAssertEqual(b.cachedFit(for: Profile.originalTargetFitID)?.targetName, "AutoEq's own filters")
        let back = try XCTUnwrap(b.switchedToCachedTarget(Profile.originalTargetFitID))
        XCTAssertNil(back.profile.targetID)
        XCTAssertEqual(back.profile.filters, own)
    }

    func testCacheIsCappedAndKeepsTheActiveFit() throws {
        let c = Counter()
        var p = measured()
        for i in 0..<12 { p = try p.retargeted(to: target("t\(i)", Double(i)), using: fitter(c)).profile }
        XCTAssertEqual(p.targetFits.count, Profile.maxCachedTargetFits)
        XCTAssertEqual(p.targetFits.first?.targetID, "t11", "active first")
        XCTAssertEqual(p.targetID, "t11")
        XCTAssertNil(p.cachedFit(for: "a"), "least recently used dropped")
        XCTAssertNotNil(p.cachedFit(for: "t4"))
    }

    func testFitterErrorsAreWrapped() throws {
        struct Boom: Error, LocalizedError { var errorDescription: String? { "boom" } }
        XCTAssertThrowsError(try measured().retargeted(to: target("b", 0), using: { _, _ in throw Boom() })) { e in
            guard case RetargetError.fitFailed(let m) = e else { return XCTFail("\(e)") }
            XCTAssertTrue(m.contains("boom") && m.contains("B"), m)
        }
    }
}
