import Foundation
import MPAudio
import MPEngine
@testable import MPHost
import XCTest

/// Sidetone logic with fake devices/events (no I/O), plus one live run on the Wing Simulator.
final class SidetoneTests: XCTestCase {

    final class FakeEngine: PassthroughControlling {
        var started = false
        var stopped = false
        var isMuted = false
        var gainDB: Double = 0
        let config: PassthroughEngine.Configuration
        init(_ c: PassthroughEngine.Configuration) { config = c }
        func start() throws { started = true }
        func stop() { stopped = true; started = false }
        var status: PassthroughEngine.Status {
            PassthroughEngine.Status(state: started ? .running : .idle, sampleRate: 48_000, usesAggregate: false, cycles: 1,
                                     callbackLoad: 0, peakCallbackLoad: 0, lateCycles: 0,
                                     latency: .init(ioDeltaFrames: 192, inputDeviceFrames: 20, outputDeviceFrames: 20,
                                                    insertFrames: 0, bufferFrames: 64, sampleRate: 48_000))
        }
    }

    final class World: @unchecked Sendable {
        let lock = NSLock()
        var traits: [String: OutputDeviceTraits] = [:]
        var defaultOut: String?
        var engines: [FakeEngine] = []
        let events = FakeDeviceEvents()
        func env() -> SidetoneEnvironment {
            SidetoneEnvironment(events: events,
                                traits: { [unowned self] uid in self.lock.withLock { self.traits[uid] } },
                                defaultOutputUID: { [unowned self] in self.lock.withLock { self.defaultOut } },
                                defaultInputUID: { "mic" },
                                outputChannelCount: { _ in 2 },
                                makeEngine: { [unowned self] cfg, _, _ in
                                    let e = FakeEngine(cfg); self.lock.withLock { self.engines.append(e) }; return e
                                })
        }
        var last: FakeEngine? { lock.withLock { engines.last } }
    }

    static let jack = OutputDeviceTraits(uid: "builtin", name: "MacBook Pro Speakers", transport: .builtIn, dataSourceName: "External Headphones")
    static let speakers = OutputDeviceTraits(uid: "builtin", name: "MacBook Pro Speakers", transport: .builtIn, dataSourceName: "MacBook Pro Speakers")
    static let airpods = OutputDeviceTraits(uid: "bt", name: "AirPods Pro", transport: .bluetooth)
    static let scarlett = OutputDeviceTraits(uid: "usb", name: "Scarlett 2i4 USB", transport: .usb, dataSourceName: "Default")

    private func settle(_ s: Sidetone) {
        // Event handling hops onto the sidetone's queue; wait for it.
        let exp = expectation(description: "settle")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { exp.fulfill() }
        wait(for: [exp], timeout: 2)
    }

    func testStartMuteUnmuteStop() throws {
        let w = World()
        w.traits["builtin"] = Self.jack
        w.defaultOut = "builtin"
        let s = Sidetone(settings: .init(allowPhysicalOutput: true), environment: w.env())
        XCTAssertEqual(s.state, .off)
        try s.start()
        XCTAssertEqual(s.state, .on)
        let e = try XCTUnwrap(w.last)
        XCTAssertTrue(e.started)
        XCTAssertEqual(e.config.outputChannels, [0, 1], "mono mic to both ears")
        XCTAssertEqual(e.config.inputChannels, [0])
        XCTAssertEqual(e.config.refusalAction, .mute)
        XCTAssertTrue(e.config.allowPhysicalOutput)
        s.isMuted = true
        XCTAssertTrue(e.isMuted); XCTAssertEqual(s.state, .muted)
        s.isMuted = false
        XCTAssertFalse(e.isMuted); XCTAssertEqual(s.state, .on)
        let r = try XCTUnwrap(s.latencyReadout)
        XCTAssertEqual(r.frames, 232)
        XCTAssertEqual(r.milliseconds, 232 / 48.0, accuracy: 1e-9)
        XCTAssertNil(r.guidance, "4.8 ms needs no advice")
        s.stop()
        XCTAssertTrue(e.stopped); XCTAssertEqual(s.state, .off)
        XCTAssertEqual(w.events.handlerCount, 0)
    }

