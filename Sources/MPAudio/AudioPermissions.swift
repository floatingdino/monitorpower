import AVFoundation
import Foundation

/// Read-only TCC status checks. Nothing here requests, grants or waits for a permission.
///
/// TCC attributes a CLI binary's requests to its *responsible process* (the app that launched the terminal
/// session: Terminal, iTerm, VS Code, the Claude app…), so these report that app's grant when run from a CLI,
/// and the bundle's own grant when run inside a signed `.app`.
public enum AudioPermissions {
    /// Coarse permission state.
    public enum Status: String, Sendable {
        case authorized, denied, notDetermined, restricted, unknown
    }

    /// Microphone permission (needed to receive non-silent input from *any* input device, including virtual ones).
    /// Uses the public `AVCaptureDevice.authorizationStatus(for: .audio)`.
    public static func microphone() -> Status {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .authorized
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        @unknown default: return .unknown
        }
    }

    /// "System Audio Recording Only" permission (TCC service `kTCCServiceAudioCapture`), needed for process taps
    /// to deliver non-silent audio. There is no public query API; this calls the private
    /// `TCCAccessPreflight` (read-only, never prompts) via `dlsym` and returns `.unknown` if unavailable.
    /// Intended for diagnostics only — don't ship logic that depends on it.
    public static func systemAudioCapture() -> Status {
        preflight("kTCCServiceAudioCapture")
    }

    static func preflight(_ service: String) -> Status {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY),
              let sym = dlsym(handle, "TCCAccessPreflight") else { return .unknown }
        typealias Fn = @convention(c) (CFString, CFDictionary?) -> Int32
        let fn = unsafeBitCast(sym, to: Fn.self)
        // Observed values: 0 = granted, 1 = denied, 2 = not determined (no record yet).
        switch fn(service as CFString, nil) {
        case 0: return .authorized
        case 1: return .denied
        case 2: return .notDetermined
        default: return .unknown
        }
    }
}
