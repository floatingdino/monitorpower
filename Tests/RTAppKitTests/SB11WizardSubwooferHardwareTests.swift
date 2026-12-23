import Foundation
import RTAudio
import RTCore
import RTCurves
import RTFit
import RTMeasure
import RTProfile
import XCTest
@testable import RTAppKit

/// Main speakers and a subwoofer on the same outputs, each switchable; the sub has its own low-pass (24 dB/oct),
/// volume and phase switch, and stands 1 ms farther away.
final class SharedSubRoomRunner: MeasurementAudioRunning, @unchecked Sendable {
    struct State {
        var mainsOn = true, subOn = true
        var lowPassHz: Double?
        var gainDB = 0.0
        var inverted = false
    }
    private let lock = NSLock()
    private var _state = State()
    private var _requests: [PlayRecordRequest] = []
    var state: State { get { lock.withLock { _state } } set { lock.withLock { _state = newValue } } }
    var requests: [PlayRecordRequest] { lock.withLock { _requests } }

    func playRecord(_ r: PlayRecordRequest, signal: [Float]) async throws -> RecordedTake {
        let s: State = lock.withLock { _requests.append(r); return _state }
        let ceiling = Float(pow(10, r.maxOutputGainDB / 20))
        let peak = signal.reduce(Float(0)) { max($0, abs($1)) }
        let scale: Float = peak > ceiling ? ceiling / peak : 1
        let n = signal.count + Int(r.tailSeconds * r.sampleRate)
        let dry = signal.map { $0 * scale } + [Float](repeating: 0, count: n - signal.count)
        var mic = [Float](repeating: 0, count: n)
        func add(_ filters: [PEQFilter], gainDB: Double, delay: Int, sign: Float) {
            var y = [dry]
            BiquadProcessor(channelCount: 1, filters: filters, preampDB: gainDB, sampleRate: r.sampleRate).process(&y)
            for i in delay..<n { mic[i] += sign * y[0][i - delay] }
        }
        if s.mainsOn { add([PEQFilter(kind: .highPass, frequency: 70, gainDB: 0, q: 0.7071)], gainDB: 20, delay: 96, sign: 1) }
        if s.subOn {
            let lp = s.lowPassHz.map { Crossover(frequency: $0, slope: .lr4).lowPassFilters } ?? []
            add([PEQFilter(kind: .highPass, frequency: 25, gainDB: 0, q: 0.7071)] + lp, gainDB: 26 + s.gainDB, delay: 144, sign: s.inverted ? -1 : 1)
        }
        var rng = SeededRandom(seed: UInt64(n))
        let a = Float(pow(10, -90.0 / 20))
        for i in 0..<n { mic[i] += a * Float(rng.nextGaussian()) }
        var rows = [mic]
        if r.inputChannels.count > 1 { rows.append(dry) }
        return RecordedTake(recording: rows, sampleRate: r.sampleRate, appliedGainDB: Double(20 * log10(scale)))
    }
}

/// SB11: the wizard's Sub setup step for a subwoofer on the main speakers' outputs.
@MainActor
final class SB11WizardSubwooferHardwareTests: XCTestCase {
    func makeWizard(_ h: Harness, loopback: Bool = true) async -> (MeasurementWizardModel, SharedSubRoomRunner) {
        let room = SharedSubRoomRunner()
        var env = h.environment
        env.audio = room
        let app = AppModel(environment: env)
        await app.launch()
        let w = app.makeWizard()
        w.outputUID = Devices.virtualLoop.uid
        w.inputUID = Devices.virtualLoop.uid
        w.inputChannel = 0
        w.calibrationMode = .leftRight
        w.leftSpeakerChannel = 0
        w.rightSpeakerChannel = 1
        if loopback { w.loopbackChannel = 1; w.loopbackOutputChannel = 3 }
        w.subwooferConnection = .mainOutputs
        w.targetID = TargetCurve.flat.id
        w.sweepDuration = 3
        return (w, room)
    }

    func measureBoth(_ w: MeasurementWizardModel, _ room: SharedSubRoomRunner) async {
        await w.playLevelCheck()
        w.goTo(.subwooferSetup)
        room.state = .init(mainsOn: true, subOn: false)
        await w.measureHardwareMains()
        room.state = .init(mainsOn: false, subOn: true)
        await w.measureHardwareSubwoofer()
    }

    func testAdviceCheckAndTheRestOfTheRun() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (w, room) = await makeWizard(h)
        XCTAssertEqual(w.steps, [.setup, .levelCheck, .subwooferSetup, .measure, .result, .fit, .save, .verify])
        w.goTo(.subwooferSetup)
        XCTAssertEqual(w.step, .setup, "not before the level check")
        w.error = nil
        w.goTo(.levelCheck)

        await measureBoth(w, room)
        XCTAssertEqual(w.step, .subwooferSetup)
        XCTAssertNil(w.error, "\(String(describing: w.error))")
        XCTAssertNil(w.hardwareProblem)
        XCTAssertEqual(room.requests.last?.outputChannels, [0, 1, 3], "the main outputs and the loopback output")
        let a = try XCTUnwrap(w.hardwareAdvice)
        XCTAssertTrue(a.polarityKnown)
        XCTAssertLessThan(a.setting.gainDB, 0, "the sub is 6 dB louder than the mains")
        XCTAssertLessThan(a.errorDB, a.currentErrorDB - 1)
        XCTAssertEqual(w.hardwareAdviceLines.count, 3)
        XCTAssertEqual(w.hardwarePlot?.traces.map(\.label), ["Main speakers", "Subwoofer (as advised)", "Target", "Together (predicted)"])

