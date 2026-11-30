import Foundation

/// An sRGB colour as 0…1 components (kept free of SwiftUI so the palette is testable).
public struct RGB: Equatable, Hashable, Sendable {
    public var r: Double, g: Double, b: Double

    public init(hex: UInt32) {
        r = Double((hex >> 16) & 0xFF) / 255; g = Double((hex >> 8) & 0xFF) / 255; b = Double(hex & 0xFF) / 255
    }

    /// WCAG relative luminance.
    public var luminance: Double {
        func lin(_ c: Double) -> Double { c <= 0.039_28 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    /// WCAG contrast ratio (1…21).
    public func contrast(with other: RGB) -> Double {
        let a = luminance, b = other.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}

/// Symbol drawn in the legend and, sparsely, on the curve so series that overlap exactly stay distinguishable.
public enum SeriesMarker: String, CaseIterable, Sendable {
    case circle, square, triangle, diamond, cross, pentagon, plus, asterisk
}

/// How one series of a response plot is drawn (T40): colour per appearance, dash pattern, line width and marker.
/// Every series in a plot gets a different colour, dash pattern and marker (`PlotModel.seriesStyles`).
public struct SeriesStyle: Equatable, Hashable, Sendable {
    /// Okabe–Ito based hues: darker variants on the light background, the bright originals on dark, each at least
    /// 3:1 against the window background (WCAG 1.4.11 for graphics).
    public var light: RGB
    public var dark: RGB
    /// Dash pattern in points; empty = solid.
    public var dash: [Double]
    public var lineWidth: Double
    public var marker: SeriesMarker

    /// Window backgrounds the palette is checked against (light `windowBackgroundColor`, dark window and raised
    /// control backgrounds).
    public static let lightBackgrounds = [RGB(hex: 0xECECEC), RGB(hex: 0xFFFFFF)]
    public static let darkBackgrounds = [RGB(hex: 0x1E1E1E), RGB(hex: 0x323232)]

    /// The palette in fallback order: the first six are the role defaults, the rest are used when a plot has more
    /// than one trace of the same role.
    public static let palette: [SeriesStyle] = [
        // measurement: blue, solid
        SeriesStyle(light: RGB(hex: 0x0072B2), dark: RGB(hex: 0x56B4E9), dash: [], lineWidth: 1.4, marker: .circle),
        // target: orange, dashed
        SeriesStyle(light: RGB(hex: 0xB86E00), dark: RGB(hex: 0xE69F00), dash: [6, 4], lineWidth: 1.6, marker: .square),
        // predicted: bluish green, long dashes
        SeriesStyle(light: RGB(hex: 0x007A5A), dark: RGB(hex: 0x2CC79A), dash: [12, 3], lineWidth: 2.0, marker: .triangle),
        // correction: vermillion, dotted
        SeriesStyle(light: RGB(hex: 0xC24F00), dark: RGB(hex: 0xF07F3C), dash: [2, 2], lineWidth: 1.6, marker: .diamond),
        // verification: reddish purple, dash-dot
        SeriesStyle(light: RGB(hex: 0xA8457E), dark: RGB(hex: 0xE08CC0), dash: [8, 2, 2, 2], lineWidth: 1.8, marker: .cross),
        // reference: grey, sparse dots
        SeriesStyle(light: RGB(hex: 0x6B6B6B), dark: RGB(hex: 0xA3A3A3), dash: [1, 3], lineWidth: 1.2, marker: .pentagon),
        // extras: near-black/near-white dash-dot-dot, olive/yellow short dashes
        SeriesStyle(light: RGB(hex: 0x4D4D4D), dark: RGB(hex: 0xE0E0E0), dash: [6, 2, 1, 2, 1, 2], lineWidth: 1.4, marker: .plus),
        SeriesStyle(light: RGB(hex: 0x7A6A00), dark: RGB(hex: 0xF0E442), dash: [4, 4], lineWidth: 1.6, marker: .asterisk),
    ]

    /// The default style of `role`.
    public static func `default`(for role: TraceRole) -> SeriesStyle {
        switch role {
        case .measurement: return palette[0]
        case .target: return palette[1]
        case .predicted: return palette[2]
        case .correction: return palette[3]
        case .verification: return palette[4]
        case .reference: return palette[5]
        }
    }

    /// One style per role in order: the role's default unless an earlier series already uses it, then the first unused
    /// palette entry that isn't another role's default in this plot (repeating only past `palette.count` series).
    public static func assign(_ roles: [TraceRole]) -> [SeriesStyle] {
        var used = Set<SeriesStyle>()
        let reserved = Set(roles.map { Self.default(for: $0) })
        return roles.map { role in
            var s = Self.default(for: role)
            if used.contains(s) {
                s = palette.first { !used.contains($0) && !reserved.contains($0) } ?? palette.first { !used.contains($0) } ?? s
            }
            used.insert(s)
            return s
        }
    }
}

public extension PlotModel {
    /// The style of each trace, in `traces` order (distinct colour, dash and marker per series).
    var seriesStyles: [SeriesStyle] { SeriesStyle.assign(traces.map(\.role)) }
}
