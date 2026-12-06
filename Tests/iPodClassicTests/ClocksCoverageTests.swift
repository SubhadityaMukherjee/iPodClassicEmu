import XCTest
import AVFoundation
@testable import iPodClassic

/// Clocks coverage beyond the basic state machines: every quick-start
/// timer preset (each is a user-selectable variant — start/pause/resume/
/// reset per duration), re-arming a running timer, the fire→ringer path
/// through the sound seam, the stopwatch's stop→start resume-from-base,
/// multi-lap cumulative splits, and RingerManager's dismiss-restore
/// variants. The ringer's session touch is stubbed via its seams — no
/// real AVAudioSession is configured here.
final class ClocksCoverageTests: XCTestCase {

    // MARK: Timer presets (variant mandate)

    /// Every preset in the quick-start panel must arm/pause/resume/reset
    /// cleanly — not just the default 5 minutes.
    func testEveryPresetArmsPausesResumesAndResets() {
        XCTAssertEqual(TimerScreen.presets, [5, 10, 15, 30, 60],
                       "the preset panel's variant list is pinned")
        for minutes in TimerScreen.presets {
            let timer = TimerModel()
            let duration = Double(minutes) * 60
            timer.start(duration: duration)
            XCTAssertTrue(timer.isRunning, "\(minutes)-min preset arms the countdown")
            XCTAssertEqual(timer.total, duration)
            XCTAssertEqual(timer.remaining, duration, "remaining starts at the full duration")
            timer.pause()
            XCTAssertFalse(timer.isRunning, "\(minutes)-min preset pauses")
            let held = timer.remaining
            timer.resume()
            XCTAssertTrue(timer.isRunning, "\(minutes)-min preset resumes from the frozen remaining")
            XCTAssertEqual(timer.remaining, held)
            timer.reset()
            XCTAssertFalse(timer.isRunning)
            XCTAssertEqual(timer.remaining, 0)
            XCTAssertEqual(timer.total, 0)
        }
    }

    func testStartWhileRunningReArmsAtTheNewDuration() {
        let timer = TimerModel()
        timer.start(duration: 300)
        timer.start(duration: 60)  // re-arm without pausing first
        XCTAssertTrue(timer.isRunning)
        XCTAssertEqual(timer.total, 60, "the new duration wins")
        XCTAssertEqual(timer.remaining, 60, "the countdown restarts from the new duration")
        timer.reset()
    }

    /// Hitting zero resets the model and raises the in-app ringer — the
    /// sound seam proves the ringer fired without touching AVAudioSession.
    func testTimerFireResetsAndRaisesTheRinger() {
        let manager = RingerManager.shared
        var rang = 0
        manager.soundStarter = { rang += 1 }
        manager.sessionRestorer = {}
        defer {
            manager.soundStarter = { RingerManager.startToneLoop() }
            manager.sessionRestorer = { RingerManager.restoreMusicSession() }
        }

        let timer = TimerModel()
        timer.start(duration: 0.3)
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        XCTAssertFalse(timer.isRunning, "a fired timer resets itself")
        XCTAssertEqual(timer.remaining, 0)
        XCTAssertEqual(timer.total, 0)
        XCTAssertGreaterThanOrEqual(rang, 1, "hitting zero raises the in-app ringer")
    }

    // MARK: Stopwatch

    /// start() after stop() is a RESUME from the banked base — the whole
    /// point of the base/segment split. Previously untested.
    func testStartAfterStopResumesFromBankedBase() {
        let stopwatch = StopwatchModel()
        stopwatch.start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        stopwatch.stop()
        let frozen = stopwatch.elapsed
        XCTAssertGreaterThan(frozen, 0.1, "elapsed reflects real time")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(stopwatch.elapsed, frozen, accuracy: 0.001,
                       "a stopped stopwatch does not accumulate")

        stopwatch.start()  // start-after-stop, not a restart
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertGreaterThan(stopwatch.elapsed, frozen + 0.1,
                             "the restarted clock continues from the banked base, not from zero")
        stopwatch.reset()
        XCTAssertEqual(stopwatch.elapsed, 0)
        XCTAssertTrue(stopwatch.laps.isEmpty)
    }

