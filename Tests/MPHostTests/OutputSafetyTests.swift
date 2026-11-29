import MPAudio
@testable import MPHost
import XCTest

/// Table-driven tests of the loudspeaker and physical-output policies over hand-written device descriptions.
final class OutputSafetyTests: XCTestCase {

    enum Expect: Equatable { case allow, confirm, refuse }

    struct Row {
        let traits: OutputDeviceTraits
        let expect: Expect
        let confirmedExpect: Expect   // after the user confirms "headphones" for this uid + data source
        let note: String
    }

    static func t(_ name: String, _ transport: AudioTransportType, source: String? = nil, uid: String? = nil) -> OutputDeviceTraits {
        OutputDeviceTraits(uid: uid ?? "uid.\(name)", name: name, transport: transport, dataSourceName: source)
    }

    let table: [Row] = [
        Row(traits: t("MacBook Pro Speakers", .builtIn, source: "MacBook Pro Speakers"), expect: .refuse, confirmedExpect: .refuse, note: "built-in speakers"),
        Row(traits: t("External Headphones", .builtIn, source: "External Headphones"), expect: .allow, confirmedExpect: .allow, note: "built-in jack"),
        Row(traits: t("Built-in Output", .builtIn, source: "Headphones"), expect: .allow, confirmedExpect: .allow, note: "older Macs"),
        Row(traits: t("Built-in Output", .builtIn, source: "Internal Speakers"), expect: .refuse, confirmedExpect: .refuse, note: "older Macs speakers"),
        Row(traits: t("Built-in Output", .builtIn), expect: .refuse, confirmedExpect: .refuse, note: "built-in, no data source"),
        Row(traits: t("DELL U2720Q", .displayPort, source: "Default"), expect: .confirm, confirmedExpect: .allow, note: "display audio (may have a jack)"),
        Row(traits: t("LG TV", .hdmi), expect: .refuse, confirmedExpect: .refuse, note: "TV by name"),
        Row(traits: t("Receiver", .hdmi), expect: .confirm, confirmedExpect: .allow, note: "HDMI"),
        Row(traits: t("Living Room", .airPlay), expect: .confirm, confirmedExpect: .allow, note: "AirPlay"),
        Row(traits: t("Scarlett 2i4 USB", .usb, source: "Default"), expect: .confirm, confirmedExpect: .allow, note: "interface without headphone source"),
        Row(traits: t("Apollo Twin", .thunderbolt, source: "Headphones"), expect: .allow, confirmedExpect: .allow, note: "interface headphone source"),
        Row(traits: t("USB Headset", .usb), expect: .allow, confirmedExpect: .allow, note: "USB headset by name"),
        Row(traits: t("Sam's AirPods Pro", .bluetooth), expect: .allow, confirmedExpect: .allow, note: "AirPods"),
        Row(traits: t("WH-1000XM5", .bluetooth), expect: .allow, confirmedExpect: .allow, note: "Sony headphones"),
        Row(traits: t("JBL Flip 6", .bluetooth), expect: .refuse, confirmedExpect: .refuse, note: "BT speaker"),
        Row(traits: t("Kitchen HomePod", .airPlay), expect: .refuse, confirmedExpect: .refuse, note: "HomePod"),
        Row(traits: t("Car Audio", .bluetooth), expect: .confirm, confirmedExpect: .allow, note: "unknown BT"),
        Row(traits: t("Wing Simulator", .virtual, source: "Default"), expect: .allow, confirmedExpect: .allow, note: "virtual test device"),
        Row(traits: t("MonitorPower Mic Feed", .virtual, uid: MonitorPowerVirtualDevice.micFeedUID), expect: .allow, confirmedExpect: .allow, note: "driver feed"),
        Row(traits: t("MonitorPower Output", .virtual, uid: MonitorPowerVirtualDevice.outputUID), expect: .refuse, confirmedExpect: .refuse, note: "plays on speakers"),
        Row(traits: t("Multi-Output Device", .aggregate), expect: .confirm, confirmedExpect: .allow, note: "aggregate"),
        Row(traits: t("Mystery", .unknown), expect: .confirm, confirmedExpect: .allow, note: "unknown"),
        Row(traits: t("Studio Monitor Speakers", .usb), expect: .refuse, confirmedExpect: .refuse, note: "speaker by name"),
    ]

