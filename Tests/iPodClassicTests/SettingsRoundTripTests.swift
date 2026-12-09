import XCTest
@testable import iPodClassic

/// AppSettings coverage: every non-reader key round-trips, every
/// enumerated setting clamps out-of-range values AT THE READ BOUNDARY
/// (UserDefaults is untrusted input — stale values must never crash
/// array-indexing consumers like Theme's color tables, WheelFeedback's
/// intensity table, or `aspectRatios`), and every key's factory default
/// is pinned.
///
/// All tests run against a PRIVATE `UserDefaults(suiteName:)` injected
/// through `AppSettings(defaults:)` — never `.standard`. A hosted test
/// run shares `.standard` with the LIVE app process and the sim's
/// accumulated app domain, where stale keys (left by earlier runs of
/// the app or UI tests) made remove-then-read assertions racy — the
/// same stale-sim-defaults gotcha documented in AGENTS.md. Fresh suites
/// are hermetic: unset keys read as nil, nothing leaks, nothing is
/// clobbered.
///
/// Reader-book settings are decoded by `ReaderStore` and covered in
/// `ReaderDefaultsTests` — this file covers the app-level keys.
final class SettingsRoundTripTests: XCTestCase {
    /// A hermetic settings instance over a fresh defaults suite. The
    /// suite's persistent domain is torn down after the test.
    private func makeSettings(file: StaticString = #filePath, line: UInt = #line) -> (s: AppSettings, d: UserDefaults) {
        let name = "settings-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        let s = AppSettings(defaults: d)
        addTeardownBlock { [weak d] in
            d?.removePersistentDomain(forName: name)
        }
        return (s, d)
    }

    // MARK: Bool round-trips (write → read → unset)

    /// Every Bool setting persists a flip and reads it back; unsetting
    /// the key returns the default.
    func testBoolSettingsRoundTrip() {
        let (s, d) = makeSettings()
        let bools: [(String, ReferenceWritableKeyPath<AppSettings, Bool>, Bool)] = [
            ("display.crt", \.crtEnabled, true),
            ("display.ambient", \.ambientEnabled, true),
            ("wheel.haptics", \.hapticsEnabled, true),
            ("wheel.tickSounds", \.tickSounds, false),
            ("wheel.infiniteTick", \.infiniteTick, false),
            ("wheel.rubberBand", \.rubberBandTick, true),
            ("wheel.tickType", \.softTick, false),
            ("playback.shuffle", \.shuffle, false),
            ("camera.lens", \.cameraFront, false),
        ]
        for (key, path, def) in bools {
            XCTAssertEqual(s[keyPath: path], def, "\(key) default")
            let flipped = !def
            s[keyPath: path] = flipped
            XCTAssertEqual(s[keyPath: path], flipped, "\(key) round trip")
            d.removeObject(forKey: key)
            XCTAssertEqual(s[keyPath: path], def, "\(key) returns to default once unset")
        }
    }

    // MARK: Int round-trips + clamps

    /// Every enumerated Int setting round-trips an in-range value AND
    /// clamps out-of-range writes (high AND low — variant coverage).
    func testEnumSettingsClampWrites() {
        let (s, _) = makeSettings()
        let cases: [(String, ReferenceWritableKeyPath<AppSettings, Int>, Int, Int)] = [
            ("display.scanlines", \.scanlineIntensity, 0, 3),
            ("wheel.scrollHaptics", \.scrollingHaptics, 0, 3),
            ("wheel.buttonHaptics", \.buttonHaptics, 0, 2),
            ("playback.repeat", \.repeatMode, 0, 2),
            ("camera.flash", \.cameraFlash, 0, 2),
            ("camera.aspect", \.cameraAspectIndex, 0, AppSettings.aspectRatios.count - 1),
            ("display.fontScale", \.fontScale, 0, 2),
            ("music.sort.songs", \.songSort, 0, 3),
            ("music.sort.albums", \.albumSort, 0, 2),
            ("music.sort.albumTracks", \.albumTrackSort, 0, TrackSort.maxIndex),
            ("music.sort.playlistTracks", \.playlistTrackSort, 0, TrackSort.maxIndex),
            ("device.theme", \.theme, 0, 1),
        ]
        for (key, path, low, high) in cases {
            // In-range round trip, at both edges.
            s[keyPath: path] = high
            XCTAssertEqual(s[keyPath: path], high, "\(key) high edge")
            s[keyPath: path] = low
            XCTAssertEqual(s[keyPath: path], low, "\(key) low edge")
            // Out-of-range writes clamp.
            s[keyPath: path] = high + 7
            XCTAssertEqual(s[keyPath: path], high, "\(key) clamps high")
            s[keyPath: path] = low - 7
            XCTAssertEqual(s[keyPath: path], low, "\(key) clamps low")
        }
    }

