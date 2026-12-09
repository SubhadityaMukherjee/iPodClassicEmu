import XCTest
import MusicKit
@testable import iPodClassic

/// Shuffle/repeat mode changes from the Now Playing Song Options panel
/// (`PlayerModel.setShuffle` / `cycleRepeat`): the choice must persist
/// to AppSettings (so later queues inherit it) AND apply to the live
/// player state immediately — no re-queue. These drive the real
/// ApplicationMusicPlayer state (writable in the simulator even though
/// playback itself needs a device).
///
/// Hermetic by injection: each PlayerModel gets its own AppSettings over
/// a private UserDefaults suite — never `.standard`, which a hosted test
/// run shares with the LIVE app and the sim's accumulated domain (stale
/// `playback.shuffle`/`playback.repeat` values from earlier runs once
/// made these assertions read garbage). `PlayerModel` is `@MainActor`
/// (its state is read by SwiftUI), so the tests run there too.
@MainActor
final class PlayerModeTests: XCTestCase {
    /// A fresh model over hermetic settings (and the suite, for raw
    /// out-of-range writes that bypass the clamping setters).
    private func makePlayer() -> (player: PlayerModel, settings: AppSettings, suite: UserDefaults) {
        let name = "player-mode-tests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        let settings = AppSettings(defaults: suite)
        let player = PlayerModel()
        player.settings = settings
        addTeardownBlock { [weak suite] in
            suite?.removePersistentDomain(forName: name)
        }
        return (player, settings, suite)
    }

    // MARK: First-launch defaults

    func testFirstLaunchDefaultsAreOff() {
        let (_, settings, _) = makePlayer()
        XCTAssertFalse(settings.shuffle)
        XCTAssertEqual(settings.repeatMode, 0)
    }

    // MARK: Shuffle (toggle row)

    func testSetShuffleOnPersistsAndAppliesLive() {
        let (player, settings, _) = makePlayer()
        player.setShuffle(true)
        XCTAssertTrue(settings.shuffle,
                      "the choice must persist so later queues start shuffled")
        XCTAssertEqual(ApplicationMusicPlayer.shared.state.shuffleMode, .songs,
                       "the live queue must reshuffle in place, without a re-queue")
    }

    func testSetShuffleOffPersistsAndAppliesLive() {
        let (player, settings, _) = makePlayer()
        player.setShuffle(true)
        player.setShuffle(false)
        XCTAssertFalse(settings.shuffle)
        XCTAssertEqual(ApplicationMusicPlayer.shared.state.shuffleMode, .off)
    }

    // MARK: Repeat (cycling row: Off → All → One → Off)

    func testCycleRepeatWalksTheFullCycle() {
        let (player, settings, _) = makePlayer()
        XCTAssertEqual(settings.repeatMode, 0, "starts at Off")

        player.cycleRepeat()
        XCTAssertEqual(settings.repeatMode, 1, "Off → All")
        XCTAssertEqual(ApplicationMusicPlayer.shared.state.repeatMode, .all)

        player.cycleRepeat()
        XCTAssertEqual(settings.repeatMode, 2, "All → One")
        XCTAssertEqual(ApplicationMusicPlayer.shared.state.repeatMode, .one)

        player.cycleRepeat()
        XCTAssertEqual(settings.repeatMode, 0, "One wraps back to Off")
        XCTAssertEqual(ApplicationMusicPlayer.shared.state.repeatMode, .none)
    }

    /// A corrupt stored value (say 7) must not wedge the cycle. Since
    /// AppSettings clamps `repeatMode` at the READ boundary, a raw 7
    /// reads as 2 (One) and the next press wraps to Off — the clamp and
    /// the modulo together guarantee the mode always lands in the ring.
    func testCycleRepeatSelfHealsFromCorruptStoredValue() {
        let (player, settings, suite) = makePlayer()
        suite.set(7, forKey: "playback.repeat")
        XCTAssertEqual(settings.repeatMode, 2, "raw 7 reads clamped to One")
        player.cycleRepeat()
        XCTAssertEqual(settings.repeatMode, 0, "One wraps to Off — never wedged")
        XCTAssertEqual(ApplicationMusicPlayer.shared.state.repeatMode, .none)
    }
}
