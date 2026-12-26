import Foundation
import RTAudio
import RTCore
import RTCurves
import RTFit
import RTMeasure
import RTProfile
import XCTest
@testable import RTAppKit

/// A room with one speaker per output channel, each with its own gain, distance (delay), polarity and response. The
/// mic hears the sum of the driven speakers; the loopback input records the signal only while the loopback output plays.
final class SubRoomRunner: MeasurementAudioRunning, @unchecked Sendable {
    struct Speaker {
        var gainDB = 14.0
        var delaySamples = 96
        var inverted = false
        var filters: [PEQFilter] = []
    }

    private let lock = NSLock()
    private var _speakers: [Int: Speaker] = [0: Speaker(), 1: Speaker(), 2: Speaker()]
    private var _requests: [PlayRecordRequest] = []
    /// Output channels whose sweep overloads the mic input.
    var clipping: Set<Int> = []
    let loopbackOutput = 3

    var requests: [PlayRecordRequest] { lock.withLock { _requests } }
    func set(_ channel: Int, _ body: (inout Speaker) -> Void) { lock.withLock { body(&_speakers[channel, default: Speaker()]) } }

    func playRecord(_ r: PlayRecordRequest, signal: [Float]) async throws -> RecordedTake {
        let speakers: [Int: Speaker] = lock.withLock { _requests.append(r); return _speakers }
        let ceiling = Float(pow(10, r.maxOutputGainDB / 20))
        let peak = signal.reduce(Float(0)) { max($0, abs($1)) }
        let scale: Float = peak > ceiling ? ceiling / peak : 1
        let n = signal.count + Int(r.tailSeconds * r.sampleRate)
        let dry = signal.map { $0 * scale } + [Float](repeating: 0, count: n - signal.count)
        var mic = [Float](repeating: 0, count: n)
        for c in r.outputChannels {
            guard let s = speakers[c] else { continue }
            var y = [dry]
            BiquadProcessor(channelCount: 1, filters: s.filters, preampDB: s.gainDB, sampleRate: r.sampleRate).process(&y)
            let sign: Float = s.inverted ? -1 : 1
            for i in s.delaySamples..<n { mic[i] += sign * y[0][i - s.delaySamples] }
        }
        var rng = SeededRandom(seed: UInt64(n))
        let a = Float(pow(10, -90.0 / 20))
        for i in 0..<n { mic[i] += a * Float(rng.nextGaussian()) }
        if !clipping.isDisjoint(with: r.outputChannels) { mic = mic.map { min(1, max(-1, $0 * 1000)) } }
        var rows = [mic]
        if r.inputChannels.count > 1 {
            rows.append(r.outputChannels.contains(loopbackOutput) ? dry : (0..<n).map { _ in a * Float(rng.nextGaussian()) })
        }
        return RecordedTake(recording: rows, sampleRate: r.sampleRate, appliedGainDB: Double(20 * log10(scale)))
    }
}

/// SB10: the wizard's Subwoofer step — setup checks, the sub's own sweep, alignment against the corrected mains, the
/// saved bass management.
@MainActor
final class SB10WizardSubwooferTests: XCTestCase {
    /// Left on output 1, right on 2, sub on 3, loopback output 4 → input 2; mic on input 1.
    func makeWizard(_ h: Harness, room: SubRoomRunner = SubRoomRunner()) async -> (MeasurementWizardModel, SubRoomRunner) {
        var env = h.environment
        env.audio = room
        let app = AppModel(environment: env)
        await app.launch()
        let w = app.makeWizard()
        w.outputUID = Devices.virtualLoop.uid
        w.inputUID = Devices.virtualLoop.uid
        w.inputChannel = 0
        w.loopbackChannel = 1
        w.calibrationMode = .leftRight
        w.leftSpeakerChannel = 0
        w.rightSpeakerChannel = 1
        w.loopbackOutputChannel = 3
        w.subwooferChannel = 2
        w.targetID = TargetCurve.flat.id
        w.sweepDuration = 3
        return (w, room)
    }

