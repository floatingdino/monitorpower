import AVFoundation
import CoreAudio
import Foundation
import MPAudio
import MPCore
import MPProfile

/// Live verification of the process-tap → EQ → output path on **virtual devices only** (T24).
///
/// The check (shared by `LiveEngineTests.testLiveTapEQIntoWingSimulator` and the app's `--live-selftest` mode):
/// tap **only this process's own output** to the "X32 Simulator" virtual device, run it through a
/// ``CorrectionEngine`` with a known stereo EQ (``referenceEQ``) into the "Wing Simulator" virtual device, play 3 s
/// of −20 dBFS white noise to X32 out 1/2, record Wing in 1/2, align, take a Welch transfer estimate and compare it
/// with the analytic cascade response from 100 Hz to 16 kHz at 1/3 octave. Pass: max error < 0.5 dB per channel.
///
/// Safety: `allowPhysicalOutput` is false everywhere (engine and both play/record sessions), and both devices must
/// report a virtual transport, so nothing can reach a physical output. The tap is a process tap on our own pid
/// (unmuted), so no other app's audio is touched.
///
/// Permissions: the System Audio Recording prompt (TCC `kTCCServiceAudioCapture`) is triggered by starting the
/// tap; the TCC-responsible process must declare `NSAudioCaptureUsageDescription` (the bundled app does, a CLI
/// launched from a terminal does not, so there it stays `notDetermined`). ``Options/permissionWaitSeconds`` keeps
/// retrying the start so a person has time to click Allow. Recording the Wing input needs the microphone permission;
/// with ``Options/requestMicrophoneAccess`` it is requested (prompt) when not yet determined.
public enum LiveSelfTest {
    public static let x32UID = "X32Simulator_Device_UID"
    public static let wingUID = "WingSimulator_Device_UID"
    /// Pass threshold: max |measured − analytic| per channel, dB.
    public static let passThresholdDB = 0.5
    /// Analysis band and resolution.
    public static let analysisFrequencies = logFrequencies(from: 100, to: 16_000, perOctave: 3)

    /// The known stereo EQ under test (left = a speaker-style correction, right = a headphone-style one).
    public static let referenceEQ = StereoEQ(
        left: EQSettings(preampDB: -6, filters: [
            PEQFilter(kind: .lowShelf, frequency: 100, gainDB: 4, q: 0.707),
            PEQFilter(kind: .peaking, frequency: 60, gainDB: -8, q: 4),
            PEQFilter(kind: .peaking, frequency: 1_000, gainDB: 6, q: 1.4),
            PEQFilter(kind: .highShelf, frequency: 8_000, gainDB: -3, q: 0.707),
        ]),
        right: EQSettings(preampDB: -3, filters: [
            PEQFilter(kind: .highShelf, frequency: 6_000, gainDB: 3, q: 0.707),
            PEQFilter(kind: .peaking, frequency: 250, gainDB: -5, q: 2),
        ]))

    // MARK: Options and result

    public struct Options: Sendable {
        /// How long to keep retrying the engine start while System Audio Recording is not granted (and to wait for
        /// the microphone prompt). 0 = a single attempt, no waiting (unit tests).
        public var permissionWaitSeconds: Double
        /// First-cycle watchdog of each start attempt.
        public var attemptTimeoutSeconds: Double
        /// Ask for microphone access (shows the prompt) when it is not determined yet. Off in unit tests, where the
        /// responsible process is a terminal / agent.
        public var requestMicrophoneAccess: Bool
        /// Excitation length (seconds of white noise at −20 dBFS).
        public var noiseSeconds: Double
        public var seed: UInt64
        /// Progress lines (permission waits, attempts). Called on the self-test's thread.
        public var log: (@Sendable (String) -> Void)?

        public init(permissionWaitSeconds: Double = 60, attemptTimeoutSeconds: Double = 3,
                    requestMicrophoneAccess: Bool = true, noiseSeconds: Double = 3, seed: UInt64 = 1234,
                    log: (@Sendable (String) -> Void)? = nil) {
            self.permissionWaitSeconds = permissionWaitSeconds
            self.attemptTimeoutSeconds = attemptTimeoutSeconds
            self.requestMicrophoneAccess = requestMicrophoneAccess
            self.noiseSeconds = noiseSeconds
            self.seed = seed
            self.log = log
        }
    }

