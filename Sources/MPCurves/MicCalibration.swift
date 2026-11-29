import Foundation
import MPCore

/// A measurement-microphone calibration: the mic's own frequency-response deviation plus any
/// metadata stated in the file.
///
/// **Sign convention:** `response` is the microphone's response as published by the vendor, i.e.
/// how many dB the mic *over-reads* at each frequency. ``apply(to:)`` therefore **subtracts** it:
/// a `+2 dB` entry at 10 kHz lowers a measurement by 2 dB at 10 kHz.
///
/// Some files store the *correction* to add instead of the response (the mirror image). For those set
/// ``inverted`` (T23): ``apply(to:)`` then **adds** the file's values. How to tell: a measurement mic's
/// own response usually rolls off below ~20–30 Hz (negative values there) and has a small capsule rise in
/// the 5–15 kHz region (positive values); a correction file shows the opposite signs. If unsure, measure a
/// known-flat source (or compare with a second, trusted mic): the right convention is the one that makes
/// the top octave flatter, not worse.
public struct MicCalibration: Codable, Equatable, Sendable {
    /// Mic orientation the calibration was made for.
    public enum Orientation: Int, Codable, Sendable {
        /// Mic pointing at the source (0°, "on-axis").
        case onAxis = 0
        /// Mic pointing at the ceiling (90°, "grazing incidence"), common for room measurement.
        case ninetyDegrees = 90
    }

    /// The mic's deviation in dB (and optionally phase in degrees) versus frequency.
    public var response: FrequencyResponse
    /// Sensitivity figure stated in the file, in dB, if any. Its meaning follows the vendor:
    /// for miniDSP files this is the `Sens Factor` (dB); for Dayton files it is the sensitivity at
    /// ``sensitivityFrequencyHz`` (typically dBV/Pa). Not applied by ``apply(to:)``.
    public var sensitivityDB: Double?
    /// Reference frequency of ``sensitivityDB`` when stated (Dayton `*1000Hz` style), else nil.
    public var sensitivityFrequencyHz: Double?
    /// Mic serial number if found in the file contents or the file name.
    public var serialNumber: String?
    /// Orientation if stated in the file contents or the file name (`…90deg…`, `0°`), else nil.
    public var orientation: Orientation?
    /// Detected file flavour.
    public var format: ResponseFileFormat
    /// File name the calibration was loaded from, if known.
    public var sourceName: String?
    /// The file stores the correction (to add) rather than the mic's response (to subtract). Default false.
    /// Not detected from the file: the user sets it (`mpcal --mic-cal-invert`, the app's invert toggle).
    public var inverted: Bool

    /// Creates a calibration directly.
    public init(
        response: FrequencyResponse,
        sensitivityDB: Double? = nil,
        sensitivityFrequencyHz: Double? = nil,
        serialNumber: String? = nil,
        orientation: Orientation? = nil,
        format: ResponseFileFormat = .generic,
        sourceName: String? = nil,
        inverted: Bool = false
    ) {
        self.inverted = inverted
        self.response = response
        self.sensitivityDB = sensitivityDB
        self.sensitivityFrequencyHz = sensitivityFrequencyHz
        self.serialNumber = serialNumber
        self.orientation = orientation
        self.format = format
        self.sourceName = sourceName
    }

