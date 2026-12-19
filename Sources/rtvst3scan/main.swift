import Foundation
import RTVST3Shim

// rtvst3scan — Roomtone's crash-isolated VST3 helper (S04).
//
// Third-party plug-in code runs here before it ever runs inside the app:
//
//   rtvst3scan scan  <bundle.vst3>          load the module, list its classes
//   rtvst3scan probe <bundle.vst3> <uid>    instantiate one class, set it up for 48 kHz stereo, render a few
//                                            blocks, round-trip its state, tear it down
//
// The answer is one line on stdout: `RTVST3-RESULT:` followed by a JSON object with `"ok": true|false`
// (plug-ins may print anything else they like). If the plug-in crashes or hangs, this process dies or is killed
// by the caller (RTHost's VST3Catalogue), which reports that instead; the app and its audio are never involved.

let resultPrefix = "RTVST3-RESULT:"

func finish(_ object: [String: Any]) -> Never {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{\"ok\":false}".utf8)
    FileHandle.standardOutput.write(Data((resultPrefix + String(decoding: data, as: UTF8.self) + "\n").utf8))
    exit(object["ok"] as? Bool == true ? 0 : 1)
}

func fail(_ message: String) -> Never { finish(["ok": false, "error": message]) }

let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2, ["scan", "probe"].contains(args[0]) else {
    FileHandle.standardError.write(Data("usage: rtvst3scan scan <bundle.vst3> | probe <bundle.vst3> <class uid>\n".utf8))
    exit(64)
}

let module: RTVST3Module
do { module = try RTVST3Module(atPath: args[1]) } catch { fail(error.localizedDescription) }

if args[0] == "scan" {
    finish([
        "ok": true,
        "name": module.name,
        "vendor": module.factoryVendor,
        "classes": module.classes.map { c -> [String: Any] in
            ["uid": c.uid, "name": c.name, "vendor": c.vendor, "version": c.version, "sdkVersion": c.sdkVersion,
             "category": c.category, "subCategories": c.subCategories, "isAudioEffect": c.isAudioEffect]
        },
    ])
}

guard args.count >= 3 else { fail("probe needs a class uid") }
do {
    let plugin = try RTVST3Plugin(module: module, classUID: args[2])
    let frames: Int32 = 512
    try plugin.prepare(withSampleRate: 48_000, channelCount: 2, maxFrames: frames)
    var status: Int32 = 0
    let n = Int(frames)
    let buffers = (0..<4).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: n) }
    for b in buffers { b.initialize(repeating: 0, count: n) }
    for c in 0..<2 { for i in 0..<n { buffers[c][i] = Float(sin(Double(i) * 0.05)) * 0.01 } }
    let ins: [UnsafePointer<Float>] = [UnsafePointer(buffers[0]), UnsafePointer(buffers[1])]
    let outs: [UnsafeMutablePointer<Float>] = [buffers[2], buffers[3]]
    for _ in 0..<8 where status == 0 {
        status = RTVST3Process(plugin.renderHandle, ins, outs, 2, frames)
    }
    let latency = plugin.latencySamples
    let parameterCount = plugin.parameters.count
    var stateBytes = 0
    var stateNote: String?
    do {
        let state = try plugin.stateData()
        stateBytes = state.count
        try plugin.restoreStateData(state)
    } catch { stateNote = error.localizedDescription }
    plugin.unprepare()
    var result: [String: Any] = ["ok": true, "latency": Int(latency), "parameterCount": parameterCount,
                                 "processStatus": Int(status), "stateBytes": stateBytes,
                                 "inputChannels": Int(plugin.pluginInputChannels),
                                 "outputChannels": Int(plugin.pluginOutputChannels)]
    if let stateNote { result["stateNote"] = stateNote }
    finish(result)
} catch {
    fail(error.localizedDescription)
}
