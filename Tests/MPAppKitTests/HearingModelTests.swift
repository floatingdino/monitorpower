import Foundation
import MPCore
import MPProfile
import XCTest
@testable import MPAppKit

/// HL2: the hearing layer in the app: persisted in `AppSettings.hearing`, composed after the tone trims in the render
/// transform (headphones, or every kind with "also on speakers"), re-applied live, never exported; `HearingModel`'s
/// switch, `isActive(for:)`, preview and summary; the "Toggle Hearing Adjustment" App Intent.
@MainActor
final class HearingModelTests: XCTestCase {
    private let fitted = [PEQFilter(kind: .peaking, frequency: 80, gainDB: 3, q: 2),
                          PEQFilter(kind: .peaking, frequency: 400, gainDB: -6, q: 3)]
    private let left = Audiogram(thresholds: [250: 15, 500: 15, 1000: 20, 2000: 30, 4000: 45, 8000: 50])
    private let right = Audiogram(thresholds: [250: 30, 500: 40, 1000: 50, 2000: 55, 4000: 60, 8000: 70])

    override func tearDown() async throws { IntentAppBridge.reset() }

    private func headphones() -> Profile { Profile(name: "HD 600", kind: .headphones, filters: fitted, preampDB: -4) }
    private func speakers() -> Profile { Profile(name: "Desk", kind: .speakers, filters: fitted, preampDB: -3) }
    private func asymmetric(enabled: Bool = true) -> HearingSettings {
        HearingSettings(enabled: enabled, left: left, right: right, notch: TinnitusNotch(enabled: true, frequencyHz: 6000))
    }

    // MARK: Settings