    /// Parses calibration text. Supports miniDSP UMIK-1/UMIK-2, REW `.cal`/`.txt`
    /// (freq, dB[, phase]), Dayton EMM-6/UMM-6 (`*1000Hz -37.5` header) and generic CSV.
    /// - Parameter fileName: optional file name, used to infer serial number and orientation.
    /// - Throws: ``ResponseFileParseError`` with a line number for malformed input.
    public static func parse(_ text: String, fileName: String? = nil) throws -> MicCalibration {
        let table = try ResponseFileParser.parse(text)
        let headers = table.headerLines.map(\.text)
        let headerText = headers.joined(separator: "\n")

        var sensitivity: Double? = nil
        var sensitivityHz: Double? = nil
        var serial: String? = nil

        if let s = firstCapture(#"sens\s*factor\s*=\s*([-+]?[0-9]+(?:[.,][0-9]+)?)\s*db"#, in: headerText) {
            sensitivity = ResponseFileParser.number(s)
        } else if let d = ResponseFileParser.daytonSensitivity(in: headers) {
            sensitivity = d.db
            sensitivityHz = d.hz
        } else if let s = firstCapture(
            #"sensitivity\s*[:=]?\s*([-+]?[0-9]+(?:[.,][0-9]+)?)\s*db"#, in: headerText) {
            sensitivity = ResponseFileParser.number(s)
        }

        serial = firstCapture(#"(?:serno|serial(?:\s*number)?|s/n)\s*[:#=]?\s*([A-Za-z0-9-]*[0-9][A-Za-z0-9-]*)"#, in: headerText)
        if serial == nil, let fileName {
            let base = (fileName as NSString).deletingPathExtension
            serial = firstCapture(#"(?:^|[^0-9])([0-9]{3}-?[0-9]{4})(?:[^0-9]|$)"#, in: base)
        }

        let orientation = Self.orientation(in: headerText) ?? fileName.flatMap { Self.orientation(in: $0) }

        return MicCalibration(
            response: table.response,
            sensitivityDB: sensitivity,
            sensitivityFrequencyHz: sensitivityHz,
            serialNumber: serial,
            orientation: orientation,
            format: table.format,
            sourceName: fileName)
    }

    private enum CodingKeys: String, CodingKey {
        case response, sensitivityDB, sensitivityFrequencyHz, serialNumber, orientation, format, sourceName, inverted
    }

    /// Decodes; files written before T23 have no `inverted` key (→ false).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        response = try c.decode(FrequencyResponse.self, forKey: .response)
        sensitivityDB = try c.decodeIfPresent(Double.self, forKey: .sensitivityDB)
        sensitivityFrequencyHz = try c.decodeIfPresent(Double.self, forKey: .sensitivityFrequencyHz)
        serialNumber = try c.decodeIfPresent(String.self, forKey: .serialNumber)
        orientation = try c.decodeIfPresent(Orientation.self, forKey: .orientation)
        format = try c.decode(ResponseFileFormat.self, forKey: .format)
        sourceName = try c.decodeIfPresent(String.self, forKey: .sourceName)
        inverted = try c.decodeIfPresent(Bool.self, forKey: .inverted) ?? false
    }

    /// A copy with ``inverted`` set to `on`.
    public func withInversion(_ on: Bool) -> MicCalibration {
        var c = self
        c.inverted = on
        return c
    }

    /// The dB actually added to a measurement at `frequency`: `−deviation`, or `+deviation` when ``inverted``.
    public func correction(at frequency: Double) -> Double {
        inverted ? deviation(at: frequency) : -deviation(at: frequency)
    }

    /// Loads and parses a calibration file; the file name is used for serial/orientation hints.
    public static func load(contentsOf url: URL) throws -> MicCalibration {
        try parse(ResponseFileParser.readText(url), fileName: url.lastPathComponent)
    }

    /// Finds `90deg` / `90°` / `90 degree` (preferred) or `0deg` / `0°` in text.
    static func orientation(in text: String) -> Orientation? {
        let unit = #"\s*[-_ ]?\s*(?:deg(?:ree)?s?|°)"#
        if firstCapture(#"(?<![0-9])(90)"# + unit, in: text) != nil { return .ninetyDegrees }
        if firstCapture(#"(?<![0-9.])(0)"# + unit, in: text) != nil { return .onAxis }
        return nil
    }

    /// The mic's deviation in dB at `frequency`, log-frequency interpolated and held flat at the
    /// first/last calibrated value outside the calibrated range.
    public func deviation(at frequency: Double) -> Double {
        LogInterpolation.magnitude(of: response, at: frequency)
    }

    /// Removes the microphone's colouration from a measurement.
    ///
    /// Each magnitude becomes `measured − deviation(f)` (see the sign convention on the type), or
    /// `measured + deviation(f)` when ``inverted``.
    /// Outside the calibrated range the nearest calibrated value is used (held flat). If both the
    /// calibration and the measurement carry phase, the calibration phase is subtracted too;
    /// otherwise the measurement's phase is passed through unchanged.
    public func apply(to measurement: FrequencyResponse) -> FrequencyResponse {
        let dev = LogInterpolation.magnitudes(of: response, on: measurement.frequencies)
        let sign: Double = inverted ? 1 : -1
        let mags = zip(measurement.magnitudeDB, dev).map { $0 + sign * $1 }
        var phase = measurement.phaseDeg
        if let mp = measurement.phaseDeg, let cp = response.phaseDeg {
            let calPhase = LogInterpolation.magnitudes(
                of: FrequencyResponse(frequencies: response.frequencies, magnitudeDB: cp), on: measurement.frequencies)
            phase = zip(mp, calPhase).map { $0 + sign * $1 }
        }
        return FrequencyResponse(frequencies: measurement.frequencies, magnitudeDB: mags, phaseDeg: phase)
    }
}
