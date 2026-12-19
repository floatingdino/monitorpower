import RTCore
import RTAudio
import RTProfile
import XCTest
import RTEngine

final class RTEngineSmokeTests: XCTestCase {
    func testBuilds() {
        XCTAssertEqual(EQRenderer().latencyFrames, 0)
    }
}
