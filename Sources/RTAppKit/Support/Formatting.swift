import Foundation

/// Display formatting shared by views and messages.
public enum Fmt {
    /// "62.5 Hz", "1.2 kHz", "20 kHz".
    public static func hz(_ f: Double) -> String {
        if f >= 1000 {
            let k = f / 1000
            return k >= 10 ? String(format: "%.0f kHz", k) : String(format: "%.1f kHz", k).replacingOccurrences(of: ".0 kHz", with: " kHz")
        }
        return f >= 100 ? String(format: "%.0f Hz", f) : String(format: "%.1f Hz", f).replacingOccurrences(of: ".0 Hz", with: " Hz")
    }

    /// Axis label: "20", "1k", "10k".
    public static func axisHz(_ f: Double) -> String {
        f >= 1000 ? String(format: "%gk", f / 1000) : String(format: "%g", f)
    }

    /// "−12.0 dB" with a real minus sign.
    public static func db(_ v: Double, decimals: Int = 1, unit: String = " dB") -> String {
        let s = String(format: "%.\(decimals)f", abs(v))
        let sign = v < -0.000_5 ? "−" : (v > 0.000_5 ? "+" : "")
        return sign + s + unit
    }

    /// "−40 dBFS".
    public static func dbfs(_ v: Double) -> String { db(v, decimals: v.rounded() == v ? 0 : 1, unit: " dBFS") }

    public static func range(_ r: ClosedRange<Double>) -> String { "\(hz(r.lowerBound)) – \(hz(r.upperBound))" }
}
