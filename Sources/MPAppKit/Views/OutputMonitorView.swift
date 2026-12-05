import AppKit
import MPEngine
import SwiftUI

/// The output monitor (T56): what the correction is sending to the speakers. Replaces the menu's "Out" meter and
/// indicator row.
///
/// - Level meter on an IEC 60268-18 style scale (`MeterScale`): momentary loudness (T75, LUFS, BS.1770-4) as the solid
///   bar, sample peak (dBFS) as the lighter extension, a thin tick at the integrated loudness (LUFS-I), a peak-hold tick
///   (held 1.5 s, then falling 20 dB/s), green → amber → red zones and dB marks; the held peak as a number next to it.
///   LUFS share the dB scale (LUFS ≈ dB of the channel-summed mean square; see `OutputLoudness`).
/// - LUFS-I integrates since the last reset (output silent ≥ 3 s then audio again, output / profile / bypass change,
///   or a click on the LUFS-I readout or the compact meter); "—" until a 400 ms block passed the gates.
/// - Safety limiter: the meter's last segment lights red while the limiter is catching peaks (its frame counter moved
///   within the last 1.5 s); the full variant also has a "LIMIT" badge and a Limiter stat.
/// - Full variant only (Options window): DSP load, added latency, effects in the path, limiter state, bypass state,
///   peak and LUFS-I. The compact (popover) variant is the meter and readout only (user, T56/T60: limiter and DSP info
///   move to the menu-bar icon).
/// - Optionally the live spectrum (`LiveSpectrumView`) above the meter.
///
/// Drop-in: `OutputMonitorView(model: appModel, compact: true)` in the menu-bar popover (≈ 316 pt wide, ≈ 125 pt tall with the
/// spectrum), `OutputMonitorView(model: appModel, compact: false)` in the Options window. It polls
/// `AppModel.liveEngineStatus()` / `liveOutputSpectrum` on a ≤ 30 fps timeline only while visible and running
/// (10 Hz with Reduce Motion).
public struct OutputMonitorView: View {
    let source: LiveMonitorSource
    public var compact: Bool
    public var showsSpectrum: Bool

    @State private var tracker: OutputMeterTracker
    private let spectrumBallistics: SpectrumBallistics?
    @State private var visible = false
    /// T75: restarts LUFS-I (the readout's click / accessibility action).
    private var resetLoudness: @MainActor () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    public init(model: AppModel, compact: Bool, showsSpectrum: Bool = true) {
        self.init(source: LiveMonitorSource(model: model, showsTarget: true), compact: compact, showsSpectrum: showsSpectrum)
        resetLoudness = { model.resetOutputLoudness() }
    }

    init(source: LiveMonitorSource, compact: Bool, showsSpectrum: Bool = true,
         tracker: OutputMeterTracker? = nil, spectrumBallistics: SpectrumBallistics? = nil) {
        self.source = source
        self.compact = compact
        self.showsSpectrum = showsSpectrum
        self.spectrumBallistics = spectrumBallistics
        _tracker = State(initialValue: tracker ?? OutputMeterTracker())
    }

