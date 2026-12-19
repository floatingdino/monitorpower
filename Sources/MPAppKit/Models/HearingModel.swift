import Foundation
import MPCore
import MPEngine
import MPProfile
import Observation

/// Preview of the hearing layer for the setup sheet's plot (HL3): what the filters do, per ear, on a log grid.
public struct HearingPreview: Equatable, Sendable {
    /// Log-spaced frequencies, Hz (1/12 octave, 20 Hz–20 kHz).
    public var frequencies: [Double]
    /// Gain the layer applies to the left channel on headphones (bank + notch), dB.
    public var left: [Double]
    /// Gain the layer applies to the right channel on headphones (bank + notch), dB.
    public var right: [Double]
    /// Gain on both channels on speakers (bank fitted to the ears' power average + notch), dB.
    public var speakers: [Double]
    /// The half-gain rule's target per ear (no notch), dB: what the filters approximate.
    public var targetLeft: [Double]
    public var targetRight: [Double]

    /// Grid every preview uses.
    public static let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 12)

    /// All zero (nothing set up).
    public static let flat: HearingPreview = {
        let z = [Double](repeating: 0, count: grid.count)
        return HearingPreview(frequencies: grid, left: z, right: z, speakers: z, targetLeft: z, targetRight: z)
    }()
}

/// The listener's "My hearing" layer in the app (HL2; docs/hearing-support.md): the settings (persisted in
/// `AppSettings.hearing`), the switch, whether the layer changes the current output, a preview of its gain per ear and
/// a one-line summary. Every change re-installs the resolver's render transform (tone trims, then the hearing layer),
/// which re-applies the running engine's profile live.
///
/// The layer is never stored in a profile and never exported (`ProfileIO` uses `ToneTrimming.effective`, which doesn't
/// include it).
@MainActor
@Observable
public final class HearingModel {
    @ObservationIgnored private let store: SettingsStore
    @ObservationIgnored private let resolver: ProfileResolver
    @ObservationIgnored private var previewCache: (settings: HearingSettings, preview: HearingPreview)?

    /// What is stored (`AppSettings.hearing`; nil = never set up).
    private var stored: HearingSettings?

    /// Owns `resolver`'s render transform from now on: installs tone trims + the stored hearing settings at once.
    public init(settings: SettingsStore, resolver: ProfileResolver) {
        self.store = settings
        self.resolver = resolver
        stored = settings.settings.hearing
        install()
    }

    /// The current settings (`.off` when never set up). Setting persists them and re-applies the layer live.
    public var settings: HearingSettings {
        get { stored ?? .off }
        set {
            // Writing the never-set-up value over "never set up" changes nothing.
            let next: HearingSettings? = (stored == nil && newValue == .off) ? nil : newValue
            guard next != stored else { return }
            stored = next
            store.update { $0.hearing = next }
            install()
        }
    }

    /// The user set something up at some point (an audiogram point or the notch), whatever the switch says.
    public var isSetUp: Bool { settings.hasContent }

    /// The switch ("Hearing adjustment"). Turning it on with nothing set up changes nothing audible.
    public var isEnabled: Bool {
        get { settings.enabled }
        set { settings.enabled = newValue }
    }

    /// Flips the switch. Returns the new state.
    @discardableResult
    public func toggle() -> Bool {
        isEnabled.toggle()
        return isEnabled
    }

    /// Whether the layer changes what `profile` plays (for the popover's "+ hearing" tag): switched on, covers the
    /// profile's kind (headphones, or any kind with "Also apply on speakers"), and builds at least one filter. False
    /// without a profile (an output with no resolved profile has no engine program to attach the layer to).
    public func isActive(for profile: Profile?) -> Bool {
        HearingLayering.changes(profile, hearing: settings)
    }

    /// `profile` as the engine plays it (trims, then the hearing layer when it applies). For predicted-response plots.
    public func rendered(_ profile: Profile) -> Profile {
        HearingLayering.rendered(profile, hearing: settings)
    }

    /// The layer's gain per ear and for speakers on `HearingPreview.grid`, for the current audiogram(s) and notch,
    /// regardless of the switch and of the speakers toggle (the setup sheet shows what it would do). Memoised.
    public var preview: HearingPreview {
        let s = settings
        if let c = previewCache, c.settings == s { return c.preview }
        let p = Self.preview(for: s)
        previewCache = (s, p)
        return p
    }

    /// One line for the Settings row, e.g. "Left/right audiogram · notch 6 kHz"; "Not set up" when there is nothing.
    public var summary: String { Self.summary(for: settings) }

    // MARK: Pure helpers

    /// `preview` for `s` (computed, not memoised).
    public static func preview(for s: HearingSettings) -> HearingPreview {
        let grid = HearingPreview.grid
        guard s.hasContent else { return .flat }
        var on = s
        on.enabled = true
        on.applyToSpeakers = true
        let fs = HearingLayer.defaultSampleRate
        let hp = HearingLayering.filters(for: on, kind: .headphones, sampleRate: fs)
        let sp = HearingLayering.filters(for: on, kind: .speakers, sampleRate: fs)
        func db(_ f: [PEQFilter]) -> [Double] {
            f.isEmpty ? [Double](repeating: 0, count: grid.count)
                : FilterCascade.response(filters: f, frequencies: grid, sampleRate: fs).magnitudeDB
        }
        return HearingPreview(frequencies: grid, left: db(hp.left), right: db(hp.right), speakers: db(sp.left),
                              targetLeft: HearingLayer.gainCurve(s.audiogram(for: .left), frequencies: grid),
                              targetRight: HearingLayer.gainCurve(s.audiogram(for: .right), frequencies: grid))
    }

    /// `summary` for `s`.
    public static func summary(for s: HearingSettings) -> String {
        var parts: [String] = []
        let l = !s.left.isEmpty, r = !s.right.isEmpty
        if s.sameForBothEars {
            if l { parts.append("Audiogram (both ears)") }
        } else if l && r {
            parts.append("Left/right audiogram")
        } else if l {
            parts.append("Left-ear audiogram")
        } else if r {
            parts.append("Right-ear audiogram")
        }
        if let n = s.activeNotch { parts.append("notch \(khzText(n.frequencyHz))") }
        guard !parts.isEmpty else { return "Not set up" }
        if s.applyToSpeakers { parts.append("speakers too") }
        return parts.joined(separator: " · ")
    }

    /// "6 kHz", "4.5 kHz", "1.25 kHz".
    static func khzText(_ hz: Double) -> String {
        let k = hz / 1000
        var t = String(format: "%.2f", k)
        while t.hasSuffix("0") { t.removeLast() }
        if t.hasSuffix(".") { t.removeLast() }
        return "\(t) kHz"
    }

    private func install() {
        ToneTrimming.install(on: resolver, hearing: stored)
    }
}

extension AppModel {
    /// The control surface's "Toggle hearing adjustment" (App Intent, and the hotkey once `HotkeyAction` has the
    /// case): flips the hearing layer's switch. Returns the new state.
    @discardableResult
    public func toggleHearingAdjustment() -> Bool {
        hearing.toggle()
    }
}
