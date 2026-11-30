import AppKit
import Foundation
import MPAudio

// Coverage indicator seam (T42). Read-only: the live probe enumerates HAL process objects and output devices and
// listens for changes. It never starts audio I/O, creates a tap, acquires hog mode or asks for a permission.

/// Source of coverage snapshots for `CoverageModel`. Live: `LiveCoverageProbe`; previews and tests: fakes.
public protocol CoverageProbing: AnyObject, Sendable {
    /// One read of the audio clients and output devices (cheap, read-only; may be called off the main thread).
    func snapshot() -> AudioCoverage.Snapshot
    /// Fires (debounced) when the snapshot may have changed. Finishing the consumer stops listening.
    func changes() -> AsyncStream<Void>
    /// The app's icon, when one can be found.
    @MainActor func appIcon(pid: Int32, bundleID: String) -> NSImage?
}

/// MPAudio's `AudioCoverage.snapshot` + `AudioCoverageMonitor`, with app names from `NSRunningApplication`.
public final class LiveCoverageProbe: CoverageProbing, @unchecked Sendable {
    public init() {}

    public func snapshot() -> AudioCoverage.Snapshot {
        AudioCoverage.snapshot(nameLookup: { pid, _ in NSRunningApplication(processIdentifier: pid)?.localizedName })
    }

    public func changes() -> AsyncStream<Void> {
        // One monitor per subscription; it is released (listeners removed) when the stream finishes.
        AudioCoverageMonitor().changes()
    }

    @MainActor public func appIcon(pid: Int32, bundleID: String) -> NSImage? {
        if let icon = NSRunningApplication(processIdentifier: pid)?.icon { return icon }
        guard !bundleID.isEmpty, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}

/// A fixed snapshot (previews; tests use their own fake). Never touches the HAL.
public final class StaticCoverageProbe: CoverageProbing, @unchecked Sendable {
    public var fixed: AudioCoverage.Snapshot
    public init(_ snapshot: AudioCoverage.Snapshot = .init()) { fixed = snapshot }
    public func snapshot() -> AudioCoverage.Snapshot { fixed }
    public func changes() -> AsyncStream<Void> { AsyncStream { _ in } }
    @MainActor public func appIcon(pid: Int32, bundleID: String) -> NSImage? { nil }
}
