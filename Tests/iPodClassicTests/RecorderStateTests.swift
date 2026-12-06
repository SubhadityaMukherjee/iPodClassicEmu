import XCTest
import AVFoundation
@testable import iPodClassic

/// RecorderModel's recording state machine: start/pause/resume/stop
/// transitions, the segment-banked elapsed math, guards, and audio-session
/// interruption handling. Drives an inert fake recorder through the
/// `recorderFactory`/`sessionActivator` seams — no real AVAudioSession is
/// ever configured and no audio hardware is touched.
final class RecorderStateTests: XCTestCase {
    /// Inert recorder double: counts lifecycle calls, writes no file.
    private final class FakeRecorder: AudioRecorderType {
        let url: URL
        private(set) var records = 0
        private(set) var pauses = 0
        private(set) var stops = 0
        init(url: URL) { self.url = url }
        @discardableResult func record(forDuration: TimeInterval) -> Bool { records += 1; return true }
        @discardableResult func record() -> Bool { records += 1; return true }
        func pause() { pauses += 1 }
        func stop() { stops += 1 }
    }

    private var recorder: RecorderModel!
    private var lastMade: FakeRecorder?
    private var released = 0
    private var originalProvider: (() -> TimeInterval)!

    override func setUp() {
        super.setUp()
        recorder = RecorderModel()
        recorder.recorderFactory = { [weak self] url in
            let fake = FakeRecorder(url: url)
            self?.lastMade = fake
            return fake
        }
        recorder.sessionActivator = { true }
        recorder.sessionReleaser = { [weak self] in self?.released += 1 }
        // RecorderModel's init registered its own provider on the shared
        // manager; keep tests isolated from that static.
        originalProvider = LiveActivityManager.recorderElapsedProvider
        LiveActivityManager.recorderElapsedProvider = { 0 }
    }

    override func tearDown() {
        recorder.stop()  // ends any session a test left open
        LiveActivityManager.recorderElapsedProvider = originalProvider
        recorder = nil
        super.tearDown()
    }

    // MARK: Start / stop

    func testStartBeginsRecordingAndRefusesSecondStart() {
        recorder.start()
        XCTAssertTrue(recorder.isRecording)
        XCTAssertFalse(recorder.isPaused)
        XCTAssertEqual(lastMade?.records, 1)
        XCTAssertEqual(recorder.currentFileURL, lastMade?.url)
        recorder.start()  // guard: never two recorders on one model
        XCTAssertEqual(lastMade?.records, 1, "a second start while recording must be refused")
        XCTAssertNotNil(recorder.currentFileURL)
    }

    func testSessionActivationFailureAbortsStart() {
        recorder.sessionActivator = { false }
        recorder.start()
        XCTAssertFalse(recorder.isRecording, "a failed session setup leaves the screen idle")
        XCTAssertNil(lastMade, "no recorder is even constructed")
    }

    func testRecorderConstructionFailureAbortsStart() {
        recorder.recorderFactory = { _ in nil }
        recorder.start()
        XCTAssertFalse(recorder.isRecording)
    }

    func testStopResetsStateHandsSessionBackAndEndsFile() {
        recorder.start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        recorder.stop()
        XCTAssertFalse(recorder.isRecording)
        XCTAssertFalse(recorder.isPaused)
        XCTAssertEqual(recorder.elapsed, 0, "after a save the duration lives on the file, not the readout")
        XCTAssertEqual(lastMade?.stops, 1)
        XCTAssertNil(recorder.currentFileURL)
        XCTAssertEqual(released, 1, "the shared session is deliberately left active (never deactivated)")
    }

    // MARK: Pause / resume elapsed math

    func testPauseFreezesReadoutAtExactlyTheBankedTime() {
        recorder.start()
        // 0.37 s: one poll tick (0.25 s) has fired, but the pause lands
        // mid-tick — the readout must SNAP to the banked segment time,
        // not linger at the last ticked value.
        RunLoop.main.run(until: Date().addingTimeInterval(0.37))
        recorder.pause()
        XCTAssertTrue(recorder.isPaused)
        XCTAssertEqual(lastMade?.pauses, 1)
        let frozen = recorder.elapsed
        XCTAssertGreaterThan(frozen, 0.30,
                             "the readout snaps to the banked time (~0.37), not the stale tick (~0.25)")
        XCTAssertLessThan(frozen, 0.50)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(recorder.elapsed, frozen, accuracy: 0.001,
                       "a paused recording accumulates nothing")
    }

