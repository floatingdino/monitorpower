import Foundation
import MPAudio
import MPCurves
import MPEngine
import MPHost
import MPMeasure
import MPProfile

/// What the user can do about an error. The UI shows `label` as a button.
public enum RecoveryAction: Equatable, Sendable {
    case openSystemAudioRecordingSettings
    case openMicrophoneSettings
    case openSoundSettings
    case retryEngine
    case measureAgain
    case reloadHeadphoneIndex

    public var label: String {
        switch self {
        case .openSystemAudioRecordingSettings: return "Open Privacy Settings"
        case .openMicrophoneSettings: return "Open Microphone Settings"
        case .openSoundSettings: return "Open Sound Settings"
        case .retryEngine: return "Try Again"
        case .measureAgain: return "Measure Again"
        case .reloadHeadphoneIndex: return "Retry"
        }
    }

    /// System Settings deep links (best effort: Apple doesn't document these anchors).
    public var settingsURL: URL? {
        switch self {
        case .openSystemAudioRecordingSettings:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")
        case .openMicrophoneSettings:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case .openSoundSettings:
            return URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")
        default: return nil
        }
    }
}

/// An error as shown to the user: short title, one or two sentences, optional recovery action.
public struct UserFacingError: Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var title: String
    public var message: String
    public var recovery: RecoveryAction?

    public init(title: String, message: String, recovery: RecoveryAction? = nil) {
        self.title = title; self.message = message; self.recovery = recovery
    }

    public static func == (a: UserFacingError, b: UserFacingError) -> Bool {
        a.title == b.title && a.message == b.message && a.recovery == b.recovery
    }
}