    public enum Outcome: String, Codable, Sendable {
        case pass, fail, skippedNoSimulators, permissionMissing, error
    }

    /// TCC states (``AudioPermissions/Status`` raw values). System Audio Recording uses the read-only private
    /// preflight directly (diagnostics only; `unknown` if the SPI is unavailable), so it is reported in release
    /// builds too.
    public struct PermissionSnapshot: Codable, Equatable, Sendable {
        public var systemAudioCapture: String
        public var microphone: String
        public init(systemAudioCapture: String, microphone: String) {
            self.systemAudioCapture = systemAudioCapture
            self.microphone = microphone
        }
        public static func current() -> PermissionSnapshot {
            PermissionSnapshot(systemAudioCapture: AudioPermissions.PrivateTCCDiagnostics.preflightSystemAudioCapture().rawValue,
                               microphone: AudioPermissions.microphone().rawValue)
        }
    }

    public struct ChannelResult: Codable, Equatable, Sendable {
        public var channel: Int
        /// Recording lag relative to the source, frames (nil: no correlation found).
        public var lagFrames: Int?
        /// Max |measured − analytic| over the analysis band, dB (nil when it could not be computed or is not finite).
        public var maxErrorDB: Double?
        /// Frequency of the worst error, Hz.
        public var worstFrequencyHz: Double?
        public var passed: Bool
        public var note: String?
        public init(channel: Int, lagFrames: Int?, maxErrorDB: Double?, worstFrequencyHz: Double?, passed: Bool, note: String? = nil) {
            self.channel = channel; self.lagFrames = lagFrames; self.maxErrorDB = maxErrorDB
            self.worstFrequencyHz = worstFrequencyHz; self.passed = passed; self.note = note
        }
    }

    public struct EngineNumbers: Codable, Equatable, Sendable {
        public var sampleRate: Double
        public var tapSampleRate: Double
        public var tapChannels: Int
        public var cycles: Int
        public var callbackLoad: Double
        public var peakCallbackLoad: Double
        public var lateCycles: Int
        public var overloads: Int
        public var limitedFrames: Int
        /// ``CorrectionEngine/LatencyEstimate`` fields (nil when the engine reported none).
        public var latencyIODeltaFrames: Int?
        public var latencyBufferFrames: Int?
        public var latencyRendererFrames: Int?
        public var latencyOutputDeviceFrames: Int?
        public var latencyAddedFrames: Int?

        public init(_ s: CorrectionEngine.Status) {
            sampleRate = finite(s.sampleRate); tapSampleRate = finite(s.tapSampleRate); tapChannels = s.tapChannels
            cycles = s.cycles; callbackLoad = finite(s.callbackLoad); peakCallbackLoad = finite(s.peakCallbackLoad)
            lateCycles = s.lateCycles; overloads = s.overloads; limitedFrames = s.limitedFrames
            latencyIODeltaFrames = s.latency?.ioDeltaFrames
            latencyBufferFrames = s.latency?.bufferFrames
            latencyRendererFrames = s.latency?.rendererFrames
            latencyOutputDeviceFrames = s.latency?.outputDeviceFrames
            latencyAddedFrames = s.latency?.addedFrames
        }
    }

    public struct Result: Codable, Equatable, Sendable {
        public var outcome: Outcome
        public var message: String
        public var timestamp: Date
        public var permissionsBefore: PermissionSnapshot
        public var permissionsAfter: PermissionSnapshot
        public var sourceDeviceUID: String
        public var outputDeviceUID: String
        /// Simulator sample rate (nil when the devices were not found).
        public var sampleRate: Double?
        public var thresholdDB: Double
        public var channels: [ChannelResult]
        public var engine: EngineNumbers?
        /// Engine start attempts and seconds spent waiting for permissions.
        public var startAttempts: Int
        public var permissionWaitedSeconds: Double

