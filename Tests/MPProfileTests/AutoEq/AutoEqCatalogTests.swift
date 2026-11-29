import XCTest
@testable import MPProfile

final class AutoEqURLTests: XCTestCase {
    private let catalog = AutoEqCatalog(configuration: AutoEqFixtures.configuration(cache: URL(fileURLWithPath: "/nonexistent")),
                                        transport: FakeAutoEqTransport())

    func testStrictPerComponentEscaping() throws {
        let sha = AutoEqFixtures.shaA
        let base = "https://raw.githubusercontent.com/jaakkopasanen/AutoEq/\(sha)/results/"
        let delta = try AutoEqFixtures.entry("Delta & Echo Q+1", source: "crinacle")
        XCTAssertEqual(catalog.rawURL(commit: sha, entry: delta, file: "\(delta.fileStem) ParametricEQ.txt").absoluteString,
                       base + "crinacle/EARS%20%2B%20711%20over-ear/Delta%20%26%20Echo%20Q%2B1/Delta%20%26%20Echo%20Q%2B1%20ParametricEQ.txt")

        let bravo = try AutoEqFixtures.entry("Bravo X-200 (ANC On)", source: "HypetheSonics")
        XCTAssertEqual(catalog.rawURL(commit: sha, entry: bravo, file: "\(bravo.fileStem).csv").absoluteString,
                       base + "HypetheSonics/GRAS%20RA0045%20in-ear/Bravo%20X-200%20%28ANC%20On%29/Bravo%20X-200%20%28ANC%20On%29.csv")

        let celo = try AutoEqFixtures.entry("Ćelo Tödi", source: "Zeta Labs")
        XCTAssertEqual(catalog.rawURL(commit: sha, entry: celo, file: "x").absoluteString,
                       base + "Zeta%20Labs/in-ear/%C4%86elo%20T%C3%B6di/x")

        let golf = try XCTUnwrap(AutoEqFixtures.entries().first { $0.fileStem.hasSuffix("\u{200B}") })
        XCTAssertTrue(catalog.rawURL(commit: sha, entry: golf, file: "f").absoluteString.contains("Golf%20Bud%E2%80%8B/f"))

        let hotel = try XCTUnwrap(AutoEqFixtures.entries().first { $0.source == "Ted's Squig Hoard" })
        XCTAssertEqual(catalog.webURL(commit: sha, entry: hotel).absoluteString,
                       "https://github.com/jaakkopasanen/AutoEq/tree/\(sha)/results/Ted%27s%20Squig%20Hoard/in-ear/Hotel%20O%27Neil%2C%20Mk%202%20%28Harman%20curve%29")
    }

    func testCommitValidation() {
        XCTAssertEqual(try AutoEqCatalog.validatedCommit(" 7AE0F56 "), "7ae0f56")
        for bad in ["", "123456", "../../etc", "master", String(repeating: "a", count: 41), "ggggggg"] {
            XCTAssertThrowsError(try AutoEqCatalog.validatedCommit(bad), bad)
        }
    }

    func testDefaultUserAgentIsGeneric() {
        let ua = URLSessionAutoEqTransport.defaultUserAgent.lowercased()
        XCTAssertFalse(ua.contains("monitorpower"))
        XCTAssertFalse(ua.contains("@"))
        XCTAssertTrue(AutoEqConfiguration.defaultCacheDirectory.path.hasSuffix("Library/Caches/MonitorPower/AutoEq"))
    }
}

final class AutoEqCatalogTests: XCTestCase {
    private var cacheDir: URL!

