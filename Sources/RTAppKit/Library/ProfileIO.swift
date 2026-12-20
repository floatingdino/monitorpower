import Foundation
import RTProfile

/// File formats offered for profile export.
public enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case equalizerAPO, rew, camillaDSP, native, firWAV

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .equalizerAPO: return "Equalizer APO / AutoEq (.txt)"
        case .rew: return "REW filter settings (.txt)"
        case .camillaDSP: return "CamillaDSP (.yml)"
        case .native: return "Roomtone profile (.rtprofile)"
        case .firWAV: return "FIR impulse (.wav)"
        }
    }

    public var fileExtension: String {
        switch self {
        case .equalizerAPO, .rew: return "txt"
        case .camillaDSP: return "yml"
        case .native: return NativeProfileCodec.fileExtension
        case .firWAV: return "wav"
        }
    }

    public func suggestedFileName(for profile: Profile) -> String {
        let safe = profile.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        switch self {
        case .equalizerAPO: return "\(safe) ParametricEQ.txt"
        case .rew: return "\(safe) REW.txt"
        default: return "\(safe).\(fileExtension)"
        }
    }
}

/// Profile import/export through the RTProfile codecs.
public enum ProfileIO {
    public struct Imported: Sendable {
        public var profile: Profile
        public var warnings: [String]
    }

    /// Reads a profile file: `.rtprofile`/JSON natively (with a fresh id), otherwise Equalizer APO,
    /// REW or CamillaDSP text detected from the content. FIR WAV files can be exported but not imported.
    public static func importProfile(from url: URL, sampleRate: Double = 48_000) throws -> Imported {
        let ext = url.pathExtension.lowercased()
        let name = (url.lastPathComponent as NSString).deletingPathExtension
        if ext == "wav" {
            throw AppFileError("FIR WAV files can be exported but not imported. Import the parametric (text) version instead.")
        }
        let data = try Data(contentsOf: url)
        if ext == NativeProfileCodec.fileExtension || ext == NativeProfileCodec.legacyFileExtension || ext == "json" {
            var p = try NativeProfileCodec.parse(data, assignNewID: true)
            if p.name.isEmpty { p.name = name }
            return Imported(profile: p, warnings: [])
        }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw AppFileError("\(url.lastPathComponent) is not a text file.")
        }
        let format = ProfileFormat.detect(text)
        if format == .native {
            return Imported(profile: try NativeProfileCodec.parse(data, assignNewID: true), warnings: [])
        }
        let imported = try format.parse(text, options: ImportOptions(sampleRate: sampleRate))
        let displayName = name.replacingOccurrences(of: " ParametricEQ", with: "")
        let p = imported.makeProfile(name: displayName.isEmpty ? "Imported" : displayName, kind: .other,
                                     source: .importedFile, notes: "Imported from \(url.lastPathComponent) (\(format.rawValue)).")
        return Imported(profile: p, warnings: imported.warnings.map(\.description))
    }

    /// Writes `profile` in `format` to `url`. Filter formats get the tone trims (T35) as extra shelves with the
    /// preamp recomputed by RTFit's headroom helper (`ToneTrimming.effective`); the native format keeps them as trims.
    /// Returns warnings about what the format cannot hold (T43: REW text has no channel delay or polarity).
    @discardableResult
    public static func export(_ profile: Profile, as format: ExportFormat, to url: URL,
                              sampleRate: Double = 48_000, firLength: Int = 32_768) throws -> [String] {
        let profile = format == .native ? profile : ToneTrimming.effective(profile)
        var warnings: [String] = []
        // T82: say so when the format cannot carry the phase correction.
        switch format {
        case .equalizerAPO, .rew, .camillaDSP:
            warnings += [profile.phaseCorrectionExportWarning(formatName: format.displayName)].compactMap { $0 }
        case .firWAV: warnings += [profile.phaseCorrectionFIRNote(sampleRate: sampleRate)].compactMap { $0 }
        case .native: break
        }
        if format == .rew {
            if let w = REWFilterCodec.alignmentWarning(for: profile) { warnings.append(w) }
            let folded = profile.alignmentLevelsFolded
            if folded.eq(for: .left) != folded.eq(for: .right) {
                warnings.append("REW filter text holds one channel; exported the left channel only.")
            }
        }
        switch format {
        case .equalizerAPO:
            try Data(EqualizerAPOCodec.export(profile, includeHeader: true).utf8).write(to: url, options: .atomic)
        case .rew:
            try Data(REWFilterCodec.export(profile).utf8).write(to: url, options: .atomic)
        case .camillaDSP:
            try Data(CamillaDSPCodec.export(profile).utf8).write(to: url, options: .atomic)
        case .native:
            try NativeProfileCodec.write(profile, to: url)
        case .firWAV:
            try FIRExport.writeImpulseWAV(for: profile, sampleRate: sampleRate, length: firLength, to: url,
                                          fadeOutLength: firLength / 16)
        }
        return warnings
    }
}
