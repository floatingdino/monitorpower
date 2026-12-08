import MPCore
import MPEngine
import MPProfile
import XCTest

/// T77: the realtime renderer plays a tilt exactly as `FilterCascade` predicts.
final class T77TiltRendererTests: XCTestCase {
    func testRendererMatchesAnalyticTilt() throws {
        let eq = EQSettings(preampDB: -3.5, filters: [
            PEQFilter(kind: .tilt, frequency: 900, gainDB: 5, q: 0.4),
            PEQFilter(kind: .peaking, frequency: 80, gainDB: -6, q: 4),
            PEQFilter(kind: .tilt, frequency: 4_000, gainDB: -2, q: 0.6),
        ])
        var cfg = EQRenderer.Configuration()
        cfg.limiter.enabled = false
        let r = EQRenderer(configuration: cfg, sampleRate: 48_000)
        try r.setEQ(StereoEQ(linked: eq), immediate: true)
        let irs = DSPCheck.impulseResponses(r, channels: 2, length: 1 << 16)
        for c in 0..<2 {
            let (err, at) = DSPCheck.maxError(ir: irs[c], eq: eq, sampleRate: 48_000)
            XCTAssertLessThan(err, 0.05, "ch\(c) at \(at) Hz")
        }
    }
}
