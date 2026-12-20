import CoreAudio
import XCTest
@testable import RTAudio

/// T20: public inits, custom tap descriptions, buffer size, virtual-driver constants, device extras,
/// gated private TCC preflight. No tap I/O is started here.
final class T20AudioTests: XCTestCase {
    // MARK: public inits

    func testPlayRecordResultMemberwiseInit() {
        let r = PlayRecordResult(recording: [[0, 1, 2]], sampleRate: 48_000, signalFrames: 2, appliedGainDB: -1,
                                 outputLatency: .init(device: 10, safetyOffset: 2, stream: 3, bufferFrames: 512),
                                 inputLatency: .init(device: 20, safetyOffset: 1, stream: 0, bufferFrames: 512),
                                 overloadCount: 1)
        XCTAssertEqual(r.reportedRoundTripFrames, 36)
        XCTAssertFalse(r.isClean)
        let minimal = PlayRecordResult(recording: [], sampleRate: 44_100, signalFrames: 0)
        XCTAssertTrue(minimal.isClean)
        XCTAssertEqual(minimal.reportedRoundTripFrames, 0)
    }

    /// Drives a render block with hand-made buffer lists: 2 sub-device input channels + 2 tap
    /// channels (non-interleaved), 4 output channels in one interleaved buffer.
    func testRenderContextCanDriveARenderBlockWithoutCoreAudio() {
        let frames = 8
        var inData = (0..<4).map { c in (0..<frames).map { Float(c * 100 + $0) } }
        var outData = [Float](repeating: 0, count: frames * 4)
        let inList = AudioBufferList.allocate(maximumBuffers: 4)
        defer { free(inList.unsafeMutablePointer) }
        for c in 0..<4 {
            inData[c].withUnsafeMutableBytes { raw in
                inList[c] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            }
        }
        let outList = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(outList.unsafeMutablePointer) }
        outData.withUnsafeMutableBytes { raw in
            outList[0] = AudioBuffer(mNumberChannels: 4, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
        }
        // The buffers above are only kept alive by the arrays; use them within this scope.
        inData.withUnsafeMutableBufferPointer { _ in
            outData.withUnsafeMutableBufferPointer { _ in
                let ctx = SystemAudioTap.RenderContext(input: UnsafePointer(inList.unsafeMutablePointer),
                                                       output: outList.unsafeMutablePointer, frameCount: frames,
                                                       tapFirstChannel: 2, tapChannelCount: 2)
                let render: SystemAudioTap.RenderBlock = { $0.passthrough(toOutputChannel: 1, gain: 0.5) }
                render(ctx)
                XCTAssertEqual(ctx.tapChannel(0)?.0.pointee, 200)
                XCTAssertNil(ctx.tapChannel(2))
                XCTAssertNil(ctx.outputChannel(4))
            }
        }
        for i in 0..<frames {
            XCTAssertEqual(outData[i * 4 + 0], 0)
            XCTAssertEqual(outData[i * 4 + 1], Float(200 + i) * 0.5)
            XCTAssertEqual(outData[i * 4 + 2], Float(300 + i) * 0.5)
            XCTAssertEqual(outData[i * 4 + 3], 0)
        }
    }

    // MARK: tap descriptions (created, never started)

    func testOptionsMapToTapDescriptions() throws {
        _ = try SystemAudioTap() // registers this process with the HAL so it has a process object
        let me = try XCTUnwrap(SystemAudioTap.processObject(pid: getpid()))

        let global = SystemAudioTap.Options().makeDescription()
        XCTAssertTrue(global.isExclusive, "global tap = exclude-list")
        XCTAssertEqual(global.processes, [me], "excludes this process by default")
        XCTAssertTrue(global.isPrivate)
        XCTAssertEqual(global.muteBehavior, .unmuted)
        XCTAssertNil(global.deviceUID)

        let include = SystemAudioTap.Options(mono: true, muteBehavior: .mutedWhenTapped, includedPIDs: [getpid(), -42])
            .makeDescription()
        XCTAssertFalse(include.isExclusive, "include-list")
        XCTAssertEqual(include.processes, [me], "unknown PIDs are skipped")
        XCTAssertTrue(include.isMono)
        XCTAssertEqual(include.muteBehavior, .mutedWhenTapped)

        let device = SystemAudioTap.Options(includedPIDs: [getpid()], deviceUID: "dev-uid", stream: 1).makeDescription()
        XCTAssertEqual(device.deviceUID, "dev-uid")
        XCTAssertEqual(device.stream, 1)
        XCTAssertFalse(device.isExclusive)

        let deviceGlobal = SystemAudioTap.Options(deviceUID: "dev-uid").makeDescription()
        XCTAssertEqual(deviceGlobal.deviceUID, "dev-uid")
        XCTAssertTrue(deviceGlobal.isExclusive)
        XCTAssertNil(deviceGlobal.stream)

        let deviceStream = SystemAudioTap.Options(deviceUID: "dev-uid", stream: 0).makeDescription()
        XCTAssertEqual(deviceStream.stream, 0)
        XCTAssertTrue(deviceStream.isExclusive)
    }

    func testTapFromIncludeListAndFromPreparedDescription() throws {
        _ = try SystemAudioTap()
        let include = try SystemAudioTap(options: .init(name: "T20 include", includedPIDs: [getpid()]))
        defer { include.invalidate() }
        XCTAssertEqual(include.format.mChannelsPerFrame, 2)
        XCTAssertNil(include.bufferFrameSize, "not started")

        let me = try XCTUnwrap(SystemAudioTap.processObject(pid: getpid()))
        let desc = CATapDescription(monoMixdownOfProcesses: [me])
        desc.isPrivate = true
        let prepared = try SystemAudioTap(description: desc, options: .init(name: "T20 prepared"))
        defer { prepared.invalidate() }
        XCTAssertEqual(prepared.format.mChannelsPerFrame, 1)
        XCTAssertEqual(prepared.options.name, "T20 prepared")
        XCTAssertNil(prepared.aggregateDeviceID)
    }

