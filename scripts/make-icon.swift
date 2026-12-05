#!/usr/bin/env swift
// Draws the MonitorPower app icon (T63) on the standard macOS icon tile (824 × 824 continuous-corner tile centred on
// the 1024 grid, soft drop shadow). Everything is drawn here with CoreGraphics: no fonts, images or other artwork.
//
//   swift scripts/make-icon.swift <outdir> [--variant <name>] [--no-icns]
//
// The committed icon is `sweep` (the default): a VU-style dial on a neutral dark tile whose scale arc is a frequency
// response, ragged (measured, the app's blue) before the needle and smooth and glowing (corrected, the app's mint)
// after it, settling onto the app's amber dashed target; colours from the app's dark palette (see SweepPalette).
// 32 and 16 px have their own simplified drawings (no ticks, thick two-colour arc, short needle).
// Other variants: sweep-warm (same on the warm graphite tile), sweep-original (the concept's first colours),
// classic (cream VU dial with an amber target curve and "MP"), classic-vu (cream dial, "VU"), curve-inline,
// curve-fill, hooded, dark, cream.
//
// Writes <outdir>/AppIcon.iconset (16, 32, 128, 256, 512 pt at @1x and @2x), <outdir>/AppIcon.icns (iconutil) and
// <outdir>/AppIcon-1024.png. To update the committed files:
//
//   swift scripts/make-icon.swift /tmp/icon && cp /tmp/icon/AppIcon.icns Resources/AppIcon.icns \
//       && cp /tmp/icon/AppIcon-1024.png Resources/AppIcon-1024.png
//
// The classic dials follow the menu-bar meter (Sources/MPAppKit/Views/MenuBarIconView.swift): needle pivoting from
// the bottom centre, ±45° sweep, amplitude-proportional VU scale (−20…+3 VU), red zone from 0 VU to the right stop.
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Options

var args = Array(CommandLine.arguments.dropFirst())
var variantName = "sweep"
var makeICNS = true
var outDir: String?
while !args.isEmpty {
    let a = args.removeFirst()
    switch a {
    case "--variant": variantName = args.isEmpty ? "" : args.removeFirst()
    case "--no-icns": makeICNS = false
    case "-h", "--help":
        print("usage: swift scripts/make-icon.swift <outdir> [--variant <name>] [--no-icns]")
        exit(0)
    default:
        if a.hasPrefix("-") { FileHandle.standardError.write("unknown option \(a)\n".data(using: .utf8)!); exit(64) }
        outDir = a
    }
}
guard let outDir else {
    FileHandle.standardError.write("usage: swift scripts/make-icon.swift <outdir> [--variant <name>]\n".data(using: .utf8)!)
    exit(64)
}

// MARK: - Geometry helpers (1024-unit canvas, origin bottom-left)

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
}

