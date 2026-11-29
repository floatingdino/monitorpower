import Foundation
import MPCore
import XCTest
@testable import MPFit

/// T28: the shared calibration fit equals the underlying fitters, its settings round-trip exactly, and preset defaults.
final class T28CalibrationFitTests: XCTestCase {
    private let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)

    private func speaker(_ filters: [PEQFilter], offset: Double = 0) -> FrequencyResponse {
        let r = FilterCascade.response(filters: filters, frequencies: grid, sampleRate: 48_000)
        return FrequencyResponse(frequencies: grid, magnitudeDB: r.magnitudeDB.map { $0 + offset })
    }

    /// The room preset with few filters, to keep debug-build fits quick.
    private var quick: FitConfig { var c = FitConfig.room; c.maxFilters = 3; return c }

    private func tilt(_ f: [Double]) -> FrequencyResponse {
        FrequencyResponse(frequencies: f, magnitudeDB: f.map { -1.0 * log2($0 / 1000) })
    }

    func testSingleEqualsPEQFitter() throws {
        let m = speaker([PEQFilter(kind: .peaking, frequency: 120, gainDB: 8, q: 4), PEQFilter(kind: .peaking, frequency: 3000, gainDB: -4, q: 2)])
        let s = CalibrationFit.Settings(mode: .single, config: quick)
        let o = try CalibrationFit.run(s, left: m, right: nil, target: tilt)
        let direct = PEQFitter.fit(measurement: m, target: tilt(m.frequencies), config: quick)
        XCTAssertEqual(o.single, direct)
        XCTAssertNil(o.stereo)
        XCTAssertEqual(o.left, o.right)
        XCTAssertEqual(o.leftPreampDB, direct.preampDB)
        XCTAssertEqual(o.rightPreampDB, direct.preampDB)
    }

    func testSeparateAndLinkedEqualStereoFit() throws {
        let l = speaker([PEQFilter(kind: .peaking, frequency: 150, gainDB: 6, q: 3)], offset: 2)
        let r = speaker([PEQFilter(kind: .peaking, frequency: 400, gainDB: 5, q: 3)])
        for mode in [CalibrationFit.Mode.separate, .linked] {
            let s = CalibrationFit.Settings(mode: mode, config: quick, levelMatch: true, levelMatchBand: 300...3000)
            let o = try CalibrationFit.run(s, left: l, right: r, target: tilt)
            let direct = StereoFit.fit(left: l, right: r, target: tilt, config: quick,
                                       options: StereoFit.Options(mode: mode == .linked ? .linked : .separate))
            XCTAssertEqual(o.stereo, direct, "\(mode)")
            XCTAssertEqual(o.leftPreampDB, direct.leftPreampDB)
            XCTAssertEqual(o.rightPreampDB, direct.rightPreampDB)
        }
        XCTAssertThrowsError(try CalibrationFit.run(CalibrationFit.Settings(mode: .separate, config: .room), left: l, right: nil, target: tilt))
    }

    func testSettingsRoundTripExactlyThroughJSON() throws {
        var cfg = FitConfig.room
        cfg.fmin = 31.234567891
        cfg.fmax = 12_345.678
        cfg.sampleRate = 44_100
        cfg.smoothing = .variable
        cfg.levelAlignment = .cutDominant(fmin: 200, fmax: 2000, quantile: 0.8)
        let s = CalibrationFit.Settings(mode: .linked, config: cfg, levelMatch: false, levelMatchBand: 250...2500)
        let back = try JSONDecoder().decode(CalibrationFit.Settings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        XCTAssertEqual(back.stereoOptions, StereoFit.Options(mode: .linked, levelMatch: false, levelMatchBand: 250...2500))
    }

    func testPresetDefaults() throws {
        XCTAssertEqual(FitConfig.preset(named: "room"), .room)
        XCTAssertEqual(FitConfig.preset(named: "Headphone"), .headphone)
        XCTAssertEqual(FitConfig.preset(named: "generic"), FitConfig())
        XCTAssertNil(FitConfig.preset(named: "nope"))
        let h = try XCTUnwrap(CalibrationFit.Settings.defaults(mode: .single, preset: "headphone", sampleRate: 48_000))
        XCTAssertEqual(h.config, .headphone, "same config as `autoeq import --refit-target`")
        let r = try XCTUnwrap(CalibrationFit.Settings.defaults(mode: .separate, preset: "room", sampleRate: 32_000, usableRange: 60...9000))
        XCTAssertEqual(r.config.sampleRate, 32_000)
        XCTAssertEqual(r.config.fmin, 60)
        XCTAssertEqual(r.config.fmax, 9000)
        let narrow = try XCTUnwrap(CalibrationFit.Settings.defaults(mode: .single, preset: "room", sampleRate: 48_000, usableRange: 100...105))
        XCTAssertEqual(narrow.config.fmin, 20, "a usable range too narrow to fit is ignored")
        XCTAssertEqual(try XCTUnwrap(CalibrationFit.Settings.defaults(mode: .single, preset: "room", sampleRate: 16_000)).config.fmax,
                       16_000 / 2 * 0.95)
        XCTAssertNil(CalibrationFit.Settings.defaults(mode: .single, preset: "x", sampleRate: 48_000))
    }
}
