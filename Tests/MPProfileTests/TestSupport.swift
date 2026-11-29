import XCTest
import MPCore
@testable import MPProfile

let testGrid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 12)

/// Max absolute dB difference between two EQs' magnitude responses.
func maxResponseDifference(_ a: EQSettings, _ b: EQSettings, sampleRate: Double = 48_000) -> Double {
    let ra = a.response(on: testGrid, sampleRate: sampleRate).magnitudeDB
    let rb = b.response(on: testGrid, sampleRate: sampleRate).magnitudeDB
    return zip(ra, rb).map { abs($0 - $1) }.max() ?? 0
}

func assertFiltersEqual(_ a: [PEQFilter], _ b: [PEQFilter], freqTol: Double = 0.006, gainTol: Double = 0.006,
                        qTol: Double = 0.0006, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(a.count, b.count, "filter count", file: file, line: line)
    for (x, y) in zip(a, b) {
        XCTAssertEqual(x.kind, y.kind, file: file, line: line)
        XCTAssertEqual(x.enabled, y.enabled, file: file, line: line)
        XCTAssertEqual(x.frequency, y.frequency, accuracy: max(freqTol, x.frequency * 1e-9), "Fc", file: file, line: line)
        if x.kind == .peaking || x.kind == .lowShelf || x.kind == .highShelf {
            XCTAssertEqual(x.gainDB, y.gainDB, accuracy: gainTol, "gain", file: file, line: line)
        }
        XCTAssertEqual(x.q, y.q, accuracy: qTol, "Q", file: file, line: line)
    }
}

func makeTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("MPProfileTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A realistic profile with every field populated.
func sampleProfile(name: String = "Living room") -> Profile {
    let f = [100.0, 1000, 10_000]
    let raw = FrequencyResponse(frequencies: f, magnitudeDB: [3, 0, -2], phaseDeg: [10, 0, -20])
    let pred = FrequencyResponse(frequencies: f, magnitudeDB: [0.5, 0, -0.5])
    var p = Profile(name: name, kind: .speakers,
                    filters: [PEQFilter(kind: .lowShelf, frequency: 105, gainDB: 4, q: 0.7),
                              PEQFilter(kind: .peaking, frequency: 63.5, gainDB: -6.2, q: 4.1),
                              PEQFilter(kind: .highPass, frequency: 20, gainDB: 0, q: 0.5, enabled: false)],
                    preampDB: -4.5, targetID: "harman-room",
                    targetCurve: FrequencyResponse(frequencies: f, magnitudeDB: [4, 0, -3]),
                    measurements: [MeasurementSnapshot(label: "MLP", date: Date(timeIntervalSince1970: 1_700_000_000.1234),
                                                       raw: raw, predictedCorrected: pred)],
                    notes: "Sub crossed at 80 Hz", createdAt: Date(timeIntervalSince1970: 1_700_000_000.5678),
                    source: .measured)
    p.pluginChain = [PluginChainEntry(key: "au.chain.output", payload: .object(["count": .number(0)]))]
    return p
}

/// Trash handler for tests (T20): moves the file into `<store dir>/TestTrash/` instead of the user's
/// Trash. Every test store that may delete must use it (`ProfileStore(directory:trash:)`).
let testTrash: ProfileStore.TrashHandler = { url in
    let trash = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("TestTrash")
    try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
    try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
}
