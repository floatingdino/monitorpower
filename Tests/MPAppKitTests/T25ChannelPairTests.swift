import MPProfile
import XCTest
@testable import MPAppKit

/// T25: channel pairs in the Devices tab and the menu.
@MainActor
final class T25ChannelPairTests: XCTestCase {
    static let scarlett = DeviceSummary(uid: "scarlett-18i8", name: "Scarlett 18i8", transport: "usb",
                                        inputChannels: 8, outputChannels: 8, sampleRate: 48_000,
                                        isDefaultOutput: true, isDefaultInput: true)

    func testPairRowsTogglesAndProfiles() async throws {
        let h = try Harness(devices: [Self.scarlett, Devices.builtInSpeakers]); defer { h.cleanup() }
        let app = await h.makeApp()
        let monitors = try app.save(Profile(name: "Monitors"))
        let phones = try app.save(Profile(name: "Phones", kind: .headphones))
        let m = app.makeProfileManager()
        let d = Self.scarlett
        XCTAssertTrue(d.hasMultiplePairs)
        XCTAssertFalse(Devices.builtInSpeakers.hasMultiplePairs)
        XCTAssertEqual(d.stereoPairs, [ChannelPair(0, 1), ChannelPair(2, 3), ChannelPair(4, 5), ChannelPair(6, 7)])

        var rows = m.pairRows(for: d)
        XCTAssertEqual(rows.map(\.pair), d.stereoPairs)
        XCTAssertTrue(rows[0].isDefault && rows[0].enabled)
        XCTAssertFalse(rows[1].enabled)
        XCTAssertTrue(app.activePairs.isEmpty)

        m.setPairProfile(monitors.id, pair: .front, of: d)
        m.setPairProfile(phones.id, pair: ChannelPair(2, 3), of: d)
        rows = m.pairRows(for: d)
        XCTAssertEqual(rows[0].profileID, monitors.id)
        XCTAssertEqual(rows[1].profileID, phones.id)
        XCTAssertTrue(rows[1].enabled, "picking a profile switches the pair on")
        // The main pair's picker writes the device's pair-less rule (shared with the assignment table).
        XCTAssertTrue(app.assignments.assignments.contains { $0.match.pair == nil && $0.profileID == monitors.id })
        XCTAssertEqual(app.activeProfile?.profile?.id, monitors.id)
        XCTAssertEqual(app.activePairs.map(\.pair), [ChannelPair(2, 3)])
        XCTAssertEqual(app.activePairs.first?.profile?.id, phones.id)

        m.setPairEnabled(false, pair: ChannelPair(2, 3), of: d)
        rows = m.pairRows(for: d)
        XCTAssertFalse(rows[1].enabled)
        XCTAssertEqual(rows[1].profileID, phones.id, "switching off keeps the profile")
        XCTAssertTrue(app.activePairs.isEmpty)
        m.setPairEnabled(false, pair: .front, of: d)
        XCTAssertTrue(m.pairRows(for: d)[0].enabled, "the main pair can't be switched off")

        m.setPairEnabled(true, pair: ChannelPair(4, 5), of: d)
        m.setPairBypass(true, pair: ChannelPair(4, 5), of: d)
        XCTAssertEqual(app.activePairs.map(\.pair), [ChannelPair(4, 5)])
        XCTAssertTrue(app.activePairs[0].bypassed)
        XCTAssertNil(app.activePairs[0].profile)

        // A hand-written rule for a pair the device doesn't have shows a problem and stays off.
        app.updateAssignments { $0.assign(phones.id, to: .uid(d.uid, pair: ChannelPair(8, 9))) }
        let bad = try XCTUnwrap(m.pairRows(for: d).first { $0.pair == ChannelPair(8, 9) })
        XCTAssertNotNil(bad.problem)
        XCTAssertFalse(bad.enabled)
        XCTAssertFalse(app.activePairs.contains { $0.pair == ChannelPair(8, 9) })
    }

    func testEngineStatusMapsPairs() {
        var s = EngineStatus()
        XCTAssertTrue(s.pairs.isEmpty)
        s.pairs = [EnginePairStatus(pair: ChannelPair(2, 3), enabled: true, peakDBFS: -12)]
        XCTAssertEqual(s.pairs.first?.pair.displayName, "3–4")
    }

    func testPreviewsIncludeChannelPairs() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MPPreviewsT25-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = await PreviewRenderer.renderAll(to: dir)
        XCTAssertTrue(out.problems.isEmpty, "\(out.problems)")
        let names = Set(out.files.map(\.lastPathComponent))
        XCTAssertTrue(names.contains("more-devices-pairs.png"))
        XCTAssertTrue(names.contains("menu-pairs.png"))
    }
}
