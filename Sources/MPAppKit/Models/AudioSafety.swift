import Foundation

/// Output level rules for everything the app plays (level check, sweeps, verification).
///
/// - Every play is an explicit user action, with the level shown.
/// - The level starts at the ceiling's default (−40 dBFS peak) and the user raises it in
///   ``levelStep`` steps (or ``fineLevelStep`` steps, T23), never above the current ceiling.
/// - The ceiling itself starts at ``defaultCeilingDBFS`` and can only be raised explicitly, in
///   ``ceilingStep`` steps, up to ``hardMaxDBFS`` (−6 dBFS, same limit as `mpcal measure`).
/// - The ceiling is passed to `PlayRecordSession.maxOutputGainDB`, which scales any louder signal down.
public enum AudioSafety {
    public static let defaultCeilingDBFS: Double = -40
    public static let hardMaxDBFS: Double = -6
    public static let ceilingStep: Double = 6
    public static let levelStep: Double = 3
    /// Fine level step (T23), dB: lets the wizard hit any whole dB value such as −12.
    public static let fineLevelStep: Double = 1
    public static let minimumLevelDBFS: Double = -80

    /// Ceiling after one explicit raise.
    public static func raisedCeiling(_ c: Double) -> Double { min(c + ceilingStep, hardMaxDBFS) }
    /// Level after one step up, capped by `ceiling` (and the hard maximum).
    public static func raisedLevel(_ l: Double, ceiling: Double) -> Double { min(l + levelStep, ceiling, hardMaxDBFS) }
    public static func loweredLevel(_ l: Double) -> Double { max(l - levelStep, minimumLevelDBFS) }
    /// Level after one step of `step` dB up, capped by `ceiling` and the hard maximum (step clamped to 0…`levelStep`).
    public static func raisedLevel(_ l: Double, ceiling: Double, step: Double) -> Double {
        min(l + max(0, min(step, levelStep)), ceiling, hardMaxDBFS)
    }
    /// Level after one step of `step` dB down (step clamped to 0…`levelStep`).
    public static func loweredLevel(_ l: Double, step: Double) -> Double {
        max(l - max(0, min(step, levelStep)), minimumLevelDBFS)
    }
    /// The ceiling handed to `PlayRecordSession` for a play at `level`.
    public static func sessionCeiling(level: Double, ceiling: Double) -> Double { min(level, ceiling, hardMaxDBFS) }
}

/// Reasons the wizard refuses to continue or to play. Each has a plain-language message.
public enum WizardRefusal: Error, Equatable, Sendable {
    case noOutputSelected
    case noInputSelected
    case noOutputChannels
    case channelOutOfRange(String)
    case sampleRateMismatch(output: Double, input: Double)
    /// A physical device was selected and the user has not confirmed that sound will come out of it.
    case physicalOutputNotConfirmed(deviceName: String)
    case microphonePermissionDenied
    case levelNotChecked
    case inputClipping
    case noInputSignal
    case levelAboveHardMaximum
    case measurementUnusable(String)
    case noFit
    case safeMode
    case busy

    public var message: String {
        switch self {
        case .noOutputSelected: return "Choose the output device to measure."
        case .noInputSelected: return "Choose the input device the microphone is connected to."
        case .noOutputChannels: return "Choose at least one output channel."
        case .channelOutOfRange(let s): return s
        case let .sampleRateMismatch(o, i):
            return "The output runs at \(Int(o)) Hz and the input at \(Int(i)) Hz. Set both to the same rate in Audio MIDI Setup (MonitorPower never changes device rates)."
        case .physicalOutputNotConfirmed(let n):
            return "\(n) is a real output: sound will come out of it. Turn your amplifier or monitors down, then confirm below."
        case .microphonePermissionDenied:
            return "MonitorPower is not allowed to use the microphone. Allow it in System Settings → Privacy & Security → Microphone."
        case .levelNotChecked: return "Play the test signal at the current level first."
        case .inputClipping: return "The microphone input is clipping. Lower the level or the interface's input gain, then check again."
        case .noInputSignal: return "No signal reached the selected input. Check the microphone cable, phantom power and input channel."
        case .levelAboveHardMaximum: return "Refused: the requested level is above the −6 dBFS safety maximum."
        case .measurementUnusable(let why): return "This measurement can't be used for a correction: \(why)"
        case .noFit: return "Run the fit first."
        case .safeMode: return "Safe mode is on (MP_APP_SAFE_MODE=1): nothing is played or recorded."
        case .busy: return "Please wait for the current step to finish."
        }
    }
}