    override func setUpWithError() throws { cacheDir = try makeTempDir() }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: cacheDir) }

    private func makeCatalog(_ transport: FakeAutoEqTransport, commit: AutoEqConfiguration.CommitSelection = .pinned(AutoEqFixtures.shaA),
                             clock: TestClock = TestClock()) -> AutoEqCatalog {
        AutoEqCatalog(configuration: AutoEqFixtures.configuration(cache: cacheDir, commit: commit),
                      transport: transport, now: { clock.now })
    }

    // MARK: Index

    func testIndexCacheMissThenHitWithoutNetwork() async throws {
        let t = FakeAutoEqTransport()
        t.set(AutoEqFixtures.indexURL(AutoEqFixtures.shaA), text: AutoEqFixtures.index)
        let clock = TestClock()
        let first = try await makeCatalog(t, clock: clock).loadIndex()
        XCTAssertEqual(first.origin, .network)
        XCTAssertEqual(first.commit, AutoEqFixtures.shaA)
        XCTAssertEqual(first.entries.count, 17)
        XCTAssertEqual(first.fetchedAt, clock.now.roundedToMilliseconds)
        XCTAssertEqual(t.requests.map(\.url), [AutoEqFixtures.indexURL(AutoEqFixtures.shaA)])
        XCTAssertNil(t.requests[0].headers["Authorization"])

        // New catalog instance, same cache dir, network gone: served from disk with no requests.
        t.resetRequests(); t.offline = true
        let catalog2 = makeCatalog(t)
        let second = try await catalog2.loadIndex()
        XCTAssertEqual(second.origin, .cache)
        XCTAssertEqual(second.entries, first.entries)
        XCTAssertEqual(second.fetchedAt, first.fetchedAt)
        XCTAssertTrue(t.requests.isEmpty)
        let fromDisk = await catalog2.cachedIndex()
        XCTAssertEqual(fromDisk?.entries.count, 17)
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            cacheDir.appendingPathComponent("commits/\(AutoEqFixtures.shaA)/index.json").path))
    }

    func testForceReloadRefetches() async throws {
        let t = FakeAutoEqTransport()
        t.set(AutoEqFixtures.indexURL(AutoEqFixtures.shaA), text: AutoEqFixtures.index)
        let c = makeCatalog(t)
        _ = try await c.loadIndex()
        _ = try await c.loadIndex()
        XCTAssertEqual(t.requests.count, 1)
        let reloaded = try await c.loadIndex(forceReload: true)
        XCTAssertEqual(reloaded.origin, .network)
        XCTAssertEqual(t.requests.count, 2)
    }

    func testOfflineWithoutCacheThrows() async {
        let t = FakeAutoEqTransport(); t.offline = true
        let c = makeCatalog(t)
        let e = await assertAutoEqError { try await c.loadIndex() }
        guard case .noCachedIndex? = e else { return XCTFail("\(String(describing: e))") }
        let none = await c.cachedIndex()
        XCTAssertNil(none)
    }

    func testOfflineFallsBackToMostRecentCachedCommit() async throws {
        let t = FakeAutoEqTransport()
        t.set(AutoEqFixtures.indexURL(AutoEqFixtures.shaA), text: AutoEqFixtures.index)
        _ = try await makeCatalog(t).loadIndex()
        t.offline = true
        let idx = try await makeCatalog(t, commit: .pinned(AutoEqFixtures.shaB)).loadIndex()
        guard case .staleCache = idx.origin else { return XCTFail("\(idx.origin)") }
        XCTAssertEqual(idx.commit, AutoEqFixtures.shaA, "results must be fetched at the commit the entries came from")
    }

    func testIndex404AndHTTPErrorsAndMalformed() async throws {
        let t = FakeAutoEqTransport()
        var e = await assertAutoEqError { try await self.makeCatalog(t).loadIndex() }
        XCTAssertEqual(e, .notFound(url: AutoEqFixtures.indexURL(AutoEqFixtures.shaA)))

        t.set(AutoEqFixtures.indexURL(AutoEqFixtures.shaA), text: "<html>oops</html>")
        e = await assertAutoEqError { try await self.makeCatalog(t).loadIndex() }
        guard case .malformedIndex? = e else { return XCTFail("\(String(describing: e))") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheDir.appendingPathComponent("commits").path),
                       "nothing cached for a malformed index")

        t.set(AutoEqFixtures.indexURL(AutoEqFixtures.shaA), text: "", status: 500)
        e = await assertAutoEqError { try await self.makeCatalog(t).loadIndex() }
        guard case .noCachedIndex? = e else { return XCTFail("5xx with no cache: \(String(describing: e))") }

        e = await assertAutoEqError { try await self.makeCatalog(t, commit: .pinned("not-a-sha")).loadIndex() }
        XCTAssertEqual(e, .invalidCommit("not-a-sha"))
    }

    // MARK: Latest

    func testResolveLatestCachesAndRevalidatesWithETag() async throws {
        let t = FakeAutoEqTransport()
        let clock = TestClock()
        t.set(AutoEqFixtures.latestURL, text: AutoEqFixtures.shaB + "\n", headers: ["ETag": "\"etag-1\""])
        t.set(AutoEqFixtures.indexURL(AutoEqFixtures.shaB), text: AutoEqFixtures.index)
        let c = makeCatalog(t, commit: .latest(branch: "master"), clock: clock)
        let idx = try await c.loadIndex()
        XCTAssertEqual(idx.commit, AutoEqFixtures.shaB)
        XCTAssertEqual(t.requests.first?.headers["Accept"], "application/vnd.github.sha")
        XCTAssertNil(t.requests.first?.headers["If-None-Match"])

        // Within max age: no API call at all.
        t.resetRequests()
        _ = try await makeCatalog(t, commit: .latest(branch: "master"), clock: clock).loadIndex()
        XCTAssertTrue(t.requests.isEmpty)

        // Expired: conditional request; 304 keeps the SHA.
        clock.advance(7 * 3600)
        t.set(AutoEqFixtures.latestURL, AutoEqHTTPResponse(statusCode: 304))
        let sha = try await makeCatalog(t, clock: clock).resolveLatestCommit()
        XCTAssertEqual(sha, AutoEqFixtures.shaB)
        XCTAssertEqual(t.requests.last?.headers["If-None-Match"], "\"etag-1\"")
    }

    func testRateLimitedLatest() async throws {
        let t = FakeAutoEqTransport()
        t.set(AutoEqFixtures.latestURL, text: #"{"message":"API rate limit exceeded"}"#, status: 403,
              headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1800003600"])
        let c = makeCatalog(t, commit: .latest(branch: "master"))
        let e = await assertAutoEqError { try await c.resolveLatestCommit() }
        XCTAssertEqual(e, .rateLimited(resetAt: Date(timeIntervalSince1970: 1_800_003_600)))
        XCTAssertEqual(e?.isConnectivityProblem, true)

        let e2 = await assertAutoEqError { try await c.loadIndex() }
        guard case .noCachedIndex? = e2 else { return XCTFail("\(String(describing: e2))") }

        // With a cached index, a rate-limited resolution falls back to it.
        t.set(AutoEqFixtures.indexURL(AutoEqFixtures.shaA), text: AutoEqFixtures.index)
        _ = try await makeCatalog(t).loadIndex()
        let idx = try await c.loadIndex()
        guard case .staleCache = idx.origin else { return XCTFail("\(idx.origin)") }

        // 429 on raw is also a rate limit.
        t.set(AutoEqFixtures.latestURL, AutoEqHTTPResponse(statusCode: 429, headers: ["Retry-After": "60"]))
        let e3 = await assertAutoEqError { try await self.makeCatalog(t).resolveLatestCommit(forceRefresh: true) }
        guard case .rateLimited(let reset)? = e3 else { return XCTFail("\(String(describing: e3))") }
        XCTAssertNotNil(reset)
    }

    func testLatestRejectsNonSHABody() async {
        let t = FakeAutoEqTransport()
        t.set(AutoEqFixtures.latestURL, text: "<html>")
        let e = await assertAutoEqError { try await self.makeCatalog(t).resolveLatestCommit() }
        XCTAssertEqual(e, .invalidCommit("<html>"))
    }
}
