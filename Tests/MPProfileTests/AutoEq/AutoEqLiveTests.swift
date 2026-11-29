import XCTest
@testable import MPProfile

/// Opt-in: reads public files from raw.githubusercontent.com. Skipped unless `MP_NETWORK_TESTS=1`.
/// Uses a temporary cache directory and the default pinned commit (no GitHub API call).
final class AutoEqLiveTests: XCTestCase {
    func testLiveIndexAndOneHeadphone() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MP_NETWORK_TESTS"] == "1",
                          "set MP_NETWORK_TESTS=1 to run the live AutoEq test")
        let cache = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: cache) }
        let catalog = AutoEqCatalog(configuration: AutoEqConfiguration(cacheDirectory: cache))

        let index = try await catalog.loadIndex()
        XCTAssertEqual(index.origin, .network)
        XCTAssertEqual(index.skippedLines, 0)
        XCTAssertGreaterThan(index.entries.count, 5000)
        XCTAssertGreaterThan(index.models.count, 3000)
        print("AutoEq live: commit \(index.commit), \(index.entries.count) entries, \(index.models.count) models")

        let hit = try XCTUnwrap(index.search("sennheiser hd600").first)
        XCTAssertEqual(hit.model.name, "Sennheiser HD 600")
        XCTAssertEqual(hit.model.preferred.source, "oratory1990")
        print("AutoEq live: HD 600 sources \(hit.model.sources)")

        let result = try await catalog.fetchResult(for: hit.model.preferred, commit: index.commit)
        let profile = result.makeProfile()
        XCTAssertGreaterThanOrEqual(profile.filters.count, 5)
        XCTAssertLessThan(profile.preampDB, 0)
        XCTAssertEqual(profile.source, .importedAutoEq)
        let curves = try XCTUnwrap(result.curves, "\(result.warnings)")
        XCTAssertGreaterThan(curves.raw.count, 100)
        XCTAssertNotNil(curves.target)
        XCTAssertNotNil(curves.parametricCorrected)
        print("AutoEq live: \(profile.name): preamp \(profile.preampDB) dB, \(profile.filters.count) filters, \(curves.raw.count) curve points; warnings \(result.warnings)")

        // Odd name (parentheses) round trip through URL escaping.
        if let paren = index.entries.first(where: { $0.name.contains("(") && $0.name.contains(" ") }) {
            let r = try await catalog.fetchResult(for: paren, commit: index.commit, includeMeasurement: false)
            XCTAssertFalse(r.imported.eq.left.filters.isEmpty, paren.relativePath)
        }

        // Second load is served from cache.
        let again = try await AutoEqCatalog(configuration: AutoEqConfiguration(cacheDirectory: cache)).loadIndex()
        XCTAssertEqual(again.origin, .cache)
    }
}
