import Foundation
import MPCore

/// CamillaDSP YAML (`filters` + `pipeline`, optionally `devices`), checked against the CamillaDSP
/// README and `src/filters/biquad.rs` (engine v4.x).
///
/// Mapping (CamillaDSP computes RBJ cookbook biquads, as `Biquad` does):
/// - peaking → `Biquad` `Peaking` with `freq`/`gain`/`q`;
/// - shelves → `Lowshelf`/`Highshelf` with `q` (CamillaDSP's shelf `q` is the cookbook Q at the
///   centre "middle of the slope" frequency — identical to `PEQFilter`; the alternative `slope` in
///   dB/oct is S·12 and is converted to Q on import);
/// - passes → `Lowpass`/`Highpass` with `q`;
/// - preamp → a `Gain` filter (`scale: dB`) placed first in the pipeline step.
///
/// Export emits one `Filter` step with `channels: [0, 1]` for a linked profile, or one step per
/// channel (`[0]`, `[1]`) otherwise. Disabled filters are defined and placed in an extra step with
/// `bypassed: true`, so they round-trip without affecting the sound. Numbers use up to 4 decimals.
///
/// Import (optional in the spec, provided for round-trips and REW/CamillaGUI exports) reads a
/// YAML subset (see `MiniYAML`): filters referenced from `Filter` pipeline steps whose `channels`
/// include 0 and/or 1 (missing/null = all). Unsupported filter types (Conv, Delay, BiquadCombo,
/// Free, Notch, …), mixers and processors are skipped with warnings. Without a pipeline, every
/// supported filter is applied to both channels in definition order (REW's filters-only export).
public enum CamillaDSPCodec {
    /// Optional `devices` section for a complete, runnable config.
    public struct Devices: Equatable, Sendable {
        public var sampleRate: Int
        public var chunkSize: Int
        /// CoreAudio capture device name (e.g. a loopback device), nil = system default.
        public var captureDevice: String?
        /// CoreAudio playback device name, nil = system default.
        public var playbackDevice: String?
        public var channels: Int

        public init(sampleRate: Int = 48_000, chunkSize: Int = 1024, captureDevice: String? = nil,
                    playbackDevice: String? = nil, channels: Int = 2) {
            self.sampleRate = sampleRate; self.chunkSize = chunkSize; self.captureDevice = captureDevice
            self.playbackDevice = playbackDevice; self.channels = channels
        }
    }

    /// YAML for a stereo EQ.
    /// - Parameters:
    ///   - title/description: optional top-level `title`/`description`.
    ///   - devices: when given, a `devices` section (CoreAudio capture/playback) is written.
    public static func export(_ eq: StereoEQ, title: String? = nil, description: String? = nil,
                              devices: Devices? = nil) -> String {
        var y: [String] = []
        if let title { y.append("title: \(quote(title))") }
        if let description { y.append("description: \(quote(description))") }
        if let d = devices {
            y += ["devices:", "  samplerate: \(d.sampleRate)", "  chunksize: \(d.chunkSize)"]
            for (section, name) in [("capture", d.captureDevice), ("playback", d.playbackDevice)] {
                y += ["  \(section):", "    type: CoreAudio", "    channels: \(d.channels)",
                      "    device: \(name.map(quote) ?? "null")"]
            }
        }
        struct Step { var channels: [Int]; var names: [String]; var bypassed: Bool }
        var steps: [Step] = []
        y.append("filters:")
        let groups: [(prefix: String, channels: [Int], eq: EQSettings)] = eq.isLinked
            ? [("mp", [0, 1], eq.left)]
            : [("mp_l", [0], eq.left), ("mp_r", [1], eq.right)]
        for g in groups {
            var active: [String] = [], disabled: [String] = []
            if g.eq.preampDB != 0 {
                let name = "\(g.prefix)_preamp"
                y += ["  \(name):", "    type: Gain", "    parameters:",
                      "      gain: \(num(g.eq.preampDB))", "      scale: dB"]
                active.append(name)
            }
            for (i, f) in g.eq.filters.enumerated() {
                let name = "\(g.prefix)_\(i + 1)"
                y += ["  \(name):", "    type: Biquad", "    parameters:", "      type: \(typeName(f.kind))",
                      "      freq: \(num(f.frequency))"]
                if f.kind.hasGain { y.append("      gain: \(num(f.gainDB))") }
                y.append("      q: \(num(f.q))")
                if f.enabled { active.append(name) } else { disabled.append(name) }
            }
            if !active.isEmpty { steps.append(Step(channels: g.channels, names: active, bypassed: false)) }
            if !disabled.isEmpty { steps.append(Step(channels: g.channels, names: disabled, bypassed: true)) }
        }
        if y.last == "filters:" { y[y.count - 1] = "filters: {}" }
        if steps.isEmpty {
            y.append("pipeline: []")
        } else {
            y.append("pipeline:")
            for s in steps {
                y += ["  - type: Filter", "    channels: [\(s.channels.map(String.init).joined(separator: ", "))]"]
                if s.bypassed { y.append("    bypassed: true") }
                y.append("    names:")
                y += s.names.map { "      - \($0)" }
            }
        }
        return y.joined(separator: "\n") + "\n"
    }

