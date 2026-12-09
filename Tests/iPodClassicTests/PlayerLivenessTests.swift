import XCTest
import MusicKit
@testable import iPodClassic

/// The decision rules behind the 2026-12-09 playback fix. On device,
/// `queue.insert` into a queue the player no longer holds (played out, no
/// current entry) aborts Apple's RemotePlayerService and every later
/// `play()` throws — so `PlayerModel` only inserts while the player holds
/// the queue, and otherwise re-sends its own queue. MusicKit `Song`s
/// can't be constructed in tests; these cover the extracted statics.
final class PlayerLivenessTests: XCTestCase {

    // MARK: holdsQueue — when is an insert safe?

    func testLiveQueueIsHeldWhilePlayingAndPaused() {
        XCTAssertTrue(PlayerModel.holdsQueue(true, status: .playing))
        XCTAssertTrue(PlayerModel.holdsQueue(true, status: .paused),
                      "a paused-but-loaded queue still has a current entry — insert is fine")
        XCTAssertTrue(PlayerModel.holdsQueue(true, status: .interrupted),
                      "an interruption (call, Siri) keeps the entries")
    }

    func testStoppedPlayerDoesNotHoldTheQueueEvenWhenFlaggedLive() {
        // The queue played out, or the playback service was reclaimed
        // while the app was suspended: the flag is stale.
        XCTAssertFalse(PlayerModel.holdsQueue(true, status: .stopped))
    }

    func testUnflaggedQueueIsNeverHeld() {
        // Restored at launch, a failed start, mid-flight: the bookkeeping
        // is the source of truth and must not be inserted into.
        XCTAssertFalse(PlayerModel.holdsQueue(false, status: .stopped))
        XCTAssertFalse(PlayerModel.holdsQueue(false, status: .playing))
    }

    // MARK: reachedEnd — finished queue vs a pause

    private let duration = 240.0

    func testPausingAtZeroRightAfterTheFinalSecondsIsTheEnd() {
        // Device-verified: a finished queue parks paused at 0:00.
        XCTAssertTrue(PlayerModel.reachedEnd(
            lastPlayingTime: 238.4, duration: duration, status: .paused, time: 0))
        // The rarer variant: stopped with no current entry.
        XCTAssertTrue(PlayerModel.reachedEnd(
            lastPlayingTime: 239.2, duration: duration, status: .stopped, time: 0))
    }

    func testAMidTrackPauseIsNotTheEnd() {
        XCTAssertFalse(PlayerModel.reachedEnd(
            lastPlayingTime: 120, duration: duration, status: .paused, time: 120))
    }

    func testPausingAtZeroEarlyInTheTrackIsNotTheEnd() {
        // Paused within the first second of a song: the playhead was
        // never near the end, so this must resume the same track.
        XCTAssertFalse(PlayerModel.reachedEnd(
            lastPlayingTime: 0.4, duration: duration, status: .paused, time: 0))
    }

    func testStillPlayingIsNotTheEnd() {
        XCTAssertFalse(PlayerModel.reachedEnd(
            lastPlayingTime: 239.9, duration: duration, status: .playing, time: 239.9))
    }

    func testUnknownDurationNeverClaimsTheEnd() {
        XCTAssertFalse(PlayerModel.reachedEnd(
            lastPlayingTime: 500, duration: 0, status: .paused, time: 0))
    }

    // MARK: resumeIndex — where play starts on an unheld queue

    func testResumesTheCurrentTrackWhenNotPlayedOut() {
        XCTAssertEqual(PlayerModel.resumeIndex(currentIndex: 3, count: 10, playedOut: false), 3)
    }

    func testPlayedOutContinuesWithWhatWasQueuedNext() {
        // Album finished, then "Play Next" song X: X sits right after the
        // finished track — play must start there, not replay the ending.
        XCTAssertEqual(PlayerModel.resumeIndex(currentIndex: 4, count: 6, playedOut: true), 5)
    }

    func testPlayedOutWithNothingQueuedWrapsToTheTop() {
        // Mirrors the player: plain play() on a finished queue restarts
        // at the first entry (device-verified).
        XCTAssertEqual(PlayerModel.resumeIndex(currentIndex: 4, count: 5, playedOut: true), 0)
    }

    func testResumeIndexClampsAndHandlesEmptyQueues() {
        XCTAssertEqual(PlayerModel.resumeIndex(currentIndex: 99, count: 5, playedOut: false), 4)
        XCTAssertEqual(PlayerModel.resumeIndex(currentIndex: -3, count: 5, playedOut: false), 0)
        XCTAssertEqual(PlayerModel.resumeIndex(currentIndex: 7, count: 0, playedOut: true), 0)
    }
}
