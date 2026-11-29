import Foundation
import XCTest
@testable import MPProfile

/// In-memory transport: routes by absolute URL string, records every request, can go "offline".
/// Unrouted URLs answer 404. Never touches the network.
final class FakeAutoEqTransport: AutoEqTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var routes: [String: AutoEqHTTPResponse] = [:]
    private var _requests: [AutoEqHTTPRequest] = []
    private var _offline = false
    private var _handler: (@Sendable (AutoEqHTTPRequest) -> AutoEqHTTPResponse?)?

    var requests: [AutoEqHTTPRequest] { lock.withLock { _requests } }
    var offline: Bool {
        get { lock.withLock { _offline } }
        set { lock.withLock { _offline = newValue } }
    }

    func set(_ url: URL, _ response: AutoEqHTTPResponse) { lock.withLock { routes[url.absoluteString] = response } }
    func set(_ url: URL, text: String, status: Int = 200, headers: [String: String] = [:]) {
        set(url, AutoEqHTTPResponse(statusCode: status, headers: headers, body: Data(text.utf8)))
    }
    func setHandler(_ h: @escaping @Sendable (AutoEqHTTPRequest) -> AutoEqHTTPResponse?) { lock.withLock { _handler = h } }
    func resetRequests() { lock.withLock { _requests = [] } }

    func send(_ request: AutoEqHTTPRequest) async throws -> AutoEqHTTPResponse {
        let (offline, handler, route): (Bool, (@Sendable (AutoEqHTTPRequest) -> AutoEqHTTPResponse?)?, AutoEqHTTPResponse?) =
            lock.withLock {
                _requests.append(request)
                return (_offline, _handler, routes[request.url.absoluteString])
            }
        if offline { throw URLError(.notConnectedToInternet) }
        if let r = handler?(request) { return r }
        return route ?? AutoEqHTTPResponse(statusCode: 404, body: Data("404: Not Found".utf8))
    }
}

/// Mutable clock for cache-age tests.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Date
    init(_ t: Date = Date(timeIntervalSince1970: 1_800_000_000)) { self.t = t }
    var now: Date { lock.withLock { t } }
    func advance(_ s: TimeInterval) { lock.withLock { t = t.addingTimeInterval(s) } }
}

enum AutoEqFixtures {
    static let shaA = String(repeating: "a", count: 40)
    static let shaB = String(repeating: "b", count: 40)

    /// Synthetic index in the exact INDEX.md format observed on 2026-11-29. All names are invented;
    /// no AutoEq data is copied. Includes parentheses, `&`, `+`, apostrophes, commas, diacritics,
    /// a trailing zero-width space, case-variant duplicates, unbalanced parentheses (as in three real names), and malformed/unsafe lines.
    static let index = """
    # Index
    This is a list of all equalization profiles. Target is in parentheses if there are results with multiple targets
    from the same source.

    - [Acme Studio 100](./Zeta%20Labs/over-ear/Acme%20Studio%20100) by Zeta Labs
    - [Acme Studio 100](./oratory1990/over-ear/Acme%20Studio%20100) by oratory1990
    - [Acme Studio 100](./crinacle/GRAS%2043AG-7%20over-ear/Acme%20Studio%20100) by crinacle on GRAS 43AG-7
    - [Acme Studio 100](./Rtings/HMS%20II.3%20over-ear/Acme%20Studio%20100) by Rtings on HMS II.3
    - [Acme Studio 1000](./Zeta%20Labs/over-ear/Acme%20Studio%201000) by Zeta Labs
    - [Acme Studio 100 Pro](./crinacle/711%20in-ear/Acme%20Studio%20100%20Pro) by crinacle on 711
    - [Bravo X-200 (ANC On)](./HypetheSonics/GRAS%20RA0045%20in-ear/Bravo%20X-200%20(ANC%20On)) by HypetheSonics on GRAS RA0045
    - [Bravo X-200 (ANC Off)](./HypetheSonics/GRAS%20RA0045%20in-ear/Bravo%20X-200%20(ANC%20Off)) by HypetheSonics on GRAS RA0045
    - [Ćelo Tödi](./Zeta%20Labs/in-ear/%C4%86elo%20T%C3%B6di) by Zeta Labs
    - [Delta & Echo Q+1](./crinacle/EARS%20+%20711%20over-ear/Delta%20&%20Echo%20Q+1) by crinacle on EARS + 711
    - [Foxtrot WH-900XM2](./Rtings/Bruel%20&%20Kjaer%205128%20over-ear/Foxtrot%20WH-900XM2) by Rtings on Bruel & Kjaer 5128
    - [Golf Bud\u{200B}](./Zeta%20Labs/earbud/Golf%20Bud%E2%80%8B) by Zeta Labs
    - [GOLF BUD](./Kazi/earbud/GOLF%20BUD) by Kazi
    - [Hotel O'Neil, Mk 2 (Harman curve)](./Ted's%20Squig%20Hoard/in-ear/Hotel%20O'Neil,%20Mk%202%20(Harman%20curve)) by Ted's Squig Hoard
    - [Kilo Nine on-off)](./Zeta%20Labs/in-ear/Kilo%20Nine%20on-off)) by Zeta Labs
    - [Lima Two (foam tips](./Zeta%20Labs/in-ear/Lima%20Two%20(foam%20tips) by Zeta Labs
    - [Mike Three (plugin off))](./oratory1990/over-ear/Mike%20Three%20(plugin%20off))) by oratory1990
    - [Broken entry](./Zeta%20Labs/over-ear/Broken
    - [Escape](../../../etc/passwd) by nobody
    - [Absolute](https://example.com/x/y/z) by nobody
    - [Acme Studio 100](./Zeta%20Labs/over-ear/Acme%20Studio%20100) by Zeta Labs
    """

