import Foundation
import MPProfile
import XCTest
@testable import mpcal

/// Offline fake of the AutoEq HTTP transport. Serves an invented index and ParametricEQ files from
/// memory; result CSVs are 404 (optional). Never touches the network.
final class FakeAutoEqTransport: AutoEqTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URL] = []
    let isOffline: Bool

    /// Result CSV served for every model when set (T23 refit tests); 404 otherwise.
    var csvText: String?

    init(offline: Bool = false) { isOffline = offline }
    static func offline() -> FakeAutoEqTransport { FakeAutoEqTransport(offline: true) }

    var requests: [URL] { lock.withLock { _requests } }

    /// Invented names only; same line format as AutoEq's results/INDEX.md.
    static let index = """
    # Index
    This is a list of all equalization profiles.

    - [Acme Studio 100](./oratory1990/over-ear/Acme%20Studio%20100) by oratory1990
    - [Acme Studio 100](./crinacle/GRAS%2043AG-7%20over-ear/Acme%20Studio%20100) by crinacle on GRAS 43AG-7
    - [Acme Studio 1000](./Zeta%20Labs/over-ear/Acme%20Studio%201000) by Zeta Labs
    - [Bravo Bud](./Zeta%20Labs/in-ear/Bravo%20Bud) by Zeta Labs
    """

    static func parametricEQ(gain: Double) -> String {
        """
        Preamp: -4.5 dB
        Filter 1: ON LSC Fc 105 Hz Gain 4.0 dB Q 0.70
        Filter 2: ON PK Fc 2500 Hz Gain \(gain) dB Q 2.00
        Filter 3: ON HSC Fc 10000 Hz Gain -2.0 dB Q 0.70
        """
    }

    func send(_ request: AutoEqHTTPRequest) async throws -> AutoEqHTTPResponse {
        lock.withLock { _requests.append(request.url) }
        if isOffline { throw URLError(.notConnectedToInternet) }
        guard request.url.host == "raw.githubusercontent.com" else { return AutoEqHTTPResponse(statusCode: 404) }
        let path = request.url.path  // decoded
        if path.hasSuffix("/results/INDEX.md") { return AutoEqHTTPResponse(statusCode: 200, body: Data(Self.index.utf8)) }
        if path.hasSuffix(" ParametricEQ.txt") {
            let gain = path.contains("/crinacle/") ? -1.5 : (path.contains("Bravo") ? 1.0 : -3.0)
            return AutoEqHTTPResponse(statusCode: 200, body: Data(Self.parametricEQ(gain: gain).utf8))
        }
        if path.hasSuffix(".csv"), let csv = lock.withLock({ csvText }) {
            return AutoEqHTTPResponse(statusCode: 200, body: Data(csv.utf8))
        }
        return AutoEqHTTPResponse(statusCode: 404)
    }
}