        public init(outcome: Outcome, message: String, timestamp: Date, permissionsBefore: PermissionSnapshot,
                    permissionsAfter: PermissionSnapshot, sourceDeviceUID: String, outputDeviceUID: String,
                    sampleRate: Double?, thresholdDB: Double, channels: [ChannelResult], engine: EngineNumbers?,
                    startAttempts: Int, permissionWaitedSeconds: Double) {
            self.outcome = outcome; self.message = message; self.timestamp = timestamp
            self.permissionsBefore = permissionsBefore; self.permissionsAfter = permissionsAfter
            self.sourceDeviceUID = sourceDeviceUID; self.outputDeviceUID = outputDeviceUID
            self.sampleRate = sampleRate; self.thresholdDB = thresholdDB; self.channels = channels; self.engine = engine
            self.startAttempts = startAttempts; self.permissionWaitedSeconds = permissionWaitedSeconds
        }

        /// One-line human summary.
        public var summary: String {
            var s = "live self-test: \(outcome.rawValue)"
            let errs = channels.map { c in "ch\(c.channel) " + (c.maxErrorDB.map { String(format: "%.3f dB", $0) } ?? "n/a") }
            if !errs.isEmpty { s += " (" + errs.joined(separator: ", ") + ")" }
            s += " — " + message
            return s
        }
    }

    // MARK: Run