    static let parametricEQ = """
    Preamp: -5.5 dB
    Filter 1: ON LSC Fc 105 Hz Gain 5.0 dB Q 0.70
    Filter 2: ON PK Fc 200 Hz Gain -2.0 dB Q 0.80
    Filter 3: ON PK Fc 3000 Hz Gain 3.0 dB Q 2.00
    Filter 4: ON HSC Fc 10000 Hz Gain -2.5 dB Q 0.70
    """

    /// Result CSV with the 11 real column names and synthetic values.
    static let resultCSV = """
    frequency,raw,smoothed,error,error_smoothed,equalization,parametric_eq,fixed_band_eq,equalized_raw,equalized_smoothed,target
    20.00,-6.00,-6.10,-9.00,-9.10,6.00,5.50,3.00,0.00,-0.10,3.00
    100.00,-2.00,-2.00,-5.00,-5.00,5.00,4.00,2.00,3.00,3.00,3.00
    1000.00,0.00,0.00,0.00,0.00,0.00,0.20,0.00,0.00,0.00,0.00
    10000.00,4.00,3.90,6.00,5.90,-6.00,-5.00,-4.00,-2.00,-2.10,-2.00
    20000.00,-8.00,-8.00,-2.00,-2.00,2.00,1.50,0.00,-6.00,-6.00,-6.00
    """

    static func configuration(cache: URL, commit: AutoEqConfiguration.CommitSelection = .pinned(shaA),
                              preference: AutoEqSourcePreference = .default) -> AutoEqConfiguration {
        AutoEqConfiguration(commit: commit, cacheDirectory: cache, sourcePreference: preference)
    }

    static func indexURL(_ sha: String) -> URL {
        URL(string: "https://raw.githubusercontent.com/jaakkopasanen/AutoEq/\(sha)/results/INDEX.md")!
    }

    static let latestURL = URL(string: "https://api.github.com/repos/jaakkopasanen/AutoEq/commits/master")!

    static func entries() throws -> [AutoEqEntry] { try AutoEqIndexParser.parse(index).entries }

    static func entry(_ name: String, source: String) throws -> AutoEqEntry {
        try XCTUnwrap(entries().first { $0.name == name && $0.source == source }, "\(name) by \(source)")
    }
}

/// Runs an async throwing closure and returns the AutoEqError it throws (fails if none).
func assertAutoEqError<T>(_ body: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async -> AutoEqError? {
    do {
        _ = try await body()
        XCTFail("expected an AutoEqError", file: file, line: line)
        return nil
    } catch let e as AutoEqError {
        return e
    } catch {
        XCTFail("unexpected error \(error)", file: file, line: line)
        return nil
    }
}
