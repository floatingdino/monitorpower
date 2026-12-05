import XCTest
@testable import MPAppKit

/// T73: the popover header — the output's icon next to the title and the output device directly under it (no
/// "Correcting" prefix), with a short state appended when it is not simply correcting.
final class T73MenuHeaderTests: XCTestCase {
    let interface = OutputIdentity(uid: "u", name: "Studio Interface 2i4")
    let builtIn = OutputIdentity(uid: "b", name: "MacBook Pro Speakers", dataSource: "Headphones")

    private func subtitle(_ phase: EnginePhase, bypassed: Bool = false, hasProfile: Bool = true, safeMode: Bool = false,
                          introAcknowledged: Bool = true, output: OutputIdentity?) -> String {
        MenuBarView.headerSubtitle(phase: phase, bypassed: bypassed, hasProfile: hasProfile, safeMode: safeMode,
                                   introAcknowledged: introAcknowledged, output: output)
    }

    func testCorrectingShowsJustTheOutput() {
        XCTAssertEqual(subtitle(.running, output: interface), "Studio Interface 2i4")
        XCTAssertEqual(subtitle(.running, output: builtIn), "MacBook Pro Speakers · Headphones")
    }

    func testOtherStatesAppendAShortState() {
        XCTAssertEqual(subtitle(.running, bypassed: true, output: interface), "Studio Interface 2i4 · Bypassed")
        XCTAssertEqual(subtitle(.running, hasProfile: false, output: interface), "Studio Interface 2i4 · No profile")
        XCTAssertEqual(subtitle(.starting, output: interface), "Studio Interface 2i4 · Starting…")
        XCTAssertEqual(subtitle(.failed(.other("x")), output: interface), "Studio Interface 2i4 · Stopped — see message")
        XCTAssertEqual(subtitle(.stopped, output: interface), "Studio Interface 2i4 · Not running")
        XCTAssertEqual(subtitle(.stopped, introAcknowledged: false, output: interface), "Studio Interface 2i4 · Not started yet")
        XCTAssertEqual(subtitle(.stopped, safeMode: true, output: interface), "Studio Interface 2i4 · Safe mode")
        XCTAssertEqual(subtitle(.waitingForDevice, output: interface), "Waiting for an output device")
    }

    func testNoOutputShowsTheStateAlone() {
        XCTAssertEqual(subtitle(.stopped, output: nil), "Not running")
        XCTAssertEqual(subtitle(.running, bypassed: true, output: nil), "Bypassed")
        XCTAssertFalse(subtitle(.running, output: interface).contains("Correcting"))
    }

    func testIconFollowsTheOutput() {
        XCTAssertEqual(MenuBarView.outputSymbol(interface), "hifispeaker")
        XCTAssertEqual(MenuBarView.outputSymbol(builtIn), "headphones")
        XCTAssertEqual(MenuBarView.outputSymbol(nil), "speaker.slash")
    }
}
