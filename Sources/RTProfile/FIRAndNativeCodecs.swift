import Foundation
import RTCore

/// FIR filter export as WAV impulse files (for convolution engines such as CamillaDSP `Conv`,
/// Equalizer APO `Convolution`, or AU convolvers).
public enum FIRExport {
    /// Errors from FIR export.
    public enum Error: Swift.Error, Equatable, LocalizedError {
        case emptyTaps
        case channelLengthMismatch
        case invalidArgument(String)
        public var errorDescription: String? {
            switch self {
            case .emptyTaps: return "FIR has no taps"
            case .channelLengthMismatch: return "Left and right FIRs have different lengths"
            case .invalidArgument(let s): return s
            }
        }
    }

    /// Writes caller-supplied taps as a mono WAV (via `RTCore.WAV`, default 32-bit float).
    public static func writeWAV(taps: [Float], sampleRate: Double, to url: URL,
                                format: WAV.SampleFormat = .float32) throws {
        guard !taps.isEmpty else { throw Error.emptyTaps }
        try WAV.write(channels: [taps], sampleRate: sampleRate, to: url, format: format)
    }

    /// Writes a stereo WAV (channel 0 = left, 1 = right). Both must have the same length.
    public static func writeWAV(left: [Float], right: [Float], sampleRate: Double, to url: URL,
                                format: WAV.SampleFormat = .float32) throws {
        guard !left.isEmpty, !right.isEmpty else { throw Error.emptyTaps }
        guard left.count == right.count else { throw Error.channelLengthMismatch }
        try WAV.write(channels: [left, right], sampleRate: sampleRate, to: url, format: format)
    }

    /// Impulse response of a biquad cascade (+ preamp), obtained by running `BiquadProcessor` on a
    /// unit impulse. This is the IIR's own (minimum-phase, not linear-phase) response truncated to
    /// `length` samples; choose `length` long enough for the lowest/highest-Q filter to decay.
    /// With `fadeOutLength` > 0 the last samples get a half-Hann fade to reduce truncation ripple.
    public static func impulseResponse(of eq: EQSettings, sampleRate: Double, length: Int,
                                       fadeOutLength: Int = 0) throws -> [Float] {
        guard length > 0 else { throw Error.invalidArgument("length must be > 0") }
        guard sampleRate > 0 else { throw Error.invalidArgument("sampleRate must be > 0") }
        let proc = BiquadProcessor(channelCount: 1, filters: eq.filters, preampDB: eq.preampDB, sampleRate: sampleRate)
        var buf = [[Float](repeating: 0, count: length)]
        buf[0][0] = 1
        proc.process(&buf)
        var ir = buf[0]
        let n = min(max(fadeOutLength, 0), length)
        if n > 0 {
            for i in 0..<n {
                let w = 0.5 * (1 + cos(Double.pi * Double(i + 1) / Double(n)))  // 1 → 0
                ir[length - n + i] *= Float(w)
            }
        }
        return ir
    }

    /// Writes a profile's per-channel impulse responses as a stereo WAV (or mono when the profile
    /// is stereo-linked and `forceStereo` is false).
    ///
    /// Channel alignment (T43) is part of the impulse: levels in the gain, polarity as a sign, delay as leading zeros
    /// (rounded to whole samples at `sampleRate`, like the engine; the tail is truncated by the same amount). A
    /// profile whose channels differ in alignment is written as stereo.
    ///
    /// An active phase correction (T82) is convolved in at rates up to `PhaseCorrection.maxSampleRate`: the impulse
    /// then starts its latency late. `Profile.phaseCorrectionFIRNote(sampleRate:)` says which happened.
    public static func writeImpulseWAV(for profile: Profile, sampleRate: Double, length: Int, to url: URL,
                                       fadeOutLength: Int = 0, forceStereo: Bool = false,
                                       format: WAV.SampleFormat = .float32) throws {
        let profile = profile.trimsAppliedForExport.alignmentLevelsFolded   // T35: trims; T43: levels
        func ir(_ ch: AudioChannel) throws -> [Float] {
            let raw = try impulseResponse(of: profile.eq(for: ch), sampleRate: sampleRate, length: length, fadeOutLength: fadeOutLength)
            // T82: the phase correction's all-pass FIR (and its latency) is part of the impulse.
            let phased = applying(profile.activePhaseCorrection, channel: ch, to: raw, sampleRate: sampleRate)
            return aligned(phased, trim: profile.alignment[ch], sampleRate: sampleRate)
        }
        let l = try ir(.left)
        let phaseLinked = profile.activePhaseCorrection?.isLinked ?? true
        if profile.isStereoLinked && profile.alignment.left == profile.alignment.right && phaseLinked && !forceStereo {
            try writeWAV(taps: l, sampleRate: sampleRate, to: url, format: format)
        } else {
            try writeWAV(left: l, right: try ir(.right), sampleRate: sampleRate, to: url, format: format)
        }
    }