    /// The buffer-size helper used before `AudioDeviceStart`, exercised on the virtual Wing Simulator
    /// only (a per-process client setting; nothing is started).
    func testBufferFrameSizeHelperClampsToRange() throws {
        guard let wing = TestEnv.loopbackDevice() else { throw XCTSkip("Wing Simulator not installed") }
        let range = try HAL.get(wing.id, HAL.address(kAudioDevicePropertyBufferFrameSizeRange),
                                initial: AudioValueRange(mMinimum: 0, mMaximum: 0))
        let before = try HAL.get(wing.id, HAL.address(kAudioDevicePropertyBufferFrameSize), initial: UInt32(0))
        defer { SystemAudioTap.setBufferFrameSize(wing.id, Int(before)) }
        let got = try XCTUnwrap(SystemAudioTap.setBufferFrameSize(wing.id, 1_000_000))
        XCTAssertLessThanOrEqual(Double(got), range.mMaximum)
        XCTAssertEqual(SystemAudioTap.setBufferFrameSize(wing.id, 256), 256)
    }

    // MARK: virtual driver constants

    func testVirtualDeviceConstantsMatchTheDriverContract() {
        XCTAssertEqual(RoomtoneVirtualDevice.micUID, "com.roomtone.device.mic")
        XCTAssertEqual(RoomtoneVirtualDevice.micFeedUID, "com.roomtone.device.mic.feed")
        XCTAssertEqual(RoomtoneVirtualDevice.outputUID, "com.roomtone.device.output")
        XCTAssertEqual(RoomtoneVirtualDevice.outputReturnUID, "com.roomtone.device.output.return")
        XCTAssertEqual(RoomtoneVirtualDevice.supportedRates, [44_100, 48_000, 88_200, 96_000])
        XCTAssertEqual(Set(RoomtoneVirtualDevice.allUIDs).count, 4)
        for role in RoomtoneVirtualDevice.Role.allCases {
            XCTAssertEqual(RoomtoneVirtualDevice.Role(uid: role.uid), role)
            XCTAssertEqual(role.twin.twin, role)
            XCTAssertNotEqual(role.isVisible, role.twin.isVisible)
            XCTAssertNotEqual(role.isInput, role.twin.isInput)
        }
        XCTAssertTrue(RoomtoneVirtualDevice.Role.mic.isVisible && RoomtoneVirtualDevice.Role.mic.isInput)
        XCTAssertNil(RoomtoneVirtualDevice.Role(uid: "BuiltInSpeakerDevice"))
        XCTAssertTrue(RoomtoneVirtualDevice.supports(sampleRate: 48_000.2))
        XCTAssertFalse(RoomtoneVirtualDevice.supports(sampleRate: 192_000))
        XCTAssertTrue(RoomtoneVirtualDevice.isInstalled(lookup: { $0 == RoomtoneVirtualDevice.micUID }))
        XCTAssertFalse(RoomtoneVirtualDevice.isInstalled(lookup: { $0 == RoomtoneVirtualDevice.outputUID }))
        XCTAssertEqual(RoomtoneVirtualDevice.presentRoles(lookup: { $0.hasSuffix("output") || $0.hasSuffix("mic") }),
                       [.mic, .output])
    }

    /// Live lookup agrees with the injected form, whether or not the driver is installed here.
    func testIsInstalledMatchesLookup() {
        let live = RoomtoneVirtualDevice.isInstalled
        XCTAssertEqual(live, AudioDevice.lookup(uid: RoomtoneVirtualDevice.micUID) != nil)
        if live {
            XCTAssertEqual(RoomtoneVirtualDevice.device(.mic)?.inputChannels, 2)
            XCTAssertEqual(RoomtoneVirtualDevice.presentRoles().count, 4)
        } else {
            XCTAssertNil(RoomtoneVirtualDevice.device(.output))
        }
    }

    // MARK: device extras

    func testPreferredStereoChannelsAndHogOwnerAreSane() throws {
        let devices = try AudioDevice.all()
        try XCTSkipIf(devices.isEmpty, "No audio devices on this host")
        for d in devices {
            if d.hasOutput {
                let p = d.preferredStereoChannels
                XCTAssertFalse(p.isEmpty, d.name)
                XCTAssertTrue(p.allSatisfy { $0 >= 0 && $0 < max(d.outputChannels, 2) }, "\(d.name): \(p)")
            }
            if d.hasInput {
                XCTAssertTrue(d.preferredStereoChannels(scope: kAudioObjectPropertyScopeInput).allSatisfy { $0 >= 0 })
            }
            if let pid = d.hogModeOwnerPID { XCTAssertGreaterThan(pid, 0, d.name) }
        }
    }

    // MARK: TCC

    func testPrivateTCCPreflightIsGated() {
        let saved = AudioPermissions.PrivateTCCDiagnostics.isEnabled
        defer { AudioPermissions.PrivateTCCDiagnostics.isEnabled = saved }
        #if DEBUG
        XCTAssertTrue(saved, "on by default in debug builds")
        #endif
        AudioPermissions.PrivateTCCDiagnostics.isEnabled = false
        XCTAssertEqual(AudioPermissions.systemAudioCapture(), .unknown, "public API never calls the SPI when gated off")
        AudioPermissions.PrivateTCCDiagnostics.isEnabled = true
        XCTAssertEqual(AudioPermissions.systemAudioCapture(),
                       AudioPermissions.PrivateTCCDiagnostics.preflightSystemAudioCapture())
    }
}