/// A rounded rectangle with continuous (curvature-continuous) corners: each corner is a superellipse quadrant spanning
/// 1.528 × `radius` along each edge, which matches the look of Apple's icon tile with the template's 185.4 radius.
func continuousRect(_ r: CGRect, radius: CGFloat, exponent n: CGFloat = 3.2) -> CGPath {
    let e = min(radius * 1.528, min(r.width, r.height) / 2)
    let p = CGMutablePath()
    let steps = 48
    // Corners: (corner point, x direction into the rect, y direction into the rect), counter-clockwise from bottom-right.
    let corners: [(CGPoint, CGFloat, CGFloat)] = [
        (CGPoint(x: r.maxX, y: r.minY), -1, 1), (CGPoint(x: r.maxX, y: r.maxY), -1, -1),
        (CGPoint(x: r.minX, y: r.maxY), 1, -1), (CGPoint(x: r.minX, y: r.minY), 1, 1),
    ]
    for (i, (c, dx, dy)) in corners.enumerated() {
        // Quadrant centre sits `e` in from the corner on both axes; sweep from the edge before to the edge after.
        let cx = c.x + dx * e, cy = c.y + dy * e
        for s in 0...steps {
            let t = CGFloat(s) / CGFloat(steps) * .pi / 2
            // Parametric superellipse: x = e·cos^(2/n), y = e·sin^(2/n).
            let ct = pow(cos(t), 2 / n), st = pow(sin(t), 2 / n)
            // Start on the edge that precedes this corner (counter-clockwise order).
            let (ux, uy): (CGFloat, CGFloat)
            switch i {
            case 0: (ux, uy) = (st, ct)   // bottom edge → right edge
            case 1: (ux, uy) = (ct, st)   // right edge → top edge
            case 2: (ux, uy) = (st, ct)   // top edge → left edge
            default: (ux, uy) = (ct, st)  // left edge → bottom edge
            }
            let pt = CGPoint(x: cx - dx * e * ux, y: cy - dy * e * uy)
            if i == 0 && s == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
    }
    p.closeSubpath()
    return p
}

/// Point at `radius` from `c` along `deg` degrees from vertical (+ = clockwise / right).
func polar(_ c: CGPoint, _ deg: CGFloat, _ radius: CGFloat) -> CGPoint {
    let a = deg * .pi / 180
    return CGPoint(x: c.x + radius * sin(a), y: c.y + radius * cos(a))
}

func arcPath(_ c: CGPoint, _ radius: CGFloat, from: CGFloat, to: CGFloat) -> CGPath {
    let p = CGMutablePath()
    p.addArc(center: c, radius: radius, startAngle: (90 - from) * .pi / 180, endAngle: (90 - to) * .pi / 180,
             clockwise: true)
    return p
}

/// CGContext shadows are in device pixels, not user space: scale canvas-unit offsets and blurs by this.
var shadowScale: CGFloat = 1
func devSize(_ s: CGSize) -> CGSize { CGSize(width: s.width * shadowScale, height: s.height * shadowScale) }

// MARK: - VU scale (same law as VUScale in MenuBarMeterModel.swift)

/// Needle sweep either side of vertical: ±45° like the menu-bar meter; wider at 32 and 16 px, where a flatter arc
/// would read as a straight bar.
var halfSweep: CGFloat = 45
let maxVU: CGFloat = 3
func vuAngle(_ vu: CGFloat) -> CGFloat {
    let pos = min(1, max(0, pow(10, (vu - maxVU) / 20)))
    return (pos * 2 - 1) * halfSweep
}
var redStart: CGFloat { vuAngle(0) }
/// Needle at rest: two-thirds of the sweep, just short of the red zone (−0.6 VU).
var needleAngle: CGFloat { vuAngle(-0.6) }

// MARK: - Styles

struct Style {
    var tileTop: CGColor, tileBottom: CGColor, tileEdge: CGColor
    var faceCentre: CGColor, faceEdge: CGColor
    var ink: CGColor, red: CGColor, needle: CGColor, cap: CGColor, capHighlight: CGColor
    var windowInset: CGFloat        // dial window inset from the tile edge (0 = the tile is the face)
    var glow: CGColor?              // extra backlight bloom at the bottom of the dial
    var glass: CGFloat              // glass highlight strength
    var needleGlow: CGColor?
    var hood = false                // dark pivot housing at the bottom of the dial
    var hoodRadius: CGFloat = 112
    var hoodDrop: CGFloat = 36      // hood centre below the pivot
    var legend = "MP"               // dial legend at ≥ 256 px: "MP" or "VU", drawn as strokes
    var curve = CurveStyle.none     // target curve wrapped around the scale (≥ 64 px)
    var curveColor: CGColor?        // accent colour for the floating curve (nil = the red)
}

enum CurveStyle { case none, inline, accent, filled }

let styles: [String: Style] = [
    // Dark meter housing with a warm cream, backlit window: the classic studio VU meter.
    "classic": Style(tileTop: rgb(0x34302c), tileBottom: rgb(0x151312), tileEdge: rgb(0x6a645c),
                     faceCentre: rgb(0xfff4d2), faceEdge: rgb(0xe9cf8e),
                     ink: rgb(0x1d1a17), red: rgb(0xc8261c), needle: rgb(0x141210), cap: rgb(0x1b1917),
                     capHighlight: rgb(0x5a554f), windowInset: 64, glow: rgb(0xfff0b8, 0.55), glass: 0.36,
                     needleGlow: nil, curve: .accent, curveColor: rgb(0xc8720e)),
    // Dark modern: black glass, charcoal dial with a warm amber scale and an orange needle.
    "dark": Style(tileTop: rgb(0x26282c), tileBottom: rgb(0x0b0c0e), tileEdge: rgb(0x55585e),
                  faceCentre: rgb(0x2b2a29), faceEdge: rgb(0x121212),
                  ink: rgb(0xf3e3bf), red: rgb(0xff4b3a), needle: rgb(0xffa630), cap: rgb(0x0e0e0f),
                  capHighlight: rgb(0x4a4c50), windowInset: 74, glow: rgb(0xffb347, 0.22), glass: 0.16,
                  needleGlow: rgb(0xff9a2a, 0.7), hood: true, legend: "VU"),
    // The whole tile is the cream face, inside a thin dark bezel.
    "cream": Style(tileTop: rgb(0x2a2725), tileBottom: rgb(0x121110), tileEdge: rgb(0x6a645c),
                   faceCentre: rgb(0xfff6da), faceEdge: rgb(0xeed69a),
                   ink: rgb(0x1d1a17), red: rgb(0xc8261c), needle: rgb(0x141210), cap: rgb(0x1b1917),
                   capHighlight: rgb(0x5a554f), windowInset: 22, glow: rgb(0xfff0b8, 0.5), glass: 0.32,
                   needleGlow: nil, legend: "VU"),
]
var allStyles = styles
allStyles["hooded"] = { var p = styles["classic"]!; p.hood = true; p.windowInset = 74; p.legend = "VU"; return p }()
allStyles["classic-vu"] = { var p = styles["classic"]!; p.legend = "VU"; p.curve = .none; return p }()
allStyles["curve-inline"] = { var p = styles["classic"]!; p.curve = .inline; return p }()
allStyles["curve-accent"] = { var p = styles["classic"]!; p.curve = .accent; return p }()
allStyles["curve-fill"] = { var p = styles["classic"]!; p.curve = .filled; return p }()
guard let style = sweeps[variantName] != nil ? styles["classic"] : allStyles[variantName] else {
    FileHandle.standardError.write("unknown variant \(variantName)\n".data(using: .utf8)!)
    exit(64)
}

// MARK: - Drawing

enum Detail { case small, medium, full }

let tileRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let tileRadius: CGFloat = 185.4

func draw(_ ctx: CGContext, pixels: Int, style s: Style) {
    let detail: Detail = pixels <= 32 ? .small : (pixels <= 128 ? .medium : .full)
    let px = 1024 / CGFloat(pixels)           // one output pixel in canvas units
    let tile = continuousRect(tileRect, radius: tileRadius)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!

    func linear(_ colors: [CGColor], _ locs: [CGFloat], from a: CGPoint, to b: CGPoint) {
        let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locs)!
        ctx.drawLinearGradient(g, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    func radial(_ colors: [CGColor], _ locs: [CGFloat], centre: CGPoint, radius: CGFloat) {
        let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locs)!
        ctx.drawRadialGradient(g, startCenter: centre, startRadius: 0, endCenter: centre, endRadius: radius,
                               options: [.drawsAfterEndLocation])
    }

    // Tile with the template's drop shadow (smaller sizes: tighter, so it doesn't smear).
    ctx.saveGState()
    ctx.setShadow(offset: devSize(CGSize(width: 0, height: -10)), blur: shadowScale * (detail == .small ? 8 : 20), color: rgb(0x000000, 0.38))
    ctx.addPath(tile); ctx.setFillColor(s.tileBottom); ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(tile); ctx.clip()
    linear([s.tileTop, s.tileBottom], [0, 1], from: CGPoint(x: 512, y: tileRect.maxY), to: CGPoint(x: 512, y: tileRect.minY))
    ctx.restoreGState()
    // Bevel: light top edge, dark bottom edge.
    ctx.saveGState()
    ctx.addPath(tile); ctx.clip()
    ctx.addPath(tile); ctx.setLineWidth(max(6, 2 * px))
    ctx.replacePathWithStrokedPath(); ctx.clip()
    linear([s.tileEdge, s.tileEdge.copy(alpha: 0)!, rgb(0x000000, 0.5)], [0, 0.45, 1],
           from: CGPoint(x: 512, y: tileRect.maxY), to: CGPoint(x: 512, y: tileRect.minY))
    ctx.restoreGState()

    // Dial window. Small sizes use a smaller inset so the dial is as big as possible.
    var inset = s.windowInset
    if detail == .small { inset = min(inset, pixels <= 16 ? 40 : 48) }
    let win = tileRect.insetBy(dx: inset, dy: inset)
    let winRadius = max(36, tileRadius - inset * 0.85)
    let window = continuousRect(win, radius: winRadius)

    // Window recess: a dark rim just outside the window.
    if inset > 30 {
        ctx.saveGState()
        ctx.addPath(continuousRect(win.insetBy(dx: -10, dy: -10), radius: winRadius + 10))
        ctx.setFillColor(rgb(0x000000, 0.55)); ctx.fillPath()
        ctx.restoreGState()
    }

    // Backlit face.
    ctx.saveGState()
    ctx.addPath(window); ctx.clip()
    let lampCentre = CGPoint(x: 512, y: win.minY + win.height * 0.30)
    radial([s.faceCentre, s.faceEdge], [0, 1], centre: lampCentre, radius: win.width * (detail == .small ? 1.1 : 0.78))
    if let glow = s.glow {
        radial([glow, glow.copy(alpha: 0)!], [0, 1], centre: lampCentre, radius: win.width * 0.45)
    }
    ctx.restoreGState()

    // Scale.
    // Stroke widths: canvas units at large sizes, whole output pixels at the small ones.
    let line: (CGFloat) -> CGFloat = { units in max(units, px * 0.9) }  // never thinner than ~1 output pixel
    let tiny = pixels <= 16
    halfSweep = tiny ? 70 : (detail == .small ? 52 : 45)
    let arcWidth: CGFloat = detail == .small ? px * (tiny ? 1.4 : 1.3) : (detail == .medium ? 12 : 7)
    let redWidth: CGFloat = detail == .small ? px * (tiny ? 1.4 : 1.8) : (detail == .medium ? 30 : 22)
    let tickLen: CGFloat = detail == .small ? px * 2.2 : (detail == .medium ? 64 : 58)
    let needleW: CGFloat = detail == .small ? px * (tiny ? 1.2 : 1.3) : (detail == .medium ? 14 : 9)
    let capR: CGFloat = detail == .small ? px * (tiny ? 1.0 : 1.3) : 30

    // Target curve (large and medium sizes): a room-target shape (raised bass shelf on the left, then a gentle
    // downward tilt) bent around the scale. `curveLift(a)` is its height above the tick tops at needle angle `a`.
    let curve = detail == .small ? .none : s.curve
    let curveAmp: CGFloat = detail == .medium ? 40 : 46
    let curveGap: CGFloat = curve == .inline ? 0 : (detail == .medium ? 18 : 16)
    func targetShape(_ t: CGFloat) -> CGFloat {      // t = 0 (left stop) … 1 (right stop); ≈ +1 bass … −0.45 treble
        func smooth(_ e0: CGFloat, _ e1: CGFloat, _ x: CGFloat) -> CGFloat {
            let u = min(1, max(0, (x - e0) / (e1 - e0))); return u * u * (3 - 2 * u)
        }
        return 1 - smooth(0.08, 0.34, t) - 0.4 * smooth(0.34, 1.0, t)
    }
    func curveLift(_ a: CGFloat) -> CGFloat { curveGap + curveAmp * targetShape((a / halfSweep + 1) / 2) }

    // Outermost element above the arc (ticks / red band / curve / needle tip).
    let curveTop: CGFloat = curve == .none ? 0 : curveLift(-halfSweep) + 6
    let outer = detail == .small ? redWidth + 8 : max(tickLen + (curve == .none ? 0 : curveLift(0)), redWidth + 4) + 8
    // The ±45° scale is wide and shallow: its width sets the radius, then the dial is centred vertically.
    let sideMargin: CGFloat = detail == .small ? 34 : (curve == .none ? 44 : 40)
    let endExtent = detail == .small ? redWidth : tickLen + curveTop
    let R = (win.width / 2 - sideMargin) / sin(halfSweep * .pi / 180) - endExtent * 0.72
    let dialHeight = R + outer + capR
    let pivot = CGPoint(x: 512, y: win.midY - dialHeight / 2 + capR + (detail == .small ? 36 : 10))
    let tickTop = R + tickLen
    func curvePath(_ from: CGFloat, _ to: CGFloat, base: CGFloat) -> CGMutablePath {
        let p = CGMutablePath(), n = 160
        for i in 0...n {
            let a = from + (to - from) * CGFloat(i) / CGFloat(n)
            let pt = polar(pivot, a, base + curveLift(a))
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        return p
    }

    ctx.saveGState()
    ctx.addPath(window); ctx.clip()
    ctx.setLineCap(.butt)

    // Soft fill between the scale and the curve (treatment c), under everything else.
    if curve == .filled, let cc = s.curveColor {
        let f = curvePath(-halfSweep, halfSweep, base: tickTop)
        f.addArc(center: pivot, radius: R, startAngle: (90 - halfSweep) * .pi / 180,
                 endAngle: (90 + halfSweep) * .pi / 180, clockwise: false)
        f.closeSubpath()
        ctx.saveGState()
        ctx.addPath(f); ctx.clip()
        linear([cc.copy(alpha: 0.30)!, cc.copy(alpha: 0.04)!], [0, 1],
               from: CGPoint(x: 512, y: pivot.y + tickTop + curveAmp), to: CGPoint(x: 512, y: pivot.y + R * 0.75))
        ctx.restoreGState()
    }

    // Red zone: a band just outside the main arc (with the inline curve, the red curve segment and ticks mark it).
    if curve != .inline {
    let redR = tiny ? R : R + redWidth / 2 + (detail == .small ? -arcWidth / 2 : 4)
    ctx.addPath(arcPath(pivot, redR, from: redStart, to: halfSweep))
    ctx.setStrokeColor(s.red); ctx.setLineWidth(redWidth); ctx.strokePath()
    }

    // Main arc (black part ends where the red begins at small sizes, so the red reads as the continuation). With the
    // inline curve the curve is the scale line instead, at the tick tops.
    if curve != .inline {
        ctx.setStrokeColor(s.ink); ctx.setLineCap(.butt)
        ctx.addPath(arcPath(pivot, R, from: -halfSweep, to: detail == .small ? redStart : halfSweep))
        ctx.setLineWidth(line(arcWidth)); ctx.strokePath()
    }

    // Ticks: major ticks cross the arc outward; minor ticks inward only.
    switch detail {
    case .small:
        // 32 px: three ticks; 16 px: none (arc, red end and needle only).
        if pixels > 16 {
            for vu: CGFloat in [-10, -5, -2] {
                let a = vuAngle(vu)
                ctx.move(to: polar(pivot, a, R - tickLen)); ctx.addLine(to: polar(pivot, a, R))
            }
            ctx.setLineWidth(px * 1.0); ctx.strokePath()
        }
    case .medium, .full:
        let majors: [CGFloat] = [-20, -10, -7, -5, -3, -2, -1, 0, 1, 2, 3]
        for vu in majors {
            let a = vuAngle(vu)
            let top = curve == .inline ? tickTop + curveLift(a) : tickTop
            ctx.move(to: polar(pivot, a, R - arcWidth / 2)); ctx.addLine(to: polar(pivot, a, top))
            ctx.setStrokeColor(vu > 0 ? s.red : s.ink)
            ctx.setLineWidth(line(detail == .medium ? 14 : 8)); ctx.strokePath()
        }
        if detail == .full {
            let minors: [CGFloat] = [-15, -8.5, -6, -4, -2.5, -1.5, -0.5, 0.5, 1.5, 2.5]
            for vu in minors {
                let a = vuAngle(vu)
                let len: CGFloat = curve == .inline ? (tickLen + curveLift(a)) * 0.55 : 30
                ctx.move(to: polar(pivot, a, R - (curve == .inline ? arcWidth / 2 : 0))); ctx.addLine(to: polar(pivot, a, R + len))
                ctx.setStrokeColor(vu > 0 ? s.red : s.ink); ctx.setLineWidth(line(5)); ctx.strokePath()
            }
            // Lower (percent) scale: a thin inner arc with a few ticks, as on real VU meters.
            let r2 = R - 70
            ctx.setStrokeColor(s.ink.copy(alpha: 0.7)!)
            ctx.addPath(arcPath(pivot, r2, from: -halfSweep, to: halfSweep)); ctx.setLineWidth(line(3)); ctx.strokePath()
            for i in 0...10 {
                let a = (CGFloat(i) / 10 * 2 - 1) * halfSweep
                ctx.move(to: polar(pivot, a, r2)); ctx.addLine(to: polar(pivot, a, r2 - (i % 5 == 0 ? 26 : 16)))
            }
            ctx.setLineWidth(line(4)); ctx.strokePath()

            // − and + marks at the ends of the scale: above the tick ends, or (with a curve, which takes that room)
            // just beyond the ends of the arc.
            let minus: CGPoint, plus: CGPoint
            if curve == .none {
                let mR = R + tickLen + 40
                minus = polar(pivot, -halfSweep + 9, mR); plus = polar(pivot, halfSweep - 9, mR)
            } else {
                minus = polar(pivot, -halfSweep - 7, R - 4); plus = polar(pivot, halfSweep + 7, R - 4)
            }
            ctx.setLineCap(.round); ctx.setLineWidth(line(9))
            ctx.setStrokeColor(s.ink)
            ctx.move(to: CGPoint(x: minus.x - 16, y: minus.y)); ctx.addLine(to: CGPoint(x: minus.x + 16, y: minus.y))
            ctx.strokePath()
            ctx.setStrokeColor(s.red)
            ctx.move(to: CGPoint(x: plus.x - 16, y: plus.y)); ctx.addLine(to: CGPoint(x: plus.x + 16, y: plus.y))
            ctx.move(to: CGPoint(x: plus.x, y: plus.y - 16)); ctx.addLine(to: CGPoint(x: plus.x, y: plus.y + 16))
            ctx.strokePath()

            drawLegend(ctx, s.legend, pivot: pivot, R: R, ink: s.ink, width: line(9))
            ctx.setLineCap(.butt)
        }
    }

    // The target curve itself, over the ticks.
    if curve != .none {
        let cw: CGFloat = detail == .medium ? 14 : (curve == .inline ? 10 : 11)
        ctx.saveGState()
        ctx.setLineCap(.round); ctx.setLineJoin(.round)
        if curve == .inline {
            // Black up to the red zone, red after it, like the scale it replaces.
            ctx.addPath(curvePath(-halfSweep, redStart, base: tickTop)); ctx.setStrokeColor(s.ink)
            ctx.setLineWidth(line(cw)); ctx.strokePath()
            ctx.addPath(curvePath(redStart, halfSweep, base: tickTop)); ctx.setStrokeColor(s.red)
            ctx.setLineWidth(line(cw)); ctx.strokePath()
        } else {
            let cc = s.curveColor ?? s.red
            ctx.setShadow(offset: devSize(CGSize(width: 0, height: -2)), blur: shadowScale * 4, color: rgb(0x5a3a00, 0.25))
            ctx.addPath(curvePath(-halfSweep, halfSweep, base: tickTop)); ctx.setStrokeColor(cc)
            ctx.setLineWidth(line(cw)); ctx.strokePath()
        }
        ctx.restoreGState()
    }

    // Pivot housing (large sizes, if the style has one): a dark dome over the bottom of the dial, under the needle.
    if s.hood && detail != .small {
        let hood = CGMutablePath()
        let hc = CGPoint(x: pivot.x, y: pivot.y - s.hoodDrop)
        hood.addArc(center: hc, radius: s.hoodRadius, startAngle: 0, endAngle: .pi, clockwise: false)
        hood.addLine(to: CGPoint(x: hc.x - s.hoodRadius, y: win.minY - 40))
        hood.addLine(to: CGPoint(x: hc.x + s.hoodRadius, y: win.minY - 40))
        hood.closeSubpath()
        ctx.saveGState()
        ctx.setShadow(offset: devSize(CGSize(width: 0, height: 4)), blur: shadowScale * 16, color: rgb(0x000000, 0.4))
        ctx.addPath(hood); ctx.setFillColor(s.cap); ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(hood); ctx.clip()
        linear([s.capHighlight, s.cap], [0, 1], from: CGPoint(x: 512, y: hc.y + s.hoodRadius),
               to: CGPoint(x: 512, y: hc.y + s.hoodRadius * 0.2))
        ctx.restoreGState()
    }

    // Needle with a soft shadow on the dial (or a glow on the dark face): slightly tapered, pivot to tip.
    let needleLen = tiny ? R - arcWidth * 1.2
        : (detail == .small ? R + redWidth : tickTop + (curve == .none ? 0 : curveLift(needleAngle) - 4))
    let tip = polar(pivot, needleAngle, needleLen)
    ctx.saveGState()
    if let g = s.needleGlow {
        ctx.setShadow(offset: devSize(.zero), blur: shadowScale * (detail == .small ? 10 : 26), color: g)
    } else if detail != .small {
        ctx.setShadow(offset: devSize(CGSize(width: 10, height: -12)), blur: shadowScale * 14, color: rgb(0x3a2a00, 0.35))
    }
    let perp = needleAngle + 90
    let baseHalf = needleW * 0.75, tipHalf = needleW * (detail == .small ? 0.5 : 0.32)
    let n = CGMutablePath()
    n.move(to: polar(pivot, perp, baseHalf)); n.addLine(to: polar(tip, perp, tipHalf))
    n.addLine(to: polar(tip, perp, -tipHalf)); n.addLine(to: polar(pivot, perp, -baseHalf)); n.closeSubpath()
    ctx.addPath(n); ctx.setFillColor(s.needle); ctx.fillPath()
    ctx.restoreGState()

    // Pivot cap over the needle root.
    ctx.saveGState()
    ctx.setShadow(offset: devSize(CGSize(width: 0, height: -4)), blur: shadowScale * 8, color: rgb(0x000000, detail == .small ? 0 : 0.4))
    ctx.addEllipse(in: CGRect(x: pivot.x - capR, y: pivot.y - capR, width: 2 * capR, height: 2 * capR))
    ctx.setFillColor(s.cap); ctx.fillPath()
    ctx.restoreGState()
    if detail != .small {
        ctx.saveGState()
        ctx.addEllipse(in: CGRect(x: pivot.x - capR, y: pivot.y - capR, width: 2 * capR, height: 2 * capR))
        ctx.clip()
        radial([s.capHighlight, s.cap], [0, 1], centre: CGPoint(x: pivot.x - capR * 0.3, y: pivot.y + capR * 0.35),
               radius: capR * 1.3)
        ctx.restoreGState()
    }
    ctx.restoreGState()  // window clip

    // Inner shadow along the top of the window, then the glass highlight.
    ctx.saveGState()
    ctx.addPath(window); ctx.clip()
    let ring = CGMutablePath()
    ring.addRect(tileRect.insetBy(dx: -200, dy: -200)); ring.addPath(window)
    ctx.setShadow(offset: devSize(CGSize(width: 0, height: -14)), blur: shadowScale * (detail == .small ? 10 : 30),
                  color: rgb(0x000000, detail == .small ? 0.3 : 0.6))
    ctx.addPath(ring); ctx.setFillColor(rgb(0x000000)); ctx.fillPath(using: .evenOdd)
    ctx.restoreGState()

    if s.glass > 0 && detail != .small {
        ctx.saveGState()
        ctx.addPath(window); ctx.clip()
        // Upper glass reflection bounded by a gentle curve.
        let g = CGMutablePath()
        g.move(to: CGPoint(x: win.minX - 10, y: win.maxY + 10))
        g.addLine(to: CGPoint(x: win.minX - 10, y: win.minY + win.height * 0.62))
        g.addCurve(to: CGPoint(x: win.maxX + 10, y: win.minY + win.height * 0.80),
                   control1: CGPoint(x: win.minX + win.width * 0.35, y: win.minY + win.height * 0.70),
                   control2: CGPoint(x: win.minX + win.width * 0.70, y: win.minY + win.height * 0.80))
        g.addLine(to: CGPoint(x: win.maxX + 10, y: win.maxY + 10))
        g.closeSubpath()
        ctx.addPath(g); ctx.clip()
        linear([rgb(0xffffff, s.glass), rgb(0xffffff, s.glass * 0.15)], [0, 1],
               from: CGPoint(x: 512, y: win.maxY), to: CGPoint(x: 512, y: win.minY + win.height * 0.62))
        ctx.restoreGState()
    }

    // Hairline window edge.
    ctx.addPath(window); ctx.setStrokeColor(rgb(0x000000, 0.45)); ctx.setLineWidth(max(3, px)); ctx.strokePath()
}

/// The dial legend ("MP" or "VU"), drawn as round-capped strokes (no fonts): centred under the scale, nudged left so
/// the resting needle passes clear of the last letter.
func drawLegend(_ ctx: CGContext, _ text: String, pivot: CGPoint, R: CGFloat, ink: CGColor, width: CGFloat) {
    let h: CGFloat = 46
    let y0 = pivot.y + R * 0.45 - h / 2
    // Glyph outlines in a local box (origin bottom-left), with advance widths.
    var glyphs: [(CGFloat, (CGMutablePath, CGFloat) -> Void)] = []
    for ch in text {
        switch ch {
        case "V":
            glyphs.append((34, { p, x in
                p.move(to: CGPoint(x: x, y: y0 + h)); p.addLine(to: CGPoint(x: x + 17, y: y0))
                p.addLine(to: CGPoint(x: x + 34, y: y0 + h)) }))
        case "U":
            glyphs.append((34, { p, x in
                p.move(to: CGPoint(x: x, y: y0 + h)); p.addLine(to: CGPoint(x: x, y: y0 + 17))
                p.addArc(center: CGPoint(x: x + 17, y: y0 + 17), radius: 17, startAngle: .pi, endAngle: 0, clockwise: false)
                p.addLine(to: CGPoint(x: x + 34, y: y0 + h)) }))
        case "M":
            glyphs.append((42, { p, x in
                p.move(to: CGPoint(x: x, y: y0)); p.addLine(to: CGPoint(x: x, y: y0 + h))
                p.addLine(to: CGPoint(x: x + 21, y: y0 + h * 0.36)); p.addLine(to: CGPoint(x: x + 42, y: y0 + h))
                p.addLine(to: CGPoint(x: x + 42, y: y0)) }))
        case "P":
            glyphs.append((30, { p, x in
                let r = h * 0.28
                p.move(to: CGPoint(x: x, y: y0)); p.addLine(to: CGPoint(x: x, y: y0 + h))
                p.addLine(to: CGPoint(x: x + 30 - r, y: y0 + h))
                p.addArc(center: CGPoint(x: x + 30 - r, y: y0 + h - r), radius: r, startAngle: .pi / 2,
                         endAngle: -.pi / 2, clockwise: true)
                p.addLine(to: CGPoint(x: x, y: y0 + h - 2 * r)) }))
        default: break
        }
    }
    let gap: CGFloat = text == "MP" ? 20 : 16
    let total = glyphs.reduce(0) { $0 + $1.0 } + gap * CGFloat(max(0, glyphs.count - 1))
    let needleX = pivot.x + (R * 0.45) * tan(needleAngle * .pi / 180)
    var x = min(512 - total / 2, needleX - 30 - total)
    let path = CGMutablePath()
    for (w, g) in glyphs { g(path, x); x += w + gap }
    ctx.saveGState()
    ctx.setStrokeColor(ink); ctx.setLineWidth(width); ctx.setLineCap(.round); ctx.setLineJoin(.round)
    ctx.addPath(path); ctx.strokePath()
    ctx.restoreGState()
}

// MARK: - Sweep (the committed icon)

/// Colours of the sweep icon. `app` takes them from the app's dark-appearance palette:
/// measured = SeriesStyle measurement dark #56B4E9 (PlotStyle.swift); at ≥ 64 px drawn subdued like the plot's
/// supporting curves (ResponsePlotView: 0.62–0.72 opacity), precomposited over the tile as opaque #488BB2;
/// corrected = SeriesStyle predicted dark #2CC79A (the plot's hero curve and the RTA/LiveSpectrumStyle colour);
/// target = SeriesStyle target dark #E69F00, dashed; tile = the dark window backgrounds #323232 / #1E1E1E.
struct SweepPalette {
    var tile: [CGColor]               // top → bottom
    var edge: CGColor                 // bevel highlight
    var bloom: CGColor                // backlight behind the dial
    var measured: CGColor, corrected: CGColor, target: CGColor?
    var ticks: CGColor, needle: CGColor
    var hood: CGColor, hoodHighlight: CGColor
    var measuredSmall: CGColor? = nil // brighter measured colour for 32 / 16 px (nil = `measured`)
}

/// (Computed, so it can be used by top-level code above its declaration.)
var sweeps: [String: SweepPalette] { [
    // App palette on a neutral dark tile (default).
    "sweep": SweepPalette(tile: [rgb(0x3a3a3c), rgb(0x232324), rgb(0x141415)], edge: rgb(0xffffff, 0.22),
                          bloom: rgb(0xffffff, 0.06), measured: rgb(0x488bb2), corrected: rgb(0x2cc79a),
                          target: rgb(0xe69f00, 0.9), ticks: rgb(0xffffff), needle: rgb(0xf4f4f4),
                          hood: rgb(0x111112), hoodHighlight: rgb(0x48484a), measuredSmall: rgb(0x56b4e9)),
    // App palette on the concept's warm graphite tile.
    "sweep-warm": SweepPalette(tile: [rgb(0x2d2a27), rgb(0x1a1816), rgb(0x0e0d0c)], edge: rgb(0xffe2b8, 0.3),
                               bloom: rgb(0xffb35c, 0.14), measured: rgb(0x4787ab), corrected: rgb(0x2cc79a),
                               target: rgb(0xe69f00, 0.9), ticks: rgb(0xf1e7d6), needle: rgb(0xf4f4f4),
                               hood: rgb(0x121110), hoodHighlight: rgb(0x4a4640), measuredSmall: rgb(0x56b4e9)),
    // The concept as first drawn (amber raw part, bright mint, cream needle, warm tile), for comparison.
    "sweep-original": SweepPalette(tile: [rgb(0x2d2a27), rgb(0x1a1816), rgb(0x0e0d0c)], edge: rgb(0xffe2b8, 0.3),
                                   bloom: rgb(0xffb35c, 0.20), measured: rgb(0xffa23a, 0.95), corrected: rgb(0x6dffcf),
                                   target: nil, ticks: rgb(0xf1e7d6), needle: rgb(0xfff4e0),
                                   hood: rgb(0x121110), hoodHighlight: rgb(0x4a4640)),
]
}

/// A VU-style dial whose scale arc is a frequency response: ragged (measured) before the needle, smooth and glowing
/// (corrected) after it, settling onto the dashed target. 32 and 16 px have their own simplified drawings.
func drawSweep(_ ctx: CGContext, pixels: Int, palette c: SweepPalette) {
    let detail: Detail = pixels <= 32 ? .small : (pixels <= 128 ? .medium : .full)
    let px = 1024 / CGFloat(pixels)
    let tiny = pixels <= 16
    let k = CGFloat(pixels) / 1024
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let tile = continuousRect(tileRect, radius: tileRadius)

    func linear(_ colors: [CGColor], _ locs: [CGFloat], from a: CGPoint, to b: CGPoint) {
        let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locs)!
        ctx.drawLinearGradient(g, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    func radial(_ colors: [CGColor], centre: CGPoint, radius: CGFloat) {
        let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
        ctx.drawRadialGradient(g, startCenter: centre, startRadius: 0, endCenter: centre, endRadius: radius,
                               options: [.drawsAfterEndLocation])
    }
    func clipped(_ path: CGPath, _ body: () -> Void) {
        ctx.saveGState(); ctx.addPath(path); ctx.clip(); body(); ctx.restoreGState()
    }
    func shadowed(_ offset: CGSize, _ blur: CGFloat, _ color: CGColor, _ body: () -> Void) {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: offset.width * k, height: offset.height * k), blur: blur * k, color: color)
        ctx.beginTransparencyLayer(auxiliaryInfo: nil); body(); ctx.endTransparencyLayer()
        ctx.restoreGState()
    }
    func fill(_ path: CGPath, _ color: CGColor) { ctx.addPath(path); ctx.setFillColor(color); ctx.fillPath() }
    func stroke(_ path: CGPath, _ color: CGColor, _ width: CGFloat, cap: CGLineCap = .round, dash: [CGFloat] = []) {
        ctx.saveGState()
        ctx.addPath(path); ctx.setStrokeColor(color); ctx.setLineWidth(width); ctx.setLineCap(cap)
        ctx.setLineJoin(.round); if !dash.isEmpty { ctx.setLineDash(phase: 0, lengths: dash) }
        ctx.strokePath(); ctx.restoreGState()
    }
    func smooth(_ e0: CGFloat, _ e1: CGFloat, _ x: CGFloat) -> CGFloat {
        let u = min(1, max(0, (x - e0) / (e1 - e0))); return u * u * (3 - 2 * u)
    }

    // Tile: drop shadow, vertical gradient.
    shadowed(CGSize(width: 0, height: -10), 20, rgb(0x000000, 0.38)) { fill(tile, c.tile.last!) }
    clipped(tile) {
        linear(c.tile, [0, 0.5, 1], from: CGPoint(x: 512, y: tileRect.maxY), to: CGPoint(x: 512, y: tileRect.minY))
    }

    // Geometry. Small sizes: larger, rounder arc (a wider sweep), the needle short and left of centre.
    let pivot = CGPoint(x: 512, y: tiny ? 300 : (detail == .small ? 318 : 296))
    let R: CGFloat = tiny ? 380 : (detail == .small ? 400 : 418)
    let half: CGFloat = tiny ? 66 : (detail == .small ? 58 : 54)
    let needleA: CGFloat = tiny ? -14 : (detail == .small ? -10 : -6)
    let lw: CGFloat = tiny ? px * 2.0 : (detail == .small ? px * 2.4 : (detail == .medium ? 34 : 24))
    let amp: CGFloat = tiny ? px * 1.3 : (detail == .small ? px * 1.3 : 50)

    /// Radial deviation of the measured response at needle angle `a`; zero from the needle on (corrected).
    func deviation(_ a: CGFloat) -> CGFloat {
        let t = (a + half) / (2 * half)
        let env = 1 - smooth(needleA - (detail == .small ? 18 : 26), needleA, a)
        let v: CGFloat
        switch detail {
        case .small: v = tiny ? sin(t * 2 * .pi * 1.6 + 0.2) : sin(t * 2 * .pi * 3.4 + 0.9)
        case .medium: v = 0.75 * sin(t * 2 * .pi * 2.4 + 0.5) + 0.3 * sin(t * 2 * .pi * 5.3 + 1.7)
        case .full: v = 0.62 * sin(t * 2 * .pi * 2.4 + 0.5) + 0.32 * sin(t * 2 * .pi * 5.3 + 1.7)
            + 0.14 * sin(t * 2 * .pi * 11 + 0.2)
        }
        return v * env * amp
    }
    var raw: [CGPoint] = [], fixed: [CGPoint] = []
    let n = 300
    for i in 0...n {
        let a = -half + 2 * half * CGFloat(i) / CGFloat(n)
        let p = polar(pivot, a, R + deviation(a))
        if a <= needleA + 0.5 { raw.append(p) }
        if a >= needleA - 0.5 { fixed.append(p) }
    }
    func polyline(_ pts: [CGPoint]) -> CGMutablePath { let p = CGMutablePath(); p.addLines(between: pts); return p }

    clipped(tile) {
        // Backlight bloom behind the dial.
        radial([c.bloom, c.bloom.copy(alpha: 0)!], centre: CGPoint(x: pivot.x, y: pivot.y + R * 0.55), radius: 520)

        // Inner scale: ticks under the arc (not at 32 / 16 px).
        if detail != .small {
            let count = detail == .full ? 20 : 10
            let r0 = R - 74
            for i in 0...count {
                let a = -half + 2 * half * CGFloat(i) / CGFloat(count)
                let major = i % 5 == 0
                stroke(polyline([polar(pivot, a, r0), polar(pivot, a, r0 - (major ? 46 : 24))]),
                       c.ticks.copy(alpha: major ? 0.5 : 0.26)!, max(major ? 9 : 5, px * 0.9), cap: .butt)
            }
            stroke(arcPath(pivot, r0, from: -half, to: half), c.ticks.copy(alpha: 0.26)!, max(4, px * 0.9), cap: .butt)
        }

        // Target: thin amber dashes along the line the corrected part settles onto (seen where the measured part
        // wanders off it).
        if let t = c.target, detail == .full {
            stroke(arcPath(pivot, R, from: -half, to: needleA), t, 7, cap: .round, dash: [26, 20])
        }

        // Measured part, then the corrected part with its glow.
        let glow = detail == .small ? 0 : (detail == .medium ? 26 : 40)
        if detail == .small {
            stroke(polyline(raw), c.measuredSmall ?? c.measured, lw * (tiny ? 0.85 : 0.8))
            stroke(polyline(fixed), c.corrected, lw)
        } else {
            stroke(polyline(raw), c.measured, lw * 0.8)
            shadowed(.zero, CGFloat(glow), c.corrected.copy(alpha: 0.8)!) { stroke(polyline(fixed), c.corrected, lw) }
        }

        // Needle: from the pivot through the arc (small sizes: short, stopping below the arc).
        let nw: CGFloat = detail == .small ? px * (tiny ? 0.5 : 0.7) : (detail == .medium ? 20 : 14)
        let tipR = detail == .small ? R - lw * 1.4 : R + 78
        let tip = polar(pivot, needleA, tipR)
        shadowed(.zero, detail == .small ? 0 : 20, rgb(0xffffff, 0.3)) {
            let perp = needleA + 90
            let p = CGMutablePath()
            p.move(to: polar(pivot, perp, nw)); p.addLine(to: polar(tip, perp, nw * 0.4))
            p.addLine(to: polar(tip, perp, -nw * 0.4)); p.addLine(to: polar(pivot, perp, -nw)); p.closeSubpath()
            fill(p, c.needle)
        }

        // Pivot: a dark dome cover (large) or a dot (small).
        if detail != .small {
            let hr: CGFloat = 118
            let hood = CGMutablePath()
            hood.addArc(center: CGPoint(x: pivot.x, y: pivot.y - 30), radius: hr, startAngle: 0, endAngle: .pi, clockwise: false)
            hood.addLine(to: CGPoint(x: pivot.x - hr, y: 0)); hood.addLine(to: CGPoint(x: pivot.x + hr, y: 0)); hood.closeSubpath()
            shadowed(CGSize(width: 0, height: 6), 22, rgb(0x000000, 0.6)) { fill(hood, c.hood) }
            clipped(hood) {
                linear([c.hoodHighlight, c.hood], [0, 1], from: CGPoint(x: 512, y: pivot.y - 30 + hr),
                       to: CGPoint(x: 512, y: pivot.y - 30))
            }
            // Faint glass sheen over the top of the tile.
            linear([rgb(0xffffff, 0.07), rgb(0xffffff, 0)], [0, 1], from: CGPoint(x: 512, y: 924), to: CGPoint(x: 512, y: 600))
        } else {
            let r = px * (tiny ? 1.0 : 1.4)
            fill(CGPath(ellipseIn: CGRect(x: pivot.x - r, y: pivot.y - r, width: 2 * r, height: 2 * r), transform: nil), c.needle)
        }
    }

    // Bevel: light top edge, dark bottom edge.
    clipped(tile) {
        clipped(tile.copy(strokingWithWidth: max(12, 2.5 * px), lineCap: .round, lineJoin: .round, miterLimit: 10)) {
            linear([c.edge, c.edge.copy(alpha: 0)!, rgb(0x000000, 0), rgb(0x000000, 0.35)], [0, 0.3, 0.7, 1],
                   from: CGPoint(x: 512, y: tileRect.maxY), to: CGPoint(x: 512, y: tileRect.minY))
        }
    }
}

// MARK: - Output

func render(pixels: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    ctx.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    shadowScale = CGFloat(pixels) / 1024
    if let sweep = sweeps[variantName] { drawSweep(ctx, pixels: pixels, palette: sweep) } else { draw(ctx, pixels: pixels, style: style) }
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fatalError("cannot write \(url.path)")
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("cannot write \(url.path)") }
}

let fm = FileManager.default
let out = URL(fileURLWithPath: outDir, isDirectory: true)
let iconset = out.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try? fm.removeItem(at: iconset)
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)

var cache: [Int: CGImage] = [:]
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = pt * scale
        let img = cache[pixels] ?? render(pixels: pixels)
        cache[pixels] = img
        let name = scale == 1 ? "icon_\(pt)x\(pt).png" : "icon_\(pt)x\(pt)@2x.png"
        writePNG(img, to: iconset.appendingPathComponent(name))
    }
}
writePNG(cache[1024] ?? render(pixels: 1024), to: out.appendingPathComponent("AppIcon-1024.png"))

if makeICNS {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    p.arguments = ["-c", "icns", iconset.path, "-o", out.appendingPathComponent("AppIcon.icns").path]
    try p.run(); p.waitUntilExit()
    guard p.terminationStatus == 0 else { fatalError("iconutil failed (\(p.terminationStatus))") }
}
print("Wrote \(iconset.path), AppIcon-1024.png\(makeICNS ? ", AppIcon.icns" : "") (variant \(variantName))")
