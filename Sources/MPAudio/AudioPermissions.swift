import AVFoundation
import Foundation

/// Read-only TCC status checks. Nothing here requests, grants or waits for a permission.
///
/// Public surface uses public APIs only (`AVCaptureDevice`); the one private-SPI query lives in
/// `PrivateTCCDiagnostics`, gated off in release builds.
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
    /// to deliver non-silent audio.
    ///
    /// There is no public query API. Since T20 this returns `.unknown` unless the private-SPI diagnostics gate
    /// `PrivateTCCDiagnostics.isEnabled` is on (default: on in DEBUG builds, off in release builds), in which
    /// case it forwards to `PrivateTCCDiagnostics.preflightSystemAudioCapture()`. Release code should rely on
    /// the public-API signal instead: `SystemAudioTap.waitForFirstCycle` returning false after `start`
    /// (the HAL never calls the IOProc without the permission).
    public static func systemAudioCapture() -> Status {
        PrivateTCCDiagnostics.isEnabled ? PrivateTCCDiagnostics.preflightSystemAudioCapture() : .unknown
    }

    /// DEBUG / DIAGNOSTICS ONLY: queries TCC through the **private** `TCCAccessPreflight` SPI (via `dlsym`,
    /// read-only, never prompts). Not for shipping logic: the SPI may change or disappear and App Review
    /// rejects it. Kept for development diagnostics of the process-tap permission.
    public enum PrivateTCCDiagnostics {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var _enabled: Bool = {
            #if DEBUG
            return true
            #else
            return false
            #endif
        }()

        /// Whether `AudioPermissions.systemAudioCapture()` may call the private SPI. Default: true in DEBUG
        /// builds, false in release builds.
        public static var isEnabled: Bool {
            get { lock.withLock { _enabled } }
            set { lock.withLock { _enabled = newValue } }
        }

        /// System Audio Recording status from the private `TCCAccessPreflight` (ignores `isEnabled`).
        public static func preflightSystemAudioCapture() -> Status { preflight("kTCCServiceAudioCapture") }

        /// Any TCC service, e.g. `"kTCCServiceMicrophone"` (ignores `isEnabled`). `.unknown` if the SPI is missing.
        public static func preflight(_ service: String) -> Status {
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

    /// Internal alias kept for existing call sites.
    static func preflight(_ service: String) -> Status { PrivateTCCDiagnostics.preflight(service) }
}
