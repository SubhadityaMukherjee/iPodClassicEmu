import XCTest
import MusicKit
@testable import iPodClassic

/// Shuffle/repeat mode changes from the Now Playing Song Options panel
/// (`PlayerModel.setShuffle` / `cycleRepeat`): the choice must persist
/// to AppSettings (so later queues inherit it) AND apply to the live
/// player state immediately — no re-queue. These drive the real
/// singleton player; ApplicationMusicPlayer's state is writable in the
/// simulator even though playback itself needs a device.
final class PlayerModeTests: XCTestCase {
    /// AppSettings keys backing `shuffle` / `repeatMode`; reset around
    /// each test so the shared singleton starts from its first-launch
    /// defaults.
    private let shuffleKey = "playback.shuffle"
    private let repeatKey = "playback.repeat"

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: shuffleKey)
        UserDefaults.standard.removeObject(forKey: repeatKey)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: shuffleKey)
        UserDefaults.standard.removeObject(forKey: repeatKey)
        super.tearDown()
    }

    // MARK: Shuffle (toggle row)

    func testFirstLaunchDefaultsAreOff() {
        XCTAssertFalse(AppSettings.shared.shuffle)
        XCTAssertEqual(AppSettings.shared.repeatMode, 0)
    }

    func testSetShuffleOnPersistsAndAppliesLive() {
        let player = PlayerModel()
        player.setShuffle(true)
        XCTAssertTrue(AppSettings.shared.shuffle,
                      "the choice must persist so later queues start shuffled")
        XCTAssertEqual(ApplicationMusicPlayer.shared.state.shuffleMode, .songs,
                       "the live queue must reshuffle in place, without a re-queue")
    }

    func testSetShuffleOffPersistsAndAppliesLive() {
        let player = PlayerModel()
        player.setShuffle(true)
        player.setShuffle(false)
        XCTAssertFalse(AppSettings.shared.shuffle)
        XCTAssertEqual(ApplicationMusicPlayer.shared.state.shuffleMode, .off)
    }

    // MARK: Repeat (cycling row: Off → All → One → Off)

    func testCycleRepeatWalksTheFullCycle() {
        let player = PlayerModel()
        XCTAssertEqual(AppSettings.shared.repeatMode, 0, "starts at Off")

        player.cycleRepeat()
        XCTAssertEqual(AppSettings.shared.repeatMode, 1, "Off → All")
        XCTAssertEqual(ApplicationMusicPlayer.shared.state.repeatMode, .all)

        player.cycleRepeat()
        XCTAssertEqual(AppSettings.shared.repeatMode, 2, "All → One")
        XCTAssertEqual(ApplicationMusicPlayer.shared.state.repeatMode, .one)

        player.cycleRepeat()
        XCTAssertEqual(AppSettings.shared.repeatMode, 0, "One wraps back to Off")
        XCTAssertEqual(ApplicationMusicPlayer.shared.state.repeatMode, .none)
    }

    /// A corrupt stored value (say 7) must not wedge the cycle: the
    /// modulo arithmetic self-heals into the 0–2 ring on the next press.
    func testCycleRepeatSelfHealsFromCorruptStoredValue() {
        UserDefaults.standard.set(7, forKey: repeatKey)
        let player = PlayerModel()
        player.cycleRepeat()
        XCTAssertEqual(AppSettings.shared.repeatMode, 2, "(7 + 1) % 3 = 2")
        XCTAssertEqual(ApplicationMusicPlayer.shared.state.repeatMode, .one)
    }
}