    /// YAML for a profile (title = profile name).
    /// Tone trims (T35) are written as extra shelves with the recomputed preamp (`Profile.trimsAppliedForExport`).
    public static func export(_ profile: Profile, devices: Devices? = nil) -> String {
        export(profile.trimsAppliedForExport.stereoEQ, title: profile.name, description: "MonitorPower profile \(profile.id.uuidString)",
               devices: devices)
    }

    /// Parses CamillaDSP YAML. `options.sampleRate` (or `devices.samplerate` when present) is used
    /// for the Peaking `bandwidth` → Q conversion.
    public static func parse(_ text: String, options: ImportOptions = .init()) throws -> ImportedEQ {
        let root = try MiniYAML.parse(text)
        guard case .map = root else { throw ProfileCodecError.invalidDocument(line: nil, reason: "top level is not a mapping") }
        var warnings: [ImportWarning] = []
        var metadata: [String: String] = [:]
        if let t = root["title"], !t.isNull, let s = t.string { metadata["title"] = s }
        if let d = root["description"], !d.isNull, let s = d.string { metadata["description"] = s }
        var fs = options.sampleRate
        if let sr = root["devices"]?["samplerate"]?.string, let v = Double(sr), v > 0 { fs = v }

        // Decode filter definitions.
        var defs: [String: CamillaDef] = [:]
        var order: [String] = []
        if let filtersNode = root["filters"], !filtersNode.isNull {
            guard case .map(let entries) = filtersNode else {
                throw ProfileCodecError.invalidDocument(line: nil, reason: "'filters' is not a mapping")
            }
            for e in entries {
                order.append(e.key)
                if let d = try decodeFilter(e, fs: fs, warnings: &warnings) { defs[e.key] = d }
            }
        }

        var left = EQSettings(), right = EQSettings()
        func apply(_ name: String, enabled: Bool, to chans: [AudioChannel], line: Int) {
            guard let d = defs[name] else { return }
            for ch in chans {
                switch d {
                case .gain(let g): if enabled { if ch == .left { left.preampDB += g } else { right.preampDB += g } }
                case .peq(var f):
                    f.enabled = f.enabled && enabled
                    if ch == .left { left.filters.append(f) } else { right.filters.append(f) }
                }
            }
        }

        if let pipe = root["pipeline"], !pipe.isNull {
            guard case .seq(let steps) = pipe else {
                throw ProfileCodecError.invalidDocument(line: nil, reason: "'pipeline' is not a list")
            }
            for step in steps {
                guard case .map(let entries) = step else {
                    throw ProfileCodecError.invalidDocument(line: nil, reason: "pipeline step is not a mapping")
                }
                let line = entries.first?.line ?? 0
                let type = step["type"]?.string ?? ""
                guard type == "Filter" else {
                    warnings.append(.init(line: line, message: "pipeline step '\(type)' not supported; ignored"))
                    continue
                }
                let bypassed = (step["bypassed"]?.string).map { $0.lowercased() == "true" } ?? false
                var chans: [AudioChannel] = [.left, .right]
                if let c = step["channels"] ?? step["channel"], !c.isNull {
                    var ids: [Int] = []
                    switch c {
                    case .seq(let items): ids = items.compactMap { $0.string.flatMap { Int($0) } }
                    case .scalar(let s, _): if let v = Int(s) { ids = [v] }
                    default: break
                    }
                    chans = AudioChannel.allCases.filter { ids.contains($0.index) }
                    let extra = ids.filter { $0 > 1 }
                    if !extra.isEmpty { warnings.append(.init(line: line, message: "channels \(extra) not supported; ignored")) }
                }
                guard case .seq(let names)? = step["names"] else {
                    throw ProfileCodecError.invalidDocument(line: line, reason: "Filter step without 'names' list")
                }
                for n in names {
                    guard let name = n.string else { continue }
                    if !order.contains(name) {
                        throw ProfileCodecError.invalidDocument(line: line, reason: "pipeline references undefined filter '\(name)'")
                    }
                    apply(name, enabled: !bypassed, to: chans, line: line)
                }
            }
        } else {
            warnings.append(.init(line: nil, message: "no pipeline; applying all filters to both channels"))
            for name in order { apply(name, enabled: true, to: [.left, .right], line: 0) }
        }
        guard !defs.isEmpty else { throw ProfileCodecError.noEQData }
        let eq = left == right ? StereoEQ(linked: left) : StereoEQ(left: left, right: right)
        return ImportedEQ(eq: eq, warnings: warnings, metadata: metadata)
    }

