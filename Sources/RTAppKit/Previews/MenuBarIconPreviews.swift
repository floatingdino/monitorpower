import AppKit
import SwiftUI

/// The menu-bar icon's faces (T60; T76: needle = true peak dBTP, tick = LUFS-I), enlarged with visible pixels: the @2x bitmap ×4 or the @1x bitmap ×8 (both 8× the
/// point size), plus actual size on a plain and a highlighted menu-bar strip. One sheet per scale and appearance.
@MainActor
enum MenuBarIconPreviews {
    struct Sample: Identifiable {
        let id: String
        let face: MenuBarMeterFace
    }

    /// The live meter after `seconds` of a steady signal (real ballistics, so the faces are ones the icon shows).
    static func metering(truePeak: Double?, lufsI: Double?, limited: Bool = false, seconds: Double = 2) -> MenuBarMeterFace {
        var m = MenuBarMeterModel()
        let dt = 1 / MenuBarMeterModel.framesPerSecond
        var t = 0.0, frames = 0
        while t < seconds {
            m.advance(truePeakDB: truePeak, integratedLUFS: lufsI, limitedFrames: limited ? frames : 0, dt: dt)
            t += dt; frames += 100
        }
        return m.face
    }

    static var samples: [Sample] {
        [
            .init(id: "rest (silent, no LUFS-I yet)", face: metering(truePeak: nil, lufsI: nil)),
            .init(id: "rest, LUFS-I −18 (paused)", face: metering(truePeak: nil, lufsI: -18)),
            .init(id: "quiet: −20 dBTP, −30 LUFS-I", face: metering(truePeak: -20, lufsI: -30)),
            .init(id: "streaming: −6 dBTP, −14 LUFS-I", face: metering(truePeak: -6, lufsI: -14)),
            .init(id: "loud: −1.5 dBTP, −9 LUFS-I", face: metering(truePeak: -1.5, lufsI: -9)),
            .init(id: "over: +0.4 dBTP, limiter", face: metering(truePeak: 0.4, lufsI: -7, limited: true)),
            .init(id: "Reduce Motion", face: .still(.meteringStill)),
            .init(id: "bypassed", face: .still(.bypassed)),
            .init(id: "starting / waiting", face: .still(.waiting)),
            .init(id: "safe mode", face: .still(.safeMode)),
            .init(id: "failed", face: .still(.failed)),
        ]
    }

    /// A pixel-exact bitmap of `face` at `scale` (1 or 2), as a template image (the renderer's own bitmap).
    static func bitmap(_ face: MenuBarMeterFace, scale: Int) -> NSImage {
        let img = NSImage(size: MenuBarMeterRenderer.size)
        img.addRepresentation(MenuBarMeterRenderer.bitmap(face, scale: scale))
        img.isTemplate = true
        return img
    }

    struct Sheet: View {
        let scale: Int

        var body: some View {
            let cols = Array(repeating: GridItem(.fixed(196), spacing: 12), count: 6)
            VStack(alignment: .leading, spacing: 10) {
                Text("Menu-bar meter icon (needle dBTP, tick LUFS-I) · @\(scale)x pixels shown ×\(8 / scale) (8× point size)")
                    .font(.headline)
                LazyVGrid(columns: cols, alignment: .leading, spacing: 14) {
                    ForEach(MenuBarIconPreviews.samples) { s in
                        VStack(alignment: .leading, spacing: 6) {
                            Image(nsImage: MenuBarIconPreviews.bitmap(s.face, scale: scale))
                                .renderingMode(.template).interpolation(.none).resizable()
                                .frame(width: 22 * 8, height: 16 * 8)
                                .foregroundStyle(.primary)
                                .background(Color.secondary.opacity(0.08))
                            HStack(spacing: 8) {
                                strip(s.face, highlighted: false)
                                strip(s.face, highlighted: true)
                                Text(s.id).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                }
            }
            .padding(16)
        }

        /// Actual size (1 pt = 1 pt) on a menu-bar-like strip; highlighted = white on the accent colour.
        private func strip(_ face: MenuBarMeterFace, highlighted: Bool) -> some View {
            Image(nsImage: MenuBarIconPreviews.bitmap(face, scale: 2))
                .renderingMode(.template)
                .foregroundStyle(highlighted ? Color.white : Color.primary)
                .frame(width: 30, height: 22)
                .background(highlighted ? Color.accentColor : Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
        }
    }

    static func render(save: (String, AnyView, CGSize, Bool) -> Void) -> [String] {
        let size = CGSize(width: 1290, height: 470)
        for scale in [2, 1] {
            for dark in [false, true] {
                save("menubar-icon-\(scale)x-\(dark ? "dark" : "light")", AnyView(Sheet(scale: scale)), size, dark)
            }
        }
        return []
    }
}
