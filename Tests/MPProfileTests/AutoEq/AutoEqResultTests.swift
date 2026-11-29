import XCTest
import MPCore
@testable import MPProfile

final class AutoEqResultTests: XCTestCase {
    private var cacheDir: URL!
    private let sha = AutoEqFixtures.shaA

    override func setUpWithError() throws { cacheDir = try makeTempDir() }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: cacheDir) }

    private func setup(_ entry: AutoEqEntry, peq: String? = AutoEqFixtures.parametricEQ,
                       csv: String? = AutoEqFixtures.resultCSV) -> (FakeAutoEqTransport, AutoEqCatalog) {
        let t = FakeAutoEqTransport()
        let c = AutoEqCatalog(configuration: AutoEqFixtures.configuration(cache: cacheDir), transport: t,
                              now: { Date(timeIntervalSince1970: 1_800_000_000) })
        if let peq { t.set(c.rawURL(commit: sha, entry: entry, file: "\(entry.fileStem) ParametricEQ.txt"), text: peq) }
        if let csv { t.set(c.rawURL(commit: sha, entry: entry, file: "\(entry.fileStem).csv"), text: csv) }
        return (t, c)
    }

    func testResultToProfileWithAttributionAndCurves() async throws {
        let entry = try AutoEqFixtures.entry("Bravo X-200 (ANC On)", source: "HypetheSonics")
        let (t, c) = setup(entry)
        let result = try await c.fetchResult(for: entry, commit: sha)
        XCTAssertEqual(t.requests.count, 2)
        XCTAssertEqual(result.parametricEQText, AutoEqFixtures.parametricEQ)
        XCTAssertTrue(result.warnings.isEmpty, "\(result.warnings)")

        let p = result.makeProfile(now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(p.name, "Bravo X-200 (ANC On) (HypetheSonics, GRAS RA0045)")
        XCTAssertEqual(p.kind, .headphones)
        XCTAssertEqual(p.source, .importedAutoEq)
        XCTAssertEqual(p.preampDB, -5.5, accuracy: 1e-9)
        XCTAssertEqual(p.filters.map(\.kind), [.lowShelf, .peaking, .peaking, .highShelf])
        XCTAssertEqual(p.filters[2].frequency, 3000, accuracy: 1e-9)
        XCTAssertTrue(p.isStereoLinked)

        for needle in ["Bravo X-200 (ANC On)", "Measured by: HypetheSonics", "Rig: GRAS RA0045", "Type: in-ear",
                       "jaakkopasanen/AutoEq@\(sha)", "Retrieved: 2027-01-15",
                       "https://github.com/jaakkopasanen/AutoEq/tree/\(sha)/results/HypetheSonics/GRAS%20RA0045%20in-ear/Bravo%20X-200%20%28ANC%20On%29",
                       "not licensed for redistribution"] {
            XCTAssertTrue(p.notes.contains(needle), "notes missing \(needle):\n\(p.notes)")
        }
        let attr = try XCTUnwrap(p.autoEqAttribution)
        XCTAssertEqual(attr, result.attribution)
        XCTAssertEqual(attr.source, "HypetheSonics")
        XCTAssertTrue(attr.parametricEQURL.hasSuffix("Bravo%20X-200%20%28ANC%20On%29%20ParametricEQ.txt"))

        // Curves: raw snapshot, predicted = raw + parametric_eq, AutoEq target.
        XCTAssertEqual(p.measurements.count, 1)
        let m = p.measurements[0]
        XCTAssertEqual(m.raw.frequencies, [20, 100, 1000, 10_000, 20_000])
        XCTAssertEqual(m.raw.magnitudeDB, [-6, -2, 0, 4, -8])
        XCTAssertEqual(try XCTUnwrap(m.predictedCorrected).magnitudeDB, [-0.5, 2, 0.2, -1, -6.5])
        XCTAssertEqual(p.targetCurve?.magnitudeDB, [3, 3, 0, -2, -6])
        XCTAssertEqual(result.curves?.equalizedRaw?.magnitudeDB.first, 0)

        // Survives a ProfileStore save/load (attribution in unknownFields, curves validated).
        let storeDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ProfileStore(directory: storeDir)
        let saved = try store.save(p)
        let loaded = try store.load(id: saved.id)
        XCTAssertEqual(loaded.autoEqAttribution, attr)
        XCTAssertEqual(loaded.notes, p.notes)
        XCTAssertEqual(loaded.measurements.count, 1)
    }

    func testFilesAreCachedAndWorkOffline() async throws {
        let entry = try AutoEqFixtures.entry("Delta & Echo Q+1", source: "crinacle")
        let (t, c) = setup(entry)
        let index = AutoEqIndex(commit: sha, fetchedAt: Date(), entries: try AutoEqFixtures.entries())
        _ = try await c.fetchProfile(for: entry, in: index)
        XCTAssertEqual(t.requests.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheDir
            .appendingPathComponent("commits/\(sha)/results/crinacle/EARS + 711 over-ear/Delta & Echo Q+1/Delta & Echo Q+1 ParametricEQ.txt").path))

        t.offline = true; t.resetRequests()
        let c2 = AutoEqCatalog(configuration: AutoEqFixtures.configuration(cache: cacheDir), transport: t)
        let p = try await c2.fetchProfile(for: entry, in: index)
        XCTAssertEqual(p.filters.count, 4)
        XCTAssertEqual(p.measurements.count, 1)
        XCTAssertTrue(t.requests.isEmpty, "served entirely from cache")
    }

    func testOfflineUncachedResultThrowsNetwork() async throws {
        let entry = try AutoEqFixtures.entry("Ćelo Tödi", source: "Zeta Labs")
        let (t, c) = setup(entry)
        t.offline = true
        let e = await assertAutoEqError { try await c.fetchResult(for: entry, commit: self.sha) }
        guard case .network? = e else { return XCTFail("\(String(describing: e))") }
    }

    func testMissingParametricEQIs404() async throws {
        let entry = try AutoEqFixtures.entry("Ćelo Tödi", source: "Zeta Labs")
        let (_, c) = setup(entry, peq: nil)
        let e = await assertAutoEqError { try await c.fetchResult(for: entry, commit: self.sha) }
        XCTAssertEqual(e, .notFound(url: c.rawURL(commit: sha, entry: entry, file: "Ćelo Tödi ParametricEQ.txt")))
    }

    func testMissingCSVIsNonFatal() async throws {
        let entry = try AutoEqFixtures.entry("Ćelo Tödi", source: "Zeta Labs")
        let (_, c) = setup(entry, csv: nil)
        let r = try await c.fetchResult(for: entry, commit: sha)
        XCTAssertNil(r.curves)
        XCTAssertEqual(r.warnings.count, 1)
        let p = r.makeProfile()
        XCTAssertTrue(p.measurements.isEmpty)
        XCTAssertNil(p.targetCurve)
        XCTAssertEqual(p.filters.count, 4)

        let (t2, c2) = setup(entry)
        _ = try await c2.fetchResult(for: entry, commit: sha, includeMeasurement: false)
        XCTAssertFalse(t2.requests.contains { $0.url.absoluteString.hasSuffix(".csv") }, "CSV not requested when not wanted")
    }

    func testMalformedParametricEQIsReportedAndNotCached() async throws {
        let entry = try AutoEqFixtures.entry("Ćelo Tödi", source: "Zeta Labs")
        let (t, c) = setup(entry, peq: "<html>Not the file</html>")
        let e = await assertAutoEqError { try await c.fetchResult(for: entry, commit: self.sha) }
        guard case .malformedResult(let file, _)? = e else { return XCTFail("\(String(describing: e))") }
        XCTAssertEqual(file, "Ćelo Tödi ParametricEQ.txt")

        t.set(c.rawURL(commit: sha, entry: entry, file: "Ćelo Tödi ParametricEQ.txt"), text: AutoEqFixtures.parametricEQ)
        let r = try await c.fetchResult(for: entry, commit: sha)
        XCTAssertEqual(r.imported.eq.left.filters.count, 4, "bad copy was not cached")
    }

    func testServerErrorOnResult() async throws {
        let entry = try AutoEqFixtures.entry("Ćelo Tödi", source: "Zeta Labs")
        let (t, c) = setup(entry)
        let url = c.rawURL(commit: sha, entry: entry, file: "Ćelo Tödi ParametricEQ.txt")
        t.set(url, text: "", status: 502)
        let e = await assertAutoEqError { try await c.fetchResult(for: entry, commit: self.sha) }
        XCTAssertEqual(e, .httpStatus(code: 502, url: url))
    }

    func testCSVParsingTolerance() throws {
        let csv = """
        Frequency,target,raw
        20,1,-1
        10,5,5
        100,,0

        1000,2,abc
        2000,3,1
        """
        let curves = try AutoEqMeasurementCurves.parse(csv)
        XCTAssertEqual(curves.raw.frequencies, [20, 100, 2000], "non-ascending row dropped; bad cell skipped per column")
        XCTAssertEqual(curves.target?.frequencies, [20, 1000, 2000])
        XCTAssertNil(curves.parametricCorrected)
        XCTAssertNil(curves.smoothed)
        XCTAssertThrowsError(try AutoEqMeasurementCurves.parse("frequency,left\n20,1\n30,2"))
        XCTAssertThrowsError(try AutoEqMeasurementCurves.parse(""))
        XCTAssertThrowsError(try AutoEqMeasurementCurves.parse("frequency,raw\n20,1"))
    }
}
