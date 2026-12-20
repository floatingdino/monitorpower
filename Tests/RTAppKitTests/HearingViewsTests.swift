import Foundation
import RTCore
import RTProfile
import XCTest
@testable import RTAppKit

/// HL3: the hearing UI (Settings row, setup sheet, popover legend tag): the sheet's helpers and the offscreen renders.
@MainActor
final class HearingViewsTests: XCTestCase {
    // MARK: Audiogram cells

    func testThresholdFieldParsesBlankNumbersAndCommas() {
        XCTAssertEqual(ThresholdField.parse("").valid, true)
        XCTAssertNil(ThresholdField.parse("  ").value)
        XCTAssertEqual(ThresholdField.parse("35").value, 35)
        XCTAssertEqual(ThresholdField.parse("-5").value, -5)
        XCTAssertEqual(ThresholdField.parse("12,5").value, 12.5)
        XCTAssertFalse(ThresholdField.parse("abc").valid)
        XCTAssertFalse(ThresholdField.parse("-").valid, "a lone minus while typing keeps the old value")
        XCTAssertEqual(ThresholdField.text(nil), "")
        XCTAssertEqual(ThresholdField.text(40), "40")
        XCTAssertEqual(ThresholdField.text(12.5), "12.5")
    }

    func testColumnHeaders() {
        XCTAssertEqual(Audiogram.standardFrequencies.map(HearingSetupForm.frequencyText),
                       ["250", "500", "1k", "2k", "3k", "4k", "6k", "8k"])
    }

    // MARK: Save

    func testFirstSaveWithContentSwitchesOnLaterSavesKeepTheSwitch() {
        let content = HearingSettings(left: Audiogram(thresholds: [4000: 50]))
        XCTAssertTrue(HearingSetupSheet.saved(content, wasSetUp: false).enabled)
        XCTAssertFalse(HearingSetupSheet.saved(content, wasSetUp: true).enabled, "editing keeps the user's switch")
        XCTAssertFalse(HearingSetupSheet.saved(.off, wasSetUp: false).enabled, "nothing entered: stays off")
    }

    func testSaveWritesTheModelsSettings() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HL3Save-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (env, _) = AppEnvironment.preview(root: root)
        let app = AppModel(environment: env)
        XCTAssertFalse(app.hearing.isSetUp)
        app.hearing.settings = HearingSetupSheet.saved(HearingPreviews.sample, wasSetUp: app.hearing.isSetUp)
        XCTAssertTrue(app.hearing.isSetUp)
        XCTAssertTrue(app.hearing.isEnabled)
        XCTAssertEqual(app.settings.settings.hearing?.left, HearingPreviews.sample.left)
    }

    // MARK: Preview plot

    func testPlotShowsOneCurvePerEarOrOneForBoth() {
        var s = HearingPreviews.sample
        let both = HearingSetupForm.plot(for: s)
        XCTAssertEqual(both.traces.map(\.label), ["Left", "Right"])
        XCTAssertTrue(both.dbRange.lowerBound <= -20 && both.dbRange.upperBound >= 20)
        XCTAssertGreaterThan(both.traces[1].points.map(\.db).max() ?? 0, 3, "a 60 dB loss gets some gain")
        s.sameForBothEars = true
        XCTAssertEqual(HearingSetupForm.plot(for: s).traces.map(\.label), ["Both ears"])
        let flat = HearingSetupForm.plot(for: .off)
        XCTAssertEqual(flat.traces.count, 2)
        XCTAssertTrue(flat.traces.allSatisfy { $0.points.allSatisfy { abs($0.db) < 1e-9 } })
    }

    func testSystemSettingsLinkUsesTheSettingsURLScheme() {
        XCTAssertEqual(HearingLinks.accessibilityAudio.scheme, "x-apple.systempreferences")
    }

    // MARK: Previews

    func testHearingPreviewsRender() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RTHL3Previews-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let out = ProcessInfo.processInfo.environment["RT_HL3_PREVIEW_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? root.appendingPathComponent("png", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let (env, _) = AppEnvironment.preview(root: root)
        let app = AppModel(environment: env)
        app.settings.update { $0.setupAssistantSeen = true; $0.introAcknowledged = true; $0.engineEnabled = true }
        await app.launch()
        let hp = Profile(name: "HD 600", kind: .headphones,
                         filters: [PEQFilter(kind: .peaking, frequency: 3000, gainDB: -3, q: 2)], preampDB: -3)
        _ = try app.save(hp, assignTo: app.currentOutput)
        XCTAssertEqual(app.activeProfile?.profile?.name, "HD 600")
        var written: [String] = []
        var failures: [String] = []
        let problems = HearingPreviews.render(app: app) { name, view, size, dark in
            do { _ = try PreviewRenderer.render(view, size: size, dark: dark, to: out.appendingPathComponent(name + ".png")); written.append(name) }
            catch { failures.append("\(name): \(error)") }
        }
        XCTAssertFalse(app.hearing.isSetUp, "the previews leave the settings as they found them")
        XCTAssertFalse(app.hearing.isActive(for: app.activeProfile?.profile))
        app.shutdown()
        XCTAssertEqual(problems, [])
        XCTAssertEqual(failures, [])
        XCTAssertEqual(written, HearingPreviews.names)
        for n in written {
            let size = (try? FileManager.default.attributesOfItem(atPath: out.appendingPathComponent(n + ".png").path)[.size] as? Int) ?? 0
            XCTAssertGreaterThan(size, 5_000, n)
        }
    }
}

@MainActor
final class HearingPlotTests: XCTestCase {
    func testPlotAddsTheHearingLayerToTheCorrectionCurve() {
        let p = Profile(name: "HD 600", kind: .headphones, filters: [PEQFilter(kind: .peaking, frequency: 1000, gainDB: -3, q: 1)])
        let s = HearingSettings(enabled: true, left: Audiogram(thresholds: [2000: 60, 4000: 60, 8000: 60]),
                                right: Audiogram(thresholds: [2000: 60, 4000: 60, 8000: 60]))
        let layer = HearingLayering.filters(for: s, kind: .headphones).left
        XCTAssertFalse(layer.isEmpty)
        let base = AppModel.plot(for: p), with = AppModel.plot(for: p, adding: layer)
        XCTAssertEqual(AppModel.plot(for: p, adding: []), base)
        XCTAssertNotEqual(with, base, "the corrected curve changes when the layer is active")
    }
}
