import CoreAudio
import XCTest
@testable import MPAudio

final class SystemAudioTapTests: XCTestCase {
    /// Creating a tap and reading its format does not start I/O and (observed on macOS 26) triggers no TCC prompt.
    func testCreateReadFormatDestroy() throws {
        let tap = try SystemAudioTap(options: .init(muteBehavior: .unmuted))
        XCTAssertNotEqual(tap.tapID, AudioObjectID(kAudioObjectUnknown))
        XCTAssertFalse(tap.tapUID.isEmpty)
        XCTAssertEqual(tap.format.mFormatID, kAudioFormatLinearPCM)
        XCTAssertEqual(tap.format.mChannelsPerFrame, 2)
        XCTAssertEqual(tap.format.mBitsPerChannel, 32)
        XCTAssertNotEqual(tap.format.mFormatFlags & kAudioFormatFlagIsFloat, 0)
        XCTAssertGreaterThan(tap.format.mSampleRate, 0)
        XCTAssertNil(tap.aggregateDeviceID)
        tap.invalidate()
        tap.invalidate() // idempotent
    }

    func testMonoTap() throws {
        let tap = try SystemAudioTap(options: .init(mono: true))
        XCTAssertEqual(tap.format.mChannelsPerFrame, 1)
    }

    func testProcessListIncludesSelfOnceAudioIsUsed() throws {
        _ = try SystemAudioTap() // touching the HAL registers this process as an audio client
        let me = try XCTUnwrap(SystemAudioTap.processObject(pid: getpid()))
        XCTAssertTrue(SystemAudioTap.audioProcesses().contains { $0.objectID == me && $0.pid == getpid() })
    }

    /// Runs the tap's IOProc into the virtual Wing Simulator (a null sink for our purposes), unmuted.
    /// Needs the System Audio Recording permission for the *responsible* app of this test process; without it
    /// coreaudiod asks TCC (may show a prompt) and the IOProc never runs → skipped with an explanation.
    func testTapIOProcRunsIntoVirtualDevice() throws {
        try XCTSkipUnless(TestEnv.hardwareTestsEnabled,
                          "Set MP_HW_TESTS=1: starting tap I/O requests System Audio Recording permission (may prompt)")
        guard let wing = TestEnv.loopbackDevice() else { throw XCTSkip("Wing Simulator not installed") }
        let tap = try SystemAudioTap(options: .init(muteBehavior: .unmuted))
        defer { tap.invalidate() }
        final class Box: @unchecked Sendable { var frames = 0; var tapFirst = -1 }
        let box = Box()
        try tap.start(outputDeviceUID: wing.uid) { ctx in
            box.frames = ctx.frameCount
            box.tapFirst = ctx.tapFirstChannel
            ctx.passthrough(toOutputChannel: 40, gain: 0) // exercise the write path silently
        }
        XCTAssertEqual(tap.aggregateSampleRate, wing.nominalSampleRate)
        guard tap.waitForFirstCycle(timeout: 1.5) else {
            throw XCTSkip("Tap IOProc never ran; System Audio Recording permission is "
                          + "\(AudioPermissions.systemAudioCapture().rawValue) for this process's responsible app")
        }
        usleep(200_000)
        tap.stop()
        XCTAssertGreaterThan(box.frames, 0)
        XCTAssertEqual(box.tapFirst, wing.inputChannels, "tap channels follow the sub-device's inputs")
    }
}