    /// Runs the live check. Never throws: every failure is a ``Result`` with the matching ``Outcome``.
    /// Blocks for up to `permissionWaitSeconds` + a few seconds; call it off the main thread in an app.
    public static func run(options: Options = Options()) -> Result {
        let before = PermissionSnapshot.current()
        var result = Result(outcome: .error, message: "", timestamp: Date(), permissionsBefore: before, permissionsAfter: before,
                            sourceDeviceUID: x32UID, outputDeviceUID: wingUID, sampleRate: nil, thresholdDB: passThresholdDB,
                            channels: [], engine: nil, startAttempts: 0, permissionWaitedSeconds: 0)
        let t0 = Date()
        func finish(_ outcome: Outcome, _ message: String) -> Result {
            result.outcome = outcome
            result.message = message
            result.permissionsAfter = PermissionSnapshot.current()
            return result
        }
        let log = options.log ?? { _ in }

        _ = try? AudioDevice.all()   // become a HAL client so our pid has a process object
        guard let wing = AudioDevice.lookup(uid: wingUID), let x32 = AudioDevice.lookup(uid: x32UID) else {
            return finish(.skippedNoSimulators, "Wing Simulator and X32 Simulator virtual devices are required")
        }
        guard wing.isVirtual, x32.isVirtual else {
            return finish(.skippedNoSimulators, "simulator devices do not report a virtual transport; refusing to play")
        }
        let rate = wing.nominalSampleRate
        guard rate > 0, rate == x32.nominalSampleRate else {
            return finish(.skippedNoSimulators, "simulators run at different rates (Wing \(rate) Hz, X32 \(x32.nominalSampleRate) Hz)")
        }
        result.sampleRate = rate
        if before.systemAudioCapture == AudioPermissions.Status.denied.rawValue {
            return finish(.permissionMissing, "System Audio Recording permission is denied for the responsible app. "
                          + "Allow it in System Settings → Privacy & Security → Screen & System Audio Recording.")
        }

        // Microphone (needed to receive the Wing input).
        var mic = AudioPermissions.microphone()
        if mic == .notDetermined && options.requestMicrophoneAccess {
            log("requesting microphone access (needed to record the Wing Simulator input) …")
            let sem = DispatchSemaphore(value: 0)
            AVCaptureDevice.requestAccess(for: .audio) { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + max(1, options.permissionWaitSeconds))
            mic = AudioPermissions.microphone()
        }
        guard mic == .authorized else {
            return finish(.permissionMissing, "Microphone permission is \(mic.rawValue): needed to record the Wing Simulator input")
        }
        // System Audio Recording: starting the tap did not prompt in the first app run, so ask explicitly.
        if options.requestMicrophoneAccess, options.permissionWaitSeconds > 0,
           AudioPermissions.PrivateTCCDiagnostics.preflightSystemAudioCapture() == .notDetermined {
            log("requesting System Audio Recording access — click Allow on the macOS prompt …")
            let answer = AudioPermissions.PrivateTCCDiagnostics.requestSystemAudioCapture(timeout: options.permissionWaitSeconds)
            log("System Audio Recording request answered: \(answer.map(String.init(describing:)) ?? "no answer")")
        }
        guard SystemAudioTap.processObject(pid: getpid()) != nil else {
            return finish(.error, "no HAL process object for this process")
        }

        // A device-stream tap (`CATapDescription(processes:deviceUID:stream:)`) only captures this process's output on
        // X32 if the process is already running output on that device when the tap aggregate starts; output started
        // later (the noise below) is not picked up and the tap delivers silence (T29, observed on macOS 26.6). Keep a
        // silent IOProc running on X32 (virtual, checked above) for the whole check so the tap binds to our stream.
        let keepAlive: SilentOutput
        do { keepAlive = try SilentOutput(device: x32.id) } catch {
            return finish(.error, "starting silent output on X32 failed: \(error)")
        }
        defer { keepAlive.stop() }

        // Engine: tap our own output to X32 → EQ → Wing. Retry while the permission prompt is pending.
        let eq = referenceEQ
        let deadline = Date().addingTimeInterval(max(0, options.permissionWaitSeconds))
        var engine: CorrectionEngine?
        while engine == nil {
            result.startAttempts += 1
            let e = CorrectionEngine(configuration: .init(
                output: .device(uid: wing.uid),
                source: .processes(pids: [getpid()], deviceUID: x32.uid, stream: 0),
                outputChannels: [0, 1], allowPhysicalOutput: false, firstCycleTimeout: options.attemptTimeoutSeconds))
            do {
                try e.apply(eq: eq)
                try e.start()
                engine = e
            } catch let err as CorrectionEngineError {
                e.stop()
                guard case let .systemAudioPermissionMissing(status, _) = err else {
                    return finish(.error, "engine start failed: \(err.description)")
                }
                if status == AudioPermissions.Status.denied.rawValue || Date() >= deadline {
                    result.permissionWaitedSeconds = Date().timeIntervalSince(t0)
                    return finish(.permissionMissing, "Live engine path unverified: \(err.description)")
                }
                log("waiting for System Audio Recording permission (status \(status), attempt \(result.startAttempts)) — "
                    + "click Allow on the macOS prompt …")
                usleep(500_000)
            } catch {
                e.stop()
                return finish(.error, "engine start failed: \(error)")
            }
        }
        result.permissionWaitedSeconds = Date().timeIntervalSince(t0)
        guard let engine else { return finish(.error, "engine did not start") }
        defer { engine.stop() }
        let st0 = engine.status
        guard st0.phase == .running, st0.output?.uid == wing.uid else {
            return finish(.error, "engine not running on the Wing Simulator (phase \(st0.phase), output \(st0.output?.uid ?? "-"))")
        }

        // Excitation: white noise at −20 dBFS on X32 out 1/2 (virtual, inaudible); record Wing in 1/2.
        var rng = Noise(seed: options.seed)
        let noise = rng.block(Int(options.noiseSeconds * rate), amplitude: 0.1)
        let recorder = PlayRecordSession(.init(outputDeviceUID: wing.uid, outputChannels: [47], inputDeviceUID: wing.uid,
                                               inputChannels: [0, 1], sampleRate: rate, maxOutputGainDB: -6,
                                               tailSeconds: 0.2, warmupSeconds: 0.05, allowPhysicalOutput: false))
        let source = PlayRecordSession(.init(outputDeviceUID: x32.uid, outputChannels: [0, 1], inputDeviceUID: x32.uid,
                                             inputChannels: [0], sampleRate: rate, maxOutputGainDB: -6,
                                             tailSeconds: 0.1, warmupSeconds: 0.05, allowPhysicalOutput: false))
        let box = RecordingBox()
        let silence = [Float](repeating: 0, count: Int((options.noiseSeconds + 1) * rate))
        let thread = Thread { box.set(Swift.Result { try recorder.run(signal: silence) }) }
        thread.start()
        usleep(300_000)
        var sourceError: Error?
        do { _ = try source.run(signal: noise) } catch { sourceError = error }
        while !thread.isFinished { usleep(10_000) }
        result.engine = EngineNumbers(engine.status)
        if let sourceError { return finish(.error, "playing the noise to X32 failed: \(sourceError)") }
        let rec: PlayRecordResult
        switch box.get() {
        case .success(let r)?: rec = r
        case .failure(let e)?: return finish(.error, "recording the Wing input failed: \(e)")
        case nil: return finish(.error, "recording thread produced no result")
        }
        guard rec.recording.count >= 2 else { return finish(.error, "Wing recording has \(rec.recording.count) channels, need 2") }

        result.channels = analyze(source: noise, recording: rec.recording, eq: eq, sampleRate: rate)
        let pass = result.channels.count == 2 && result.channels.allSatisfy(\.passed)
        return finish(pass ? .pass : .fail,
                      pass ? "applied response within \(passThresholdDB) dB of the analytic EQ on both channels"
                           : "applied response deviates from the analytic EQ (threshold \(passThresholdDB) dB)")
    }

