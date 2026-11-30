import Foundation
import MPCore
import MPCurves
import MPMeasure
import MPProfile
import XCTest
@testable import MPAppKit

/// A room whose response depends on where the mic is: two "positions" alternating every two noise segments per
/// speaker, so the moving-mic average is their power average. Silence (the pre-roll) records only noise.
final class MovingRoomRunner: MeasurementAudioRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [[Int]: Int] = [:]
    /// Noise segments recorded at position A / B, per output-channel set.
    private(set) var positionCounts: [[Int]: (a: Int, b: Int)] = [:]
    private(set) var requests: [PlayRecordRequest] = []
    private(set) var peaks: [Float] = []
    /// Called after each recorded call (on the runner's thread), e.g. to press Stop part-way.
    var onCall: (@Sendable (Int) -> Void)?
    var noiseDBFS = -90.0
    var clip = false

    static let positionA = [PEQFilter(kind: .peaking, frequency: 200, gainDB: 6, q: 1)]
    static let positionB = [PEQFilter(kind: .peaking, frequency: 200, gainDB: -6, q: 1)]
    /// The right speaker (output channel 1) is 3 dB quieter.
    static func gainDB(_ outputs: [Int]) -> Double { outputs.contains(1) && !outputs.contains(0) ? -13 : -10 }

    /// The exact spatial average (power, weighted by the segments recorded at each position), dB, at `f`.
    func truth(at f: Double, outputs: [Int], fs: Double = 48_000) -> Double {
        let a = Self.positionA.reduce(1.0) { $0 * Biquad(filter: $1, sampleRate: fs).response(at: f, sampleRate: fs).magnitude }
        let b = Self.positionB.reduce(1.0) { $0 * Biquad(filter: $1, sampleRate: fs).response(at: f, sampleRate: fs).magnitude }
        let c: (a: Int, b: Int) = lock.withLock { positionCounts[outputs] } ?? (a: 1, b: 1)
        let na = Double(c.a), nb = Double(c.b)
        let pa: Double = na * a * a
        let pb: Double = nb * b * b
        let power: Double = (pa + pb) / (na + nb)
        return Self.gainDB(outputs) + 10 * log10(power)
    }

    var callCount: Int { lock.withLock { requests.count } }

    func playRecord(_ r: PlayRecordRequest, signal: [Float]) async throws -> RecordedTake {
        // Noise segments: non-silent, no tail (the level check's burst has a tail and is not counted).
        let noise = r.tailSeconds == 0 && !signal.allSatisfy { $0 == 0 }
        let (index, n): (Int, Int) = lock.withLock {
            requests.append(r)
            peaks.append(signal.reduce(Float(0)) { max($0, abs($1)) })
            let i = counts[r.outputChannels, default: 0]
            if noise {
                counts[r.outputChannels] = i + 1
                var c = positionCounts[r.outputChannels] ?? (0, 0)
                if (i / 2) % 2 == 0 { c.a += 1 } else { c.b += 1 }
                positionCounts[r.outputChannels] = c
            }
            return (requests.count, i)
        }
        let ceiling = Float(pow(10, r.maxOutputGainDB / 20))
        let peak = signal.reduce(Float(0)) { max($0, abs($1)) }
        let scale: Float = peak > ceiling ? ceiling / peak : 1
        let len = signal.count + Int(r.tailSeconds * r.sampleRate)
        var x = [signal.map { $0 * scale } + [Float](repeating: 0, count: len - signal.count)]
        let filters = (n / 2) % 2 == 0 ? Self.positionA : Self.positionB
        BiquadProcessor(channelCount: 1, filters: filters, preampDB: Self.gainDB(r.outputChannels), sampleRate: r.sampleRate).process(&x)
        var mic = [Float](repeating: 0, count: 48) + x[0].prefix(len - 48)
        var rng = SeededRandom(seed: UInt64(index))
        let a = Float(pow(10, noiseDBFS / 20) / 2.0.squareRoot())
        for i in 0..<len { mic[i] += a * Float(rng.nextGaussian()) }
        if clip { mic = mic.map { min(1, max(-1, $0 * 1000)) } }   // input gain far too high
        var rows = [mic]
        if r.inputChannels.count > 1 { rows.append(signal.map { $0 * scale } + [Float](repeating: 0, count: len - signal.count)) }
        onCall?(index)
        return RecordedTake(recording: rows, sampleRate: r.sampleRate, appliedGainDB: Double(20 * log10(scale)))
    }
}

