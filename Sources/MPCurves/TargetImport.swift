import Foundation
import MPCore

extension TargetCurve {
    /// Parses a user target file (generic CSV/TSV/whitespace, REW text export, AutoEq CSV) into a
    /// tabulated ``TargetCurve``. Phase columns are ignored.
    ///
    /// - Parameters:
    ///   - text: file contents.
    ///   - id: identifier for the new curve.
    ///   - displayName: picker name.
    ///   - category: defaults to `.custom`.
    /// - Throws: ``ResponseFileParseError`` (with line numbers) for malformed input.
    public static func parse(
        _ text: String,
        id: String,
        displayName: String,
        category: TargetCategory = .custom
    ) throws -> TargetCurve {
        let table = try ResponseFileParser.parse(text)
        let r = table.response
        return TargetCurve(
            id: id,
            displayName: displayName,
            category: category,
            description: "Imported \(table.format.rawValue) target, \(r.count) points, \(format(r.frequencies.first!))–\(format(r.frequencies.last!)) Hz.",
            attribution: "User import",
            shape: .tabulated(FrequencyResponse(frequencies: r.frequencies, magnitudeDB: r.magnitudeDB)))
    }

    /// Loads a user target file. `id` defaults to `"custom.<file name>"` and `displayName` to the
    /// file name without extension.
    public static func load(
        contentsOf url: URL,
        id: String? = nil,
        displayName: String? = nil,
        category: TargetCategory = .custom
    ) throws -> TargetCurve {
        let base = url.deletingPathExtension().lastPathComponent
        return try parse(
            ResponseFileParser.readText(url),
            id: id ?? "custom.\(base)",
            displayName: displayName ?? base,
            category: category)
    }
}

private func format(_ hz: Double) -> String {
    hz >= 1000 ? String(format: "%.3gk", hz / 1000) : String(format: "%.3g", hz)
}