    func testAppSettingsDecodeHearingLeniently() throws {
        var s = AppSettings()
        XCTAssertNil(s.hearing, "never set up by default")
        s.hearing = asymmetric()
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back.hearing, asymmetric())
        XCTAssertNil(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(AppSettings())).hearing)
        // A broken value is dropped without losing the rest of the file.
        let messy = #"{"engineEnabled": true, "hearing": 42, "sweepRepeats": 3}"#
        let d = try JSONDecoder().decode(AppSettings.self, from: Data(messy.utf8))
        XCTAssertNil(d.hearing)
        XCTAssertEqual(d.sweepRepeats, 3)
        // A partial value takes defaults for the rest.
        let partial = #"{"hearing": {"enabled": true, "left": {"thresholds": {"4000": 60}}}}"#
        let p = try XCTUnwrap(try JSONDecoder().decode(AppSettings.self, from: Data(partial.utf8)).hearing)
        XCTAssertTrue(p.enabled)
        XCTAssertEqual(p.left.thresholds, [4000: 60])
        XCTAssertFalse(p.applyToSpeakers)
    }

    func testEditsPersistAndSurviveRelaunch() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        XCTAssertEqual(app.hearing.settings, .off)
        app.hearing.settings = .off
        XCTAssertNil(app.settings.settings.hearing, "writing the default over 'never set up' stores nothing")
        XCTAssertFalse(app.hearing.isSetUp)

        app.hearing.settings = asymmetric(enabled: false)
        app.hearing.isEnabled = true
        XCTAssertEqual(app.settings.settings.hearing, asymmetric())
        XCTAssertEqual(SettingsStore(url: h.paths.settingsFile).settings.hearing, asymmetric(), "written to disk")

        // A fresh app on the same files renders with it at once.
        let p = try app.save(headphones())
        let app2 = await h.makeApp(launch: false)
        XCTAssertEqual(app2.hearing.settings, asymmetric())
        let r = try XCTUnwrap(app2.resolver.renderProfile(p))
        XCTAssertGreaterThan(r.eq(for: .left).filters.count, fitted.count)
    }

    // MARK: Render transform

    func testRenderTransformIsTrimsThenHearingOnHeadphones() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        var p = headphones()
        p.trims = ToneTrims(bassDB: 3, trebleDB: 0)
        p = try app.save(p)
        let trimmed = ToneTrimming.effective(p)
        XCTAssertEqual(app.resolver.renderProfile(p), trimmed, "layer off: trims only")

        app.hearing.settings = asymmetric()
        let r = try XCTUnwrap(app.resolver.renderProfile(p), "re-installed live")
        let layer = HearingLayering.filters(for: asymmetric(), kind: .headphones)
        XCTAssertFalse(layer.left.isEmpty)
        XCTAssertNotEqual(layer.left, layer.right)
        XCTAssertEqual(r.eq(for: .left).filters, trimmed.filters + layer.left, "fitted → trims → hearing (left ear)")
        XCTAssertEqual(r.eq(for: .right).filters, trimmed.filters + layer.right, "right ear")
        for ch in AudioChannel.allCases {
            XCTAssertLessThanOrEqual(r.eq(for: ch).preampDB, trimmed.eq(for: ch).preampDB, "preamp never raised")
        }
        XCTAssertEqual(r, HearingLayering.rendered(p, hearing: asymmetric()))
        XCTAssertEqual(app.hearing.rendered(p), r)

        app.hearing.toggle()
        XCTAssertFalse(app.hearing.isEnabled)
        XCTAssertEqual(app.resolver.renderProfile(p), trimmed, "switched off live")
        XCTAssertEqual(app.profile(id: p.id), p, "the stored profile never carries the layer")
    }

    func testRunningEngineGetsTheLayer() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        app.hearing.settings = asymmetric()
        let p = try app.save(headphones())
        app.assignToCurrentOutput(p.id)
        app.settings.update { $0.introAcknowledged = true }
        await app.setEngineEnabled(true)
        await waitUntil { app.engineStatus.isRunning }
        await waitUntil { h.engine.renderedProfiles.last??.id == p.id }
        let rendered = try XCTUnwrap(h.engine.renderedProfiles.last ?? nil)
        XCTAssertEqual(rendered.eq(for: .right).filters, fitted + HearingLayering.filters(for: asymmetric(), kind: .headphones).right)
        XCTAssertTrue(app.hearing.isActive(for: app.activeProfile?.profile))
    }

    func testSpeakersOnlyWithTheSpeakersToggle() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let s = try app.save(speakers())
        app.hearing.settings = asymmetric()
        XCTAssertEqual(app.resolver.renderProfile(s), s, "speakers untouched by default")
        XCTAssertFalse(app.hearing.isActive(for: s))

        app.hearing.settings.applyToSpeakers = true
        let r = try XCTUnwrap(app.resolver.renderProfile(s))
        let avg = HearingLayering.filters(for: app.hearing.settings, kind: .speakers)
        XCTAssertEqual(avg.left, avg.right, "ears averaged, both channels")
        XCTAssertTrue(r.isStereoLinked)
        XCTAssertEqual(r.filters, fitted + avg.left)
        XCTAssertLessThanOrEqual(r.preampDB, -3)
        XCTAssertTrue(app.hearing.isActive(for: s))
        var other = s
        other.kind = .other
        XCTAssertTrue(app.hearing.isActive(for: other))
    }

    func testIsActive() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let hp = headphones()
        XCTAssertFalse(app.hearing.isActive(for: hp), "never set up")
        app.hearing.settings = asymmetric(enabled: false)
        XCTAssertFalse(app.hearing.isActive(for: hp), "switched off")
        app.hearing.isEnabled = true
        XCTAssertTrue(app.hearing.isActive(for: hp))
        XCTAssertFalse(app.hearing.isActive(for: nil), "no resolved profile: nothing to attach the layer to")
        app.hearing.settings = HearingSettings(enabled: true, left: Audiogram(thresholds: [1000: 10, 4000: 20]), sameForBothEars: true)
        XCTAssertFalse(app.hearing.isActive(for: hp), "normal hearing builds no filters")
        XCTAssertEqual(app.resolver.renderProfile(hp), hp)
        app.hearing.settings = HearingSettings(enabled: true, notch: TinnitusNotch(enabled: true, frequencyHz: 4000))
        XCTAssertTrue(app.hearing.isActive(for: hp), "the notch alone")
    }

    // MARK: Exports

    func testExportsNeverIncludeTheLayer() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        var p = headphones()
        p.trims = ToneTrims(bassDB: 2, trebleDB: 1)
        p = try app.save(p)
        let dir = h.root.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func exportAll(_ tag: String) throws -> [ExportFormat: Data] {
            var out: [ExportFormat: Data] = [:]
            for f in [ExportFormat.equalizerAPO, .rew, .camillaDSP, .native] {
                let url = dir.appendingPathComponent("\(tag).\(f.rawValue).\(f.fileExtension)")
                try ProfileIO.export(p, as: f, to: url)
                out[f] = try Data(contentsOf: url)
            }
            return out
        }
        let without = try exportAll("off")
        app.hearing.settings = asymmetric()
        XCTAssertNotEqual(app.resolver.renderProfile(p), ToneTrimming.effective(p), "the layer is active for playback")
        let with = try exportAll("on")
        XCTAssertEqual(with, without, "exports are identical with the layer on")
        let eqapo = String(decoding: try XCTUnwrap(with[.equalizerAPO]), as: UTF8.self)
        XCTAssertFalse(eqapo.contains("6000 Hz Gain -20"), "no notch in the export")
    }

    // MARK: Preview and summary

    func testPreviewPerEar() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        XCTAssertEqual(app.hearing.preview, .flat)
        app.hearing.settings = HearingSettings(enabled: false, left: left, right: right)   // shown even while off
        let pv = app.hearing.preview
        XCTAssertEqual(pv.frequencies, HearingPreview.grid)
        XCTAssertEqual(pv.left.count, pv.frequencies.count)
        XCTAssertNotEqual(pv.left, pv.right)
        for (i, f) in pv.frequencies.enumerated() where (250...8_000).contains(f) {
            XCTAssertEqual(pv.left[i], pv.targetLeft[i], accuracy: 1, "left at \(f)")
            XCTAssertEqual(pv.right[i], pv.targetRight[i], accuracy: 1, "right at \(f)")
            XCTAssertEqual(pv.speakers[i], HearingLayer.powerAverage(pv.targetLeft[i], pv.targetRight[i]), accuracy: 1)
        }
        XCTAssertEqual(app.hearing.preview, pv, "memoised and stable")
        app.hearing.settings.notch = TinnitusNotch(enabled: true, frequencyHz: 4000)
        let fr = app.hearing.preview.frequencies
        let i4k = try XCTUnwrap(fr.indices.min { abs(log(fr[$0] / 4000)) < abs(log(fr[$1] / 4000)) })
        XCTAssertLessThan(app.hearing.preview.left[i4k], pv.left[i4k] - 15, "the notch shows in the preview")
    }

    func testSummary() {
        XCTAssertEqual(HearingModel.summary(for: .off), "Not set up")
        XCTAssertEqual(HearingModel.summary(for: HearingSettings(left: left, right: right,
                                                                 notch: TinnitusNotch(enabled: true, frequencyHz: 6000))),
                       "Left/right audiogram · notch 6 kHz")
        XCTAssertEqual(HearingModel.summary(for: HearingSettings(left: left, right: right, sameForBothEars: true)),
                       "Audiogram (both ears)")
        XCTAssertEqual(HearingModel.summary(for: HearingSettings(left: left)), "Left-ear audiogram")
        XCTAssertEqual(HearingModel.summary(for: HearingSettings(right: right, applyToSpeakers: true)),
                       "Right-ear audiogram · speakers too")
        XCTAssertEqual(HearingModel.summary(for: HearingSettings(notch: TinnitusNotch(enabled: true, frequencyHz: 4500))),
                       "notch 4.5 kHz")
        XCTAssertEqual(HearingModel.summary(for: HearingSettings(notch: TinnitusNotch(enabled: false))), "Not set up")
    }

    // MARK: Control surface

    func testToggleIntent() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        IntentAppBridge.register(app)
        IntentAppBridge.markReady()
        app.hearing.settings = asymmetric(enabled: false)
        _ = try await ToggleHearingAdjustmentIntent().perform()
        XCTAssertTrue(app.hearing.isEnabled)
        XCTAssertEqual(app.settings.settings.hearing?.enabled, true, "persisted")
        _ = try await ToggleHearingAdjustmentIntent().perform()
        XCTAssertFalse(app.hearing.isEnabled)
        XCTAssertTrue(app.toggleHearingAdjustment())
        XCTAssertEqual(ToggleHearingAdjustmentIntent.dialog(on: false, setUp: true), "Hearing adjustment is off.")
        XCTAssertTrue(ToggleHearingAdjustmentIntent.dialog(on: true, setUp: false).contains("nothing is set up"))
    }
}
