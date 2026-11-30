import Foundation
import Observation

/// Shared display preferences of response plots (T40): the smoothing selector, persisted in `AppSettings.plotSmoothing`.
/// One instance is put into the environment of every window (`MonitorPowerScenes`); `ResponsePlotView` reads it and
/// falls back to its own state when there is none (previews, tests).
@MainActor
@Observable
public final class PlotDisplayPreferences {
    @ObservationIgnored private let store: SettingsStore?

    public var smoothing: DisplaySmoothing {
        didSet {
            guard smoothing != oldValue else { return }
            store?.update { $0.plotSmoothing = smoothing }
        }
    }

    public init(store: SettingsStore?) {
        self.store = store
        smoothing = store?.settings.plotSmoothing ?? .default
    }
}