    func testRefusesSpeakersAndAsksForConfirmationOnAmbiguousOutputs() throws {
        let w = World()
        w.traits["builtin"] = Self.speakers
        w.traits["usb"] = Self.scarlett
        w.defaultOut = "builtin"
        let s = Sidetone(settings: .init(allowPhysicalOutput: true), environment: w.env())
        XCTAssertThrowsError(try s.start()) {
            guard case .refused = $0 as? Sidetone.SidetoneError else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(w.engines.isEmpty, "nothing opened")
        w.defaultOut = "usb"
        XCTAssertThrowsError(try s.start()) {
            guard case .needsConfirmation = $0 as? Sidetone.SidetoneError else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(w.engines.isEmpty)
        XCTAssertEqual(s.confirmHeadphonesForCurrentOutput()?.isAllowed, true)
        try s.start()
        XCTAssertEqual(s.state, .on)
        s.stop()
    }

    func testAutoMutesWhenDataSourceTurnsIntoSpeakersAndStaysMuted() throws {
        let w = World()
        w.traits["builtin"] = Self.jack
        let s = Sidetone(settings: .init(output: .device(uid: "builtin"), allowPhysicalOutput: true), environment: w.env())
        try s.start()
        let e = try XCTUnwrap(w.last)
        // Headphones unplugged: the built-in device switches to its speakers.
        w.lock.withLock { w.traits["builtin"] = Self.speakers }
        w.events.fire(.dataSourceChanged(uid: "builtin", isInput: false, sourceName: "MacBook Pro Speakers"))
        settle(s)
        guard case .autoMuted = s.state else { return XCTFail("state \(s.state)") }
        XCTAssertTrue(e.isMuted)
        // Unmute is refused while on speakers.
        s.isMuted = false
        XCTAssertTrue(e.isMuted)
        guard case .autoMuted = s.state else { return XCTFail("state \(s.state)") }
        // Plugged back in: stays muted until the user unmutes.
        w.lock.withLock { w.traits["builtin"] = Self.jack }
        w.events.fire(.dataSourceChanged(uid: "builtin", isInput: false, sourceName: "External Headphones"))
        settle(s)
        XCTAssertTrue(e.isMuted)
        s.isMuted = false
        XCTAssertFalse(e.isMuted)
        XCTAssertEqual(s.state, .on)
        // Input-side data source events are ignored.
        w.events.fire(.dataSourceChanged(uid: "builtin", isInput: true, sourceName: "x"))
        settle(s)
        XCTAssertEqual(s.state, .on)
        s.stop()
    }

    func testFollowsDefaultOutputSafely() throws {
        let w = World()
        w.traits["builtin"] = Self.jack
        w.traits["bt"] = Self.airpods
        w.defaultOut = "builtin"
        let s = Sidetone(settings: .init(allowPhysicalOutput: true), environment: w.env())
        try s.start()
        let first = try XCTUnwrap(w.last)
        // Default switches to AirPods (allowed): moves there, but muted — never surprise-start sound.
        w.lock.withLock { w.defaultOut = "bt" }
        w.events.fire(.defaultOutputChanged(uid: "bt"))
        settle(s)
        XCTAssertTrue(first.stopped)
        let second = try XCTUnwrap(w.last)
        XCTAssertTrue(second !== first)
        XCTAssertEqual(second.config.outputDeviceUID, "bt")
        XCTAssertTrue(second.isMuted)
        XCTAssertEqual(s.state, .muted)
        // Bluetooth latency guidance.
        XCTAssertNotNil(s.latencyReadout?.guidance)
        // Default switches to the built-in speakers: refused → I/O stopped, auto-muted.
        w.lock.withLock { w.traits["builtin"] = Self.speakers; w.defaultOut = "builtin" }
        w.events.fire(.defaultOutputChanged(uid: "builtin"))
        settle(s)
        XCTAssertTrue(second.stopped)
        XCTAssertEqual(w.engines.count, 2, "no engine on the speakers")
        guard case .autoMuted = s.state else { return XCTFail("state \(s.state)") }
        s.stop()
    }

    func testDeviceDisappearanceAutoMutes() throws {
        let w = World()
        w.traits["bt"] = Self.airpods
        let s = Sidetone(settings: .init(output: .device(uid: "bt"), allowPhysicalOutput: true), environment: w.env())
        try s.start()
        w.lock.withLock { w.traits["bt"] = nil }
        w.events.fire(.deviceListChanged)
        settle(s)
        guard case .autoMuted = s.state else { return XCTFail("state \(s.state)") }
        XCTAssertTrue(try XCTUnwrap(w.last).isMuted)
        s.stop()
    }

    func testLatencyGuidanceThresholds() {
        func r(_ frames: Int, _ t: AudioTransportType = .usb) -> Sidetone.LatencyReadout {
            Sidetone.readout(.init(ioDeltaFrames: frames, inputDeviceFrames: 0, outputDeviceFrames: 0, insertFrames: 0,
                                   bufferFrames: 64, sampleRate: 48_000), transport: t)
        }
        XCTAssertNil(r(240).guidance)                       // 5 ms
        XCTAssertTrue(r(720).guidance?.contains("fine") ?? false)          // 15 ms
        XCTAssertTrue(r(1_200).guidance?.contains("noticeable") ?? false)  // 25 ms
        XCTAssertTrue(r(2_400).guidance?.contains("echo") ?? false)        // 50 ms
        XCTAssertTrue(r(240, .bluetooth).guidance?.contains("Bluetooth") ?? false)
    }

    func testSettingsApplyToProcessor() throws {
        let w = World()
        let s = Sidetone(settings: .init(gainDB: 6, highPassHz: 120, limiterCeilingDB: -6), environment: w.env())
        XCTAssertEqual(s.processor.channelSettings.first?.preampDB, 6)
        XCTAssertEqual(s.processor.channelSettings.first?.filters.first?.frequency, 120)
        s.gainDB = 99
        XCTAssertEqual(s.gainDB, 24, "clamped")
        s.highPassHz = nil
        XCTAssertEqual(s.processor.channelSettings.first?.filters.count, 0)
        // Settings and policy confirmations persist as JSON (app preferences).
        let st = Sidetone.Settings(output: .device(uid: "x"), gainDB: 3)
        XCTAssertEqual(try JSONDecoder().decode(Sidetone.Settings.self, from: JSONEncoder().encode(st)), st)
        let conf = LoudspeakerPolicy.Confirmation(uid: "u", dataSourceName: nil)
        XCTAssertEqual(try JSONDecoder().decode(LoudspeakerPolicy.Confirmation.self, from: JSONEncoder().encode(conf)), conf)
        // Limiter: +24 dB on a loud input never exceeds the −6 dBFS ceiling.
        var x = [Sig.sine(1_000, amp: 0.9, frames: 9_600)]
        s.processor.process(&x)
        XCTAssertLessThanOrEqual(Double(Sig.peak(x[0][...])), pow(10, -6.0 / 20) + 1e-6)
    }

    // MARK: Live on the Wing Simulator (virtual only)

    func testLiveSidetoneOnWingSimulator() throws {
        guard let wing = HostTestEnv.wing() else { throw XCTSkip("Wing Simulator not installed") }
        let rate = wing.nominalSampleRate
        // Wing in 0 → HPF 100 Hz, −6 dB, limiter → Wing out 2 + 3 (loop to Wing in 2 + 3).
        let s = Sidetone(settings: .init(inputDeviceUID: wing.uid, inputChannel: 0, output: .device(uid: wing.uid),
                                         outputChannels: [2, 3], gainDB: -6, highPassHz: 100, limiterCeilingDB: -1,
                                         ioBufferFrames: 64, allowPhysicalOutput: false))
        try s.start()
        defer { s.stop() }
        XCTAssertEqual(s.state, .on)
        usleep(200_000)
        let n = Int(rate)
        let tone = (0..<n).map { i -> Float in
            let t = Double(i) / rate
            return Float(0.5 * sin(2 * .pi * 1_000 * t) + 0.5 * sin(2 * .pi * 30 * t))
        }
        let rec = try PlayRecordSession(.init(outputDeviceUID: wing.uid, outputChannels: [0], inputDeviceUID: wing.uid,
                                              inputChannels: [0, 2, 3], sampleRate: rate, maxOutputGainDB: -20,
                                              tailSeconds: 0.1)).run(signal: tone)
        if Sig.peak(rec.recording[0][...]) == 0 { throw XCTSkip("silent input: Microphone permission likely missing") }
        let seg = (n / 2)..<(n - 2_000)
        let ref1k = Sig.toneAmplitude(rec.recording[0][seg], f: 1_000, rate: rate)
        let ref30 = Sig.toneAmplitude(rec.recording[0][seg], f: 30, rate: rate)
        let l1k = Sig.db(Sig.toneAmplitude(rec.recording[1][seg], f: 1_000, rate: rate) / ref1k)
        let r1k = Sig.db(Sig.toneAmplitude(rec.recording[2][seg], f: 1_000, rate: rate) / ref1k)
        let l30 = Sig.db(Sig.toneAmplitude(rec.recording[1][seg], f: 30, rate: rate) / ref30)
        let readout = try XCTUnwrap(s.latencyReadout)
        print("[sidetone] Wing: 1 kHz L \(String(format: "%.2f", l1k)) / R \(String(format: "%.2f", r1k)) dB (expected −6), "
              + "30 Hz \(String(format: "%.1f", l30)) dB (HPF 100 Hz, expected ≈ −6 −21), latency \(String(format: "%.2f", readout.milliseconds)) ms "
              + "(\(readout.frames) fr) guidance: \(readout.guidance ?? "none")")
        XCTAssertEqual(l1k, -6, accuracy: 0.15)
        XCTAssertEqual(r1k, -6, accuracy: 0.15)
        XCTAssertLessThan(l30, -20)
        // Quick mute.
        s.isMuted = true
        XCTAssertEqual(s.state, .muted)
        usleep(100_000)
        let rec2 = try PlayRecordSession(.init(outputDeviceUID: wing.uid, outputChannels: [0], inputDeviceUID: wing.uid,
                                               inputChannels: [2], sampleRate: rate, maxOutputGainDB: -20,
                                               tailSeconds: 0.05)).run(signal: Array(tone[0..<9_600]))
        XCTAssertEqual(Sig.peak(rec2.recording[0][...]), 0)
        s.isMuted = false
        XCTAssertEqual(s.state, .on)
    }
}