    /// Stale out-of-range values ALREADY IN the store read back clamped
    /// — the read boundary is the trust boundary (consumers index arrays
    /// with these values; a raw 7 would crash or misrender).
    func testEnumSettingsClampStaleStoredValues() {
        let (s, d) = makeSettings()
        let cases: [(String, KeyPath<AppSettings, Int>, Int, Int)] = [
            ("display.scanlines", \.scanlineIntensity, 0, 3),
            ("wheel.scrollHaptics", \.scrollingHaptics, 0, 3),
            ("wheel.buttonHaptics", \.buttonHaptics, 0, 2),
            ("playback.repeat", \.repeatMode, 0, 2),
            ("camera.flash", \.cameraFlash, 0, 2),
            ("camera.aspect", \.cameraAspectIndex, 0, AppSettings.aspectRatios.count - 1),
            ("display.fontScale", \.fontScale, 0, 2),
            ("music.sort.songs", \.songSort, 0, 3),
            ("music.sort.albums", \.albumSort, 0, 2),
            ("music.sort.albumTracks", \.albumTrackSort, 0, TrackSort.maxIndex),
            ("music.sort.playlistTracks", \.playlistTrackSort, 0, TrackSort.maxIndex),
            ("device.theme", \.theme, 0, 1),
        ]
        for (key, path, low, high) in cases {
            d.set(high + 9, forKey: key)
            XCTAssertEqual(s[keyPath: path], high, "\(key) stale-high reads clamped")
            d.set(low - 9, forKey: key)
            XCTAssertEqual(s[keyPath: path], low, "\(key) stale-low reads clamped")
        }
    }

    /// Note font size clamps to 11…24 at read and write; dim-after
    /// clamps to ≥ 0; the read-aloud speed index clamps into the speeds
    /// table.
    func testRangeSettingsClamp() {
        let (s, d) = makeSettings()
        s.noteFontSize = 99
        XCTAssertEqual(s.noteFontSize, 24)
        s.noteFontSize = 2
        XCTAssertEqual(s.noteFontSize, 11)
        d.set(99, forKey: "notes.fontSize")
        XCTAssertEqual(s.noteFontSize, 24, "stale high reads clamped")
        d.set(2, forKey: "notes.fontSize")
        XCTAssertEqual(s.noteFontSize, 11, "stale low reads clamped")

        s.dimAfterSeconds = -30
        XCTAssertEqual(s.dimAfterSeconds, 0)
        d.set(-30, forKey: "display.dimAfter")
        XCTAssertEqual(s.dimAfterSeconds, 0, "stale negative reads clamped")
        s.dimAfterSeconds = 30
        XCTAssertEqual(s.dimAfterSeconds, 30)

        d.set(99, forKey: "audiobook.speed")
        XCTAssertEqual(s.audiobookSpeedIndex, AudiobookModel.speeds.count - 1,
                       "stale speed index clamps into the table")
        d.set(-5, forKey: "audiobook.speed")
        XCTAssertEqual(s.audiobookSpeedIndex, 0)
    }

    // MARK: Defaults

    /// Every app-level key's factory default (fresh suite → default).
    /// Keys the factory-setup writes are asserted by
    /// DefaultPreferencesTests; this pins the REST.
    func testFactoryDefaultsForAppLevelKeys() {
        let (s, _) = makeSettings()
        XCTAssertEqual(s.theme, 0, "black is the default theme")
        XCTAssertEqual(s.dimAfterSeconds, 0, "dim never")
        XCTAssertTrue(s.ambientEnabled, "ambient light defaults on")
        XCTAssertEqual(s.fontScale, 0)
        XCTAssertEqual(s.scanlineIntensity, 2)
        XCTAssertTrue(s.crtEnabled)
        XCTAssertFalse(s.infiniteTick)
        XCTAssertTrue(s.rubberBandTick)
        XCTAssertFalse(s.softTick)
        XCTAssertFalse(s.shuffle)
        XCTAssertEqual(s.repeatMode, 0)
        XCTAssertEqual(s.volumeStep, 0.06, accuracy: 1e-12)
        XCTAssertEqual(s.cameraFlash, 2, "auto flash")
        XCTAssertEqual(s.cameraAspectIndex, 0)
        XCTAssertFalse(s.cameraFront)
        XCTAssertEqual(s.songSort, 0)
        XCTAssertEqual(s.albumSort, 0)
        XCTAssertEqual(s.albumTrackSort, 0, "album tracks start in track order")
        XCTAssertEqual(s.playlistTrackSort, 0, "playlist tracks start in playlist order")
        XCTAssertEqual(s.noteFontSize, 14)
        XCTAssertEqual(s.readAloudEngine, "paradee")
        XCTAssertEqual(s.audiobookSpeedIndex, 1)
    }

    /// Read Aloud voice keys are per-engine and independent: each
    /// engine remembers its own choice; unset reads "".
    func testAudiobookVoicePerEngineRoundTrip() {
        let (s, _) = makeSettings()
        XCTAssertEqual(s.audiobookVoice(engine: "paradee"), "")
        XCTAssertEqual(s.audiobookVoice(engine: "pocket18"), "")
        s.setAudiobookVoice("af_heart", engine: "paradee")
        s.setAudiobookVoice("literary_03", engine: "pocket18")
        XCTAssertEqual(s.audiobookVoice(engine: "paradee"), "af_heart")
        XCTAssertEqual(s.audiobookVoice(engine: "pocket18"), "literary_03",
                       "one engine's choice must not leak into the other")
    }

    /// Volume step round-trips through its 0…1 ⇄ percentage encoding.
    func testVolumeStepRoundTrip() {
        let (s, d) = makeSettings()
        s.volumeStep = 0.12
        XCTAssertEqual(s.volumeStep, 0.12, accuracy: 1e-12)
        s.volumeStep = 0.0
        XCTAssertEqual(s.volumeStep, 0.0, accuracy: 1e-12)
        d.removeObject(forKey: "playback.volumeSteps")
        XCTAssertEqual(s.volumeStep, 0.06, accuracy: 1e-12, "unset returns factory step")
    }
}