        // Controls off the advice: the check says which way to turn each.
        room.state = .init(lowPassHz: a.setting.lowPassHz + 40, gainDB: a.setting.gainDB + 4, inverted: !a.setting.inverted)
        await w.checkHardwareSettings()
        var c = try XCTUnwrap(w.hardwareCheck)
        XCTAssertFalse(c.matches)
        XCTAssertEqual(c.gainOffDB, 4, accuracy: 1)
        XCTAssertEqual(c.lowPassOffHz, 40, accuracy: 10)
        XCTAssertTrue(c.polarityWrong)
        XCTAssertTrue(c.instructions.contains { $0.contains("volume down") }, "\(c.instructions)")
        XCTAssertTrue(c.instructions.contains { $0.contains("low-pass down") }, "\(c.instructions)")
        XCTAssertTrue(c.instructions.contains { $0.contains("phase switch") }, "\(c.instructions)")

        // As advised: the check agrees and the measured sum is what was predicted.
        room.state = .init(lowPassHz: a.setting.lowPassHz, gainDB: a.setting.gainDB, inverted: a.setting.inverted)
        await w.checkHardwareSettings()
        c = try XCTUnwrap(w.hardwareCheck)
        XCTAssertTrue(c.matches, "\(c.instructions)")
        XCTAssertEqual(c.errorDB, a.errorDB, accuracy: 0.5)
        XCTAssertEqual(w.hardwarePlot?.traces.last?.label, "Together (measured)")

        // The usual run follows on the finished system; nothing is added to the profile but a note.
        await w.measureNextPosition()
        await w.runFit()
        w.saveProfile()
        XCTAssertNil(w.error, "\(String(describing: w.error))")
        let p = try XCTUnwrap(w.savedProfile)
        XCTAssertNil(p.bassManagement)
        XCTAssertTrue(p.notes.contains("Subwoofer on the main outputs"), p.notes)
        XCTAssertTrue(p.notes.contains("the check sweep agreed"), p.notes)
        XCTAssertNotNil(w.hardwareAdvice, "kept while the positions are measured")
        for _ in 0..<4 { w.back() }
        XCTAssertEqual(w.step, .subwooferSetup)
    }

    func testWithoutALoopbackThePhaseSwitchIsLeftToTheListener() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (w, room) = await makeWizard(h, loopback: false)
        await measureBoth(w, room)
        XCTAssertEqual(room.requests.last?.outputChannels, [0, 1])
        let a = try XCTUnwrap(w.hardwareAdvice)
        XCTAssertFalse(a.polarityKnown)
        XCTAssertTrue(w.hardwareAdviceLines.last?.contains("try 0° and 180°") == true)
        room.state = .init(lowPassHz: a.setting.lowPassHz, gainDB: a.setting.gainDB + 5)
        await w.checkHardwareSettings()
        let c = try XCTUnwrap(w.hardwareCheck)
        XCTAssertFalse(c.polarityWrong)
        XCTAssertTrue(c.instructions.contains { $0.contains("volume down") } || c.reading.residualDB > WizardHardwareCheck.maxResidualDB, "\(c.instructions)")
    }

    func testTheConnectionPickerAndWhatASlopeChangeDoes() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (w, room) = await makeWizard(h)
        XCTAssertEqual(w.subwooferConnection, .mainOutputs)
        XCTAssertNil(w.subwooferChannel)
        w.subwooferConnection = .ownOutput
        XCTAssertEqual(w.subwooferChannel, 2, "the first output that is neither a main speaker nor the loopback")
        XCTAssertFalse(w.hasSharedSubwoofer)
        XCTAssertTrue(w.steps.contains(.subwoofer) && !w.steps.contains(.subwooferSetup))
        w.subwooferConnection = .none
        XCTAssertNil(w.subwooferChannel)
        XCTAssertFalse(w.steps.contains(.subwoofer) || w.steps.contains(.subwooferSetup))
        w.subwooferChannel = 2
        w.subwooferConnection = .mainOutputs
        XCTAssertNil(w.subwooferChannel, "one or the other")
        XCTAssertTrue(w.setupProblems.isEmpty, "\(w.setupProblems)")

        await measureBoth(w, room)
        let lr4 = try XCTUnwrap(w.hardwareAdvice)
        room.state = .init(lowPassHz: lr4.setting.lowPassHz, gainDB: lr4.setting.gainDB, inverted: lr4.setting.inverted)
        await w.checkHardwareSettings()
        XCTAssertNotNil(w.hardwareCheck)
        w.subwooferLowPassSlope = .bw2
        XCTAssertNil(w.hardwareCheck, "the check belonged to the old advice")
        XCTAssertNotEqual(w.hardwareAdvice, lr4)
        w.subwooferConnection = .none
        XCTAssertNil(w.hardwareAdvice)
        XCTAssertNil(w.hardwareMains)
    }
}
