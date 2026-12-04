import AppKit
import SwiftUI

/// The menu-bar icon's faces (T60), enlarged with visible pixels: the @2x bitmap ×4 or the @1x bitmap ×8 (both 8× the
/// point size), plus actual size on a plain and a highlighted menu-bar strip. One sheet per scale and appearance.
@MainActor
enum MenuBarIconPreviews {
    struct Sample: Identifiable {
        let id: String
        let face: MenuBarMeterFace
    }

    /// The live meter after `seconds` of a steady signal (real ballistics, so the faces are ones the icon shows).
    static func metering(rms: Double?, peak: Double?, limited: Bool = false, seconds: Double = 2) -> MenuBarMeterFace {
        var m = MenuBarMeterModel()
        let dt = 1 / MenuBarMeterModel.framesPerSecond
        var t = 0.0, frames = 0
        while t < seconds {
            m.advance(rmsDBFS: rms, peakDBFS: peak, limitedFrames: limited ? frames : 0, dt: dt)
            t += dt; frames += 100
        }
        return m.face
    }

    static var samples: [Sample] {
        [
            .init(id: "rest (silent)", face: metering(rms: nil, peak: nil)),
            .init(id: "−24 dBFS RMS", face: metering(rms: -24, peak: -12)),
            .init(id: "−14 dBFS (≈ −4 VU)", face: metering(rms: -14, peak: -4)),
            .init(id: "−8 dBFS (≈ +2 VU)", face: metering(rms: -8, peak: -2.5)),
            .init(id: "pinned, limiter", face: metering(rms: -3, peak: 0, limited: true)),
            .init(id: "Reduce Motion", face: .still(.meteringStill)),
            .init(id: "bypassed", face: .still(.bypassed)),
            .init(id: "starting / waiting", face: .still(.waiting)),
            .init(id: "safe mode", face: .still(.safeMode)),
            .init(id: "failed", face: .still(.failed)),
        ]
    }

    /// A pixel-exact bitmap of `face` at `scale` (1 or 2), as a template image.
    static func bitmap(_ face: MenuBarMeterFace, scale: Int) -> NSImage {
        let size = MenuBarMeterRenderer.size
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        if face.kind == .failed {
            let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            if let sym = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)?
                .withSymbolConfiguration(cfg) {
                let s = sym.size
                sym.draw(in: CGRect(x: (size.width - s.width) / 2, y: (size.height - s.height) / 2, width: s.width, height: s.height))
            }
        } else {
            MenuBarMeterRenderer.draw(face)
        }
        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: size)
        img.addRepresentation(rep)
        img.isTemplate = true
        return img
    }

    struct Sheet: View {
        let scale: Int

        var body: some View {
            let cols = Array(repeating: GridItem(.fixed(196), spacing: 12), count: 5)
            VStack(alignment: .leading, spacing: 10) {
                Text("Menu-bar VU icon · @\(scale)x pixels shown ×\(8 / scale) (8× point size)")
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
        let size = CGSize(width: 1080, height: 470)
        for scale in [2, 1] {
            for dark in [false, true] {
                save("menubar-icon-\(scale)x-\(dark ? "dark" : "light")", AnyView(Sheet(scale: scale)), size, dark)
            }
        }
        return []
    }
}