final class AutoEqCommandTests: MPCalTestCase {
    var transport: FakeAutoEqTransport!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let t = FakeAutoEqTransport()
        transport = t
        MPCalEnvironment.autoEqTransportFactory = { t }
    }

    private var cacheDir: String { path("autoeq-cache") }

    private func autoeq(_ args: [String]) -> CLIRun {
        mpcal(["profile", "autoeq"] + args + ["--cache", cacheDir])
    }

    func testParsing() throws {
        let s = try XCTUnwrap(try MPCal.parseAsRoot(["profile", "autoeq", "search", "hd 6", "--form-factor", "in-ear",
                                                      "--limit", "5", "--cache", "/tmp/c"]) as? AutoEqCommand.Search)
        XCTAssertEqual(s.formFactor, .inEar); XCTAssertEqual(s.limit, 5); XCTAssertEqual(s.autoEq.cache, "/tmp/c")
        let i = try XCTUnwrap(try MPCal.parseAsRoot(["profile", "autoeq", "import", "Acme", "--source", "crinacle",
                                                      "--name", "Mine", "--assign-device", "X"]) as? AutoEqCommand.Import)
        XCTAssertEqual(i.source, "crinacle"); XCTAssertEqual(i.name, "Mine"); XCTAssertEqual(i.assignDevice, "X")
        XCTAssertThrowsError(try MPCal.parseAsRoot(["profile", "autoeq", "search", "x", "--form-factor", "on-ear"]))
        XCTAssertThrowsError(try MPCal.parseAsRoot(["profile", "autoeq", "search", "x", "--limit", "0"]))
        XCTAssertThrowsError(try MPCal.parseAsRoot(["profile", "autoeq", "import"]))
    }

    func testCacheDirectoryOverride() throws {
        let none = try AutoEqOptions.parse([])
        XCTAssertEqual(none.cacheDirectory(environment: ["MPCAL_AUTOEQ_CACHE": "/tmp/aq"]).path, "/tmp/aq")
        XCTAssertEqual(none.cacheDirectory(environment: [:]), AutoEqConfiguration.defaultCacheDirectory)
        let opt = try AutoEqOptions.parse(["--cache", cacheDir])
        XCTAssertEqual(opt.cacheDirectory(environment: ["MPCAL_AUTOEQ_CACHE": "/tmp/aq"]).path, cacheDir)
    }

    func testSearchJSONAndCacheReuse() throws {
        let r = autoeq(["search", "acme studio", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let j = try r.json()
        XCTAssertEqual(j["origin"] as? String, "downloaded")
        XCTAssertEqual(j["commit"] as? String, AutoEqConfiguration.defaultPinnedCommit)
        let results = try XCTUnwrap(j["results"] as? [[String: Any]])
        XCTAssertEqual(results.first?["name"] as? String, "Acme Studio 100")
        XCTAssertEqual(results.first?["sources"] as? [String], ["oratory1990", "crinacle"])
        let entries = try XCTUnwrap(results.first?["entries"] as? [[String: Any]])
        XCTAssertEqual(entries[1]["rig"] as? String, "GRAS 43AG-7")
        XCTAssertEqual(entries[0]["formFactor"] as? String, "over-ear")
        XCTAssertTrue(results.contains { $0["name"] as? String == "Acme Studio 1000" })
        XCTAssertTrue(transport.requests.allSatisfy { $0.host == "raw.githubusercontent.com" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheDir + "/commits"), "index cached under --cache")

        // Second search is served from the --cache directory without any request.
        let before = transport.requests.count
        let again = try autoeq(["search", "bravo", "--form-factor", "in-ear", "--json"]).json()
        XCTAssertEqual(transport.requests.count, before)
        XCTAssertEqual(again["origin"] as? String, "cached")
        XCTAssertEqual((again["results"] as? [[String: Any]])?.map { $0["name"] as? String }, ["Bravo Bud"])
        XCTAssertEqual((try autoeq(["search", "bravo", "--form-factor", "over-ear", "--json"]).json()["results"] as? [Any])?.count, 0)

        let human = autoeq(["search", "acme"])
        XCTAssertTrue(human.out.contains("crinacle (GRAS 43AG-7)"), human.out)
    }

    func testImportSavesProfileWithAttributionAndAssigns() throws {
        let r = autoeq(["import", "Acme Studio 100", "--assign-device", "Built-in Output", "--data-source", "Headphones", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let j = try r.json()
        let attribution = try XCTUnwrap(j["attribution"] as? [String: Any])
        XCTAssertEqual(attribution["source"] as? String, "oratory1990", "preferred measurer by default")
        XCTAssertEqual(attribution["model"] as? String, "Acme Studio 100")
        XCTAssertEqual(attribution["commit"] as? String, AutoEqConfiguration.defaultPinnedCommit)
        XCTAssertNotNil(j["notice"] as? String)
        XCTAssertEqual(j["assignedTo"] as? String, "Built-in Output [fake-builtin] / Headphones")

        let s = ProfileStore(directory: store)
        let p = try XCTUnwrap(s.loadAll().profiles.first)
        XCTAssertEqual(p.name, "Acme Studio 100 (oratory1990)")
        XCTAssertEqual(p.kind, .headphones)
        XCTAssertEqual(p.source, .importedAutoEq)
        XCTAssertEqual(p.preampDB, -4.5, accuracy: 1e-9)
        XCTAssertEqual(p.filters.count, 3)
        XCTAssertEqual(p.filters[1].gainDB, -3, accuracy: 1e-9)
        XCTAssertEqual(p.autoEqAttribution?.source, "oratory1990")
        XCTAssertEqual(s.resolveProfile(uid: "fake-builtin", name: nil, dataSource: "Headphones")?.id, p.id)

        let human = autoeq(["import", "acme studio 100", "--source", "CRINACLE", "--name", "Cans"])
        XCTAssertEqual(human.code, 0, human.err)
        XCTAssertTrue(human.out.contains("Attribution:"), human.out)
        XCTAssertTrue(human.out.contains("Measured by: crinacle"), human.out)
        XCTAssertTrue(human.out.contains("not licensed for redistribution"), human.out)
        let cans = try XCTUnwrap(s.loadAll().profiles.first { $0.name == "Cans" })
        XCTAssertEqual(cans.filters[1].gainDB, -1.5, accuracy: 1e-9)
    }

    func testImportErrors() {
        let ambiguous = autoeq(["import", "acme"])
        XCTAssertEqual(ambiguous.code, MPCalExit.usage)
        XCTAssertTrue(ambiguous.err.contains("Acme Studio 100") && ambiguous.err.contains("Acme Studio 1000"), ambiguous.err)
        let noSource = autoeq(["import", "Acme Studio 100", "--source", "Rtings"])
        XCTAssertEqual(noSource.code, 1)
        XCTAssertTrue(noSource.err.contains("oratory1990, crinacle"), noSource.err)
        XCTAssertEqual(autoeq(["import", "Zzzz Nothing"]).code, 1)
        let before = transport.requests.count
        XCTAssertEqual(autoeq(["import", "Bravo Bud", "--assign-device", "No Such Device"]).code, 1)
        XCTAssertEqual(transport.requests.count, before, "bad device fails before any download")
        XCTAssertTrue(ProfileStore(directory: store).loadAll().profiles.isEmpty)
    }

    func testOfflineWithoutCacheFails() {
        MPCalEnvironment.autoEqTransportFactory = { FakeAutoEqTransport.offline() }
        let r = autoeq(["search", "acme", "--json"])
        XCTAssertEqual(r.code, 1)
        XCTAssertTrue(r.err.contains("autoeq-error"), r.err)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheDir + "/commits"), "nothing cached when offline")
    }
}
