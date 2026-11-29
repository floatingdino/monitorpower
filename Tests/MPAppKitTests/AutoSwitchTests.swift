import Foundation
import MPProfile
import XCTest
@testable import MPAppKit

/// T13: automatic profile switching per output device and data source, through the real
/// `ProfileResolver` + `ProfileStore` and a fake engine that follows CorrectionEngine's contract.
@MainActor
final class AutoSwitchTests: XCTestCase {
    let speakersDS = OutputIdentity(uid: "BuiltInSpeakerDevice", name: "MacBook Speakers", dataSource: "Internal Speakers")
    let phonesDS = OutputIdentity(uid: "BuiltInSpeakerDevice", name: "MacBook Speakers", dataSource: "Headphones")
    let usb = OutputIdentity(uid: "usb-iface", name: "Test Interface")

    func testSwitchesOnDeviceAndDataSourceChange() async throws {
        let h = try Harness(); defer { h.cleanup() }
        h.engine.simulateOutputChange(speakersDS)
        let app = await h.makeApp()
        let speakers = try app.save(sampleProfile(name: "Laptop speakers"), assignTo: speakersDS, dataSourceOnly: true)
        let phones = try app.save(sampleProfile(name: "HD 600", kind: .headphones), assignTo: phonesDS, dataSourceOnly: true)
        let monitors = try app.save(sampleProfile(name: "Monitors"), assignTo: usb)

        await app.acknowledgeIntroAndStart()
        XCTAssertEqual(h.engine.lastApplied, speakers.id)

        h.engine.simulateOutputChange(phonesDS)          // headphones plugged into the jack
        XCTAssertEqual(h.engine.lastApplied, phones.id)
        await waitUntil { app.currentOutput == self.phonesDS }
        XCTAssertEqual(app.activeProfile?.profile?.id, phones.id)

        h.engine.simulateOutputChange(usb)               // user picks the interface as default output
        XCTAssertEqual(h.engine.lastApplied, monitors.id)

        h.engine.simulateOutputChange(OutputIdentity(uid: "airpods", name: "AirPods"))
        XCTAssertEqual(h.engine.lastApplied, .some(nil), "unassigned output runs flat")
    }

    func testStoreChangeReResolvesWhileRunning() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        await app.acknowledgeIntroAndStart()
        XCTAssertEqual(h.engine.lastApplied, .some(nil))

        let p = try app.save(sampleProfile())
        app.assignToCurrentOutput(p.id)
        XCTAssertEqual(h.engine.lastApplied, p.id, "assignment applies immediately to the running engine")

        app.updateAssignments { $0.defaultProfileID = p.id }
        h.engine.simulateOutputChange(OutputIdentity(uid: "new-device", name: "New DAC"))
        XCTAssertEqual(h.engine.lastApplied, p.id, "default profile covers outputs without a rule")

        app.updateAssignments { $0.globalBypass = true }
        await waitUntil { app.engineStatus.bypassed }
    }

    func testCurrentOutputFollowsDeviceChangesWhenEngineIsOff() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let p = try app.save(sampleProfile(name: "Laptop"), assignTo: Devices.builtInSpeakers.outputIdentity)
        XCTAssertEqual(app.currentOutput?.uid, Devices.speakers.uid)
        XCTAssertNil(app.activeProfile?.profile)

        var builtIn = Devices.builtInSpeakers; builtIn.isDefaultOutput = true
        var iface = Devices.speakers; iface.isDefaultOutput = false
        h.devices.set([iface, builtIn])
        await waitUntil { app.currentOutput?.uid == builtIn.uid }
        XCTAssertEqual(app.activeProfile?.profile?.id, p.id)
    }
}