/// T38: the wizard's moving-mic mode — mode switch, capture, progress, stop/redo, calibration, level limits,
/// result feeding fit/save, left/right.
@MainActor
final class T38MovingMicWizardTests: XCTestCase {
    func makeWizard(_ h: Harness, runner: MovingRoomRunner) async -> (AppModel, MeasurementWizardModel) {
        var env = h.environment
        env.audio = runner
        let app = AppModel(environment: env)
        await app.launch()
        let w = app.makeWizard()
        w.outputUID = Devices.virtualLoop.uid
        w.outputChannels = [0]
        w.inputUID = Devices.virtualLoop.uid
        w.inputChannel = 2
        w.targetID = TargetCurve.flat.id
        w.measureMethod = .movingMic
        w.movingMicSeconds = 20
        return (app, w)
    }

    private func level(at f: Double, _ r: FrequencyResponse?) -> Double {
        guard let r, let i = r.frequencies.indices.min(by: { abs(r.frequencies[$0] - f) < abs(r.frequencies[$1] - f) }) else { return .nan }
        return r.magnitudeDB[i]
    }

    func testCaptureAveragesPositionsAndFeedsFitAndSave() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let runner = MovingRoomRunner()
        let (app, w) = await makeWizard(h, runner: runner)
        XCTAssertTrue(w.estimatedTimeText.contains("pink noise"), w.estimatedTimeText)
        await w.playLevelCheck()
        XCTAssertNil(w.error)
        let checked = w.levelDBFS
        w.goTo(.measure)
        XCTAssertEqual(w.step, .measure)
        XCTAssertEqual(w.movingMicProgress, 0)
        XCTAssertNotNil(w.movingMicPlan)
        let plan = try XCTUnwrap(w.movingMicPlan)
        XCTAssertGreaterThanOrEqual(plan.secondsPerPass, 20)

        await w.startMovingMic()
        XCTAssertNil(w.error, "\(String(describing: w.error))")
        XCTAssertFalse(w.movingMicRunning)
        XCTAssertEqual(w.movingMicProgress, 1)
        XCTAssertEqual(w.movingMicRemainingSeconds, 0)
        XCTAssertEqual(runner.callCount, 1 + 1 + plan.segmentsPerPass, "level check + pre-roll + segments")
        // Every noise segment peaks at the checked level and never above it; the pre-roll is silent.
        let peaks = runner.peaks.dropFirst()
        XCTAssertEqual(peaks.first, 0)
        for p in peaks.dropFirst() { XCTAssertLessThanOrEqual(Double(p), pow(10, checked / 20) + 1e-7) }
        XCTAssertTrue(runner.requests.dropFirst().allSatisfy { $0.maxOutputGainDB <= checked && $0.maxOutputGainDB <= AudioSafety.hardMaxDBFS })
        XCTAssertTrue(runner.requests.dropFirst().allSatisfy { $0.tailSeconds == 0 && $0.outputChannels == [0] })

        let o = try XCTUnwrap(w.outcome)
        XCTAssertNotNil(o.movingMic)
        XCTAssertNil(o.sweep)
        XCTAssertTrue(o.isUsable, o.refusalReason ?? "")
        XCTAssertNil(o.response.phaseDeg, "magnitude only")
        XCTAssertTrue(o.details.contains { $0.contains("Moving-mic average") }, o.details.joined(separator: "\n"))
        // The average of the two positions (±6 dB at 200 Hz average to ≈ +1.3 dB re the base gain).
        for f in [100.0, 200, 400, 1000, 5000] {
            XCTAssertEqual(level(at: f, o.response), runner.truth(at: f, outputs: [0]), accuracy: 0.3, "at \(f) Hz")
        }
        XCTAssertEqual(w.takes.count, 1)
        XCTAssertNotNil(w.movingMicPlot)
        XCTAssertNil(w.suggestedSweep, "no sweep advice for a moving-mic capture")