    private func kind(_ v: LoudspeakerPolicy.Verdict) -> Expect {
        switch v { case .allowed: return .allow; case .needsConfirmation: return .confirm; case .refused: return .refuse }
    }

    func testLoudspeakerPolicyTable() {
        let policy = LoudspeakerPolicy()
        for row in table {
            let v = policy.evaluate(row.traits)
            XCTAssertEqual(kind(v), row.expect, "\(row.note): \(row.traits.name) → \(v)")
            XCTAssertFalse(v.reason.isEmpty)
            var confirmed = LoudspeakerPolicy()
            confirmed.confirmedHeadphones.insert(.init(row.traits))
            XCTAssertEqual(kind(confirmed.evaluate(row.traits)), row.confirmedExpect, "confirmed: \(row.note)")
        }
    }

    func testConfirmationIsPerDataSource() {
        var p = LoudspeakerPolicy()
        let jack = Self.t("Display", .displayPort, source: "Headphone Jack?")
        let hdmi = Self.t("Display", .displayPort, source: "Default")
        p.confirmedHeadphones.insert(.init(hdmi))
        XCTAssertTrue(p.evaluate(hdmi).isAllowed)
        // Same uid, other source: confirmation doesn't carry over (this one is not headphone-named either).
        XCTAssertFalse(p.evaluate(OutputDeviceTraits(uid: hdmi.uid, name: "Display", transport: .displayPort, dataSourceName: "Speakers")).isAllowed)
        _ = jack
    }

    func testPhysicalOutputGuard() {
        let deny = PhysicalOutputGuard()
        let allow = PhysicalOutputGuard(allowPhysicalOutput: true)
        let scarlett = Self.t("Scarlett", .usb)
        let wing = Self.t("Wing Simulator", .virtual)
        let feed = Self.t("Feed", .virtual, uid: MonitorPowerVirtualDevice.micFeedUID)
        let mpOut = Self.t("MonitorPower Output", .virtual, uid: MonitorPowerVirtualDevice.outputUID)
        let agg = Self.t("Agg", .aggregate)
        XCTAssertFalse(deny.evaluate(scarlett).isAllowed)
        XCTAssertTrue(allow.evaluate(scarlett).isAllowed)
        XCTAssertTrue(deny.evaluate(wing).isAllowed)
        XCTAssertTrue(deny.evaluate(feed).isAllowed)
        XCTAssertFalse(deny.evaluate(mpOut).isAllowed)
        XCTAssertFalse(allow.evaluate(mpOut).isAllowed, "MonitorPower Output is never a destination")
        XCTAssertFalse(deny.evaluate(agg).isAllowed)
        XCTAssertTrue(allow.evaluate(agg).isAllowed)
    }

    /// The real devices on this machine are classified (printed for the record; no I/O).
    func testClassifiesPresentDevices() throws {
        let p = LoudspeakerPolicy()
        for d in try AudioDevice.outputs() where !d.isHidden {
            print("[policy] \(d.name) [\(d.transportType.rawValue), source=\(d.outputDataSourceName ?? "-")] → \(p.evaluate(OutputDeviceTraits(d)))")
            if d.transportType == .builtIn, (d.outputDataSourceName ?? "").lowercased().contains("speaker") {
                XCTAssertFalse(p.evaluate(OutputDeviceTraits(d)).isAllowed)
            }
            if !d.isVirtual { XCTAssertFalse(PhysicalOutputGuard().evaluate(OutputDeviceTraits(d)).isAllowed) }
        }
    }
}
