import Foundation
import MPEngine

extension AppModel {
    /// T56: the live spectrum of the corrected output (see `EngineControlling.outputSpectrum`); nil while stopped.
    /// Read straight from the engine (not observed), for views that poll it on a timeline.
    public func liveOutputSpectrum(bandsPerOctave: Int = 6) -> SpectrumSnapshot? {
        environment.engine.outputSpectrum(bandsPerOctave: bandsPerOctave)
    }
}

extension AppModel {
    /// T75: restart the output's integrated loudness (LUFS-I) now (see `EngineControlling.resetOutputLoudness()`).
    public func resetOutputLoudness() { environment.engine.resetOutputLoudness() }
}