    func testResumeContinuesFromBankedSegments() {
        recorder.start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))   // segment 1
        recorder.pause()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))   // paused gap: must not count
        recorder.resume()
        XCTAssertFalse(recorder.isPaused)
        XCTAssertEqual(lastMade?.records, 2, "resume re-arms the recorder")
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))   // segment 2
        recorder.pause()
        // Two ~0.3 s segments, the 0.2 s paused gap excluded.
        XCTAssertEqual(recorder.elapsed, 0.6, accuracy: 0.2,
                       "elapsed = finished segments + live segment; paused gaps never count")
        XCTAssertGreaterThan(recorder.elapsed, 0.45)
    }

    func testInvalidTransitionsAreGuarded() {
        recorder.pause()   // pause while idle
        XCTAssertFalse(recorder.isRecording)
        recorder.resume()  // resume while idle
        XCTAssertFalse(recorder.isRecording)
        recorder.stop()    // stop while idle
        XCTAssertEqual(released, 0, "an idle stop never touches the session")
        XCTAssertNil(lastMade)

        recorder.start()
        recorder.pause()
        recorder.pause()  // pause while paused: guard, no second bank
        XCTAssertEqual(lastMade?.pauses, 1)
        recorder.stop()
        recorder.resume()  // resume after stop: guard
        XCTAssertFalse(recorder.isRecording)
        XCTAssertNil(recorder.currentFileURL)
    }

    // MARK: Interruptions

    /// Interruption paused the recording itself → the interruption ending
    /// resumes it (long captures survive calls/Siri).
    func testInterruptionPausesAndAutoResumesAnActiveRecording() {
        recorder.observeInterruptions()
        recorder.start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        postInterruption(.began)
        drainMainQueue()
        XCTAssertTrue(recorder.isPaused, "interruption began pauses an active capture")
        XCTAssertEqual(lastMade?.pauses, 1)
        postInterruption(.ended)
        drainMainQueue()
        XCTAssertFalse(recorder.isPaused, "interruption ended resumes a capture IT paused")
        XCTAssertEqual(lastMade?.records, 2)
    }

    /// Regression (2026-12-06): a recording the USER paused before an
    /// interruption must stay paused when the interruption ends — the old
    /// handler resumed any paused recording, silently hotting the mic
    /// again after a phone call nobody asked to record.
    func testInterruptionDoesNotResumeAUserPausedRecording() {
        recorder.observeInterruptions()
        recorder.start()
        recorder.pause()  // the user's own pause, before the call
        postInterruption(.began)
        drainMainQueue()
        XCTAssertEqual(lastMade?.pauses, 1, "an already-paused capture is untouched by began")
        postInterruption(.ended)
        drainMainQueue()
        XCTAssertTrue(recorder.isPaused,
                      "a user-paused recording must NOT auto-resume — the mic would silently go hot")
        XCTAssertEqual(lastMade?.records, 1, "the recorder is never re-armed")
    }

    func testInterruptionWhileIdleIsIgnored() {
        recorder.observeInterruptions()
        postInterruption(.began)
        drainMainQueue()
        postInterruption(.ended)
        drainMainQueue()
        XCTAssertFalse(recorder.isRecording)
        XCTAssertNil(lastMade, "interruptions with no capture start nothing")
    }

    // MARK: File-name date parsing

    func testDateFromNameAcceptsBothStampShapes() {
        var comps = DateComponents()
        comps.year = 2026; comps.month = 11; comps.day = 4
        comps.hour = 14; comps.minute = 5
        let expected = Calendar.current.date(from: comps)
        XCTAssertEqual(RecorderModel.date(fromName: "Recording 2026-11-04 14-05-37"), expected)
        XCTAssertEqual(RecorderModel.date(fromName: "Recording 2026-11-04 14-05"), expected,
                       "old files without seconds parse to the same minute")
        XCTAssertNil(RecorderModel.date(fromName: "QA State Machine"))
        XCTAssertNil(RecorderModel.date(fromName: "Restored 3"))
    }

    // MARK: Helpers

    /// Posts an interruption notification (pure NotificationCenter — no
    /// audio session is involved; that is the whole point of the seam).
    private func postInterruption(_ type: AVAudioSession.InterruptionType) {
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
    }

    /// Lets the observer's main-queue deliveries run before asserting.
    private func drainMainQueue() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
}