    /// `taps` delayed by the trim's delay (whole samples, same length) and sign-flipped when inverted. The level is
    /// not applied here (callers fold it into the preamp first).
    static func aligned(_ taps: [Float], trim: ChannelTrim, sampleRate: Double) -> [Float] {
        let d = min(taps.count, max(0, Int((trim.delayMS / 1000 * sampleRate).rounded())))
        var out = taps
        if d > 0 { out = [Float](repeating: 0, count: d) + taps.prefix(taps.count - d) }
        if trim.inverted { out = out.map { -$0 } }
        return out
    }
}

/// Native single-profile sharing format (`.rtprofile`): the profile's JSON, identical to the
/// store's file format (pretty-printed, sorted keys, `schemaVersion`).
public enum NativeProfileCodec {
    /// File extension, without the dot.
    public static let fileExtension = "rtprofile"
    /// Extension used before the rename from MonitorPower; still read on import.
    public static let legacyFileExtension = "mpprofile"

    /// Encodes a profile as `.rtprofile` JSON data.
    public static func export(_ profile: Profile) throws -> Data {
        try ProfileJSON.encoder().encode(profile)
    }

    /// Decodes `.rtprofile` data. With `assignNewID` (recommended when importing a shared file)
    /// the profile gets a fresh id so it cannot overwrite an existing one; its source becomes
    /// `.importedFile` unless it already records an import.
    public static func parse(_ data: Data, assignNewID: Bool = false) throws -> Profile {
        do {
            var p = try ProfileJSON.decoder().decode(Profile.self, from: data)
            if assignNewID {
                p.id = UUID()
                if p.source == .measured || p.source == .manual { p.source = .importedFile }
            }
            return p
        } catch let e as DecodingError {
            throw ProfileCodecError.invalidDocument(line: nil, reason: "not a valid .rtprofile: " + ProfileStore.describe(e))
        }
    }

    /// Writes a profile to `url` atomically.
    public static func write(_ profile: Profile, to url: URL) throws {
        try export(profile).write(to: url, options: .atomic)
    }

    /// Reads a profile from `url`.
    public static func read(from url: URL, assignNewID: Bool = false) throws -> Profile {
        try parse(Data(contentsOf: url), assignNewID: assignNewID)
    }
}

/// Text/file formats Roomtone can import or export.
public enum ProfileFormat: String, CaseIterable, Sendable {
    case equalizerAPO, rewFilters, camillaDSP, native

    /// Best guess at the format of `text` from its content.
    public static func detect(_ text: String) -> ProfileFormat {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        if t.hasPrefix("{") { return .native }
        let lines = splitLines(t).map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.contains(where: { $0.hasPrefix("Filter Settings file") || $0.lowercased().hasPrefix("equaliser:") }) {
            return .rewFilters
        }
        if lines.contains(where: { $0.hasPrefix("filters:") || $0.hasPrefix("pipeline:") }) { return .camillaDSP }
        return .equalizerAPO
    }

    /// Imports text in this format (native JSON is decoded as a profile and wrapped).
    public func parse(_ text: String, options: ImportOptions = .init()) throws -> ImportedEQ {
        switch self {
        case .equalizerAPO: return try EqualizerAPOCodec.parse(text, options: options)
        case .rewFilters: return try REWFilterCodec.parse(text, options: options)
        case .camillaDSP: return try CamillaDSPCodec.parse(text, options: options)
        case .native:
            let p = try NativeProfileCodec.parse(Data(text.utf8))
            return ImportedEQ(eq: p.stereoEQ, metadata: ["name": p.name], alignment: p.alignment)
        }
    }
}
