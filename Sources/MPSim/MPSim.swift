import MPCore
import MPMeasure

// MPSim: a deterministic, hardware-free stand-in for "loudspeaker + room + microphone + audio
// interface", so the measure → fit → apply → re-measure loop can be tested automatically.
//
//   SimulatedSystem       Codable model (Loudspeaker, Room, Microphone, AudioInterface, seed)
//     .process(_:sampleRate:)                    playback → "recording"
//     .process(_:sampleRate:through:preampDB:)   with correction EQ before the speaker
//     .trueResponse(on:sampleRate:components:…)  analytic ground truth
//     .atPosition(_:)                            perturbed mic positions for spatial averaging
//   SimScenario.all       named scenario library
//   MovingMicSimulation   a mic moving between positions (T38) + its exact spatial average
//
// MPSim never touches audio devices.
