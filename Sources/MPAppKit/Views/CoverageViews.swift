import AppKit
import SwiftUI

/// The menu's coverage line (T42), owning its `CoverageModel`. Shown only while correction is on; the probe runs
/// only while this view is on screen.
struct CoverageMenuSection: View {
    let app: AppModel
    @State private var model: CoverageModel?

    var body: some View {
        Group {
            if let model, model.isApplicable { CoverageMenuLine(model: model) }
        }
        .onAppear {
            if model == nil { model = app.makeCoverageModel() }
            model?.setVisible(true)
        }
        .onDisappear { model?.setVisible(false) }
        .onChange(of: app.coverageEngineState) { _, _ in model?.engineStateChanged() }
    }
}

/// "All audio corrected" / "2 apps not corrected"; click for the list.
public struct CoverageMenuLine: View {
    let model: CoverageModel
    @State private var showDetails = false

    public init(model: CoverageModel) { self.model = model }

    public var body: some View {
        Button { showDetails.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(tint)
                Text(model.headline).font(.callout)
                Spacer()
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("What MonitorPower can and can't correct right now")
        .accessibilityLabel(model.headline)
        .accessibilityHint("Shows which apps are not corrected and how to fix it")
        .popover(isPresented: $showDetails, arrowEdge: .trailing) {
            CoverageListView(model: model).frame(width: 360)
        }
    }

    private var symbol: String {
        if model.report == nil { return "ellipsis.circle" }
        return model.allCorrected ? "checkmark.seal" : "exclamationmark.triangle"
    }

    private var tint: Color {
        if model.report == nil { return .secondary }
        return model.allCorrected ? .green : .orange
    }
}

/// Each uncorrected app (icon, name, reason, fix), then informational rows: apps left on other outputs (device-stream
/// tap) or moved to the corrected one (global fallback tap).
public struct CoverageListView: View {
    let model: CoverageModel

    public init(model: CoverageModel) { self.model = model }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.headline).font(.headline)
            if model.items.isEmpty {
                Text(model.notes.contains { $0.kind == .otherDevice }
                     ? "Everything playing to \(model.correctedName) is corrected. MonitorPower corrects that output only."
                     : "Nothing playing right now is known to bypass the correction.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(model.items) { CoverageRow(item: $0, icon: model.icon(for: $0)) }
            }
            if !model.notes.isEmpty {
                Divider()
                Text(model.notesTitle).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(model.notes) { CoverageRow(item: $0, icon: model.icon(for: $0)) }
            }
            Divider()
            Text("Based on what macOS reports about apps playing audio. Not yet checked against every kind of app (DRM video, AirPlay, system alerts).")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
    }
}

struct CoverageRow: View {
    let item: CoverageItem
    let icon: NSImage?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Group {
                if let icon { Image(nsImage: icon).resizable() } else {
                    Image(systemName: item.pid == nil ? "hifispeaker.badge.exclamationmark" : "app.dashed")
                        .resizable().scaledToFit().foregroundStyle(.secondary).padding(3)
                }
            }
            .frame(width: 24, height: 24)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.appName).font(.callout.weight(.medium)).lineLimit(1)
                Text(item.reason).font(.caption).fixedSize(horizontal: false, vertical: true)
                Text(item.fix).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The menu's compatibility-tap warning (T50): one line, click for why. Shown only while correction is on and the
/// engine runs its global fallback tap (`EngineStatus.tapGainUnknown`).
struct TapFallbackMenuSection: View {
    let app: AppModel

    var body: some View {
        if let w = app.tapFallbackWarning { TapFallbackLine(warning: w) }
    }
}

/// "Level may be reduced (compatibility tap)"; click for the reason in plain words.
public struct TapFallbackLine: View {
    let warning: TapFallbackWarning
    @State private var showDetails = false

    public init(warning: TapFallbackWarning) { self.warning = warning }

    public var body: some View {
        Button { showDetails.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "speaker.wave.1").foregroundStyle(.orange)
                Text(TapFallbackWarning.headline).font(.callout)
                Spacer()
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(warning.reason)
        .accessibilityLabel(TapFallbackWarning.headline)
        .accessibilityHint("Explains why corrected sound may be quieter")
        .popover(isPresented: $showDetails, arrowEdge: .trailing) {
            TapFallbackDetailView(warning: warning).frame(width: 340)
        }
    }
}

/// The popover: why, what it means, what to do, and the engine's own words.
public struct TapFallbackDetailView: View {
    let warning: TapFallbackWarning

    public init(warning: TapFallbackWarning) { self.warning = warning }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(TapFallbackWarning.headline).font(.headline)
            Text(warning.explanation).font(.callout).fixedSize(horizontal: false, vertical: true)
            Text(TapFallbackWarning.advice).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let raw = warning.technicalReason {
                Divider()
                Text("Details: \(raw)").font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
    }
}
