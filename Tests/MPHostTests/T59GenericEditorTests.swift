import AppKit
import AudioToolbox
import Foundation
@testable import MPHost
import XCTest

/// T59: the generated editor for plug-ins without a view — parameter mapping, two-way sync, persistence through the
/// unit's full state, and (when installed) an Airwindows unit, which ships no view.
@MainActor
final class T59GenericEditorTests: XCTestCase {

    /// Spins the main queue so observer callbacks (hopped to main) are delivered.
    private func pump(_ seconds: TimeInterval = 0.2) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testClassificationRules() {
        typealias K = GenericControlKind
        XCTAssertEqual(K.classify(unit: .decibels, min: -24, max: 24, valueStrings: nil, writable: true, displayLogarithmic: false),
                       .slider(min: -24, max: 24, logarithmic: false))
        XCTAssertEqual(K.classify(unit: .hertz, min: 20, max: 20_000, valueStrings: nil, writable: true, displayLogarithmic: false),
                       .slider(min: 20, max: 20_000, logarithmic: true), "frequencies are logarithmic")
        XCTAssertEqual(K.classify(unit: .hertz, min: 0, max: 20_000, valueStrings: nil, writable: true, displayLogarithmic: false),
                       .slider(min: 0, max: 20_000, logarithmic: false), "no log scale through zero")
        XCTAssertEqual(K.classify(unit: .generic, min: 1, max: 1000, valueStrings: nil, writable: true, displayLogarithmic: true),
                       .slider(min: 1, max: 1000, logarithmic: true), "the display-logarithmic flag")
        XCTAssertEqual(K.classify(unit: .boolean, min: 0, max: 1, valueStrings: nil, writable: true, displayLogarithmic: false), .toggle)
        XCTAssertEqual(K.classify(unit: .indexed, min: 0, max: 2, valueStrings: ["A", "B", "C"], writable: true, displayLogarithmic: false),
                       .picker(min: 0, names: ["A", "B", "C"]))
        XCTAssertEqual(K.classify(unit: .indexed, min: 1, max: 3, valueStrings: nil, writable: true, displayLogarithmic: false),
                       .picker(min: 1, names: ["1", "2", "3"]))
        XCTAssertEqual(K.classify(unit: .decibels, min: -96, max: 0, valueStrings: nil, writable: false, displayLogarithmic: false), .readOnly)
        let p = GenericEditorParameter(address: 1, name: "Freq", kind: .slider(min: 20, max: 20_000, logarithmic: true), unit: .hertz,
                                       unitName: nil, value: 632.5, display: "")
        XCTAssertEqual(p.position(of: 632.5), 0.5, accuracy: 0.001, "geometric centre of 20 Hz…20 kHz")
        XCTAssertEqual(p.value(at: 0.5), 632.5, accuracy: 0.5)
        XCTAssertEqual(GenericPluginEditorModel.format(1500, p), "1.50 kHz")
    }

    /// AUNBandEQ through the generic path: kinds, ranges, units, grouping; preset-free; bypass.
    func testAppleNBandEQMapping() throws {
        let slot = try PluginSlot.loadSync(.Apple.nBandEQ, policy: .inProcess)
        let m = GenericPluginEditorModel(slot: slot)
        defer { m.close() }
        XCTAssertGreaterThan(m.parameterCount, 10)
        let all = m.groups.flatMap(\.parameters)
        let freq = try XCTUnwrap(all.first { $0.address == PluginSlot.P.nbFreq(0) })
        guard case let .slider(lo, hi, log) = freq.kind else { return XCTFail("\(freq.kind)") }
        XCTAssertTrue(log, "band frequency on a log slider")
        XCTAssertGreaterThan(hi, lo)
        XCTAssertEqual(freq.unit, .hertz)
        let type = try XCTUnwrap(all.first { $0.address == PluginSlot.P.nbType(0) })
        guard case let .picker(_, names) = type.kind else { return XCTFail("\(type.kind)") }
        XCTAssertTrue(names.contains { $0.localizedCaseInsensitiveContains("parametric") }, "\(names)")
        let bypassBand = try XCTUnwrap(all.first { $0.address == PluginSlot.P.nbBypass(0) })
        XCTAssertEqual(bypassBand.kind, .toggle)
        let gain = try XCTUnwrap(all.first { $0.address == PluginSlot.P.nbGain(0) })
        XCTAssertTrue(gain.display.hasSuffix("dB"), gain.display)
        print("[T59] AUNBandEQ: \(m.groups.count) group(s), \(m.parameterCount) parameters; e.g. \(freq.name) = \(freq.display), \(type.name) = \(type.display)")
        m.isBypassed = true
        XCTAssertTrue(slot.isBypassed, "the editor's bypass is the slot's bypass")
    }

