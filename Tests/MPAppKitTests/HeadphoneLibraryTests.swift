import Foundation
import MPProfile
import XCTest
@testable import MPAppKit

@MainActor
final class HeadphoneLibraryTests: XCTestCase {
    static let sha = AutoEqConfiguration.defaultPinnedCommit

    /// Synthetic index (invented names, same format as AutoEq's INDEX.md).
    static let index = """
    # Index
    - [Acme Studio 100](./oratory1990/over-ear/Acme%20Studio%20100) by oratory1990
    - [Acme Studio 100](./crinacle/GRAS%2043AG-7%20over-ear/Acme%20Studio%20100) by crinacle on GRAS 43AG-7
    - [Bravo Buds](./Zeta%20Labs/in-ear/Bravo%20Buds) by Zeta Labs
    """

    static let peq = """
    Preamp: -5.5 dB
    Filter 1: ON LSC Fc 105 Hz Gain 5.0 dB Q 0.70
    Filter 2: ON PK Fc 200 Hz Gain -2.0 dB Q 0.80
    Filter 3: ON PK Fc 3000 Hz Gain 3.0 dB Q 2.00
    """

    static let csv = """
    frequency,raw,smoothed,error,error_smoothed,equalization,parametric_eq,fixed_band_eq,equalized_raw,equalized_smoothed,target
    20.00,-6.00,-6.10,-9.00,-9.10,6.00,5.50,3.00,0.00,-0.10,3.00
    100.00,-2.00,-2.00,-5.00,-5.00,5.00,4.00,2.00,3.00,3.00,3.00
    1000.00,0.00,0.00,0.00,0.00,0.00,0.20,0.00,0.00,0.00,0.00
    10000.00,4.00,3.90,6.00,5.90,-6.00,-5.00,-4.00,-2.00,-2.10,-2.00
    20000.00,-8.00,-8.00,-2.00,-2.00,2.00,1.50,0.00,-6.00,-6.00,-6.00
    """

    func route(_ h: Harness, _ app: AppModel) throws {
        let c = app.catalog
        h.transport.set(c.rawURL(commit: Self.sha, pathComponents: ["results", "INDEX.md"]), text: Self.index)
        let entries = try AutoEqIndexParser.parse(Self.index).entries
        let acme = try XCTUnwrap(entries.first { $0.source == "oratory1990" })
        h.transport.set(c.rawURL(commit: Self.sha, entry: acme, file: "\(acme.fileStem) ParametricEQ.txt"), text: Self.peq)
        h.transport.set(c.rawURL(commit: Self.sha, entry: acme, file: "\(acme.fileStem).csv"), text: Self.csv)
    }

    func testSearchPreviewImportAssign() async throws {
        let phones = DeviceSummary(uid: "BuiltIn", name: "MacBook Speakers", transport: "builtIn", outputChannels: 2,
                                   outputDataSource: "Headphones", isDefaultOutput: true)
        let h = try Harness(devices: [phones, Devices.speakers]); defer { h.cleanup() }
        let app = await h.makeApp()
        try route(h, app)
        let lib = app.makeHeadphoneLibrary()
        XCTAssertEqual(lib.assignOutputUID, "BuiltIn", "defaults to the current output")
        await lib.loadIndex()
        guard case .ready(_, let stale) = lib.indexState else { return XCTFail("\(lib.indexState)") }
        XCTAssertFalse(stale)
        XCTAssertEqual(lib.entryCount, 3)

        lib.query = "acme"
        await lib.search()
        let hit = try XCTUnwrap(lib.results.first)
        XCTAssertEqual(hit.model.name, "Acme Studio 100")
        XCTAssertEqual(hit.model.entries.count, 2)

        await lib.select(hit.model)
        XCTAssertEqual(lib.selectedEntry?.source, "oratory1990", "preferred measurer first")
        let preview = try XCTUnwrap(lib.preview, "\(String(describing: lib.error))")
        XCTAssertEqual(preview.imported.eq.left.filters.count, 3)
        XCTAssertNotNil(lib.previewPlot)
        XCTAssertEqual(lib.previewPlot?.traces.map(\.role), [.measurement, .target, .predicted])
        XCTAssertTrue(lib.attributionText?.contains("oratory1990") == true)
        XCTAssertTrue(lib.attributionText?.contains("not licensed for redistribution") == true)

        let p = try XCTUnwrap(lib.importSelected())
        XCTAssertEqual(p.source, .importedAutoEq)
        XCTAssertEqual(p.kind, .headphones)
        XCTAssertEqual(p.autoEqAttribution?.source, "oratory1990")
        XCTAssertEqual(p.preampDB, -5.5, accuracy: 1e-9)
        let rule = try XCTUnwrap(app.assignments.assignments.first)
        XCTAssertEqual(rule.match.dataSource, "Headphones")
        XCTAssertEqual(rule.profileID, p.id)
        XCTAssertEqual(app.activeProfile?.profile?.id, p.id)
        // Stored profile keeps the attribution across a reload.
        let reloaded = try app.store.load(id: p.id)
        XCTAssertEqual(reloaded.autoEqAttribution, p.autoEqAttribution)
    }

    func testOfflineWithoutCacheShowsFailure() async throws {
        let h = try Harness(); defer { h.cleanup() }
        h.transport.offline = true
        let app = await h.makeApp()
        let lib = app.makeHeadphoneLibrary()
        await lib.loadIndex()
        guard case .failed(let msg) = lib.indexState else { return XCTFail("\(lib.indexState)") }
        XCTAssertTrue(msg.contains("offline"), msg)
        XCTAssertNil(lib.importSelected())
    }

    func testOfflineWithCacheShowsStaleList() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        try route(h, app)
        let lib = app.makeHeadphoneLibrary()
        await lib.loadIndex()
        h.transport.offline = true
        await lib.loadIndex(forceReload: true)
        guard case .ready(let note, let stale) = lib.indexState else { return XCTFail("\(lib.indexState)") }
        XCTAssertTrue(stale)
        XCTAssertTrue(note.hasPrefix("Offline"), note)
        lib.query = "bravo"
        await lib.search()
        XCTAssertEqual(lib.results.first?.model.name, "Bravo Buds")
    }

    func testFormFactorFilter() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        try route(h, app)
        let lib = app.makeHeadphoneLibrary()
        await lib.loadIndex()
        lib.query = "a"
        lib.formFactor = .inEar
        await lib.search()
        XCTAssertTrue(lib.results.allSatisfy { $0.model.entries.allSatisfy { $0.formFactor == .inEar } })
    }
}