/// Maps library errors to `UserFacingError`. Unknown errors fall back to their localized description.
public enum ErrorMapper {
    public static func map(_ error: Error, context: String? = nil) -> UserFacingError {
        let title = context ?? "Something went wrong"
        switch error {
        case let e as EngineFailure: return map(e)
        case let e as CorrectionEngineError: return map(EngineFailure(e))
        case let e as WizardRefusal:
            let rec: RecoveryAction?
            switch e {
            case .microphonePermissionDenied: rec = .openMicrophoneSettings
            case .measurementUnusable, .inputClipping: rec = .measureAgain
            default: rec = nil
            }
            return UserFacingError(title: context ?? "Can't continue yet", message: e.message, recovery: rec)
        case let e as MicCalibrationRefusal:
            if case .wizard(let w) = e { return map(w, context: context) }
            let rec: RecoveryAction? = { if case .measurementUnusable = e { return .measureAgain }; return nil }()
            return UserFacingError(title: context ?? "Can't continue yet", message: e.message, recovery: rec)
        case let e as MPAudioError: return map(e, title: context ?? "Audio problem")
        case let e as MeasurementError:
            let msg: String
            switch e {
            case .recordingTooShort: msg = "The recording was shorter than the sweep. The device may have stalled; try again."
            case .emptyInput: msg = "Nothing was recorded. Check the input device and channel."
            case .incompatibleResponses, .missingPhase: msg = "The measurements could not be averaged (different settings). Measure all positions again."
            @unknown default: msg = "\(e)"
            }
            return UserFacingError(title: context ?? "Measurement failed", message: msg, recovery: .measureAgain)
        case let e as AutoEqError:
            let rec: RecoveryAction? = e.isConnectivityProblem ? .reloadHeadphoneIndex : nil
            let msg: String
            switch e {
            case .network: msg = "Can't reach GitHub right now. Check your internet connection and try again."
            case .rateLimited: msg = "GitHub's download limit for this hour is used up. Try again later; already downloaded results still work."
            case .noCachedIndex: msg = "You're offline and the headphone list hasn't been downloaded yet. Connect to the internet once."
            case .notFound: msg = "That result is no longer available at this AutoEq version."
            default: msg = e.errorDescription ?? "\(e)"
            }
            return UserFacingError(title: context ?? "Headphone library", message: msg, recovery: rec)
        case let e as ProfileCodecError:
            return UserFacingError(title: context ?? "Can't import this file", message: e.errorDescription ?? "\(e)")
        case let e as ResponseFileParseError:
            return UserFacingError(title: context ?? "Can't read this file", message: e.description)
        case let e as ProfileStoreError:
            return UserFacingError(title: context ?? "Profile problem", message: e.errorDescription ?? "\(e)")
        case let e as TargetRegistryError:
            return UserFacingError(title: context ?? "Target problem", message: e.errorDescription ?? "\(e)")
        case let e as AppFileError:
            return UserFacingError(title: context ?? "File problem", message: e.message)
        case let e as Sidetone.SidetoneError:
            switch e {
            case .noOutput: return UserFacingError(title: context ?? "Sidetone", message: "There is no output device.")
            case .noInput: return UserFacingError(title: context ?? "Sidetone", message: "There is no microphone (input device).")
            case let .refused(r): return UserFacingError(title: context ?? "Sidetone refused", message: "\(r). Sidetone only plays to headphones.")
            case let .needsConfirmation(r): return UserFacingError(title: context ?? "Sidetone", message: r)
            }
        case let e as PassthroughError:
            let rec: RecoveryAction? = { if case .noAudioCycles = e { return .openMicrophoneSettings }; return nil }()
            return UserFacingError(title: context ?? "Audio routing problem", message: e.description, recovery: rec)
        case let e as PluginHostError:
            return UserFacingError(title: context ?? "Plug-in problem", message: e.description)
        default:
            return UserFacingError(title: title, message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    public static func map(_ e: EngineFailure) -> UserFacingError {
        switch e {
        case .permissionMissing:
            return UserFacingError(
                title: "Allow System Audio Recording",
                message: "MonitorPower needs “System Audio Recording” to correct what your Mac plays. Turn on MonitorPower in System Settings → Privacy & Security → Screen & System Audio Recording, then try again. Your audio keeps playing normally meanwhile.",
                recovery: .openSystemAudioRecordingSettings)
        case .noAudioCycles:
            return UserFacingError(title: "Correction didn't start",
                                   message: "The audio tap started but no audio arrived. Check System Audio Recording permission, then try again.",
                                   recovery: .retryEngine)
        case .noOutputDevice:
            return UserFacingError(title: "No output device",
                                   message: "There is no default output. Correction resumes when one is selected.",
                                   recovery: .openSoundSettings)
        case .outputNotFound:
            return UserFacingError(title: "Output disconnected",
                                   message: "The output device went away. Correction resumes when it (or another default output) is back.")
        case let .unsupportedOutput(name, reason) where reason == CorrectionEngine.virtualOutputRefusalReason:
            return virtualOutputSelected(name: name)
        case let .unsupportedOutput(name, reason):
            return UserFacingError(title: "Can't correct \(name)",
                                   message: "This output type isn't supported (\(reason)). Multi-output and aggregate devices can't be corrected; pick the real device as output.",
                                   recovery: .openSoundSettings)
        case let .outputHogged(name):
            return UserFacingError(title: "\(name) is in exclusive use",
                                   message: "Another app has taken exclusive control of this output (hog mode). Quit it or turn off its exclusive mode, then try again.",
                                   recovery: .retryEngine)
        case .safeMode:
            return UserFacingError(title: "Safe mode",
                                   message: "Safe mode is on (MP_APP_SAFE_MODE=1): the correction engine is disabled.")
        case let .other(s):
            return UserFacingError(title: "Correction stopped", message: s, recovery: .retryEngine)
        }
    }

    /// The default output is the driver's "MonitorPower Output" (T23): correction refuses to run into it.
    public static func virtualOutputSelected(name: String) -> UserFacingError {
        UserFacingError(title: "Pick your real output",
                        message: "“\(name)” is MonitorPower's own virtual output. The fallback path that would process audio sent to it is not built yet, so correction can't run there and you may hear nothing. Select your audio interface or speakers in System Settings → Sound, and correction starts by itself.",
                        recovery: .openSoundSettings)
    }

    static func map(_ e: MPAudioError, title: String) -> UserFacingError {
        switch e {
        case .deviceNotFound:
            return UserFacingError(title: title, message: "The selected audio device is not connected anymore.")
        case .physicalOutputNotAllowed:
            return UserFacingError(title: title, message: "Playing on a real output needs your confirmation first.")
        case let .sampleRateMismatch(_, nominal, requested):
            return UserFacingError(title: title, message: "Device rate \(Int(nominal)) Hz differs from \(Int(requested)) Hz. Set both devices to the same rate in Audio MIDI Setup.")
        case .invalidChannel(_, let ch, let n):
            return UserFacingError(title: title, message: "Channel \(ch + 1) doesn't exist on this device (it has \(n)).")
        case .timeout:
            return UserFacingError(title: title, message: "The audio device didn't respond in time. It may be busy or asleep; try again.", recovery: .measureAgain)
        default:
            return UserFacingError(title: title, message: e.description)
        }
    }
}

/// App-level file errors with plain messages.
public struct AppFileError: Error, Equatable, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
}