    /// Level check, the main speakers' sweeps and the fit; leaves the wizard on the Subwoofer step.
    func measureMains(_ w: MeasurementWizardModel, file: StaticString = #filePath, line: UInt = #line) async {
        await w.playLevelCheck()
        await w.measureNextPosition()
        await w.runFit()
        w.goTo(.subwoofer)
        XCTAssertNil(w.error, "\(String(describing: w.error))", file: file, line: line)
        XCTAssertEqual(w.step, .subwoofer, file: file, line: line)
    }

    func testAFartherSubDelaysTheMainsAndIsSavedWithTheProfile() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (w, room) = await makeWizard(h)
        room.set(2) { $0.delaySamples = 96 + 72 }   // 1.5 ms farther than the mains
        await measureMains(w)
        XCTAssertNil(w.subwooferTimingNote)
        XCTAssertNil(w.subwooferSetup)
        XCTAssertNil(w.subwooferBassManagement, "nothing to save before the sub is measured")

        await w.measureSubwoofer()
        XCTAssertNil(w.error, "\(String(describing: w.error))")
        XCTAssertEqual(room.requests.last?.outputChannels, [2, 3], "the sub alone, plus the loopback output")
        XCTAssertEqual(room.requests.last?.maxOutputGainDB, w.levelDBFS, "through the same level guard as every sweep")
        let s = try XCTUnwrap(w.subwooferSetup)
        let a = try XCTUnwrap(s.alignment)
        XCTAssertEqual(s.mainsDelayMS, 1.5, accuracy: 0.05)
        XCTAssertEqual(s.subDelayMS, 0)
        XCTAssertFalse(s.inverted)
        XCTAssertLessThan(a.lossDB, 0.2)
        XCTAssertEqual(s.levelDB, 6, accuracy: 0.5, "one sub against two main speakers playing the same bass")
        XCTAssertNil(s.levelOnlyReason)
        XCTAssertLessThanOrEqual(s.eq.filters.count, WizardSubwoofer.maxEQFilters)
        let plot = try XCTUnwrap(w.subwooferPlot)
        XCTAssertEqual(plot.traces.map(\.label), ["Main speakers", "Subwoofer", "Target", "Together (predicted)"])

