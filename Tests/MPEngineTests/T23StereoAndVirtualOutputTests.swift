import MPAudio
import MPCore
import MPEngine
import MPProfile
import XCTest

/// T23: per-channel profiles (separate L/R calibration) render per channel, and the engine refuses the
/// driver's "MonitorPower Output" (fallback path not built).
final class T23StereoAndVirtualOutputTests: XCTestCase {
    func testLeftRightProfileWithDifferentPreampsRendersPerChannel() throws {
        let left = EQSettings(preampDB: -4.2, filters: [PEQFilter(kind: .peaking, frequency: 150, gainDB: -6, q: 3),
                                                        PEQFilter(kind: .peaking, frequency: 60, gainDB: 3, q: 1)])
        let right = EQSettings(preampDB: -2.0, filters: [PEQFilter(kind: .peaking, frequency: 3000, gainDB: -4, q: 2)])
        var p = Profile(name: "L/R")
        p.stereoEQ = StereoEQ(left: left, right: right)
        XCTAssertFalse(p.isStereoLinked)
        XCTAssertEqual(p.eq(for: .left), left)
        XCTAssertEqual(p.eq(for: .right), right)
        let r = EQRenderer()
        try r.setProfile(p, immediate: true)
        let irs = DSPCheck.impulseResponses(r, channels: 2, length: 1 << 16)
        XCTAssertLessThan(DSPCheck.maxError(ir: irs[0], eq: left, sampleRate: 48_000).err, 0.05)
        XCTAssertLessThan(DSPCheck.maxError(ir: irs[1], eq: right, sampleRate: 48_000).err, 0.05)
    }

    func testEngineRefusesTheDriversVirtualOutput() {
        let reason = CorrectionEngine.outputRefusalReason(forUID: MonitorPowerVirtualDevice.outputUID)
        XCTAssertEqual(reason, CorrectionEngine.virtualOutputRefusalReason)
        XCTAssertTrue(reason?.contains("not built") == true)
        XCTAssertNil(CorrectionEngine.outputRefusalReason(forUID: MonitorPowerVirtualDevice.micUID))
        XCTAssertNil(CorrectionEngine.outputRefusalReason(forUID: "AppleUSBAudioEngine:Focusrite:Scarlett"))
    }
}
