import Foundation
import MPAudio
import MPCore
import MPEngine
import MPMeasure
import MPProfile
import XCTest
@testable import MPAppKit

final class ErrorMappingTests: XCTestCase {
    func testEngineErrors() {
        let perm = ErrorMapper.map(CorrectionEngineError.systemAudioPermissionMissing(status: "notDetermined", waitedSeconds: 2))
        XCTAssertEqual(perm.recovery, .openSystemAudioRecordingSettings)
        XCTAssertEqual(perm.title, "Allow System Audio Recording")
        XCTAssertNotNil(perm.recovery?.settingsURL)

        let hog = ErrorMapper.map(EngineFailure.outputHogged(name: "Scarlett"))
        XCTAssertTrue(hog.title.contains("Scarlett"))
        XCTAssertEqual(hog.recovery, .retryEngine)

        let unsupported = ErrorMapper.map(EngineFailure.unsupportedOutput(name: "Multi-Output", reason: "aggregate"))
        XCTAssertEqual(unsupported.recovery, .openSoundSettings)
        XCTAssertEqual(ErrorMapper.map(EngineFailure.noOutputDevice).recovery, .openSoundSettings)
        XCTAssertNil(ErrorMapper.map(EngineFailure.safeMode).recovery)
        XCTAssertEqual(EngineFailure(CorrectionEngineError.noOutputDevice), .noOutputDevice)
        XCTAssertEqual(EngineFailure(CorrectionEngineError.invalidConfiguration("x")), .other("x"))
    }

    func testWizardAndAudioErrors() {
        XCTAssertEqual(ErrorMapper.map(WizardRefusal.inputClipping).recovery, .measureAgain)
        XCTAssertEqual(ErrorMapper.map(WizardRefusal.microphonePermissionDenied).recovery, .openMicrophoneSettings)
        XCTAssertTrue(ErrorMapper.map(WizardRefusal.physicalOutputNotConfirmed(deviceName: "Monitors")).message.contains("Monitors"))
        XCTAssertEqual(ErrorMapper.map(MPAudioError.timeout("x")).recovery, .measureAgain)
        XCTAssertTrue(ErrorMapper.map(MPAudioError.sampleRateMismatch(deviceUID: "a", nominal: 44_100, requested: 48_000)).message.contains("44100"))
        XCTAssertEqual(ErrorMapper.map(MeasurementError.emptyInput).recovery, .measureAgain)
    }

    func testAutoEqAndFileErrors() {
        XCTAssertEqual(ErrorMapper.map(AutoEqError.network(reason: "offline")).recovery, .reloadHeadphoneIndex)
        XCTAssertNil(ErrorMapper.map(AutoEqError.invalidCommit("zz")).recovery)
        XCTAssertTrue(ErrorMapper.map(AutoEqError.noCachedIndex(underlying: "x")).message.contains("offline"))
        let codec = ErrorMapper.map(ProfileCodecError.noEQData, context: "Import")
        XCTAssertEqual(codec.title, "Import")
        XCTAssertEqual(codec.message, "No preamp or filter lines found")
        struct Weird: Error {}
        XCTAssertEqual(ErrorMapper.map(Weird(), context: "Ctx").title, "Ctx")
    }
}

final class PlotModelTests: XCTestCase {
    func testDecimationAndRange() {
        let f = FrequencyGrid.logSpaced(fmin: 10, fmax: 24_000, pointsPerOctave: 96)
        let r = FrequencyResponse(frequencies: f, magnitudeDB: f.map { 3 * sin(log($0)) })
        let t = PlotTrace(label: "x", role: .measurement, response: r, maxPoints: 200)
        XCTAssertLessThanOrEqual(t.points.count, 200)
        XCTAssertGreaterThanOrEqual(t.points.first!.frequency, 20)
        XCTAssertLessThanOrEqual(t.points.last!.frequency, 20_000)
        let m = PlotModel(traces: [t], usableRange: 5...30_000)
        XCTAssertEqual(m.usableRange, 20...20_000)
        XCTAssertGreaterThanOrEqual(m.dbRange.upperBound - m.dbRange.lowerBound, 24)
        XCTAssertEqual(m.dbRange.lowerBound.truncatingRemainder(dividingBy: 5), 0)
    }

    func testDeepNullDoesNotSquashRange() {
        let f = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        var mags = [Double](repeating: 0, count: f.count)
        mags[40] = -90
        let m = PlotModel(traces: [PlotTrace(label: "x", role: .measurement, response: FrequencyResponse(frequencies: f, magnitudeDB: mags))])
        XCTAssertLessThanOrEqual(m.dbRange.upperBound - m.dbRange.lowerBound, 70)
    }

    func testResponsePlotAlignsTargetToMeasurement() {
        let f = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        let raw = FrequencyResponse(frequencies: f, magnitudeDB: f.map { _ in 75 })
        let target = FrequencyResponse(frequencies: f, magnitudeDB: f.map { _ in -3 })
        let m = PlotModel.response(raw: raw, target: target, predicted: raw)
        XCTAssertEqual(m.traces.map(\.role), [.measurement, .target, .predicted])
        for t in m.traces { XCTAssertEqual(t.points[10].db, 0, accuracy: 1e-6) }
    }

    func testFormatting() {
        XCTAssertEqual(Fmt.hz(62.5), "62.5 Hz")
        XCTAssertEqual(Fmt.hz(1000), "1 kHz")
        XCTAssertEqual(Fmt.hz(20_000), "20 kHz")
        XCTAssertEqual(Fmt.db(-12), "−12.0 dB")
        XCTAssertEqual(Fmt.dbfs(-40), "−40 dBFS")
        XCTAssertEqual(Fmt.axisHz(2000), "2k")
    }

    func testSettingsDecodeIsTolerant() throws {
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"engineEnabled": true, "future": 1, "sweepDuration": "bad"}"#.utf8))
        XCTAssertTrue(s.engineEnabled)
        XCTAssertEqual(s.sweepDuration, 6)
        XCTAssertFalse(s.introAcknowledged)
    }

    func testLaunchFlagsAndPaths() {
        XCTAssertTrue(AppLaunchFlags.from(environment: ["MP_APP_SAFE_MODE": "1"]).safeMode)
        XCTAssertFalse(AppLaunchFlags.from(environment: ["MP_APP_SAFE_MODE": "0"]).safeMode)
        XCTAssertFalse(AppLaunchFlags.from(environment: [:]).allowLoginItemRegistration)
        let p = AppPaths.live(environment: ["MP_APP_SUPPORT_DIR": "/tmp/x"])
        XCTAssertEqual(p.support.path, "/tmp/x")
        XCTAssertEqual(p.autoEqCache.path, "/tmp/x/AutoEqCache")
        XCTAssertEqual(p.targets.lastPathComponent, "Targets")
    }

    func testBuiltInTargetsOutsideAppBundle() {
        let (targets, problem) = BuiltInTargets.load()
        XCTAssertNil(problem)
        XCTAssertEqual(targets.map(\.id), ["flat", "room.harman-style", "room.bk-1974", "cinema.x-curve",
                                           "headphone.harman-oe-2018", "headphone.harman-ie-2019"])
    }
}
