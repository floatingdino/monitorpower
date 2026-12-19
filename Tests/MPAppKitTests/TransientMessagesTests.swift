import XCTest
@testable import MPAppKit

/// Errors withdraw themselves once normal operation resumes; info notices clear after a short delay.
@MainActor
final class TransientMessagesTests: XCTestCase {
    func testEngineErrorClearsWhenCorrectionRunsAgain() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        await app.acknowledgeIntroAndStart()
        await waitUntil { app.engineStatus.isRunning }

        h.engine.simulate(phase: .failed(.outputNotFound(uid: "speakers")))
        await waitUntil { app.error != nil }
        XCTAssertEqual(app.error?.title, "Output disconnected")

        h.engine.simulate(phase: .running)
        await waitUntil { app.error == nil }
    }

    func testDismissedEngineErrorStaysDismissedWhileTheFailureLasts() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        await app.acknowledgeIntroAndStart()
        await waitUntil { app.engineStatus.isRunning }
        h.engine.simulate(phase: .failed(.outputNotFound(uid: "speakers")))
        await waitUntil { app.error != nil }
        app.error = nil
        h.engine.simulate(phase: .failed(.outputNotFound(uid: "speakers")))   // the same failure reported again
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(app.error)
    }

    func testFailedStartClearsOnAutomaticRestart() async throws {
        let h = try Harness(); defer { h.cleanup() }
        h.engine.startFailure = .other("boom")
        let app = await h.makeApp()
        await app.acknowledgeIntroAndStart()
        XCTAssertNotNil(app.error)
        h.engine.simulate(phase: .running)
        await waitUntil { app.error == nil }
    }

    func testUnrelatedErrorIsNotClearedByTheEngine() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        await app.acknowledgeIntroAndStart()
        await waitUntil { app.engineStatus.isRunning }
        app.error = UserFacingError(title: "Something else", message: "x")
        h.engine.simulate(phase: .failed(.outputNotFound(uid: "speakers")))
        h.engine.simulate(phase: .running)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotEqual(app.error?.title, "Output disconnected")
    }

    func testConditionalErrorsOnlyClearWhatTheyRaised() {
        var slots = ConditionalErrors<Int>()
        var shown: UserFacingError?
        slots.raise(UserFacingError(title: "A", message: ""), for: 1, in: &shown)
        shown = UserFacingError(title: "B", message: "")   // replaced by another problem
        slots.resolve(1, in: &shown)
        XCTAssertEqual(shown?.title, "B")
        slots.raise(UserFacingError(title: "C", message: ""), for: 2, in: &shown)
        slots.resolve(2, in: &shown)
        XCTAssertNil(shown)
    }

    func testNoticeTimerClearsAfterItsLifetime() async throws {
        NoticeTimer.lifetimeOverride = .milliseconds(50)
        defer { NoticeTimer.lifetimeOverride = nil }
        let timer = NoticeTimer()
        var text: String? = "Saved."
        timer.shown(text) { text = nil }
        XCTAssertNotNil(text)
        await waitUntil { text == nil }

        // A newer notice restarts the timer; nil cancels it.
        text = "Imported."
        timer.shown(text) { text = nil }
        timer.shown(nil) { text = nil }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(text, "Imported.")
    }

    func testNoticeLifetimeScalesWithLength() {
        XCTAssertEqual(NoticeTimer.lifetime(for: "Saved."), .milliseconds(4300))
        XCTAssertEqual(NoticeTimer.lifetime(for: String(repeating: "x", count: 1000)), .seconds(12))
    }
}