    // MARK: Analysis (pure)

    /// Per channel: align the recording to the source, Welch transfer estimate H = Σ R·S* / Σ |S|² over 2 s starting
    /// 0.5 s in, compared with the analytic response of that channel's EQ at ``analysisFrequencies``.
    public static func analyze(source: [Float], recording: [[Float]], eq: StereoEQ, sampleRate rate: Double,
                               thresholdDB: Double = passThresholdDB) -> [ChannelResult] {
        let channelEQ = [eq.left, eq.right]
        let s = source.map(Double.init)
        let start = Int(0.5 * rate)
        let len = min(Int(2 * rate), max(0, s.count - start))
        var out: [ChannelResult] = []
        for c in 0..<min(2, recording.count) {
            let r = recording[c].map(Double.init)
            guard let lag = Spectral.bestLag(reference: s, signal: r, maxLag: Int(rate)) else {
                out.append(ChannelResult(channel: c, lagFrames: nil, maxErrorDB: nil, worstFrequencyHz: nil, passed: false,
                                         note: "no correlation between source and recording (tap captured nothing?)"))
                continue
            }
            guard len >= 8192, lag + start + len <= r.count else {
                out.append(ChannelResult(channel: c, lagFrames: lag, maxErrorDB: nil, worstFrequencyHz: nil, passed: false,
                                         note: "recording too short for lag \(lag)"))
                continue
            }
            let x = Array(s[start..<(start + len)]), y = Array(r[(lag + start)..<(lag + start + len)])
            let (binFreqs, measured) = Spectral.welchMagnitudeDB(x: x, y: y, sampleRate: rate, at: analysisFrequencies)
            let analytic = FilterCascade.response(filters: channelEQ[c].filters, preampDB: channelEQ[c].preampDB,
                                                  frequencies: binFreqs, sampleRate: rate).magnitudeDB
            var worst = (err: -1.0, at: 0.0)
            for (i, (m, a)) in zip(measured, analytic).enumerated() {
                let e = abs(m - a)
                if !e.isFinite { worst = (.infinity, binFreqs[i]); break }
                if e > worst.err { worst = (e, binFreqs[i]) }
            }
            if worst.err.isFinite && worst.err >= 0 {
                out.append(ChannelResult(channel: c, lagFrames: lag, maxErrorDB: worst.err, worstFrequencyHz: worst.at,
                                         passed: worst.err < thresholdDB))
            } else {
                out.append(ChannelResult(channel: c, lagFrames: lag, maxErrorDB: nil, worstFrequencyHz: worst.at, passed: false,
                                         note: "non-finite transfer estimate (silent band?)"))
            }
        }
        return out
    }

    /// Log-spaced frequencies from `lo` to `hi`, `perOctave` per octave.
    public static func logFrequencies(from lo: Double = 20, to hi: Double = 20_000, perOctave: Double = 12) -> [Double] {
        var out: [Double] = []
        var f = lo
        while f <= hi * 1.0001 { out.append(f); f *= pow(2, 1 / perOctave) }
        return out
    }

    /// Deterministic white noise in [-amp, amp] (xorshift64).
    public struct Noise: Sendable {
        public var state: UInt64
        public init(seed: UInt64 = 0x9E37_79B9_7F4A_7C15) { state = seed }
        public mutating func next() -> Float {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Float(Double(state >> 11) / Double(1 << 53) * 2 - 1)
        }
        public mutating func block(_ n: Int, amplitude: Float) -> [Float] { (0..<n).map { _ in next() * amplitude } }
    }

    public enum Spectral {
        static func pow2(_ n: Int) -> Int { var p = 1; while p < n { p <<= 1 }; return p }

