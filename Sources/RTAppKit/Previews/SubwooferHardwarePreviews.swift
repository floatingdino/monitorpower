import CoreGraphics
import Foundation
import RTCore
import RTMeasure
import SwiftUI

/// Preview room for the Sub setup step (SB11): main speakers that give out below 70 Hz and a subwoofer on the same
/// outputs, each switchable, the sub with its own low-pass, volume and phase switch.
final class PreviewSharedSubRunner: MeasurementAudioRunning, @unchecked Sendable {
    struct State {
        var mainsOn = true, subOn = true
        /// nil = fully open.
        var lowPassHz: Double?
        var gainDB = 0.0
        var inverted = false
    }
    private let lock = NSLock()
    private var _state = State()
    var state: State { get { lock.withLock { _state } } set { lock.withLock { _state = newValue } } }

    func playRecord(_ r: PlayRecordRequest, signal: [Float]) async throws -> RecordedTake {
        let s = state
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
        if s.mainsOn {
            add([PEQFilter(kind: .highPass, frequency: 70, gainDB: 0, q: 0.7), PEQFilter(kind: .peaking, frequency: 140, gainDB: -5, q: 3),
                 PEQFilter(kind: .peaking, frequency: 2_500, gainDB: 2.5, q: 1.2)], gainDB: -14, delay: 60, sign: 1)
        }
        if s.subOn {
            let lp = s.lowPassHz.map { Crossover(frequency: $0, slope: .lr4).lowPassFilters } ?? []
            add([PEQFilter(kind: .highPass, frequency: 26, gainDB: 0, q: 0.7), PEQFilter(kind: .peaking, frequency: 42, gainDB: 5, q: 4)] + lp,
                gainDB: -7 + s.gainDB, delay: 150, sign: s.inverted ? -1 : 1)
        }
        var seed: UInt64 = 0x5B11
        for i in 0..<n {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            mic[i] += Float(Double(seed >> 11) / Double(1 << 53) * 2 - 1) * 0.0002
        }
        var rows = [mic]
        if r.inputChannels.count > 1 { rows.append(dry) }
        return RecordedTake(recording: rows, sampleRate: r.sampleRate, appliedGainDB: Double(20 * log10(scale)))
    }
}

/// Offscreen renders of the Sub setup step, called from `PreviewRenderer.renderAll`.
@MainActor
enum SubwooferHardwarePreviews {
    static func render(root: URL, save: (String, AnyView, CGSize, Bool) -> Void) async -> [String] {
        var problems: [String] = []
        var (env, _) = AppEnvironment.preview(root: root.appendingPathComponent("SubwooferHardwarePreviews", isDirectory: true))
        let room = PreviewSharedSubRunner()
        env.audio = room
        let app = AppModel(environment: env)
        app.settings.update { $0.introAcknowledged = true; $0.setupAssistantSeen = true }
        await app.launch()
        let w = app.makeWizard()
        w.outputUID = PreviewDevices.interface.uid
        w.inputUID = PreviewDevices.interface.uid
        w.inputChannel = 1
        w.loopbackChannel = 0
        w.outputChannels = [1, 2]
        w.loopbackOutputChannel = 0
        w.subwooferConnection = .mainOutputs
        w.physicalOutputConfirmed = true
        w.sweepDuration = 3
        save("wizard-subhw-1-setup", AnyView(WizardView(wizard: w)), CGSize(width: 700, height: 1500), false)
        w.goTo(.levelCheck)
        for _ in 0..<5 { w.raiseCeiling() }
        for _ in 0..<9 { w.raiseLevel() }
        await w.playLevelCheck()
        w.goTo(.subwooferSetup)
        save("wizard-subhw-3-start", AnyView(WizardView(wizard: w)), CGSize(width: 700, height: 760), false)
        room.state = .init(mainsOn: true, subOn: false)
        await w.measureHardwareMains()
        room.state = .init(mainsOn: false, subOn: true)
        await w.measureHardwareSubwoofer()
        guard let advice = w.hardwareAdvice else { return ["wizard sub setup: no advice (\(w.hardwareProblem ?? w.error?.message ?? "?"))"] }
        save("wizard-subhw-3-advice", AnyView(WizardView(wizard: w)), CGSize(width: 700, height: 1150), false)
        // The low-pass dial a little high and the volume not turned down far enough.
        room.state = .init(lowPassHz: min(200, advice.setting.lowPassHz + 35), gainDB: advice.setting.gainDB + 4, inverted: advice.setting.inverted)
        await w.checkHardwareSettings()
        if w.hardwareCheck?.matches != false { problems.append("wizard sub setup: a mis-set sub was not noticed") }
        save("wizard-subhw-3-check-off", AnyView(WizardView(wizard: w)), CGSize(width: 700, height: 1250), false)
        room.state = .init(lowPassHz: advice.setting.lowPassHz, gainDB: advice.setting.gainDB, inverted: advice.setting.inverted)
        await w.checkHardwareSettings()
        if w.hardwareCheck?.matches != true { problems.append("wizard sub setup: the advised setting did not check out (\(w.hardwareCheck?.instructions ?? []))") }
        save("wizard-subhw-3-check-ok", AnyView(WizardView(wizard: w)), CGSize(width: 700, height: 1250), false)
        if let e = w.error { problems.append("wizard sub setup: \(e.title): \(e.message)") }
        return problems
    }
}
