import CoreGraphics
import Foundation
import MPCore
import MPMeasure
import SwiftUI

/// Preview room whose bass changes from position to position (as a real room's does), with an optional "mic pointed
/// the wrong way" treble loss, so the Measure step's overlay and consistency check have something to show (T34).
final class PreviewPositionsRunner: MeasurementAudioRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _spot = 1
    private var _tilted = false
    /// Which spot the next sweeps are "measured" at (changes the room modes).
    var spot: Int { get { lock.withLock { _spot } } set { lock.withLock { _spot = newValue } } }
    /// The mic is aimed differently (a 90° capsule pointed at the speakers): −9 dB above ~6 kHz.
    var tilted: Bool { get { lock.withLock { _tilted } } set { lock.withLock { _tilted = newValue } } }

    func playRecord(_ r: PlayRecordRequest, signal: [Float]) async throws -> RecordedTake {
        let (spot, tilted) = lock.withLock { (_spot, _tilted) }
        let secondSpeaker = r.outputChannels.contains(2) && !r.outputChannels.contains(1)
        let ceiling = Float(pow(10, r.maxOutputGainDB / 20))
        let peak = signal.reduce(Float(0)) { max($0, abs($1)) }
        let scale: Float = peak > ceiling ? ceiling / peak : 1
        let n = signal.count + Int(r.tailSeconds * r.sampleRate)
        var x = [signal.map { $0 * scale * (secondSpeaker ? 0.17 : 0.2) } + [Float](repeating: 0, count: n - signal.count)]
        let k = Double(spot - 1)
        var room = [PEQFilter(kind: .peaking, frequency: (secondSpeaker ? 72 : 55) + 7 * sin(k * 1.7), gainDB: 9 - 2.5 * cos(k * 1.3), q: 5),
                    PEQFilter(kind: .peaking, frequency: (secondSpeaker ? 180 : 140) + 25 * sin(k * 2.1), gainDB: -7 + 3 * sin(k), q: 3),
                    PEQFilter(kind: .peaking, frequency: 2_500, gainDB: 2.5, q: 1.2), PEQFilter(kind: .highShelf, frequency: 9_000, gainDB: -3, q: 0.7),
                    PEQFilter(kind: .highPass, frequency: 45, gainDB: 0, q: 0.7)]
        if tilted { room.append(PEQFilter(kind: .highShelf, frequency: 6_000, gainDB: -9, q: 0.7)) }
        BiquadProcessor(channelCount: 1, filters: room, preampDB: 0, sampleRate: r.sampleRate).process(&x)
        var state: UInt64 = 0x1234_5678 &+ UInt64(spot)
        var mic = [Float](repeating: 0, count: 60) + x[0].prefix(n - 60)
        for i in 0..<n {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            mic[i] += Float(Double(state >> 11) / Double(1 << 53) * 2 - 1) * 0.0002
        }
        var rows = [mic]
        if r.inputChannels.count > 1 { rows.append(signal.map { $0 * scale } + [Float](repeating: 0, count: n - signal.count)) }
        return RecordedTake(recording: rows, sampleRate: r.sampleRate, appliedGainDB: Double(20 * log10(scale)))
    }
}

/// Offscreen renders of the guided Measure step (T34), called from `PreviewRenderer.renderAll`.
@MainActor
enum MeasureStepPreviews {
    /// Names of the files written (without extension).
    static let names = ["wizard-3-measure-map", "wizard-3-measure-overlay", "wizard-3-measure-done", "wizard-lr-3-measure"]

    /// Returns problems (empty when every scene reached its expected state).
    static func render(root: URL, save: (String, AnyView, CGSize, Bool) -> Void) async -> [String] {
        var problems: [String] = []
        let dir = root.appendingPathComponent("MeasureStepPreviews", isDirectory: true)   // under the renderer's scratch dir
        var (env, _) = AppEnvironment.preview(root: dir)
        let runner = PreviewPositionsRunner()
        env.audio = runner
        let app = AppModel(environment: env)
        app.settings.update { $0.introAcknowledged = true; $0.setupAssistantSeen = true }
        await app.launch()

        // A 90° calibration file, so the map shows the "point it at the ceiling" reminder.
        let calURL = dir.appendingPathComponent("UMIK-1 7001234_90deg.txt")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? "\"Sens Factor =-1.2dB, SERNO: 7001234\"\n20\t-1.5\n100\t0.1\n1000\t0.0\n8000\t1.8\n20000\t-0.6\n"
            .write(to: calURL, atomically: true, encoding: .utf8)

        func configured(leftRight: Bool) async -> MeasurementWizardModel {
            let w = app.makeWizard()
            w.outputUID = PreviewDevices.interface.uid
            w.inputUID = PreviewDevices.interface.uid
            w.inputChannel = 1
            w.loopbackChannel = 0
            if leftRight {
                w.calibrationMode = .leftRight
                w.loopbackOutputChannel = 0
                w.leftSpeakerChannel = 1
                w.rightSpeakerChannel = 2
            } else {
                w.outputChannels = [1]
            }
            w.physicalOutputConfirmed = true
            w.sweepDuration = 3
            w.importMicCal(from: calURL)
            w.goTo(.levelCheck)
            for _ in 0..<4 { w.raiseCeiling() }
            for _ in 0..<8 { w.raiseLevel() }
            runner.spot = 1; runner.tilted = false
            await w.playLevelCheck()
            return w
        }
        func measure(_ w: MeasurementWizardModel, tilted: Bool = false) async {
            runner.spot = w.nextPosition; runner.tilted = tilted
            await w.measureNextPosition()
            runner.tilted = false
        }
        let size = CGSize(width: 700, height: 1080)

        // 5 positions, nothing measured yet: the map with the centre highlighted.
        let w = await configured(leftRight: false)
        w.positions = 5
        w.goTo(.measure)
        save("wizard-3-measure-map", AnyView(WizardView(wizard: w)), CGSize(width: 700, height: 640), false)
        if w.nextSpot != 1 { problems.append("measure preview: centre not first") }

        // Four positions in; position 3 was measured with the mic aimed differently (flagged).
        await measure(w)
        await measure(w)
        await measure(w, tilted: true)
        await measure(w)
        save("wizard-3-measure-overlay", AnyView(WizardView(wizard: w)), size, false)
        if w.spotState(3) != .flagged { problems.append("measure preview: tilted position 3 not flagged") }

        // Position 3 redone, position 5 measured: all done, ready to continue.
        runner.spot = 3
        await w.redoPosition(3)
        await measure(w)
        save("wizard-3-measure-done", AnyView(WizardView(wizard: w)), size, false)
        if !w.allPositionsDone || w.spotState(3) == .flagged { problems.append("measure preview: redo did not clear the flag") }
        if let e = w.error { problems.append("measure preview: \(e.title): \(e.message)") }

        // Left/right, 3 positions: two measured, the third next.
        let lr = await configured(leftRight: true)
        lr.positions = 3
        await measure(lr)
        await measure(lr)
        save("wizard-lr-3-measure", AnyView(WizardView(wizard: lr)), size, false)
        if lr.takes.count != 2 || lr.rightOutcome == nil { problems.append("measure preview: left/right positions missing") }
        if let e = lr.error { problems.append("measure preview L/R: \(e.title): \(e.message)") }
        return problems
    }
}
