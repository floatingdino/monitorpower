import Foundation
import MPAudio
import MPProfile
import XCTest
@testable import MPAppKit

/// T57: the Devices tab's grouping/filtering with a device list as large as the user's Mac.
@MainActor
final class T57DeviceListTests: XCTestCase {
    static let scarlett = DeviceSummary(uid: "scarlett", name: "Scarlett 2i4 USB", transport: "usb", inputChannels: 2, outputChannels: 4,
                                        isDefaultOutput: true)
    static let builtIn = DeviceSummary(uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers", transport: "builtIn", outputChannels: 2,
                                       outputDataSource: "MacBook Pro Speakers")
    static let display = DeviceSummary(uid: "display", name: "LG HDR 4K", transport: "displayPort", outputChannels: 2)
    static let buds = DeviceSummary(uid: "buds", name: "AirPods", transport: "bluetooth", outputChannels: 2)
    static let wing = DeviceSummary(uid: "WingSimulator_Device_UID", name: "Wing Simulator", transport: "virtual", isVirtual: true,
                                    inputChannels: 48, outputChannels: 48)
    static let x32 = DeviceSummary(uid: "X32Simulator_Device_UID", name: "X32 Simulator", transport: "virtual", isVirtual: true,
                                   inputChannels: 32, outputChannels: 32)
    static let aggregate = DeviceSummary(uid: "agg", name: "Studio Aggregate", transport: "aggregate", outputChannels: 52)
    static let mpOutput = DeviceSummary(uid: MonitorPowerVirtualDevice.outputUID, name: "MonitorPower Output", transport: "virtual",
                                        isVirtual: true, outputChannels: 2)
    static let mpMic = DeviceSummary(uid: MonitorPowerVirtualDevice.micUID, name: "MonitorPower Mic", transport: "virtual",
                                     isVirtual: true, inputChannels: 2)
    static let tapAggregate = DeviceSummary(uid: "com.monitorpower.private-aggregate.ABC", name: "MonitorPower Tap Aggregate",
                                            transport: "aggregate", inputChannels: 2, outputChannels: 4)
    static let mic = DeviceSummary(uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", transport: "builtIn", inputChannels: 1)
    static let all = [display, buds, mic, builtIn, wing, x32, mpMic, mpOutput, aggregate, tapAggregate, scarlett]

    func testGroupsHidesAndOrders() {
        let list = DeviceList(devices: Self.all, assignments: AssignmentTable(), currentOutputUID: Self.scarlett.uid)
        XCTAssertEqual(list.main.map(\.device.uid), [Self.scarlett.uid, "buds", "display", "BuiltInSpeakerDevice"],
                       "current first, then by name (AirPods, LG, MacBook)")
        XCTAssertTrue(list.main[0].isCurrent)
        XCTAssertEqual(list.other.map(\.device.uid), ["agg", "WingSimulator_Device_UID", "X32Simulator_Device_UID"])
        XCTAssertEqual(list.hiddenCount, 2, "MonitorPower Output and the private tap aggregate (the mic has no outputs)")
        XCTAssertFalse(list.allEntries.contains { $0.device.uid.hasPrefix("com.monitorpower.") })
        XCTAssertFalse(list.other.first { $0.device.uid == "agg" }!.isCorrectable)
        XCTAssertTrue(list.other.first { $0.device.uid == "WingSimulator_Device_UID" }!.isCorrectable)
        XCTAssertEqual(list.other.first { $0.device.uid == "WingSimulator_Device_UID" }!.pairCount, 24)
        XCTAssertTrue(list.unattached.isEmpty)
    }

    func testVirtualCurrentOutputIsPromotedAndRulesSortFirst() {
        var t = AssignmentTable()
        t.assign(UUID(), to: DeviceMatch(deviceUID: "display", deviceName: "LG HDR 4K"))
        let list = DeviceList(devices: Self.all, assignments: t, currentOutputUID: Self.x32.uid)
        XCTAssertEqual(list.main.first?.device.uid, Self.x32.uid)
        XCTAssertEqual(list.main.dropFirst().first?.device.uid, "display", "a device with a rule comes before the others")
        XCTAssertFalse(list.other.contains { $0.device.uid == Self.x32.uid })
    }

    func testRulesAttachToDevicesOrAreUnattached() {
        var t = AssignmentTable()
        let a = UUID(), b = UUID(), c = UUID()
        t.assign(a, to: DeviceMatch(deviceUID: Self.builtIn.uid, deviceName: Self.builtIn.name, dataSource: "Headphones"))
        t.assign(b, to: DeviceMatch(deviceUID: Self.builtIn.uid, deviceName: Self.builtIn.name))
        t.assign(c, to: DeviceMatch(deviceName: "wing simulator ", pair: ChannelPair(6, 7)))   // by name
        t.assign(c, to: DeviceMatch(deviceUID: "unplugged", deviceName: "Clarett"))
        t.assign(c, to: DeviceMatch(deviceUID: MonitorPowerVirtualDevice.outputUID, deviceName: "MonitorPower Output"))
        let list = DeviceList(devices: Self.all, assignments: t, currentOutputUID: Self.scarlett.uid)
        let builtIn = list.main.first { $0.device.uid == Self.builtIn.uid }!
        XCTAssertEqual(builtIn.rules.map(\.profileID), [b, a], "device-wide rule first, data-source rules after")
        XCTAssertEqual(builtIn.deviceRule?.profileID, b)
        XCTAssertEqual(builtIn.dataSourceRules.count, 1)
        XCTAssertTrue(builtIn.canAddDataSourceRule, "no rule for the current data source yet")
        let wing = list.other.first { $0.device.uid == Self.wing.uid }!
        XCTAssertTrue(wing.rules.isEmpty, "pair rules are not main-pair rules")
        XCTAssertEqual(wing.activeExtraPairs, 1)
        XCTAssertEqual(list.other.first?.device.uid, Self.wing.uid, "the Wing has a rule, so it sorts before the aggregate")
        XCTAssertEqual(Set(list.unattached.compactMap(\.match.deviceUID)), ["unplugged", MonitorPowerVirtualDevice.outputUID])
    }

    func testLabelsAndTransport() {
        XCTAssertEqual(DeviceList.ruleLabel(DeviceMatch(deviceUID: "x")), "All outputs")
        XCTAssertEqual(DeviceList.ruleLabel(DeviceMatch(deviceUID: "x", dataSource: "Headphones")), "Only “Headphones”")
        XCTAssertEqual(DeviceList.ruleLabel(DeviceMatch(deviceUID: "x", pair: ChannelPair(2, 3))), "Outputs 3–4")
        XCTAssertEqual(DeviceList(devices: [Self.builtIn], assignments: .init(), currentOutputUID: nil).main[0].subtitle,
                       "Built-in · 2 outputs · MacBook Pro Speakers")
        XCTAssertEqual(DeviceList.transportName("autoAggregate"), "Aggregate")
    }

    func testVisiblePairsOnLargeDevice() async throws {
        let h = try Harness(devices: Self.all); defer { h.cleanup() }
        let app = await h.makeApp()
        let p = try app.save(Profile(name: "Monitors"))
        let m = app.makeProfileManager()
        let wing = Self.wing
        var rows = m.pairRows(for: wing)
        XCTAssertEqual(rows.count, 24)
        XCTAssertEqual(DeviceList.visiblePairs(rows, showAll: false).map(\.pair), [.front], "collapsed: only the main pair")
        m.setPairProfile(p.id, pair: ChannelPair(10, 11), of: wing)
        m.setPairEnabled(true, pair: ChannelPair(30, 31), of: wing)
        rows = m.pairRows(for: wing)
        XCTAssertEqual(DeviceList.visiblePairs(rows, showAll: false).map(\.pair), [.front, ChannelPair(10, 11), ChannelPair(30, 31)])
        XCTAssertEqual(DeviceList.visiblePairs(rows, showAll: true).count, 24)
        m.setPairEnabled(false, pair: ChannelPair(30, 31), of: wing)
        rows = m.pairRows(for: wing)
        XCTAssertEqual(DeviceList.visiblePairs(rows, showAll: false).map(\.pair), [.front, ChannelPair(10, 11)],
                       "a switched-off pair without profile collapses away")
        let list = DeviceList(devices: app.outputs, assignments: app.assignments, currentOutputUID: app.currentOutput?.uid)
        XCTAssertEqual(list.other.first { $0.device.uid == wing.uid }?.activeExtraPairs, 1)
        XCTAssertEqual(list.hiddenCount, 2)
    }
}
