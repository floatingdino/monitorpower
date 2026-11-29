// mpprobe: coordinator's hardware sweep probe. Plays one log sweep on a named device and reports per-input levels.
// Usage: mpprobe <device-name-substring> <levelDBFS> <seconds> <outCh,outCh> <inCh,inCh> [calFile]
import Foundation
import MPAudio
import MPCore
import MPCurves
import MPMeasure

let a = CommandLine.arguments
guard a.count >= 6, let level = Double(a[2]), let secs = Double(a[3]), level <= -6 else {
    print("usage: mpprobe <device> <levelDBFS (<= -6)> <seconds> <outs> <ins> [calFile]"); exit(2)
}
let outs = a[4].split(separator: ",").compactMap { Int($0) }
let ins = a[5].split(separator: ",").compactMap { Int($0) }
guard let dev = try AudioDevice.all().first(where: { $0.name.localizedCaseInsensitiveContains(a[1]) }) else {
    print("device not found: \(a[1])"); exit(1)
}
print("device: \(dev.name) rate \(dev.nominalSampleRate) in \(dev.inputChannels) out \(dev.outputChannels)")
let sweep = LogSweep(config: SweepConfig(startFrequency: 20, endFrequency: 22000, duration: secs,
                                         sampleRate: dev.nominalSampleRate, amplitudeDBFS: level))
let session = PlayRecordSession(.init(outputDeviceUID: dev.uid, outputChannels: outs,
                                      inputDeviceUID: dev.uid, inputChannels: ins,
                                      sampleRate: dev.nominalSampleRate, maxOutputGainDB: level,
                                      tailSeconds: 1.0, allowPhysicalOutput: true))
let r = try session.run(signal: sweep.playback)
print("applied gain \(r.appliedGainDB) dB, clean \(r.isClean), overloads \(r.overloadCount), reported round trip \(r.reportedRoundTripFrames) frames")
if let dir = ProcessInfo.processInfo.environment["MPPROBE_SAVE"] {
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let stamp = Int(Date().timeIntervalSince1970)
    try WAV.write(channels: r.recording, sampleRate: r.sampleRate, to: URL(fileURLWithPath: "\(dir)/rec-\(stamp)-\(Int(level))dBFS.wav"))
    try WAV.write(channels: [sweep.playback], sampleRate: r.sampleRate, to: URL(fileURLWithPath: "\(dir)/sweep-\(stamp).wav"))
    print("saved to \(dir)")
}
let cal = a.count > 6 ? try MicCalibration.load(contentsOf: URL(fileURLWithPath: a[6])) : nil
if let cal { print("cal: format \(cal.format) sens \(cal.sensitivityDB ?? .nan) dB @ \(cal.sensitivityFrequencyHz ?? .nan) Hz, \(cal.response.count) points, serial \(cal.serialNumber ?? "-")") }
for (i, rec) in r.recording.enumerated() {
    let res = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep)
    let q = res.quality
    print(String(format: "input ch %d: peak %.1f dBFS, rms %.1f dBFS, noise floor %.1f dBFS, latency %d samples, IR peak/noise %.1f dB, verdict %@",
                 ins[i], q.peakDBFS, q.rmsDBFS, q.noiseFloorDBFS ?? .nan, res.latencySamples, q.irPeakToNoiseDB ?? .nan, "\(q.verdict)"))
    for m in q.reasons { print("   - \(m)") }
    print("   band SNR (raw/effective): " + q.bandSNR.map {
        String(format: "%.0fHz:%.0f/%.0f", $0.centerFrequency, $0.snrDB, $0.effectiveSNRDB) }.joined(separator: " "))
    print("   usable range: " + (q.usableRange.map { String(format: "%.0f–%.0f Hz", $0.lowerBound, $0.upperBound) } ?? "none"))
    if let rec = q.recommendation {
        print(String(format: "   recommendation: x%.1f sweep energy (%.1f s sweep or %d repeats) for %@", rec.energyScale,
                     rec.suggestedDuration, rec.suggestedRepeats, rec.bands.map { String(format: "%.0f", $0) }.joined(separator: ",") + " Hz")
              + (rec.unreachableBands.isEmpty ? "" : "; unreachable " + rec.unreachableBands.map { String(format: "%.0f", $0) }.joined(separator: ",") + " Hz"))
    }
    var fr = res.response.smoothed(octaveFraction: 3)
    if i == r.recording.count - 1, let cal { fr = cal.apply(to: fr) }
    let pts: [Double] = [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    print("   1/3-oct response dB: " + pts.map { String(format: "%.0f:%.1f", $0, fr.magnitude(at: $0, extrapolation: .hold) ?? .nan) }.joined(separator: " "))
}