    /// UI → unit (no echo), unit → UI (observer), and persistence through `stateData()` like a custom view's edits.
    func testTwoWaySyncAndStateRoundTrip() throws {
        let slot = try PluginSlot.loadSync(.Apple.delay, policy: .inProcess)
        let m = GenericPluginEditorModel(slot: slot)
        defer { m.close() }
        let all = m.groups.flatMap(\.parameters)
        let time = try XCTUnwrap(all.first { $0.address == PluginSlot.P.delayTime })
        let wet = try XCTUnwrap(all.first { $0.address == PluginSlot.P.delayWetDry })
        print("[T59] AUDelay: " + all.map { "\($0.name) \($0.kind) = \($0.display)" }.joined(separator: "; "))
        // UI → unit.
        m.set(0.25, for: time.address)
        XCTAssertEqual(try slot.value(of: time.address), 0.25, accuracy: 1e-5)
        XCTAssertEqual(m.parameter(time.address)?.value ?? 0, 0.25, accuracy: 1e-5)
        m.set(10_000, for: wet.address)
        XCTAssertEqual(try slot.value(of: wet.address), wet.kind == .readOnly ? 0 : 100, accuracy: 1e-3, "clamped to the range")
        // Unit → UI (a change from elsewhere: preset, automation, another editor).
        try slot.setValue(0.5, for: time.address)
        pump()
        XCTAssertEqual(m.parameter(time.address)?.value ?? 0, 0.5, accuracy: 1e-5)
        // Persisted like any edit: the full state carries the generic editor's values into a fresh unit.
        m.set(0.125, for: time.address)
        let blob = try XCTUnwrap(try slot.stateData())
        let fresh = try PluginSlot.loadSync(.Apple.delay, policy: .inProcess)
        try fresh.restore(stateData: blob)
        XCTAssertEqual(try fresh.value(of: time.address), 0.125, accuracy: 1e-5)
        let m2 = GenericPluginEditorModel(slot: fresh)
        XCTAssertEqual(m2.parameter(time.address)?.value ?? 0, 0.125, accuracy: 1e-5)
        m2.close()
    }

    /// Forcing the generic editor for an Apple unit that has its own view.
    func testPreferGenericSkipsTheCustomView() throws {
        let slot = try PluginSlot.loadSync(.Apple.nBandEQ, policy: .inProcess)
        let done = expectation(description: "ui")
        slot.requestUserInterface(preferGeneric: true) { ui in
            if case .generic = ui {} else { XCTFail("expected generic") }
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }

    /// Airwindows (the user's example) ships no view. Out of process (how the app loads third-party units) the unit
    /// says so before a view is requested, and requesting one anyway returns an empty 1×1 remote container — the
    /// blank editor window the user saw; the editor now goes generic. The parameter model is checked in process:
    /// out-of-process units have no parameter tree inside the xctest runner (a plain executable sees all 5 of
    /// BassDrive's, see the T59 report). Skipped when no Airwindows unit is installed.
    func testAirwindowsUnitHasNoViewAndMapsToTheGenericEditor() throws {
        let found = PluginCatalogue.scan().first { $0.manufacturerName.localizedCaseInsensitiveContains("airwindows")
            || $0.name.localizedCaseInsensitiveContains("airwindows") }
        guard let d = found else { throw XCTSkip("no Airwindows unit installed") }
        let isolated = try PluginSlot.loadSync(d.identifier, policy: .outOfProcess(fallbackToInProcess: false))
        XCTAssertTrue(isolated.isAvailable)
        XCTAssertEqual(isolated.audioUnit?.providesUserInterface, false, "\(d.name) reports no view")
        for slot in [isolated, try PluginSlot.loadSync(d.identifier, policy: .inProcess)] {
            let done = expectation(description: "ui")
            var gotCustom = true
            slot.requestUserInterface { ui in
                if case .custom = ui { gotCustom = true } else { gotCustom = false }
                done.fulfill()
            }
            wait(for: [done], timeout: 10)
            XCTAssertFalse(gotCustom, "\(d.name) ships no view → generic editor")
        }
        let slot = try PluginSlot.loadSync(d.identifier, policy: .inProcess)
        let m = GenericPluginEditorModel(slot: slot)
        defer { m.close() }
        XCTAssertGreaterThan(m.parameterCount, 0)
        let p = try XCTUnwrap(m.groups.first?.parameters.first { if case .slider = $0.kind { return true } else { return false } })
        let target = p.value(at: 0.75)
        m.setPosition(0.75, for: p.address)
        XCTAssertEqual(try slot.value(of: p.address), target, accuracy: 1e-4)
        let blob = try XCTUnwrap(try slot.stateData())
        let fresh = try PluginSlot.loadSync(d.identifier, policy: .inProcess)
        try fresh.restore(stateData: blob)
        XCTAssertEqual(try fresh.value(of: p.address), target, accuracy: 1e-4, "generic edits persist through the chain state")
        let listing = m.groups.flatMap { $0.parameters }.map { "\($0.name) = \($0.display)" }.joined(separator: "; ")
        print("[T59] \(d.name) (\(d.identifier.stringValue)): no view; groups \(m.groups.map(\.name)); \(listing)")
    }

    /// An empty out-of-process container counts as "no view"; a real one does not.
    func testEmptyRemoteContainerIsNotAView() {
        final class RemoteAUv2ContainerViewController: NSViewController { override func loadView() { view = NSView() } }
        let empty = RemoteAUv2ContainerViewController()
        empty.preferredContentSize = NSSize(width: 1, height: 1)
        XCTAssertTrue(PluginSlot.isEmptyRemoteView(empty))
        let real = RemoteAUv2ContainerViewController()
        real.preferredContentSize = NSSize(width: 550, height: 453)
        XCTAssertFalse(PluginSlot.isEmptyRemoteView(real))
        XCTAssertFalse(PluginSlot.isEmptyRemoteView(NSViewController()), "an in-process view controller sized by its view")
    }
}