        w.saveProfile()
        XCTAssertEqual(w.step, .save)
        let p = try XCTUnwrap(w.savedProfile)
        let bm = try XCTUnwrap(p.bassManagement)
        XCTAssertEqual(bm.crossover, Crossover(frequency: 80, slope: .lr4))
        XCTAssertTrue(bm.highPassMains)
        XCTAssertEqual(bm.subwoofers.count, 1)
        XCTAssertEqual(bm.subwoofers[0].outputChannel, 2)
        XCTAssertEqual(bm.subwoofers[0].levelDB, s.levelDB)
        XCTAssertEqual(bm.subwoofers[0].delayMS, 0)
        XCTAssertFalse(bm.subwoofers[0].inverted)
        XCTAssertEqual(p.alignment.left.delayMS, s.mainsDelayMS, accuracy: 1e-9)
        XCTAssertEqual(p.alignment.right.delayMS, s.mainsDelayMS, accuracy: 1e-9)
        XCTAssertTrue(p.notes.contains("Subwoofer: Sub on output 3"), p.notes)
    }

    func testANearerInvertedSubIsDelayedAndFlipped() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (w, room) = await makeWizard(h)
        room.set(2) { $0.delaySamples = 96 - 48; $0.inverted = true }   // 1 ms nearer, wired backwards
        await measureMains(w)
        await w.measureSubwoofer()
        let s = try XCTUnwrap(w.subwooferSetup)
        XCTAssertEqual(s.subDelayMS, 1.0, accuracy: 0.05)
        XCTAssertEqual(s.mainsDelayMS, 0)
        XCTAssertTrue(s.inverted)
        w.saveProfile()
        let sub = try XCTUnwrap(w.savedProfile?.bassManagement?.subwoofers.first)
        XCTAssertEqual(sub.delayMS, s.subDelayMS)
        XCTAssertTrue(sub.inverted)
        XCTAssertEqual(w.savedProfile?.alignment.left.delayMS, 0)
    }

    func testWithoutALoopbackOnlyTheLevelIsSet() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (w, room) = await makeWizard(h)
        w.loopbackChannel = nil
        w.loopbackOutputChannel = nil
        room.set(2) { $0.delaySamples = 96 + 72; $0.gainDB = 11 }   // 3 dB quieter than each main speaker
        XCTAssertNotNil(w.subwooferTimingNote)
        await measureMains(w)
        await w.measureSubwoofer()
        XCTAssertEqual(room.requests.last?.outputChannels, [2])
        let s = try XCTUnwrap(w.subwooferSetup)
        XCTAssertTrue(s.isLevelOnly)
        XCTAssertNotNil(s.levelOnlyReason)
        XCTAssertEqual(s.levelDB, 9, accuracy: 0.5)
        XCTAssertNil(s.predictedSum)
        XCTAssertEqual(w.subwooferPlot?.traces.map(\.label), ["Main speakers", "Subwoofer", "Target"])
        w.saveProfile()
        let p = try XCTUnwrap(w.savedProfile)
        let sub = try XCTUnwrap(p.bassManagement?.subwoofers.first)
        XCTAssertEqual(sub.delayMS, 0)
        XCTAssertFalse(sub.inverted)
        XCTAssertEqual(p.alignment.left.delayMS, 0)
    }

    func testTheSubIsMatchedToTheCorrectedMainsAndGetsItsOwnEQ() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (w, room) = await makeWizard(h)
        // A broad hump just above the crossover that the mains' fit cuts, and a room mode on the sub.
        let mainsRoom = [PEQFilter(kind: .peaking, frequency: 120, gainDB: 6, q: 1.5)]
        let subRoom = [PEQFilter(kind: .peaking, frequency: 50, gainDB: 9, q: 4)]
        for c in [0, 1] { room.set(c) { $0.filters = mainsRoom } }
        room.set(2) { $0.filters = subRoom }
        await measureMains(w)
        let st = try XCTUnwrap(w.stereoFit)
        XCTAssertFalse(st.left.filters.isEmpty)
        await w.measureSubwoofer()
        let s = try XCTUnwrap(w.subwooferSetup)
        let fit = try XCTUnwrap(s.eqFit)
        XCTAssertTrue(fit.filters.contains { abs($0.frequency - 50) < 5 && $0.gainDB < -4 }, "\(fit.filters)")
        XCTAssertLessThanOrEqual(fit.bandMax, 160.5, "the sub's EQ stops an octave above the crossover")
        // What plays: two mains (+6 dB) through their EQ over the octave above the crossover, against the sub through
        // its EQ and level over the octave below it (flat target, so the two should meet).
        func mean(_ filters: [PEQFilter], preampDB: Double, _ band: ClosedRange<Double>) -> Double {
            let g = FrequencyGrid.logSpaced(fmin: band.lowerBound, fmax: band.upperBound, pointsPerOctave: 24)
            return FilterCascade.response(filters: filters, preampDB: preampDB, frequencies: g, sampleRate: 48_000).magnitudeDB.reduce(0, +) / Double(g.count)
        }
        let mainsPlays = 6 + mean(mainsRoom + st.left.filters, preampDB: st.leftPreampDB, 80...160)
        let subPlays = mean(subRoom + s.eq.filters, preampDB: s.eq.preampDB, 40...80) + s.levelDB
        XCTAssertEqual(subPlays, mainsPlays, accuracy: 0.75)
        XCTAssertEqual(w.subwooferBassManagement?.subwoofers.first?.eq, s.eq)

        w.subwooferEQEnabled = false
        await w.refreshSubwoofer()
        let plain = try XCTUnwrap(w.subwooferSetup)
        XCTAssertNil(plain.eqFit)
        XCTAssertEqual(plain.eq, EQSettings())
    }

    func testAClippingSubIsRefusedAndTheProfileCanBeSavedWithoutIt() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (w, room) = await makeWizard(h)
        await measureMains(w)
        room.clipping = [2]
        await w.measureSubwoofer()
        XCTAssertNil(w.subwooferSetup)
        XCTAssertTrue(w.subwooferProblem?.contains("clipped") == true, "\(String(describing: w.subwooferProblem))")
        w.saveProfile()
        let p = try XCTUnwrap(w.savedProfile)
        XCTAssertNil(p.bassManagement)
        XCTAssertTrue(p.alignment.isNeutral)

        room.clipping = []
        await w.measureSubwoofer()
        XCTAssertNil(w.subwooferProblem)
        XCTAssertNotNil(w.subwooferSetup)
        XCTAssertNil(w.savedProfile, "save again to keep the sub")
    }

    func testCrossoverChangesRealignAndANewMeasurementOfTheMainsDropsTheSub() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (w, room) = await makeWizard(h)
        room.set(2) { $0.delaySamples = 96 + 72 }
        await measureMains(w)
        await w.measureSubwoofer()
        w.saveProfile()
        XCTAssertNotNil(w.savedProfile)

        w.crossoverFrequency = 1_000
        XCTAssertEqual(w.crossoverFrequency, 250, "clamped to the crossover range")
        w.crossoverFrequency = 120
        w.crossoverSlope = .lr2
        XCTAssertNil(w.savedProfile, "the saved profile no longer matches")
        await w.refreshSubwoofer()
        let filtered = try XCTUnwrap(w.subwooferSetup)
        XCTAssertEqual(filtered.mainsDelayMS, 1.5, accuracy: 0.1, "ideal speakers: still the distance difference")
        XCTAssertTrue(filtered.inverted, "LR2 branches are half a cycle apart")

        w.highPassMains = false
        await w.refreshSubwoofer()
        let s = try XCTUnwrap(w.subwooferSetup)
        // Full-range mains also wait for the sub's low-pass: an LR2 at 120 Hz lags by 1.5 to 2.5 ms (phase delay)
        // within an octave of the crossover.
        XCTAssertEqual(s.mainsDelayMS, 1.5 + 1.86, accuracy: 0.1, "the distance difference plus the low-pass's lag")
        XCTAssertFalse(s.inverted)
        XCTAssertLessThan(try XCTUnwrap(s.alignment).lossDB, 0.1)
        XCTAssertEqual(w.subwooferBassManagement?.crossover, Crossover(frequency: 120, slope: .lr2))
        XCTAssertEqual(w.subwooferBassManagement?.highPassMains, false)

        await w.redoPosition(1)
        XCTAssertNil(w.subwooferMeasurement)
        XCTAssertNil(w.subwooferSetup)
        XCTAssertNil(w.fit)
    }

    /// Holds back the subwoofer computation per crossover frequency until the test releases it.
    private actor ComputeGate {
        private var open: Set<Double> = []
        private var waiting: [Double: [CheckedContinuation<Void, Never>]] = [:]
        func wait(_ f: Double) async {
            if open.contains(f) { return }
            await withCheckedContinuation { waiting[f, default: []].append($0) }
        }
        func release(_ f: Double) {
            open.insert(f)
            waiting.removeValue(forKey: f)?.forEach { $0.resume() }
        }
    }

    func testAnAwaitedRefreshWaitsForTheNewestSettingsAndSavingIsRefusedUntilThen() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (w, room) = await makeWizard(h)
        room.set(2) { $0.delaySamples = 96 + 72 }
        await measureMains(w)
        await w.measureSubwoofer()
        XCTAssertFalse(w.isRefreshingSubwoofer)

        // Each result's level says which crossover it was worked out for.
        let gate = ComputeGate(), base = try XCTUnwrap(w.subwooferSetup)
        w.subwooferCompute = { i in
            await gate.wait(i.crossover.frequency)
            var s = base
            s.levelDB = -i.crossover.frequency / 10
            return .setup(s)
        }
        w.crossoverFrequency = 100
        let first = try XCTUnwrap(w.subwooferRefresh)
        var returned = false
        let awaited = Task { await w.refreshSubwoofer(); returned = true }
        while w.subwooferRefresh == first { await Task.yield() }   // the awaited refresh has started, also for 100 Hz
        let second = try XCTUnwrap(w.subwooferRefresh)
        w.crossoverFrequency = 120   // supersedes the refresh being awaited

        await gate.release(100)
        await first.value
        await second.value
        for _ in 0..<100 { await Task.yield() }
        XCTAssertFalse(returned, "the newest settings' result isn't there yet")
        XCTAssertEqual(w.subwooferSetup?.levelDB, base.levelDB, "superseded results are dropped")
        XCTAssertTrue(w.isRefreshingSubwoofer)
        w.saveProfile()
        XCTAssertNil(w.savedProfile, "the 80 Hz delay and EQ must not be saved with a 120 Hz crossover")
        XCTAssertNotNil(w.error)

        await gate.release(120)
        await awaited.value
        XCTAssertFalse(w.isRefreshingSubwoofer)
        XCTAssertEqual(w.subwooferSetup?.levelDB, -12)
        w.saveProfile()
        XCTAssertNil(w.error)
        let bm = try XCTUnwrap(w.savedProfile?.bassManagement)
        XCTAssertEqual(bm.crossover.frequency, 120)
        XCTAssertEqual(bm.subwoofers.first?.levelDB, -12)
    }

    func testSetupChecksAndTheStepOnlyExistsWithASubwoofer() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (w, _) = await makeWizard(h)
        typealias Step = MeasurementWizardModel.Step
        XCTAssertTrue(w.setupProblems.isEmpty, "\(w.setupProblems)")
        XCTAssertEqual(w.steps, [.setup, .levelCheck, .measure, .result, .fit, .subwoofer, .save, .verify])
        XCTAssertEqual(w.subwooferSweepChannels, [2, 3])

        w.subwooferChannel = 1
        XCTAssertTrue(w.setupProblems.contains { $0.message.contains("different output from the main speakers") })
        w.subwooferChannel = 3
        XCTAssertTrue(w.setupProblems.contains { $0.message.contains("loopback output must differ from the subwoofer") })
        w.subwooferChannel = 8
        XCTAssertTrue(w.setupProblems.contains { $0.message.contains("Subwoofer output 9 doesn't exist") })

        // Together mode: the loopback output plays with the ticked channels only when there is a sub to time.
        w.calibrationMode = .together
        w.outputChannels = [0, 1]
        w.subwooferChannel = 2
        XCTAssertTrue(w.setupProblems.isEmpty, "\(w.setupProblems)")
        XCTAssertEqual(w.sweepPasses, [[0, 1, 3]])
        w.subwooferChannel = 0
        XCTAssertFalse(w.setupProblems.isEmpty)
        w.subwooferChannel = nil
        XCTAssertEqual(w.sweepPasses, [[0, 1]])
        XCTAssertNil(w.subwooferSweepChannels)
        XCTAssertFalse(w.steps.contains(.subwoofer))

        // Without a sub the run goes from Fit straight to Save, and Back skips the step.
        w.loopbackChannel = nil   // nothing drives the loopback output now
        await w.playLevelCheck()
        await w.measureNextPosition()
        await w.runFit()
        w.goTo(.subwoofer)
        XCTAssertEqual(w.step, .fit, "no Subwoofer step without a subwoofer")
        w.error = nil
        await w.measureSubwoofer()
        XCTAssertNil(w.subwooferMeasurement)
        w.error = nil
        w.saveProfile()
        XCTAssertEqual(w.step, .save)
        XCTAssertNil(w.savedProfile?.bassManagement)
        w.back()
        XCTAssertEqual(w.step, .fit)
    }

    func testBackFromSaveReturnsToTheSubwooferStep() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (w, _) = await makeWizard(h)
        await measureMains(w)
        await w.measureSubwoofer()
        w.saveProfile()
        w.back()
        XCTAssertEqual(w.step, .subwoofer)
        w.back()
        XCTAssertEqual(w.step, .fit)
    }
}
