import XCTest
import ActivityKit
@testable import iPodClassic

/// LiveActivityManager's first-launch retry loop: a start that can't be
/// requested schedules up to 4 retries, ending the kind cancels them, and
/// count-up kinds re-derive their elapsed base from the registered
/// provider on every retry. Runs with the authorization check forced
/// false and a millisecond retry delay, so no real activity is ever
/// requested — the loop's bookkeeping is the whole subject.
final class LiveActivityRetryTests: XCTestCase {
    private var manager: LiveActivityManager { LiveActivityManager.shared }
    private var originalRecorder: (() -> TimeInterval)!
    private var originalStopwatch: (() -> TimeInterval)!

    override func setUp() {
        super.setUp()
        manager.activitiesEnabledCheck = { false }
        manager.retryDelay = 0.05
        originalRecorder = LiveActivityManager.recorderElapsedProvider
        originalStopwatch = LiveActivityManager.stopwatchElapsedProvider
    }

    override func tearDown() {
        // End every kind so no pending retry leaks into later tests.
        manager.recorderEnded()
        manager.stopwatchEnded()
        manager.timerEnded()
        manager.activitiesEnabledCheck = { ActivityAuthorizationInfo().areActivitiesEnabled }
        manager.retryDelay = 1.2
        LiveActivityManager.recorderElapsedProvider = originalRecorder
        LiveActivityManager.stopwatchElapsedProvider = originalStopwatch
        super.tearDown()
    }

    /// Drains the main run loop so scheduled retry work items fire.
    private func drain(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testFailedStartRetriesAtMostFourTimes() {
        var calls = 0
        LiveActivityManager.recorderElapsedProvider = { calls += 1; return 12 }
        manager.recorderStarted()
        drain(0.6)
        XCTAssertEqual(calls, 4,
                       "exactly 4 retry attempts — the documented cap — then the kind is given up")
        XCTAssertEqual(manager.retryAttempts[.recorder], 4)
    }

    func testEndingTheKindCancelsPendingRetries() {
        var calls = 0
        LiveActivityManager.recorderElapsedProvider = { calls += 1; return 0 }
        manager.recorderStarted()
        manager.recorderEnded()  // user reset before any retry fires
        drain(0.3)
        XCTAssertEqual(calls, 0, "ending the kind cancels its pending retry")
        XCTAssertEqual(manager.retryAttempts[.recorder] ?? -1, 0,
                       "attempt bookkeeping is cleared on finish")
    }

    func testStopwatchRetryReDerivesBaseFromProvider() {
        var calls = 0
        LiveActivityManager.stopwatchElapsedProvider = { calls += 1; return 33 }
        manager.stopwatchStarted()
        drain(0.3)
        XCTAssertGreaterThanOrEqual(calls, 1,
                                     "every retry re-derives the count-up base from the provider")
        XCTAssertEqual(manager.retryAttempts[.stopwatch] ?? 0, 4)
    }

    /// Regression (2026-12-06): a failed TIMER start kept its requested
    /// state only on success, so the retry fired once, found no state to
    /// re-post, and gave up — the timer card was silently lost on the
    /// first-launch race. The state must be remembered before the request
    /// so all 4 retries have something to re-post.
    func testTimerRetryRetainsItsRequestedState() {
        manager.timerStarted(endDate: Date().addingTimeInterval(300), total: 300)
        drain(0.6)
        XCTAssertEqual(manager.retryAttempts[.timer] ?? 0, 4,
                       "a failed timer start keeps retrying with its original state (all 4 attempts)")
    }

    /// Count-up retry state re-derivation must also work for the recorder
    /// when its elapsed base is non-zero — the provider is the source.
    func testRecorderRetryUsesProviderValue() {
        var calls = 0
        LiveActivityManager.recorderElapsedProvider = { calls += 1; return 97 }
        manager.recorderStarted()
        drain(0.3)
        XCTAssertEqual(calls, 4, "the provider backs every retry re-derivation")
    }
}
