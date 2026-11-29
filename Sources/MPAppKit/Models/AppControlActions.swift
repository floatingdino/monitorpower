import Foundation
import MPProfile

/// Why a shortcut / Shortcuts action could not do what was asked.
public enum AppControlError: Error, Equatable, Sendable {
    /// Correction was never turned on: the first-run explanation (and the System Audio Recording prompt) must be
    /// seen in the app first.
    case needsFirstRun
    case safeMode
    /// The engine could not start (message from the app's error mapping).
    case couldNotStart(String)
    /// Bypass only means something while correction runs.
    case correctionOff
    case noOutput
    case noProfiles
    case profileNotFound
    /// The app did not finish launching in time (Shortcuts only).
    case appNotReady

    public var message: String {
        switch self {
        case .needsFirstRun:
            return "Turn correction on once from the MonitorPower menu first (macOS asks for System Audio Recording the first time)."
        case .safeMode: return "MonitorPower is running in safe mode; correction is disabled."
        case .couldNotStart(let m): return "Correction couldn't start: \(m)"
        case .correctionOff: return "Correction is off, so there is nothing to bypass."
        case .noOutput: return "There is no output device."
        case .noProfiles: return "There are no profiles yet."
        case .profileNotFound: return "That profile no longer exists."
        case .appNotReady: return "MonitorPower didn't finish starting. Try again."
        }
    }
}

extension AppControlError: LocalizedError {
    public var errorDescription: String? { message }
}

/// The control surface shared by global hotkeys (T36) and App Intents: small, synchronous where possible, and
/// the same code paths the menu uses (`setEngineEnabled`, `bypass`, `assignToCurrentOutput`).
extension AppModel {
    /// Turns correction on or off. Never shows the first-run explanation or a permission prompt by itself: if
    /// correction was never turned on, this throws `.needsFirstRun`. Returns the resulting state.
    @discardableResult
    public func setCorrection(_ on: Bool) async throws(AppControlError) -> Bool {
        if on {
            if safeMode { throw .safeMode }
            if !settings.settings.introAcknowledged { throw .needsFirstRun }
            if engineEnabled && !engineBusy { return true }
            await setEngineEnabled(true)
            guard engineEnabled else { throw .couldNotStart(error?.message ?? "unknown error") }
            return true
        }
        await setEngineEnabled(false)
        return engineEnabled
    }

    /// Flips correction on/off. Returns the new state.
    @discardableResult
    public func toggleCorrection() async throws(AppControlError) -> Bool {
        try await setCorrection(!engineEnabled)
    }

    /// Flips the A/B bypass of the running correction. Returns the new bypass state.
    @discardableResult
    public func toggleBypassFromControl() throws(AppControlError) -> Bool {
        guard engineStatus.isRunning else { throw .correctionOff }
        bypass.toggle()
        return bypass
    }

    /// Assigns the profile with `id` to the current output (as the menu's picker does). Returns that profile.
    @discardableResult
    public func selectProfileForCurrentOutput(id: UUID) throws(AppControlError) -> Profile {
        guard currentOutput != nil else { throw .noOutput }
        guard let p = profile(id: id) else { throw .profileNotFound }
        assignToCurrentOutput(p.id)
        return p
    }

    /// The profile after the current output's one in `profiles` order (wrapping; the first when none is active).
    public func nextProfile(after id: UUID?) -> Profile? {
        guard !profiles.isEmpty else { return nil }
        guard let id, let i = profiles.firstIndex(where: { $0.id == id }) else { return profiles[0] }
        return profiles[(i + 1) % profiles.count]
    }

    /// Steps the current output to the next profile. Returns the newly assigned profile.
    @discardableResult
    public func selectNextProfile() throws(AppControlError) -> Profile {
        guard currentOutput != nil else { throw .noOutput }
        guard let next = nextProfile(after: activeProfile?.profile?.id) else { throw .noProfiles }
        assignToCurrentOutput(next.id)
        return next
    }

    /// Runs a global-shortcut action. Failures surface as the app's error banner (shown when the menu opens).
    public func perform(_ action: HotkeyAction) async {
        do {
            switch action {
            case .toggleCorrection:
                if !engineEnabled && !settings.settings.introAcknowledged && !safeMode {
                    // Same as the menu switch: queue the first-run explanation instead of prompting from a key press.
                    await setEngineEnabled(true)
                    return
                }
                try await toggleCorrection()
            case .toggleBypass: try toggleBypassFromControl()
            case .nextProfile: try selectNextProfile()
            }
        } catch {
            if case .couldNotStart = error { return } // the engine start already set `self.error`
            self.error = UserFacingError(title: "Shortcut didn't work", message: error.message)
        }
    }
}