        /// Lag (0…maxLag) maximising the cross-correlation of `signal` against `reference`, via FFT. nil when the
        /// peak is below 1e-3 of the reference energy (no correlation).
        public static func bestLag(reference: [Double], signal: [Double], maxLag: Int) -> Int? {
            guard !reference.isEmpty, !signal.isEmpty else { return nil }
            let n = pow2(reference.count + signal.count)
            let a = FFT.forward(real: reference + [Double](repeating: 0, count: n - reference.count))
            let b = FFT.forward(real: signal + [Double](repeating: 0, count: n - signal.count))
            var re = [Double](repeating: 0, count: n), im = re
            for k in 0..<n {   // B · conj(A)
                re[k] = b.real[k] * a.real[k] + b.imag[k] * a.imag[k]
                im[k] = b.imag[k] * a.real[k] - b.real[k] * a.imag[k]
            }
            let xc = FFT.inverse(real: re, imag: im).real
            var best = 0, bestV = 0.0
            for l in 0...min(max(0, maxLag), n - 1) where abs(xc[l]) > bestV { bestV = abs(xc[l]); best = l }
            let energy = reference.reduce(0) { $0 + $1 * $1 }
            return bestV > 1e-3 * energy ? best : nil
        }

        /// |Σ Y·X* / Σ |X|²| (Hann, 50 % overlap, 8192-point) at the bins nearest `freqs`, in dB.
        public static func welchMagnitudeDB(x: [Double], y: [Double], sampleRate: Double, at freqs: [Double]) -> (freqs: [Double], db: [Double]) {
            let m = 8192
            let win = (0..<m).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(m)) }
            var sxyR = [Double](repeating: 0, count: m / 2), sxyI = sxyR, sxx = sxyR
            var off = 0
            while off + m <= min(x.count, y.count) {
                let fx = FFT.forward(real: (0..<m).map { x[off + $0] * win[$0] })
                let fy = FFT.forward(real: (0..<m).map { y[off + $0] * win[$0] })
                for k in 0..<(m / 2) {
                    sxyR[k] += fy.real[k] * fx.real[k] + fy.imag[k] * fx.imag[k]
                    sxyI[k] += fy.imag[k] * fx.real[k] - fy.real[k] * fx.imag[k]
                    sxx[k] += fx.real[k] * fx.real[k] + fx.imag[k] * fx.imag[k]
                }
                off += m / 2
            }
            let bins = freqs.map { min(m / 2 - 1, max(1, Int(($0 / sampleRate * Double(m)).rounded()))) }
            return (bins.map { Double($0) * sampleRate / Double(m) },
                    bins.map { k in 10 * log10((sxyR[k] * sxyR[k] + sxyI[k] * sxyI[k]) / (sxx[k] * sxx[k])) })
        }
    }
}

private func finite(_ v: Double) -> Double { v.isFinite ? v : 0 }

/// An IOProc writing zeros to every output channel of `device` until ``stop()`` (makes this process a running
/// output client of that device; see the device-stream tap note in ``LiveSelfTest/run(options:)``).
private final class SilentOutput {
    private let device: AudioObjectID
    private var proc: AudioDeviceIOProcID?

    init(device: AudioObjectID) throws {
        self.device = device
        var p: AudioDeviceIOProcID?
        let st = AudioDeviceCreateIOProcIDWithBlock(&p, device, nil) { _, _, _, out, _ in
            for b in UnsafeMutableAudioBufferListPointer(out) { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
        }
        guard st == noErr, let p else { throw MPAudioError.coreAudio(status: st, operation: "AudioDeviceCreateIOProcIDWithBlock(silent)") }
        let start = AudioDeviceStart(device, p)
        guard start == noErr else {
            AudioDeviceDestroyIOProcID(device, p)
            throw MPAudioError.coreAudio(status: start, operation: "AudioDeviceStart(silent)")
        }
        proc = p
        usleep(100_000)   // let the HAL register the running output before the tap aggregate starts
    }

    func stop() {
        guard let p = proc else { return }
        AudioDeviceStop(device, p)
        AudioDeviceDestroyIOProcID(device, p)
        proc = nil
    }

    deinit { stop() }
}

private final class RecordingBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<PlayRecordResult, Error>?
    func set(_ v: Result<PlayRecordResult, Error>) { lock.withLock { value = v } }
    func get() -> Result<PlayRecordResult, Error>? { lock.withLock { value } }
}