    public var body: some View {
        let running = source.isRunning()
        VStack(alignment: .leading, spacing: compact ? 7 : 12) {
            if !compact { header(running) }
            if showsSpectrum {
                LiveSpectrumView(source: source, compact: compact, ballistics: spectrumBallistics)
                    .frame(height: compact ? 78 : nil)
                    .frame(minHeight: compact ? 78 : 190)
            }
            TimelineView(.animation(minimumInterval: reduceMotion ? 0.1 : 1.0 / 30, paused: !visible || !running)) { tl in
                let s = running ? source.status() : EngineStatus.stopped
                let t = tracker.update(peakDBFS: s.outputPeakDBFS, limitedFrames: s.limitedFrames, running: s.isRunning, at: tl.date)
                let reading = MeterReading(status: s, peakHoldDB: t.peakHoldDB, limiting: t.limiting,
                                           limitedEarlier: t.limitedSinceStart, resetLoudness: resetLoudness)
                VStack(alignment: .leading, spacing: compact ? 6 : 10) {
                    meterRow(reading)
                    // Popover (compact): meter only; limiter, DSP, latency and effects live in the menu-bar icon
                    // (T60) and the Options window.
                    if !compact { stats(reading) }
                }
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
    }

    // MARK: Header (large)

    private func header(_ running: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Output").font(.headline)
            let s = source.status()
            StateChip(text: !running ? "Idle" : s.bypassed ? "Bypassed" : "Corrected",
                      tint: !running ? .secondary : s.bypassed ? .orange : SeriesStyle.default(for: .predicted).color)
            Spacer(minLength: 0)
            if let name = s.output?.displayName, running {
                Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    // MARK: Meter

    /// Compact (T73): the bar lines up with the plot well directly above it — under the menu's `ResponsePlotView`
    /// (`showsSpectrum == false`) it starts after the plot's Y-label gutter, with the "OUT" caption in that gutter
    /// (flush with the popover's left edge, like the tick labels); under the standalone spectrum (whose well has no
    /// gutter) it starts on the left edge. The readout ends on the right edge, like the plot.
    private func meterRow(_ r: MeterReading) -> some View {
        let gutter = compact && !showsSpectrum ? ResponsePlotView.leadingGutter(compact: true) : 0
        return HStack(alignment: compact ? .center : .top, spacing: compact ? 8 : 10) {
            HStack(spacing: 0) {
                if gutter > 0 {
                    Text("OUT").font(.system(size: 8, weight: .semibold)).tracking(0.3).foregroundStyle(.secondary)
                        .lineLimit(1).fixedSize()
                        .frame(width: gutter, height: 22, alignment: .topLeading)   // centred on the bar (top 8 pt)
                        .accessibilityHidden(true)
                }
                OutputLevelMeter(reading: r, compact: compact, highContrast: contrast == .increased)
                    .frame(height: compact ? 22 : 30)
            }
            readout(r)
            if !compact {
                LimiterBadge(limiting: r.limiting, limitedEarlier: r.limitedEarlier, running: r.running, compact: compact)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func readout(_ r: MeterReading) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text(r.running ? MeterReading.number(r.peakHoldDB) : "—")
                .font(.system(size: compact ? 12 : 15, weight: .medium).monospacedDigit())
                .foregroundStyle(r.running ? (r.zone(r.peakHoldDB) == .clip ? Color.red : Color.primary) : Color.secondary)
            Text("dB").font(.system(size: compact ? 9 : 10)).foregroundStyle(.secondary)
        }
        .frame(width: compact ? 50 : 62, alignment: .trailing)
        .padding(.top, compact ? 0 : 1)
        .accessibilityLabel("Output peak")
        .accessibilityValue(r.running ? MeterReading.number(r.peakHoldDB) + " dBFS" : "Not running")
    }

    // MARK: Stats

    @ViewBuilder
    private func stats(_ r: MeterReading) -> some View {
        if !r.running {
            Text("Not running — nothing is being corrected")
                .font(.caption2).foregroundStyle(.secondary)
        } else {
            HStack(alignment: .top, spacing: 22) {
                BigStat(label: "Peak", value: MeterReading.number(r.status.outputTruePeakDBTP ?? r.status.outputPeakDBFS), unit: r.status.outputTruePeakDBTP != nil ? "dBTP" : "dBFS")
                Button(action: r.resetLoudness) {
                    BigStat(label: "LUFS-I", value: MeterReading.number(r.integratedDB), unit: "LUFS")
                }
                .buttonStyle(.plain)
                .help(r.loudnessHelp)
                .accessibilityLabel("Integrated loudness")
                .accessibilityValue(r.integratedDB.map { MeterReading.number($0) + " LUFS" } ?? "Not measured yet")
                .accessibilityAction(named: "Reset") { r.resetLoudness() }
                BigStat(label: "Latency", value: r.latencyText ?? "—", unit: "")
                BigStat(label: "DSP load", value: r.dspText, unit: "")
                BigStat(label: "Effects", value: r.status.effectsActive ? "On" : "None", unit: "")
                BigStat(label: "Limiter", value: r.limiting ? "Limiting" : r.limitedEarlier ? "Idle (earlier)" : "Idle", unit: "")
                Spacer(minLength: 0)
            }
        }
    }
}

/// What the meter shows for one frame.
struct MeterReading {
    var status: EngineStatus
    var peakHoldDB: Double?
    var limiting: Bool
    var limitedEarlier: Bool
    /// T75: restarts LUFS-I.
    var resetLoudness: @MainActor () -> Void = {}

    var running: Bool { status.isRunning }
    var peakDB: Double? { status.outputPeakDBFS }
    /// T75: the bar's solid part — momentary loudness (400 ms, LUFS) on the dB scale.
    var momentaryDB: Double? { status.outputLoudness?.momentaryLUFS }
    /// T75: integrated loudness (LUFS-I) since the last reset; nil = "—".
    var integratedDB: Double? { status.outputLoudness?.integratedLUFS }

    /// Tooltip of the LUFS-I readout / compact meter.
    var loudnessHelp: String {
        let since = status.outputLoudness.map { l -> String in
            let t = Int(l.integrationSeconds.rounded())
            return t >= 60 ? " over the last \(t / 60) min \(t % 60) s" : t > 0 ? " over the last \(t) s" : ""
        } ?? ""
        let value = integratedDB.map { "Integrated loudness (LUFS-I) \(Self.number($0)) LUFS\(since)" }
            ?? "Integrated loudness (LUFS-I): nothing measured yet"
        return value + ". It restarts after 3 s of silence, on a new output, profile or bypass. Click to reset."
    }

    enum Zone { case normal, loud, hot, clip }
    func zone(_ db: Double?) -> Zone {
        guard let db else { return .normal }
        if db >= MeterScale.clipFromDB { return .clip }
        if db >= MeterScale.hotFromDB { return .hot }
        if db >= MeterScale.loudFromDB { return .loud }
        return .normal
    }

    /// "−14.2", "0.0", "—" below the meter's floor.
    static func number(_ db: Double?) -> String {
        guard let db, db > MeterScale.floorDB else { return "—" }
        let s = String(format: "%.1f", abs(db))
        return db < -0.05 ? "−" + s : s
    }

    var dspText: String { String(format: status.callbackLoad < 0.1 ? "%.1f %%" : "%.0f %%", status.callbackLoad * 100) }
    var latencyText: String? { status.addedLatencyMilliseconds.map { String(format: "%.1f ms", $0) } }
}

/// Horizontal level meter (Canvas): track, momentary-loudness bar (T75), peak extension, LUFS-I tick, peak-hold tick,
/// zone colours and dB marks.
struct OutputLevelMeter: View {
    var reading: MeterReading
    var compact: Bool
    var highContrast: Bool

    static func zoneGradient(opacity: Double = 1) -> Gradient {
        let g = Color(red: 0.20, green: 0.74, blue: 0.42), y = Color(red: 0.93, green: 0.76, blue: 0.18)
        let o = Color(red: 0.98, green: 0.55, blue: 0.16), r = Color(red: 0.94, green: 0.26, blue: 0.24)
        let fl = MeterScale.fraction(MeterScale.loudFromDB), fh = MeterScale.fraction(MeterScale.hotFromDB)
        let fc = MeterScale.fraction(MeterScale.clipFromDB)
        return Gradient(stops: [
            .init(color: g.opacity(opacity), location: 0), .init(color: g.opacity(opacity), location: fl - 0.04),
            .init(color: y.opacity(opacity), location: fl + 0.08), .init(color: y.opacity(opacity), location: fh - 0.04),
            .init(color: o.opacity(opacity), location: fh + 0.02), .init(color: o.opacity(opacity), location: fc - 0.01),
            .init(color: r.opacity(opacity), location: fc), .init(color: r.opacity(opacity), location: 1),
        ])
    }

    var body: some View {
        Canvas { ctx, size in
            let barH: CGFloat = compact ? 7 : 10
            let bar = CGRect(x: 0, y: 1, width: size.width, height: barH)
            let track = Path(roundedRect: bar, cornerRadius: barH / 2, style: .continuous)
            ctx.fill(track, with: .color(ChartChrome.plotWell(true)))
            var inner = ctx
            inner.clip(to: track)
            let shading = GraphicsContext.Shading.linearGradient(Self.zoneGradient(), startPoint: CGPoint(x: bar.minX, y: 0),
                                                                 endPoint: CGPoint(x: bar.maxX, y: 0))
            let pf = MeterScale.fraction(reading.running ? reading.peakDB : nil)
            let rf = MeterScale.fraction(reading.running ? reading.momentaryDB : nil)
            if pf > 0 {
                var faint = inner
                faint.opacity = highContrast ? 0.6 : 0.45
                faint.fill(Path(CGRect(x: bar.minX, y: bar.minY, width: bar.width * pf, height: bar.height)), with: shading)
            }
            if rf > 0 {
                inner.fill(Path(CGRect(x: bar.minX, y: bar.minY, width: bar.width * rf, height: bar.height)), with: shading)
            }
            // LED-style segments: hairline gaps every 4 pt (punched out of the fill, not the track).
            var gaps = Path()
            var gx = bar.minX + 3.5
            while gx < bar.maxX { gaps.addRect(CGRect(x: gx, y: bar.minY, width: 0.75, height: bar.height)); gx += 4 }
            var punch = inner
            punch.blendMode = .destinationOut
            punch.opacity = 0.45
            punch.fill(gaps, with: .color(.black))
            // Clip lamp: the meter's last segment lights while the safety limiter is catching peaks.
            if reading.running && reading.limiting {
                let lamp = CGRect(x: bar.maxX - barH * 1.4, y: bar.minY, width: barH * 1.4, height: bar.height)
                inner.fill(Path(lamp), with: .color(Self.color(for: .clip)))
            }
            // T75: integrated loudness (LUFS-I) as a thin tick inside the bar.
            if reading.running, let li = reading.integratedDB, MeterScale.fraction(li) > 0 {
                let ix = max(bar.minX + 1, min(bar.maxX - 1, bar.minX + bar.width * MeterScale.fraction(li)))
                ctx.fill(Path(CGRect(x: ix - 0.75, y: bar.minY, width: 1.5, height: bar.height)),
                         with: .color(.primary.opacity(highContrast ? 1 : 0.8)))
            }
            // Peak-hold tick.
            if reading.running, let h = reading.peakHoldDB, MeterScale.fraction(h) > 0 {
                let hx = max(bar.minX + 1, min(bar.maxX - 1, bar.minX + bar.width * MeterScale.fraction(h)))
                let tick = Path(roundedRect: CGRect(x: hx - 1, y: bar.minY - 1, width: 2, height: bar.height + 2), cornerRadius: 1)
                ctx.fill(tick, with: .color(Self.color(for: reading.zone(h))))
            }
            // Scale marks.
            let marks = compact ? MeterScale.compactMarks : MeterScale.marks
            for m in marks {
                let mx = bar.minX + bar.width * MeterScale.fraction(m)
                var t = Path()
                t.move(to: CGPoint(x: mx, y: bar.maxY + 2)); t.addLine(to: CGPoint(x: mx, y: bar.maxY + 4.5))
                ctx.stroke(t, with: .color(.secondary.opacity(0.6)), lineWidth: 0.75)
                let label = Text(m == 0 ? "0" : "−\(Int(-m))").font(.system(size: compact ? 8 : 9).monospacedDigit())
                    .foregroundStyle(.tertiary)
                let anchor: UnitPoint = m == 0 ? .topTrailing : .top
                ctx.draw(label, at: CGPoint(x: m == 0 ? min(mx + 3, size.width) : mx, y: bar.maxY + 4.5), anchor: anchor)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Output level")
        .accessibilityValue(reading.running
            ? "Peak \(MeterReading.number(reading.peakDB)) dBFS, momentary loudness \(MeterReading.number(reading.momentaryDB)) LUFS, "
                + "integrated \(reading.integratedDB.map { MeterReading.number($0) + " LUFS" } ?? "not measured yet")"
                + (reading.limiting ? ", safety limiter catching peaks" : "")
            : "Not running")
        // T75: the compact (popover) variant has no LUFS-I readout; the meter carries it as a tooltip and resets it.
        .help(compact && reading.running ? reading.loudnessHelp : "")
        .accessibilityAction(named: "Reset integrated loudness") { reading.resetLoudness() }
        .onTapGesture { if compact && reading.running { reading.resetLoudness() } }
    }

    static func color(for zone: MeterReading.Zone) -> Color {
        switch zone {
        case .normal: return Color(red: 0.20, green: 0.74, blue: 0.42)
        case .loud: return Color(red: 0.88, green: 0.70, blue: 0.10)
        case .hot: return Color(red: 0.98, green: 0.55, blue: 0.16)
        case .clip: return Color(red: 0.94, green: 0.26, blue: 0.24)
        }
    }
}

/// "LIMIT": lit (orange) while the safety limiter is catching peaks.
struct LimiterBadge: View {
    var limiting: Bool
    var limitedEarlier: Bool
    var running: Bool
    var compact: Bool

    var body: some View {
        Text("LIMIT")
            .font(.system(size: compact ? 8.5 : 9.5, weight: .bold)).tracking(0.5)
            .foregroundStyle(limiting ? Color.white : Color.secondary.opacity(running ? 0.8 : 0.45))
            .padding(.horizontal, compact ? 5 : 6).padding(.vertical, compact ? 2 : 3)
            .background(Capsule().fill(limiting ? Color.orange : Color.clear))
            .overlay(Capsule().strokeBorder(limiting ? Color.orange : Color.secondary.opacity(running ? 0.35 : 0.2), lineWidth: 0.75))
            .help(limiting ? "The safety limiter is catching peaks above −0.3 dBFS. If it stays lit, lower the preamp."
                  : limitedEarlier ? "The safety limiter caught peaks earlier (idle now). It catches peaks above −0.3 dBFS after the correction."
                  : "Safety limiter idle: it catches peaks above −0.3 dBFS after the correction.")
            .accessibilityElement()
            .accessibilityLabel("Safety limiter")
            .accessibilityValue(!running ? "Off" : limiting ? "Limiting now" : limitedEarlier ? "Idle, limited earlier" : "Idle")
    }
}

/// Small coloured state label ("Corrected", "Bypassed", "Idle").
struct StateChip: View {
    var text: String
    var tint: Color
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(tint).frame(width: 6, height: 6)
            Text(text).font(.caption.weight(.medium)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.12)))
    }
}

/// Label over value (large stats).
private struct BigStat: View {
    var label: String
    var value: String
    var unit: String
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label.uppercased()).font(.system(size: 9, weight: .semibold)).tracking(0.5).foregroundStyle(.tertiary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value).font(.system(size: 13, weight: .medium).monospacedDigit())
                if !unit.isEmpty { Text(unit).font(.system(size: 9.5)).foregroundStyle(.secondary) }
            }
        }
        .accessibilityElement(children: .combine)
    }
}
