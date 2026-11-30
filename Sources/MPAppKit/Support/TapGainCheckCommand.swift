import Foundation
import MPAudio

/// `--tap-gaincheck <output.json>`: diagnostic that measures the level a system-audio tap delivers.
///
/// It creates an **unmuted** tap of every other process (nothing is muted, nothing is played, no engine starts),
/// records it for a few seconds through a tap-only aggregate and writes per-channel RMS plus the amplitude of a
/// probe tone. Someone else plays a tone of known level meanwhile (e.g. `afplay` of a 1 kHz sine); comparing the
/// two gives the tap's gain. Launch the bundle so TCC attributes the tap to it:
///
///     open -W -n dist/MonitorPower.app --args --tap-gaincheck /abs/out.json
///
/// Env: `MP_GAINCHECK_SECONDS` (default 4), `MP_GAINCHECK_HZ` (default 1000), `MP_GAINCHECK_DEVICE_UID` (restrict the
/// mixdown to one output device), `MP_GAINCHECK_MONO=1`, `MP_GAINCHECK_STREAM=<n>` (device-stream tap; needs the UID).
public enum TapGainCheckCommand {
    public struct Result: Codable, Sendable {
        public var ok: Bool
        public var message: String
        public var kind: String
        public var sampleRate: Double
        public var tapChannels: Int
        public var seconds: Double
        public var probeHz: Double
        /// Per tap channel: broadband RMS (dBFS) and the probe tone's peak amplitude (dBFS).
        public var rmsDBFS: [Double]
        public var probePeakDBFS: [Double]
        public var cycles: Int
    }

    /// Peak amplitude of a sinusoid at `hz` in `x` (single-bin DFT), linear.
    public static func toneAmplitude(_ x: [Float], sampleRate: Double, hz: Double) -> Double {
        guard !x.isEmpty else { return 0 }
        var re = 0.0, im = 0.0
        let w = 2 * Double.pi * hz / sampleRate
        for (i, v) in x.enumerated() {
            re += Double(v) * cos(w * Double(i))
            im -= Double(v) * sin(w * Double(i))
        }
        return 2 * (re * re + im * im).squareRoot() / Double(x.count)
    }

    public static func runIfRequested(arguments: [String] = CommandLine.arguments,
                                      environment: [String: String] = ProcessInfo.processInfo.environment) -> Never? {
        guard let i = arguments.firstIndex(of: "--tap-gaincheck") else { return nil }
        guard arguments.indices.contains(i + 1) else {
            FileHandle.standardError.write(Data("usage: --tap-gaincheck <output.json>\n".utf8))
            exit(64)
        }
        let path = arguments[i + 1]
        Thread.detachNewThread {
            let result = run(environment: environment)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let code: Int32
            if let data = try? enc.encode(result), (try? data.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil {
                code = result.ok ? 0 : 1
            } else {
                code = 2
            }
            print(result.message)
            fflush(stdout)
            DispatchQueue.main.async { exit(code) }
        }
        let keepAlive = Timer(timeInterval: 1, repeats: true) { _ in }
        RunLoop.main.add(keepAlive, forMode: .default)
        while true { _ = RunLoop.main.run(mode: .default, before: .distantFuture) }
    }

    static func run(environment: [String: String]) -> Result {
        let seconds = Double(environment["MP_GAINCHECK_SECONDS"] ?? "") ?? 4
        let hz = Double(environment["MP_GAINCHECK_HZ"] ?? "") ?? 1000
        var options = SystemAudioTap.Options(name: "MonitorPower Gain Check")
        options.muteBehavior = .unmuted
        options.mono = environment["MP_GAINCHECK_MONO"] == "1"
        options.deviceUID = environment["MP_GAINCHECK_DEVICE_UID"].flatMap { $0.isEmpty ? nil : $0 }
        options.stream = Int(environment["MP_GAINCHECK_STREAM"] ?? "")
        // `MP_GAINCHECK_INCLUDE_PID=<pid>`: tap only that process (e.g. a running MonitorPower engine's output).
        if let pid = Int32(environment["MP_GAINCHECK_INCLUDE_PID"] ?? "") { options.includedPIDs = [pid] }
        let kind = (options.deviceUID == nil ? "global" : (options.stream == nil ? "device-mixdown" : "device-stream"))
            + (options.mono ? "-mono" : "")
        func fail(_ m: String) -> Result {
            Result(ok: false, message: m, kind: kind, sampleRate: 0, tapChannels: 0, seconds: seconds, probeHz: hz,
                   rmsDBFS: [], probePeakDBFS: [], cycles: 0)
        }
        let tap: SystemAudioTap
        do { tap = try SystemAudioTap(options: options) } catch { return fail("could not create tap: \(error)") }
        defer { tap.invalidate() }
        let channels = Int(tap.format.mChannelsPerFrame)
        let rate = tap.format.mSampleRate
        let capacity = Int(rate * seconds)
        let buffers = (0..<channels).map { _ -> UnsafeMutablePointer<Float> in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: capacity); p.initialize(repeating: 0, count: capacity); return p
        }
        defer { buffers.forEach { $0.deallocate() } }
        let written = UnsafeMutablePointer<Int>.allocate(capacity: 1); written.initialize(to: 0)
        defer { written.deallocate() }
        do {
            try tap.start { ctx in
                let start = written.pointee
                let n = min(ctx.frameCount, capacity - start)
                guard n > 0 else { return }
                for c in 0..<channels {
                    guard let (src, stride) = ctx.tapChannel(c) else { continue }
                    for i in 0..<n { buffers[c][start + i] = src[i * stride] }
                }
                written.pointee = start + n
            }
        } catch { return fail("could not start tap: \(error)") }
        guard tap.waitForFirstCycle(timeout: 5) else {
            tap.stop()
            return fail("the tap never ran (System Audio Recording permission?)")
        }
        let deadline = Date().addingTimeInterval(seconds + 2)
        while written.pointee < capacity && Date() < deadline { usleep(20_000) }
        let cycles = tap.ioCycleCount
        tap.stop()
        let n = written.pointee
        var rms: [Double] = [], probe: [Double] = []
        for c in 0..<channels {
            let x = Array(UnsafeBufferPointer(start: buffers[c], count: n))
            let p = x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, n))
            rms.append(10 * log10(max(p, 1e-30)))
            probe.append(20 * log10(max(toneAmplitude(x, sampleRate: rate, hz: hz), 1e-15)))
        }
        let line = "tap gain check (\(kind)): \(channels) ch @ \(Int(rate)) Hz, probe \(Int(hz)) Hz peak "
            + probe.map { String(format: "%.2f", $0) }.joined(separator: " / ") + " dBFS"
        return Result(ok: n > 0, message: line, kind: kind, sampleRate: rate, tapChannels: channels,
                      seconds: Double(n) / max(rate, 1), probeHz: hz, rmsDBFS: rms, probePeakDBFS: probe, cycles: cycles)
    }
}
