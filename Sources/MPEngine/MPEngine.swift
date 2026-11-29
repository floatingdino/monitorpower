// MPEngine — the live "slot-in" correction engine. See docs/engine.md.
//
// * `EQRenderer`: realtime-safe DSP core (biquad cascades, preamp, glitch-free program swaps, bypass, limiter).
// * `CorrectionEngine`: process tap → private aggregate → EQRenderer → output device, following the default output.
// * `ProfileResolver`: ProfileStore + AssignmentTable → the profile for the current output.
import MPAudio
import MPCore
import MPProfile
