import ArgumentParser
import Foundation
import RTCore
import RTProfile

/// File formats `profile export` / `fit --export` can write.
enum ExportFormat: String, ExpressibleByArgument, CaseIterable {
    case eqapo, rew, camilladsp, rtprofile
    case firWav = "fir-wav"
}

/// File formats `profile import` can read.
enum ImportFormat: String, ExpressibleByArgument, CaseIterable {
    case auto, eqapo, rew, camilladsp, rtprofile
}

/// `--kind` values.
extension Profile.Kind: ExpressibleByArgument {}

/// `<format>:<path>` export request (e.g. `eqapo:out.txt`).
struct ExportSpec: ExpressibleByArgument, Equatable {
    var format: ExportFormat
    var path: String

    init(format: ExportFormat, path: String) { self.format = format; self.path = path }

    init?(argument: String) {
        guard let i = argument.firstIndex(of: ":"), let f = ExportFormat(rawValue: String(argument[..<i])) else { return nil }
        let p = String(argument[argument.index(after: i)...])
        guard !p.isEmpty else { return nil }
        format = f; path = p
    }
}

enum ProfileSupport {
    /// Finds a stored profile by full UUID, unique UUID prefix (≥ 4 chars) or name (case-insensitive).
    static func resolve(_ ref: String, in store: ProfileStore) throws -> Profile {
        if let id = UUID(uuidString: ref) {
            do { return try store.load(id: id) } catch ProfileStoreError.profileNotFound {
                throw CLIError.notFound("No profile with id \(ref)")
            } catch {
                throw CLIError.failure(error.localizedDescription)
            }
        }
        let all = store.loadAll().profiles
        let byName = all.filter { $0.name.compare(ref, options: .caseInsensitive) == .orderedSame }
        if byName.count == 1 { return byName[0] }
        if byName.count > 1 {
            throw CLIError.usage("Several profiles are named \"\(ref)\"; use an id: "
                                 + byName.map { $0.id.uuidString }.joined(separator: ", "))
        }
        if ref.count >= 4 {
            let byPrefix = all.filter { $0.id.uuidString.lowercased().hasPrefix(ref.lowercased()) }
            if byPrefix.count == 1 { return byPrefix[0] }
            if byPrefix.count > 1 { throw CLIError.usage("Id prefix \"\(ref)\" is ambiguous") }
        }
        throw CLIError.notFound("No profile named or with id \"\(ref)\" (see `rtcal profile list`)")
    }

    /// A stored profile (name / id / id prefix) or, when `ref` is an existing file, a `.rtprofile` file.
    static func resolveOrLoad(_ ref: String, in store: ProfileStore) throws -> Profile {
        let path = (ref as NSString).expandingTildeInPath
        if FileManager.default.fileExists(atPath: path) {
            do { return try NativeProfileCodec.read(from: URL(fileURLWithPath: path)) } catch {
                throw CLIError.failure("Cannot read profile file \(ref): \(error.localizedDescription)", code: "parse-error")
            }
        }
        return try resolve(ref, in: store)
    }

    /// Writes `profile` in `format` to `url`. Returns warnings (e.g. channels a format cannot hold).
    @discardableResult
    static func export(_ profile: Profile, format: ExportFormat, to url: URL, sampleRate: Double = 48_000,
                       firLength: Int = 32_768) throws -> [String] {
        var warnings: [String] = []
        // T79: say so when the format cannot carry the phase correction.
        switch format {
        case .eqapo: warnings += [profile.phaseCorrectionExportWarning(formatName: "Equalizer APO text")].compactMap { $0 }
        case .rew: warnings += [profile.phaseCorrectionExportWarning(formatName: "REW filter text")].compactMap { $0 }
        case .camilladsp: warnings += [profile.phaseCorrectionExportWarning(formatName: "CamillaDSP biquad YAML")].compactMap { $0 }
        case .firWav: warnings += [profile.phaseCorrectionFIRNote(sampleRate: sampleRate)].compactMap { $0 }
        case .rtprofile: break
        }
        do {
            switch format {
            case .eqapo:
                try EqualizerAPOCodec.export(profile, includeHeader: true).write(to: url, atomically: true, encoding: .utf8)
            case .rew:
                // REW text has no channel concept: per-channel profiles get one file per channel.
                if let w = REWFilterCodec.alignmentWarning(for: profile) { warnings.append(w) }   // T43
                let urls = try REWFilterCodec.writePerChannel(profile, to: url)
                if urls.count > 1 {
                    warnings.append("REW filter text holds one channel; wrote "
                                    + urls.map(\.lastPathComponent).joined(separator: " and ") + " (left, right)")
                }
            case .camilladsp:
                try CamillaDSPCodec.export(profile).write(to: url, atomically: true, encoding: .utf8)
            case .rtprofile:
                try NativeProfileCodec.write(profile, to: url)
            case .firWav:
                try FIRExport.writeImpulseWAV(for: profile, sampleRate: sampleRate, length: firLength, to: url,
                                              fadeOutLength: max(1, firLength / 16))
            }
        } catch {
            throw CLIError.failure("Cannot export to \(url.path): \(error.localizedDescription)", code: "io-error")
        }
        return warnings
    }

    /// Parses an EQ file into a new profile (not saved). Native files keep everything except the id.
    static func importProfile(from path: String, format: ImportFormat, name: String?, kind: Profile.Kind?,
                              sampleRate: Double = 48_000) throws -> (profile: Profile, warnings: [String], format: String) {
        let url = fileURL(path)
        guard let data = try? Data(contentsOf: url) else { throw CLIError.notFound("Cannot read \(path)") }
        let text = String(decoding: data, as: UTF8.self)
        let resolved: ProfileFormat
        switch format {
        case .auto: resolved = ProfileFormat.detect(text)
        case .eqapo: resolved = .equalizerAPO
        case .rew: resolved = .rewFilters
        case .camilladsp: resolved = .camillaDSP
        case .rtprofile: resolved = .native
        }
        let base = url.deletingPathExtension().lastPathComponent
        do {
            if resolved == .native {
                var p = try NativeProfileCodec.parse(data, assignNewID: true)
                if let name { p.name = name }
                if let kind { p.kind = kind }
                return (p, [], resolved.rawValue)
            }
            let imported = try resolved.parse(text, options: ImportOptions(sampleRate: sampleRate))
            let p = imported.makeProfile(name: name ?? base, kind: kind ?? .other, source: .importedFile,
                                         notes: "Imported from \(url.lastPathComponent)")
            return (p, imported.warnings.map(\.description), resolved.rawValue)
        } catch let e as CLIError {
            throw e
        } catch {
            throw CLIError.failure("Cannot import \(path) as \(resolved.rawValue): \(error.localizedDescription)", code: "parse-error")
        }
    }

    static func filterRows(_ filters: [PEQFilter]) -> String {
        guard !filters.isEmpty else { return "  (no filters)" }
        return Fmt.table(["#", "TYPE", "FREQ Hz", "GAIN dB", "Q", "ON"], filters.enumerated().map { i, f in
            [String(i + 1), f.kind.rawValue, Fmt.num(f.frequency, 1), Fmt.db(f.gainDB, 2), Fmt.num(f.q, 3), f.enabled ? "on" : "off"]
        })
    }
}
