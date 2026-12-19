import Foundation
import MPCore
import MPCurves
import MPSim

/// Extra scenarios used only by the conformance suite.
enum ConformanceScenarios {
    /// A 5" two-way nearfield monitor (like the user's): ported, 4th-order roll-off at 70 Hz
    /// (≈ −10 dB at 50 Hz, little output below ~60 Hz), a small port bump at 110 Hz, crossover dip,
    /// on a desk in the small room. The room's 43/57 Hz modes sit inside the roll-off.
    static let smallMonitorRoom: SimScenario = {
        var s = SimScenario.bookshelfSmallRoom.system
        s.loudspeaker = Loudspeaker(
            lowFrequencyRollOff: RollOff(frequency: 70, order: 4),
            highFrequencyRollOff: RollOff(frequency: 22_000, order: 2),
            resonances: [
                PEQFilter(kind: .peaking, frequency: 110, gainDB: 1.5, q: 1.2),
                PEQFilter(kind: .peaking, frequency: 2_600, gainDB: -2, q: 2.5),
                PEQFilter(kind: .peaking, frequency: 5_000, gainDB: 1.5, q: 3),
            ],
            sensitivityDB: -4)
        s.seed = 0x5_1A11
        return SimScenario(name: "smallMonitorRoom",
                           summary: "5\" monitor (70 Hz 4th-order roll-off) on a desk in the small room",
                           kind: .room, system: s)
    }()

    /// Speaker scenarios fitted with the `.room` preset (noisy / clipping go through the gate).
    static var speakerScenarios: [SimScenario] {
        SimScenario.all.filter { $0.kind != .headphone }
    }

    static var headphoneScenarios: [SimScenario] {
        SimScenario.all.filter { $0.kind == .headphone }
    }

    static let roomTargets: [TargetCurve] = [.flat, .harmanInRoom, .bk1974]
    static let headphoneTargets: [TargetCurve] = [.monitorPowerOverEar, .flat]
}
