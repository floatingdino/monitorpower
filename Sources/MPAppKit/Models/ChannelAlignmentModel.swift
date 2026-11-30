import Foundation
import MPMeasure
import MPProfile

// T43: per-channel level, delay and polarity from the profile editor, and the wizard's arrival-time prefill. Like the
// tone trims (T35), a change is saved to the profile at once; the store observer makes the resolver re-resolve and the
// engine crossfades (20 ms) to the new program, so the controls apply live without a restart.

extension AppModel {
    /// Level control step, dB.
    public static let channelLevelStep = 0.5
    /// Delay control step, ms (≈ 3.4 mm; the engine rounds to whole samples anyway).
    public static let channelDelayStep = 0.01

    /// Sets the alignment of profile `id` (levels snapped to `channelLevelStep`, delays to `channelDelayStep`) and
    /// saves it. Returns the saved profile, nil when it doesn't exist or saving failed (`error` set).
    @discardableResult
    public func setAlignment(_ alignment: ChannelAlignment, forProfile id: UUID) -> Profile? {
        guard var p = profile(id: id) else { return nil }
        let snapped = Self.snapped(alignment)
        guard snapped != p.alignment else { return p }
        p.alignment = snapped
        do { return try save(p) } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't save the channel alignment")
            return nil
        }
    }

    static func snapped(_ a: ChannelAlignment) -> ChannelAlignment {
        func s(_ t: ChannelTrim) -> ChannelTrim {
            ChannelTrim(levelDB: (t.levelDB / channelLevelStep).rounded() * channelLevelStep,
                        delayMS: (t.delayMS / channelDelayStep).rounded() * channelDelayStep, inverted: t.inverted)
        }
        return ChannelAlignment(left: s(a.left), right: s(a.right))
    }
}

extension ProfileManagerModel {
    /// Alignment of the selected profile.
    public var selectedAlignment: ChannelAlignment { draft?.alignment ?? .none }

    /// Level trim of one channel, dB (saved and applied at once).
    public func setChannelLevel(_ db: Double, for channel: AudioChannel) {
        var a = selectedAlignment; a[channel].levelDB = db; applyAlignment(a)
    }

    /// Delay of one channel, ms.
    public func setChannelDelay(ms: Double, for channel: AudioChannel) {
        var a = selectedAlignment; a[channel].delayMS = ms; applyAlignment(a)
    }

    /// Delay of one channel given as a path-length difference, centimetres.
    public func setChannelDelay(centimetres cm: Double, for channel: AudioChannel) {
        setChannelDelay(ms: ChannelAlignment.delayMS(forCentimetres: cm), for: channel)
    }

    /// Polarity of one channel.
    public func setChannelInverted(_ on: Bool, for channel: AudioChannel) {
        var a = selectedAlignment; a[channel].inverted = on; applyAlignment(a)
    }

    /// Both channels back to neutral.
    public func resetAlignment() { applyAlignment(.none) }

    /// Notes for the selected profile's alignment (headroom offset), nil when there is nothing to say.
    public var alignmentNote: String? {
        let a = selectedAlignment
        guard a.headroomOffsetDB > 0 else { return nil }
        return String(format: "Levels are relative: both channels are lowered by %.1f dB so the louder one keeps its headroom.",
                      a.headroomOffsetDB)
    }
}

/// Wizard prefill (T43): the arrival-time suggestion from a left/right measurement.
public enum WizardAlignmentPrefill {
    /// The suggestion from the measured spots: the centre spot (1) when measured, else the first. Needs both speakers'
    /// arrival times referenced to the loopback (`PositionMeasurement.acousticDelaySamples`); reliable only when both
    /// sweeps passed their quality checks (verdict not `.fail`) and the times are plausible.
    public static func suggestion(takes: [PositionTake]) -> ArrivalAlignment? {
        guard let t = takes.first(where: { $0.spot == 1 }) ?? takes.first, let r = t.right,
              let dl = t.left.acousticDelaySamples, let dr = r.acousticDelaySamples, t.sampleRate > 0 else { return nil }
        let trusted = t.left.quality.verdict != .fail && r.quality.verdict != .fail
        return ArrivalAlignment.suggest(leftArrivalSeconds: Double(dl) / t.sampleRate,
                                        rightArrivalSeconds: Double(dr) / t.sampleRate, measurementsTrusted: trusted)
    }
}

extension MeasurementWizardModel {
    /// Arrival-time alignment offered on save (left/right mode with a loopback; nil otherwise or when already aligned).
    public var arrivalAlignment: ArrivalAlignment? {
        isLeftRight ? WizardAlignmentPrefill.suggestion(takes: takes) : nil
    }

    /// Whether the save applies `arrivalAlignment`: the user's choice, else on only when the estimate is reliable.
    public var appliesArrivalAlignment: Bool {
        get { arrivalAlignmentChoice ?? (arrivalAlignment?.reliable ?? false) }
        set { arrivalAlignmentChoice = newValue }
    }

    /// The alignment a left/right save stores (applied to `profile`'s existing alignment), or `profile` unchanged.
    func withArrivalAlignment(_ profile: Profile) -> Profile {
        guard appliesArrivalAlignment, let s = arrivalAlignment else { return profile }
        var p = profile
        p.alignment = s.applied(to: p.alignment)
        return p
    }
}
