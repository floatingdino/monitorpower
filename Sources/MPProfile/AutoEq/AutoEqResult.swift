import Foundation
import MPCore

/// Where an AutoEq-derived profile came from. Stored in the profile's notes (human-readable) and,
/// machine-readably, in `Profile.attribution` (since T20; JSON key `attribution`).
public struct AutoEqAttribution: Codable, Equatable, Sendable {
    /// Key under which pre-T20 files stored the attribution in `Profile.unknownFields` (still read).
    public static let profileFieldKey = "autoEqAttribution"

    /// Shown with every AutoEq profile: the data is not ours and is not redistributed.
    public static let notice = "Measurement data belongs to its measurer and is not licensed for redistribution; "
        + "fetched on demand from the AutoEq project (code MIT, © Jaakko Pasanen). For personal use."

    /// Model name as listed by AutoEq.
    public var model: String
    /// Measurer, e.g. `oratory1990`.
    public var source: String
    public var rig: String?
    public var formFactor: AutoEqFormFactor
    /// `owner/name` of the AutoEq repository.
    public var repository: String
    /// Commit SHA the files were read at.
    public var commit: String
    /// GitHub page of the result directory at that commit.
    public var pageURL: String
    /// Raw URL of the `ParametricEQ.txt` that was imported.
    public var parametricEQURL: String
    public var retrievedAt: Date

    public init(model: String, source: String, rig: String?, formFactor: AutoEqFormFactor, repository: String,
                commit: String, pageURL: String, parametricEQURL: String, retrievedAt: Date) {
        self.model = model; self.source = source; self.rig = rig; self.formFactor = formFactor
        self.repository = repository; self.commit = commit; self.pageURL = pageURL
        self.parametricEQURL = parametricEQURL; self.retrievedAt = retrievedAt.roundedToMilliseconds
    }

    /// Multi-line text for `Profile.notes`.
    public var notesText: String {
        let day = ISO8601DateFormatter.string(from: retrievedAt, timeZone: TimeZone(identifier: "UTC")!,
                                              formatOptions: [.withFullDate])
        var lines = ["AutoEq result: \(model)", "Measured by: \(source)"]
        if let rig { lines.append("Rig: \(rig)") }
        if formFactor != .unknown { lines.append("Type: \(formFactor.rawValue)") }
        lines += ["Source: \(pageURL)", "Commit: \(repository)@\(commit)", "Retrieved: \(day)", Self.notice]
        return lines.joined(separator: "\n")
    }
}

/// Curves from an AutoEq result CSV (`frequency,raw,smoothed,error,…,equalized_raw,…,target`),
/// all in dB on the CSV's frequency grid. Only `raw` is required.
public struct AutoEqMeasurementCurves: Equatable, Sendable {
    /// The headphone's measured response (compensation-free raw column).
    public var raw: FrequencyResponse
    /// `smoothed` column.
    public var smoothed: FrequencyResponse?
    /// The target AutoEq fitted to (`target` column).
    public var target: FrequencyResponse?
    /// Response of AutoEq's parametric EQ alone (`parametric_eq` column).
    public var parametricEQ: FrequencyResponse?
    /// `raw + parametric_eq`: the predicted response with the imported PEQ applied.
    public var parametricCorrected: FrequencyResponse?
    /// `equalized_raw` column (raw + AutoEq's ideal, non-parametric equalisation).
    public var equalizedRaw: FrequencyResponse?