        w.continueToResult()
        XCTAssertEqual(w.step, .result)
        await w.runFit()
        XCTAssertNotNil(w.fit)
        XCTAssertEqual(w.step, .fit)
        w.profileName = "Moving"
        w.saveProfile()
        XCTAssertNil(w.error)
        let saved = try XCTUnwrap(w.savedProfile)
        XCTAssertEqual(saved.measurements.first?.method, .movingMic)
        XCTAssertTrue(saved.measurements.first?.label.hasPrefix("Moving-mic average") == true)
        XCTAssertTrue(saved.notes.contains("Magnitude only"))
        XCTAssertEqual(app.profiles.first { $0.id == saved.id }?.measurements.first?.method, .movingMic, "persisted")
    }

    func testSweepSnapshotsRecordTheSweepMethod() async throws {
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -90, roomMode: nil)); defer { h.cleanup() }
        let app = await h.makeApp()
        let w = app.makeWizard()
        w.outputUID = Devices.virtualLoop.uid; w.outputChannels = [0]
        w.inputUID = Devices.virtualLoop.uid; w.inputChannel = 0
        w.targetID = TargetCurve.flat.id; w.sweepDuration = 3
        await w.playLevelCheck()
        await w.measureNextPosition()
        await w.runFit()
        w.saveProfile()
        XCTAssertEqual(w.savedProfile?.measurements.first?.method, .sweep)
    }

    func testMicCalibrationIsApplied() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let runner = MovingRoomRunner()
        let (_, w) = await makeWizard(h, runner: runner)
        let calURL = h.root.appendingPathComponent("mic.txt")
        try "20 0\n1000 0\n4000 3\n20000 3\n".write(to: calURL, atomically: true, encoding: .utf8)
        w.importMicCal(from: calURL)
        XCTAssertNotNil(w.micCalID)
        await w.playLevelCheck()
        await w.startMovingMic()
        let m = try XCTUnwrap(w.completed.first)
        let lift = level(at: 8000, m.uncalibrated) - level(at: 8000, m.response)
        XCTAssertEqual(lift, 3, accuracy: 0.05, "the mic's +3 dB above 4 kHz is subtracted, as for sweeps")
        XCTAssertEqual(level(at: 500, m.uncalibrated) - level(at: 500, m.response), 0, accuracy: 0.05)
    }

    func testLevelLimitsAndRefusalsMatchSweeps() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let runner = MovingRoomRunner()
        let (_, w) = await makeWizard(h, runner: runner)
        // Nothing plays before the level check.
        await w.startMovingMic()
        XCTAssertNotNil(w.error)
        XCTAssertEqual(runner.callCount, 0)
        // A physical output needs the confirmation, as for sweeps.
        w.outputUID = Devices.speakers.uid
        w.inputUID = Devices.speakers.uid
        w.inputChannel = 0
        XCTAssertTrue(w.setupProblems.contains { if case .physicalOutputNotConfirmed = $0 { return true }; return false })
        await w.startMovingMic()
        XCTAssertEqual(runner.callCount, 0)
        // Changing the level after the check makes it stale: refused again.
        w.outputUID = Devices.virtualLoop.uid
        w.inputUID = Devices.virtualLoop.uid
        w.inputChannel = 2
        await w.playLevelCheck()
        w.raiseCeiling(); w.raiseLevel()
        await w.startMovingMic()
        XCTAssertEqual(runner.callCount, 1, "only the level check played")
        // Safe mode refuses outright.
        let h2 = try Harness(safeMode: true); defer { h2.cleanup() }
        let r2 = MovingRoomRunner()
        let (_, w2) = await makeWizard(h2, runner: r2)
        await w2.startMovingMic()
        XCTAssertEqual(r2.callCount, 0)
        XCTAssertNotNil(w2.error)
        // The plan's noise never exceeds the level, and the live runner refuses anything above −6 dBFS.
        let plan = MovingMicPlan(sampleRate: 48_000, levelDBFS: -40, seconds: 20)
        XCTAssertLessThanOrEqual(Double(plan.noise.cycle.reduce(Float(0)) { max($0, abs($1)) }), pow(10, -40.0 / 20) + 1e-9)
        let req = PlayRecordRequest(outputUID: "x", outputChannels: [0], inputUID: "x", inputChannels: [0], sampleRate: 48_000,
                                    maxOutputGainDB: -3, allowPhysicalOutput: false, tailSeconds: 0)
        do { _ = try await LiveAudioRunner().playRecord(req, signal: [0]); XCTFail("must refuse") } catch {
            XCTAssertEqual(error as? WizardRefusal, .levelAboveHardMaximum)
        }
    }

    func testStopEarlyAndRedo() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let runner = MovingRoomRunner()
        let (_, w) = await makeWizard(h, runner: runner)
        await w.playLevelCheck()
        // Press Stop as soon as the 6th call (level, pre-roll, 4 segments) has been recorded.
        runner.onCall = { [weak w] i in if i == 6 { Task { @MainActor in w?.stopMovingMic() } } }
        await w.startMovingMic()
        XCTAssertNil(w.error, "\(String(describing: w.error))")
        let calls = runner.callCount
        XCTAssertLessThan(calls, 2 + w.movingMicPlan!.segmentsPerPass, "stopped early")
        XCTAssertNotNil(w.outcome, "what was captured is used")
        XCTAssertLessThan(w.movingMicResults.first?.frameCount ?? 0, 2 * w.movingMicPlan!.segmentsPerPass)

        // Redo replaces it with a full capture.
        runner.onCall = nil
        await w.redoMovingMic()
        XCTAssertEqual(w.movingMicResults.first?.frameCount, 2 * w.movingMicPlan!.segmentsPerPass)
        XCTAssertEqual(w.takes.count, 1)

        // Stopping before any noise segment keeps nothing and says why.
        let preRollCall = runner.callCount + 1
        runner.onCall = { [weak w] i in if i == preRollCall { Task { @MainActor in w?.stopMovingMic() } } }
        await w.redoMovingMic()
        XCTAssertNotNil(w.error)
        XCTAssertNil(w.outcome)
        XCTAssertTrue(w.takes.isEmpty)
    }

    func testModeSwitchDiscardsAndMeasureAgainClears() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let runner = MovingRoomRunner()
        let (_, w) = await makeWizard(h, runner: runner)
        await w.playLevelCheck()
        await w.measureNextPosition()   // in moving-mic mode this starts the capture
        XCTAssertNotNil(w.outcome?.movingMic)
        w.measureMethod = .positions
        XCTAssertNil(w.outcome)
        XCTAssertTrue(w.takes.isEmpty)
        XCTAssertTrue(w.movingMicResults.isEmpty)
        XCTAssertFalse(w.isMovingMic)
        w.measureMethod = .movingMic
        await w.startMovingMic()
        XCTAssertNotNil(w.outcome)
        w.measureAgain()
        XCTAssertTrue(w.movingMicResults.isEmpty)
        XCTAssertTrue(w.movingMicLive.isEmpty)
        XCTAssertEqual(w.step, .levelCheck)
    }

    func testProgressAdvancesDuringTheCapture() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let runner = MovingRoomRunner()
        let (_, w) = await makeWizard(h, runner: runner)
        await w.playLevelCheck()
        final class Box: @unchecked Sendable { var seen: [(Double, Double, Int)] = [] }
        let box = Box()
        runner.onCall = { [weak w] _ in
            Task { @MainActor in if let w { box.seen.append((w.movingMicProgress, w.movingMicRemainingSeconds, w.movingMicLive.count)) } }
        }
        await w.startMovingMic()
        await waitUntil { box.seen.count >= 10 }
        let seen = box.seen
        let progress = seen.map(\.0)
        XCTAssertTrue(zip(progress, progress.dropFirst()).allSatisfy { $0 <= $1 + 1e-9 }, "monotonic: \(progress)")
        XCTAssertTrue(seen.dropFirst(3).allSatisfy { $0.2 == 1 }, "live spectrum after the first segments")
        XCTAssertTrue(seen.contains { $0.1 > 0 })
    }

    func testLeftRightAlternatesSpeakersAndFitsBoth() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let runner = MovingRoomRunner()
        let (_, w) = await makeWizard(h, runner: runner)
        w.calibrationMode = .leftRight
        w.leftSpeakerChannel = 0
        w.rightSpeakerChannel = 1
        w.loopbackOutputChannel = 3
        w.loopbackChannel = 3
        await w.playLevelCheck()
        await w.startMovingMic()
        XCTAssertNil(w.error, "\(String(describing: w.error))")
        let segs = runner.requests.dropFirst(2).map(\.outputChannels)
        XCTAssertEqual(Array(segs.prefix(4)), [[0, 3], [1, 3], [0, 3], [1, 3]], "speakers alternate")
        XCTAssertEqual(w.movingMicResults.map(\.reference), [.loopback, .loopback])
        let l = try XCTUnwrap(w.outcome), r = try XCTUnwrap(w.rightOutcome)
        XCTAssertNotNil(r.movingMic)
        XCTAssertEqual(level(at: 1000, l.response) - level(at: 1000, r.response), 3, accuracy: 0.2, "right speaker 3 dB quieter")
        XCTAssertEqual(w.movingMicPlot?.traces.map(\.label), ["Left speaker", "Right speaker", "Target"])
        await w.runFit()
        XCTAssertNotNil(w.stereoFit)
        w.saveProfile()
        XCTAssertEqual(w.savedProfile?.measurements.map(\.method), [.movingMic, .movingMic])
    }

    /// Coordinator request (T48 × wizard): a custom target's correction limit narrows the wizard's fit band, while
    /// the profile's stored fit recipe keeps the full band (a retarget applies the limit of its own target).
    func testTargetCorrectionLimitNarrowsTheFitButNotTheRecipe() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let runner = MovingRoomRunner()
        let (app, w) = await makeWizard(h, runner: runner)
        var t = EditableTarget(nodes: [TargetNode(frequency: 20, levelDB: 0), TargetNode(frequency: 20_000, levelDB: 0)])
        t.correctionLimit = TargetCorrectionLimit(lowHz: 200, highHz: 5_000)
        let curve = try app.targets.saveUserTarget(t, name: "Limited")
        w.targetID = curve.id
        await w.playLevelCheck()
        await w.startMovingMic()
        await w.runFit()
        XCTAssertNil(w.error, "\(String(describing: w.error))")
        let fit = try XCTUnwrap(w.fit)
        XCTAssertGreaterThanOrEqual(fit.band.lowerBound, 200 - 1e-6)
        XCTAssertLessThanOrEqual(fit.band.upperBound, 5_000 + 1e-6)
        let stored = try XCTUnwrap(w.fitSettings)
        XCTAssertLessThan(stored.config.fmin, 200, "unlimited settings kept")
        XCTAssertGreaterThan(stored.config.fmax, 5_000)
        w.saveProfile()
        let recipe = try XCTUnwrap(w.savedProfile?.fitRecipe)
        let fromRecipe = try ProfileRetargeting.settings(for: recipe)
        XCTAssertLessThan(fromRecipe.config.fmin, 200)
        XCTAssertGreaterThan(fromRecipe.config.fmax, 5_000)
    }

    func testClippingCaptureIsUnusable() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let runner = MovingRoomRunner()
        let (_, w) = await makeWizard(h, runner: runner)
        await w.playLevelCheck()
        runner.clip = true
        await w.startMovingMic()
        XCTAssertEqual(w.outcome?.isUsable, false)
        XCTAssertTrue(w.outcome?.refusalReason?.contains("clipped") == true)
        w.goTo(.fit)
        XCTAssertNotEqual(w.step, .fit)
    }
}

/// The Measure step's preview scenes (T34 + T38 moving mic) reach their expected states (no rendering here).
@MainActor
final class T38MovingMicPreviewTests: XCTestCase {
    func testPreviewScenesReachTheirStates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("T38Previews-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var names: [String] = []
        let out = ProcessInfo.processInfo.environment["MP_T38_PREVIEW_DIR"]
        let problems = await MeasureStepPreviews.render(root: root) { name, view, size, dark in
            names.append(name)
            if let out { _ = try? PreviewRenderer.render(view, size: size, dark: dark, to: URL(fileURLWithPath: out).appendingPathComponent(name + ".png")) }
        }
        XCTAssertEqual(problems, [])
        XCTAssertEqual(names, MeasureStepPreviews.names)
    }
}