    private static func decodeFilter(_ e: YAMLEntry, fs: Double, warnings: inout [ImportWarning]) throws -> CamillaDef? {
        let node = e.value
        let type = node["type"]?.string ?? ""
        guard let params = node["parameters"], case .map = params else {
            throw ProfileCodecError.invalidDocument(line: e.line, reason: "filter '\(e.key)' has no parameters")
        }
        func number(_ key: String, required: Bool = true) throws -> Double? {
            guard let n = params[key], !n.isNull else {
                if required { throw ProfileCodecError.invalidDocument(line: e.line, reason: "filter '\(e.key)': missing '\(key)'") }
                return nil
            }
            guard let s = n.string, let v = Double(s), v.isFinite else {
                throw ProfileCodecError.invalidValue(line: e.line, field: "\(e.key).\(key)", value: n.string ?? "?", reason: "not a number")
            }
            return v
        }
        switch type {
        case "Gain":
            var g = try number("gain")!
            if (params["scale"]?.string ?? "dB").lowercased() == "linear" {
                guard g != 0 else { throw ProfileCodecError.invalidValue(line: e.line, field: "\(e.key).gain", value: "0", reason: "linear gain 0 cannot be expressed in dB") }
                if g < 0 { warnings.append(.init(line: e.line, message: "'\(e.key)': polarity inversion ignored")) }
                g = 20 * log10(abs(g))
            }
            if params["inverted"]?.string?.lowercased() == "true" {
                warnings.append(.init(line: e.line, message: "'\(e.key)': polarity inversion ignored"))
            }
            if params["mute"]?.string?.lowercased() == "true" {
                warnings.append(.init(line: e.line, message: "'\(e.key)': mute ignored"))
            }
            return .gain(g)
        case "Biquad":
            let bt = params["type"]?.string ?? ""
            let freq = try number("freq")!
            guard freq > 0 else { throw ProfileCodecError.invalidValue(line: e.line, field: "\(e.key).freq", value: String(freq), reason: "must be > 0") }
            func positive(_ v: Double, _ key: String) throws -> Double {
                guard v > 0 else { throw ProfileCodecError.invalidValue(line: e.line, field: "\(e.key).\(key)", value: String(v), reason: "must be > 0") }
                return v
            }
            switch bt {
            case "Peaking":
                let gain = try number("gain")!
                if let q = try number("q", required: false) {
                    return .peq(PEQFilter(kind: .peaking, frequency: freq, gainDB: gain, q: try positive(q, "q")))
                }
                guard let bw = try number("bandwidth", required: false) else {
                    throw ProfileCodecError.invalidDocument(line: e.line, reason: "filter '\(e.key)': missing 'q' or 'bandwidth'")
                }
                let w0 = 2 * Double.pi * min(freq, 0.4999 * fs) / fs
                let q = 1 / (2 * sinh(log(2) / 2 * (try positive(bw, "bandwidth")) * w0 / sin(w0)))
                return .peq(PEQFilter(kind: .peaking, frequency: freq, gainDB: gain, q: q))
            case "Lowshelf", "Highshelf":
                let kind: PEQFilter.Kind = bt == "Lowshelf" ? .lowShelf : .highShelf
                let gain = try number("gain")!
                if let q = try number("q", required: false) {
                    return .peq(PEQFilter(kind: kind, frequency: freq, gainDB: gain, q: try positive(q, "q")))
                }
                guard let slope = try number("slope", required: false) else {
                    throw ProfileCodecError.invalidDocument(line: e.line, reason: "filter '\(e.key)': missing 'q' or 'slope'")
                }
                guard let q = ShelfConversion.q(fromSlope: try positive(slope, "slope") / 12, gainDB: gain) else {
                    throw ProfileCodecError.invalidValue(line: e.line, field: "\(e.key).slope", value: String(slope), reason: "too steep for the gain")
                }
                return .peq(PEQFilter(kind: kind, frequency: freq, gainDB: gain, q: q))
            case "Lowpass", "Highpass":
                let q = try positive(try number("q")!, "q")
                return .peq(PEQFilter(kind: bt == "Lowpass" ? .lowPass : .highPass, frequency: freq, gainDB: 0, q: q))
            default:
                warnings.append(.init(line: e.line, message: "Biquad type '\(bt)' of '\(e.key)' not supported; skipped"))
                return nil
            }
        default:
            warnings.append(.init(line: e.line, message: "filter type '\(type)' of '\(e.key)' not supported; skipped"))
            return nil
        }
    }

    static func typeName(_ k: PEQFilter.Kind) -> String {
        switch k {
        case .peaking: return "Peaking"
        case .lowShelf: return "Lowshelf"
        case .highShelf: return "Highshelf"
        case .lowPass: return "Lowpass"
        case .highPass: return "Highpass"
        }
    }

    static func num(_ v: Double) -> String { NumberFormat.trimmed(v, maxDecimals: 4) }

    /// Double-quoted YAML string.
    static func quote(_ s: String) -> String {
        let esc = s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(esc)\""
    }
}

/// A decoded CamillaDSP filter definition.
private enum CamillaDef { case peq(PEQFilter), gain(Double) }
