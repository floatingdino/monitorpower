import Foundation
import MPCurves
import Observation

/// One imported microphone calibration file.
public struct MicCalEntry: Identifiable, Equatable, Sendable {
    /// File name inside the library directory (stable id).
    public var id: String
    public var url: URL
    public var calibration: MicCalibration

    public var displayName: String {
        var s = (id as NSString).deletingPathExtension
        if let serial = calibration.serialNumber, !s.contains(serial) { s += " (\(serial))" }
        return s
    }

    public var summary: String {
        var parts = ["\(calibration.response.count) points", calibration.format.rawValue]
        if let sens = calibration.sensitivityDB { parts.append("sens \(Fmt.db(sens))") }
        if let o = calibration.orientation { parts.append(o == .ninetyDegrees ? "90°" : "0°") }
        return parts.joined(separator: " · ")
    }
}

/// Imported mic calibration files, copied into `directory` so they survive the original moving.
/// Observable so lists refresh when another window (the mic-calibration flow) adds a file.
@Observable
public final class MicCalLibrary {
    public let directory: URL
    public private(set) var entries: [MicCalEntry] = []
    public private(set) var problems: [String] = []

    public init(directory: URL) {
        self.directory = directory
        reload()
    }

    public func reload() {
        entries = []; problems = []
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return }
        for url in urls.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            do {
                entries.append(MicCalEntry(id: url.lastPathComponent, url: url, calibration: try MicCalibration.load(contentsOf: url)))
            } catch {
                problems.append("\(url.lastPathComponent): \(error)")
            }
        }
    }

    public func entry(id: String?) -> MicCalEntry? { id.flatMap { i in entries.first { $0.id == i } } }

    /// Validates (parses) and copies a calibration file into the library. A different file with the
    /// same name gets a numbered name; re-importing an identical file returns the existing entry.
    @discardableResult
    public func importFile(_ source: URL) throws -> MicCalEntry {
        let cal = try MicCalibration.load(contentsOf: source)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try Data(contentsOf: source)
        let base = (source.lastPathComponent as NSString).deletingPathExtension
        let ext = source.pathExtension.isEmpty ? "txt" : source.pathExtension
        var name = source.lastPathComponent.isEmpty ? "calibration.txt" : source.lastPathComponent
        var n = 2
        while fm.fileExists(atPath: directory.appendingPathComponent(name).path) {
            let existing = directory.appendingPathComponent(name)
            if (try? Data(contentsOf: existing)) == data, let e = entries.first(where: { $0.id == name }) { return e }
            name = "\(base) \(n).\(ext)"; n += 1
        }
        let dest = directory.appendingPathComponent(name)
        try data.write(to: dest, options: .atomic)
        let entry = MicCalEntry(id: name, url: dest, calibration: cal)
        entries.append(entry)
        entries.sort { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
        return entry
    }

    /// Moves a calibration file to the Trash.
    public func remove(id: String, trash: FileTrashing) throws {
        guard let e = entry(id: id) else { return }
        try trash.trash(e.url)
        entries.removeAll { $0.id == id }
    }
}
