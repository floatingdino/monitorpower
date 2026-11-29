import MPCore
import MPAudio
import MPProfile
import XCTest
import MPEngine

final class MPEngineSmokeTests: XCTestCase {
    func testBuilds() {
        XCTAssertEqual(EQRenderer().latencyFrames, 0)
    }
}