    /// Parses result-CSV text. Columns are found by header name (any order, case-insensitive).
    /// Rows whose frequency is not positive and strictly increasing are dropped; a missing or empty
    /// cell omits that point from that column's curve only.
    public static func parse(_ text: String, fileName: String = "CSV") throws -> AutoEqMeasurementCurves {
        let lines = text.split(whereSeparator: \.isNewline).map { String($0) }.filter {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        guard let headerLine = lines.first else {
            throw AutoEqError.malformedResult(file: fileName, reason: "empty file")
        }
        let header = headerLine.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard let fCol = header.firstIndex(of: "frequency"), let rawCol = header.firstIndex(of: "raw") else {
            throw AutoEqError.malformedResult(file: fileName, reason: "missing frequency/raw columns")
        }
        func col(_ n: String) -> Int? { header.firstIndex(of: n) }
        let names = ["raw", "smoothed", "target", "parametric_eq", "equalized_raw"]
        var series: [String: ([Double], [Double])] = [:]
        var both: ([Double], [Double]) = ([], [])
        var lastF = 0.0
        for line in lines.dropFirst() {
            let cells = line.split(separator: ",", omittingEmptySubsequences: false)
            func value(_ c: Int?) -> Double? {
                guard let c, c < cells.count else { return nil }
                guard let v = Double(cells[c].trimmingCharacters(in: .whitespaces)), v.isFinite else { return nil }
                return v
            }
            guard let f = value(fCol), f > lastF else { continue }
            lastF = f
            for n in names {
                if let v = value(col(n)) { series[n, default: ([], [])].0.append(f); series[n, default: ([], [])].1.append(v) }
            }
            if let r = value(rawCol), let p = value(col("parametric_eq")) { both.0.append(f); both.1.append(r + p) }
        }
        func response(_ n: String) -> FrequencyResponse? {
            guard let s = series[n], s.0.count >= 2 else { return nil }
            return FrequencyResponse(frequencies: s.0, magnitudeDB: s.1)
        }
        guard let raw = response("raw") else {
            throw AutoEqError.malformedResult(file: fileName, reason: "fewer than 2 valid data rows")
        }
        return AutoEqMeasurementCurves(
            raw: raw, smoothed: response("smoothed"), target: response("target"),
            parametricEQ: response("parametric_eq"),
            parametricCorrected: both.0.count >= 2 ? FrequencyResponse(frequencies: both.0, magnitudeDB: both.1) : nil,
            equalizedRaw: response("equalized_raw"))
    }
}

/// A downloaded and parsed AutoEq result.
public struct AutoEqResult: Sendable {
    public var entry: AutoEqEntry
    public var commit: String
    /// The `ParametricEQ.txt` text exactly as downloaded.
    public var parametricEQText: String
    public var imported: ImportedEQ
    /// Curves from the result CSV, when requested and available.
    public var curves: AutoEqMeasurementCurves?
    public var attribution: AutoEqAttribution
    /// Non-fatal notes: codec warnings and a missing/unreadable CSV.
    public var warnings: [String]

    public init(entry: AutoEqEntry, commit: String, parametricEQText: String, imported: ImportedEQ,
                curves: AutoEqMeasurementCurves?, attribution: AutoEqAttribution, warnings: [String] = []) {
        self.entry = entry; self.commit = commit; self.parametricEQText = parametricEQText
        self.imported = imported; self.curves = curves; self.attribution = attribution; self.warnings = warnings
    }

    /// Default profile name: `Sennheiser HD 600 (oratory1990)`, or `(crinacle, GRAS 43AG-7)` with a rig.
    public var suggestedProfileName: String {
        "\(entry.name) (\([entry.source, entry.rig].compactMap { $0 }.joined(separator: ", ")))"
    }

    /// A `.headphones` profile with source `.importedAutoEq`, the imported filters/preamp,
    /// attribution in `notes` and in `attribution`, and, when curves were fetched, one
    /// measurement snapshot (raw, with `raw + parametric_eq` as the predicted correction) and the
    /// AutoEq target as `targetCurve`.
    public func makeProfile(name: String? = nil, now: Date = Date()) -> Profile {
        var p = imported.makeProfile(name: name ?? suggestedProfileName, kind: .headphones,
                                     source: .importedAutoEq, notes: attribution.notesText)
        p.createdAt = now.roundedToMilliseconds
        p.modifiedAt = p.createdAt
        if let curves {
            p.measurements = [MeasurementSnapshot(label: "AutoEq raw — \(entry.sourceDescription)",
                                                  date: attribution.retrievedAt, raw: curves.raw,
                                                  predictedCorrected: curves.parametricCorrected)]
            p.targetCurve = curves.target
            // T28: the raw curve can be refitted to another target (headphone preset, as `--refit-target`).
            p.fitRecipe = FitRecipe(origin: .autoEq, mode: .single, preset: "headphone", measurementIDs: [p.measurements[0].id])
        }
        p.autoEqAttribution = attribution
        return p
    }
}

extension Profile {
    /// AutoEq provenance stored by `AutoEqResult.makeProfile`, if any. Setting nil removes it.
    ///
    /// Since T20 this is an alias of the first-class `attribution` property.
    public var autoEqAttribution: AutoEqAttribution? {
        get { attribution }
        set { attribution = newValue }
    }
}
