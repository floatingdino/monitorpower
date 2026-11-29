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

        /// Asks TCC to show the System Audio Recording prompt through the **private** `TCCAccessRequest` SPI
        /// (there is no public request API, and starting a process tap did not prompt in the T24 app run).
        /// Blocks up to `timeout` seconds for the user's answer. Returns the granted flag, or nil if the SPI is
        /// missing or the user has not answered in time. Never call from the main thread of a UI app.
        public static func requestSystemAudioCapture(timeout: TimeInterval) -> Bool? {
            guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY),
                  let sym = dlsym(handle, "TCCAccessRequest") else { return nil }
            typealias Fn = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
            let fn = unsafeBitCast(sym, to: Fn.self)
            let sem = DispatchSemaphore(value: 0)
            let answer = NSLock()
            nonisolated(unsafe) var granted: Bool?
            fn("kTCCServiceAudioCapture" as CFString, nil) { ok in
                answer.withLock { granted = ok }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + timeout)
            return answer.withLock { granted }
        }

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
