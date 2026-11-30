import Foundation
import MPCore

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

    /// Writes caller-supplied taps as a mono WAV (via `MPCore.WAV`, default 32-bit float).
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
    public static func writeImpulseWAV(for profile: Profile, sampleRate: Double, length: Int, to url: URL,
                                       fadeOutLength: Int = 0, forceStereo: Bool = false,
                                       format: WAV.SampleFormat = .float32) throws {
        let profile = profile.trimsAppliedForExport   // T35: trims included in the impulse
        let l = try impulseResponse(of: profile.eq(for: .left), sampleRate: sampleRate, length: length, fadeOutLength: fadeOutLength)
        if profile.isStereoLinked && !forceStereo {
            try writeWAV(taps: l, sampleRate: sampleRate, to: url, format: format)
        } else {
            let r = try impulseResponse(of: profile.eq(for: .right), sampleRate: sampleRate, length: length, fadeOutLength: fadeOutLength)
            try writeWAV(left: l, right: r, sampleRate: sampleRate, to: url, format: format)
        }
    }
}

/// Native single-profile sharing format (`.mpprofile`): the profile's JSON, identical to the
/// store's file format (pretty-printed, sorted keys, `schemaVersion`).
public enum NativeProfileCodec {
    /// File extension, without the dot.
    public static let fileExtension = "mpprofile"

    /// Encodes a profile as `.mpprofile` JSON data.
    public static func export(_ profile: Profile) throws -> Data {
        try ProfileJSON.encoder().encode(profile)
    }

    /// Decodes `.mpprofile` data. With `assignNewID` (recommended when importing a shared file)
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
            throw ProfileCodecError.invalidDocument(line: nil, reason: "not a valid .mpprofile: " + ProfileStore.describe(e))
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

/// Text/file formats MonitorPower can import or export.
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
            return ImportedEQ(eq: p.stereoEQ, metadata: ["name": p.name])
        }
    }
}