    /// Laps are cumulative splits (the total clock at each press), oldest
    /// first — never intervals, never unsorted.
    func testLapsAreCumulativeSplitsOldestFirst() {
        let stopwatch = StopwatchModel()
        stopwatch.start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        stopwatch.lap()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        stopwatch.lap()
        stopwatch.lap()  // back-to-back press: same split as the previous
        XCTAssertEqual(stopwatch.laps.count, 3)
        XCTAssertEqual(stopwatch.laps, stopwatch.laps.sorted(),
                       "cumulative splits never decrease")
        XCTAssertGreaterThan(stopwatch.laps[1], stopwatch.laps[0],
                             "lap 2 is the TOTAL clock at the press, not the interval since lap 1")
        XCTAssertEqual(stopwatch.laps[2], stopwatch.laps[1], accuracy: 0.001,
                       "two presses without time between them record the same split")
    }

    /// Lap while stopped/paused records the frozen clock (documented
    /// behavior — the Lap row is reachable while stopped in the UI).
    func testLapWhileStoppedRecordsFrozenClock() {
        let stopwatch = StopwatchModel()
        stopwatch.start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        stopwatch.stop()
        let frozen = stopwatch.elapsed
        stopwatch.lap()
        XCTAssertEqual(stopwatch.laps.last ?? -1, frozen, accuracy: 0.001)
    }

    func testStopwatchStopWhenIdleIsGuarded() {
        let stopwatch = StopwatchModel()
        stopwatch.stop()  // never started: guard, no crash
        XCTAssertFalse(stopwatch.isRunning)
        XCTAssertEqual(stopwatch.elapsed, 0)
    }

    // MARK: RingerManager dismiss-restore variants

    /// Dismiss restores the un-ducked music-shaped session exactly once
    /// and releases the tone-loop player.
    @MainActor
    func testRingerStopRestoresSessionAndReleasesTonePlayer() throws {
        let manager = RingerManager.shared
        var restored = 0
        manager.sessionRestorer = { restored += 1 }
        manager.soundStarter = {}
        defer {
            manager.sessionRestorer = { RingerManager.restoreMusicSession() }
            manager.soundStarter = { RingerManager.startToneLoop() }
        }

        // A real (never-played) player stands in for the live tone loop;
        // merely CONSTRUCTING an AVAudioPlayer configures no session. A
        // PCM .caf is used because AVAudioPlayer can fail to open
        // AAC files in the test runner (HardwareCodec availability).
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("qa-tone-\(UUID().uuidString)")
            .appendingPathExtension("caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                   sampleRate: 44_100, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 22_050)!
        buf.frameLength = 22_050
        try file.write(from: buf)
        manager.tonePlayer = try AVAudioPlayer(contentsOf: url)

        manager.stop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(restored, 1,
                       "dismiss restores the un-ducked .playback session exactly once")
        XCTAssertNil(manager.tonePlayer, "the looping tone player is released")
    }

    /// Dismiss with nothing ringing still restores the session — pinned
    /// here so the "always restore" contract is deliberate, not accidental.
    @MainActor
    func testRingerStopWithoutPlayerStillRestoresSession() {
        let manager = RingerManager.shared
        var restored = 0
        manager.sessionRestorer = { restored += 1 }
        defer { manager.sessionRestorer = { RingerManager.restoreMusicSession() } }

        manager.stop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(restored, 1)
        XCTAssertNil(manager.tonePlayer)
    }

    /// Without a live AppModel (tests, app launch) there is no overlay to
    /// dedup ringer requests — every request must start the sound.
    @MainActor
    func testRingerStartWithoutAppModelAlwaysStartsSound() {
        let manager = RingerManager.shared
        var started = 0
        manager.soundStarter = { started += 1 }
        manager.sessionRestorer = {}
        defer {
            manager.soundStarter = { RingerManager.startToneLoop() }
            manager.sessionRestorer = { RingerManager.restoreMusicSession() }
        }

        manager.startTimerRinger()
        manager.startTimerRinger()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(started, 2,
                       "the dedup guard is the overlay's job (AppModel.ringer); with no model, always ring")
        manager.stop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
}
