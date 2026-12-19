#!/usr/bin/env python3
"""Draws docs/targets.svg: MonitorPower's own targets (T78), with the bundled Harman curves dashed for comparison.

Usage (from the repo root):  swift build --product mpcal && python3 scripts/plot-targets.py
The MonitorPower curves come from `mpcal targets export`, so the chart always shows what the code computes.
The Harman comparison curves are no longer bundled (T79): they are downloaded once from AutoEq's pinned commit into
~/Library/Caches/MonitorPower/harman-targets and never committed. Pass --no-harman to skip them. Standard library only.
"""
import csv, io, math, os, subprocess, sys, urllib.parse, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MPCAL = os.environ.get("MPCAL", os.path.join(ROOT, ".build", "debug", "mpcal"))
OUT = os.path.join(ROOT, "docs", "targets.svg")


def parse(text):
    """(frequency, dB) pairs from a CSV/text curve, skipping comments and headers."""
    pts = []
    for row in csv.reader(io.StringIO(text)):
        if len(row) < 2 or row[0].lstrip().startswith(("#", "*")):
            continue
        try:
            pts.append((float(row[0]), float(row[1])))
        except ValueError:
            continue
    return pts


def interp(pts, f):
    lf = math.log(f)
    for (f0, d0), (f1, d1) in zip(pts, pts[1:]):
        if f0 <= f <= f1:
            t = (lf - math.log(f0)) / (math.log(f1) - math.log(f0))
            return d0 + t * (d1 - d0)
    return pts[0][1] if f < pts[0][0] else pts[-1][1]


def normalised(pts):
    ref = interp(pts, 1000)
    return [(f, d - ref) for f, d in pts if 20 <= f <= 20000]


def mp(target_id):
    out = subprocess.run([MPCAL, "targets", "export", target_id], check=True, capture_output=True, text=True).stdout
    return normalised(parse(out))


AUTOEQ = "https://raw.githubusercontent.com/jaakkopasanen/AutoEq/7ae0f56d53074872b028649617a22bbb4232feb7/targets/"
CACHE = os.path.expanduser("~/Library/Caches/MonitorPower/harman-targets")


def harman(name):
    """A Harman target from AutoEq's pinned commit, cached locally (not redistributed)."""
    path = os.path.join(CACHE, name + ".csv")
    if not os.path.exists(path):
        os.makedirs(CACHE, exist_ok=True)
        urllib.request.urlretrieve(AUTOEQ + urllib.parse.quote(name + ".csv"), path)
    with open(path) as f:
        return normalised(parse(f.read()))


def harman_style_room():
    # RoomTargetParameters.harmanInRoomApprox: +4 dB shelf (corner 100 Hz) on a −0.8 dB/oct tilt about 1 kHz.
    level = lambda f: 4 / (1 + (f / 100) ** 2) - 0.8 * math.log2(f / 1000)
    fs = [20 * 2 ** (i / 24) for i in range(0, 240)]
    return [(f, level(f) - level(1000)) for f in fs if f <= 20000]


W, H, L, R, T, B = 900, 420, 60, 20, 20, 40


def x(f):
    return L + (math.log10(f) - math.log10(20)) / 3 * (W - L - R)


def panel(series, lo, hi, title, oy, legend=("right", "top")):
    ph = H - T - B
    y = lambda d: oy + T + (hi - max(lo, min(hi, d))) / (hi - lo) * ph
    s = [f'<text x="{L}" y="{oy + 14}" font-size="14" font-weight="600">{title}</text>']
    for d in range(lo, hi + 1, 5 if hi - lo > 20 else 2):
        s.append(f'<line x1="{L}" x2="{W - R}" y1="{y(d):.1f}" y2="{y(d):.1f}" stroke="#ddd"/>'
                 f'<text x="{L - 6}" y="{y(d) + 4:.1f}" font-size="11" text-anchor="end">{d:+d}</text>')
    for f in [20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000]:
        lab = f"{f // 1000}k" if f >= 1000 else str(f)
        s.append(f'<line x1="{x(f):.1f}" x2="{x(f):.1f}" y1="{oy + T}" y2="{oy + T + ph}" stroke="#eee"/>'
                 f'<text x="{x(f):.1f}" y="{oy + T + ph + 14}" font-size="11" text-anchor="middle">{lab}</text>')
    for i, (pts, name, colour, dashed) in enumerate(series):
        dash = ' stroke-dasharray="6 4"' if dashed else ""
        p = " ".join(f"{x(f):.1f},{y(d):.1f}" for f, d in pts)
        s.append(f'<polyline fill="none" stroke="{colour}" stroke-width="{1.5 if dashed else 2}"{dash} points="{p}"/>')
        lx = W - R - 270 if legend[0] == "right" else L + 14
        ly = oy + T + 10 + i * 16 if legend[1] == "top" else oy + T + ph - 10 - (len(series) - 1 - i) * 16
        s.append(f'<line x1="{lx}" x2="{lx + 18}" y1="{ly}" y2="{ly}" stroke="{colour}" stroke-width="2"{dash}/>'
                 f'<text x="{lx + 24}" y="{ly + 4}" font-size="12">{name}</text>')
    return s


def main():
    if not os.path.exists(MPCAL):
        sys.exit(f"{MPCAL} not found: run `swift build --product mpcal` first (or set MPCAL).")
    svg = ['<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 900 840" '
           'font-family="-apple-system,Helvetica,sans-serif"><rect width="900" height="840" fill="#fff"/>']
    compare = "--no-harman" not in sys.argv
    svg += panel([
        (mp("room.mp-near-field"), "Near-field (1 m)", "#0072B2", False),
        (mp("room.mp-far-field"), "Far-field (2.7 m)", "#E69F00", False),
        (harman_style_room(), "Harman-style in-room (built-in approx.)", "#555555", True),
    ], -8, 10, "Speaker targets (dB re 1 kHz)", 0)
    headphones = [
        (mp("headphone.mp-flat-diffuse"), "Perceptually flat: diffuse field", "#999999", False),
        (mp("headphone.mp-flat-room"), "Perceptually flat: speakers in room", "#009E73", False),
        (mp("headphone.mp-over-ear"), "Over-ear", "#0072B2", False),
        (mp("headphone.mp-in-ear"), "In-ear", "#D55E00", False),
    ]
    if compare:
        headphones += [
            (harman("Harman over-ear 2018"), "Harman over-ear 2018 (for comparison)", "#0072B2", True),
            (harman("Harman in-ear 2019"), "Harman in-ear 2019 (for comparison)", "#D55E00", True),
        ]
    svg += panel(headphones, -15, 15, "Headphone targets at the eardrum (dB re 1 kHz)", 420, ("left", "bottom"))
    svg.append("</svg>")
    with open(OUT, "w") as f:
        f.write("\n".join(svg) + "\n")
    print(f"wrote {OUT}")


if __name__ == "__main__":
    main()
