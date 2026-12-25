import XCTest

/// End-to-end checks over real touch events for the newer features:
/// Reader, search hold-nav surface, Now Playing.
final class E2ETests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(start: String, fakeLibrary: Bool = false,
                        extra: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        // A lingering instance from a previous test (e.g. one that left an
        // audio session alive) can race the relaunch and the system drops
        // the launch environment — always terminate first.
        app.terminate()
        app.launchEnvironment["RESET_DEFAULTS"] = "1"
        app.launchEnvironment["START_ROUTE"] = start
        if fakeLibrary { app.launchEnvironment["FAKE_LIBRARY"] = "1" }
        for (k, v) in extra { app.launchEnvironment[k] = v }
        // Rare XCUI race on a warm app: the relaunch happens WITHOUT the
        // launch environment, so the first-run tour appears instead of the
        // route. Detect it and relaunch once with a settled process.
        for _ in 0..<2 {
            app.launch()
            if !app.staticTexts["The iPod, rebuilt"].waitForExistence(timeout: 2) {
                return app
            }
            app.terminate()
            sleep(1)
        }
        return app
    }

    // MARK: Wheel helpers

    @MainActor
    private func wheel(_ app: XCUIApplication) -> XCUIElement {
        let wheel = app.otherElements["clickwheel"]
        XCTAssertTrue(wheel.waitForExistence(timeout: 5), "clickwheel element not found")
        return wheel
    }

    @MainActor
    private func tick(_ wheel: XCUIElement) {
        let origin = wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        origin.withOffset(CGVector(dx: 64, dy: 64))
            .press(forDuration: 0.02, thenDragTo: origin.withOffset(CGVector(dx: 45, dy: 78)))
    }

    @MainActor
    private func menu(_ wheel: XCUIElement) {
        wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .withOffset(CGVector(dx: 0, dy: -96)).tap()
    }

    @MainActor
    private func wheelCenterTap(_ wheel: XCUIElement) {
        wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    // MARK: Reader

    @MainActor
    func testReaderEmptyStateRenders() throws {
        let app = launch(start: "reader")
        // Reader is now a Books/Articles selector; "Add from Files" lives
        // one level down in the Books list.
        XCTAssertTrue(app.staticTexts["Books"].waitForExistence(timeout: 5),
                      "Reader selector did not render its Books row")
        XCTAssertTrue(app.staticTexts["Articles"].waitForExistence(timeout: 3),
                      "Reader selector did not render its Articles row")
        XCTAssertTrue(app.staticTexts["Reader"].waitForExistence(timeout: 3),
                      "Reader title bar missing")
    }

    /// Select Multiple on the Books list: hold a book → Select Multiple →
    /// center picks it → hold center → "Delete 1 Item" → the permanent
    /// confirm panel (Cancel preselected) → Delete removes the book.
    /// Books have no trash, so this is the one list where multi-delete
    /// is permanent — which is why it gets the extra confirm.
    @MainActor
    func testReaderSelectMultipleDeletesPickedBooks() throws {
        let app = launch(start: "readerBooks", extra: ["READER_SEED": "1"])
        let wheelEl = wheel(app)
        XCTAssertTrue(app.staticTexts["QA Seed Book"].waitForExistence(timeout: 5),
                      "seeded book row missing from the Books list")

        // "Add from Files" is row 0; the seeded book is row 1.
        tick(wheelEl)
        wheelEl.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1.0)
        XCTAssertTrue(app.staticTexts["Select Multiple"].waitForExistence(timeout: 3),
                      "Book Options panel did not open")
        app.staticTexts["Select Multiple"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Add from Files"].waitForNonExistence(timeout: 3),
                      "select mode should hide the action row")

        // Select mode starts on the book; center picks it, hold center
        // opens the trash/cancel panel.
        wheelCenterTap(wheelEl)
        wheelEl.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1.0)
        XCTAssertTrue(app.staticTexts["Delete 1 Item"].waitForExistence(timeout: 3),
                      "multi-select panel did not show the picked count")
        // The confirm row is preselected: center on the wheel runs it.
        wheelCenterTap(wheelEl)

        // Confirm panel: Cancel is preselected — one tick down, delete.
        let warning = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "will be removed.")).firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 3),
                      "permanent multi-delete confirm panel did not open")
        tick(wheelEl)
        wheelCenterTap(wheelEl)
        // The "Add from Files" row always stays, so the list never shows
        // its empty text — assert the book's own row is gone instead.
        XCTAssertTrue(app.staticTexts["QA Seed Book"].waitForNonExistence(timeout: 5),
                      "picked book was not deleted")
        XCTAssertTrue(app.staticTexts["Add from Files"].exists,
                      "leaving select mode should bring the action row back")
    }

    @MainActor
    func testReaderBackToPageRestoresPosition() throws {
        // READER_SEED writes + registers a 3-chapter book so this test
        // needs no file in the app container.
        let app = launch(start: "readerBooks", extra: ["READER_SEED": "1"])
        let wheelEl = wheel(app)

        /// The tiny "cur/total" page readout right of the progress bar.
        /// (The readout Text carries the "pageReadout" identifier.)
        func readout() -> String {
            let q = app.staticTexts["pageReadout"]
            return q.exists ? q.label : ""
        }

        /// Polls until the readout settles (two identical non-empty reads)
        /// — it trails wheel input by ~0.3 s.
        func settledReadout() -> String {
            var last = ""
            for _ in 0..<12 {
                Thread.sleep(forTimeInterval: 0.5)
                let current = readout()
                if !current.isEmpty && current == last { return current }
                last = current
            }
            return last
        }

        // "Add from Files" is row 0; the seeded book is row 1 — one tick
        // down, then open it.
        XCTAssertTrue(app.staticTexts["QA Seed Book"].waitForExistence(timeout: 5),
                      "seeded book row missing from the Books list")
        tick(wheelEl)
        wheelCenterTap(wheelEl)

        // Wait for the WEB VIEW (not just the readout — BookScreen renders
        // the readout from estimates before the chapter has loaded, and
        // ticks fired before load are no-ops).
        let firstPara = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH 'Chapter 1 seed paragraph 0'")).firstMatch
        XCTAssertTrue(firstPara.waitForExistence(timeout: 10),
                      "chapter text never rendered")

        // Two wheel ticks forward (fresh books are 1 page/tick). Ticks
        // are READING: they set the Back-to-Page anchor. Whatever page
        // they land on becomes the expected restore point.
        tick(wheelEl)
        Thread.sleep(forTimeInterval: 0.45)
        tick(wheelEl)
        let beforeJump = settledReadout()
        XCTAssertFalse(beforeJump.isEmpty, "readout never rendered")
        XCTAssertFalse(beforeJump.hasPrefix("1/"), "ticks never left page 1 (got \(beforeJump))")

        // Mis-tap NEXT once: chapter 2. Jumps never touch the anchor.
        wheelEl.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .withOffset(CGVector(dx: 100, dy: 0)).tap()
        let afterJump = settledReadout()
        XCTAssertNotEqual(afterJump, beforeJump, "NEXT did not leave chapter 1")

        // Hold center → Book Settings; "Back to Page" leads the panel.
        wheelEl.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 1.0)
        XCTAssertTrue(app.staticTexts["Back to Page"].waitForExistence(timeout: 4),
                      "Back to Page row missing from Book Settings")

        // Center on it: back to the exact pre-jump page, panel closed.
        // (Wait out the "Back to Page" toast — ~1.7 s — before checking
        // that the ROW is gone, or the toast text matches the query.)
        wheelCenterTap(wheelEl)
        let restored = settledReadout()
        Thread.sleep(forTimeInterval: 2.0)
        XCTAssertFalse(app.staticTexts["Back to Page"].exists,
                       "settings panel should be closed after the jump back")
        XCTAssertEqual(restored, beforeJump,
                       "Back to Page did not restore the reading position (got \(restored), wanted \(beforeJump))")
    }

    @MainActor
    func testHomeShowsRecentsSection() throws {
        let app = XCUIApplication()
        app.launchEnvironment["RESET_DEFAULTS"] = "1"
        app.launchEnvironment["RECENTS_SEED"] = "1"
        app.launch()
        let wheelEl = wheel(app)
        // Recents rows sit below the standard home rows — scroll to them.
        // 11 ticks lands on the QA Book row; the article row follows, then
        // the binaural row (only rendered once selected — the menu shows
        // a window).
        for _ in 0..<11 { tick(wheelEl) }
        XCTAssertTrue(app.staticTexts["Recents"].waitForExistence(timeout: 3),
                      "Recents header missing on home")
        XCTAssertTrue(app.staticTexts["QA Book"].exists, "recent book row missing")
        tick(wheelEl)
        XCTAssertTrue(app.staticTexts["QA Article"].exists, "recent article row missing")
        tick(wheelEl)
        XCTAssertTrue(app.staticTexts["QA Binaural"].exists, "recent binaural row missing")
    }

    @MainActor
    func testBinauralSessionJumpsBackFromRecents() throws {
        // Start on HOME (START_ROUTE replaces the stack — extras would leave
        // no home in it, and the two MENU pops would hit the root guard).
        let app = launch(start: "home")
        let wheelEl = wheel(app)

        // Home: Extras is the 7th row — six ticks, open it.
        for _ in 0..<6 { tick(wheelEl) }
        wheelCenterTap(wheelEl)
        XCTAssertTrue(app.staticTexts["Clocks"].waitForExistence(timeout: 3),
                      "Extras menu did not open")

        // Extras: Clocks, Calendar, Binaural — two ticks down, open it.
        for _ in 0..<2 { tick(wheelEl) }
        wheelCenterTap(wheelEl)
        XCTAssertTrue(app.staticTexts["Off"].waitForExistence(timeout: 3),
                      "Binaural screen did not open")

        // One tick selects Delta; center starts the session — the Off row
        // flips to Stop, and the preset is recorded into Recents.
        tick(wheelEl)
        wheelCenterTap(wheelEl)
        XCTAssertTrue(app.staticTexts["Stop"].waitForExistence(timeout: 3),
                      "starting a preset did not flip Off to Stop")

        // Stop the session again (center on Delta toggles) so the Recents
        // row has to actually RESUME playback when clicked.
        wheelCenterTap(wheelEl)
        XCTAssertTrue(app.staticTexts["Off"].waitForExistence(timeout: 3),
                      "second center press did not stop the session")

        // Back to home: MENU pops Binaural, MENU pops Extras. Home keeps
        // its selection (Extras, index 6) because buried routes stay alive.
        menu(wheelEl)
        menu(wheelEl)
        XCTAssertTrue(app.staticTexts["Music"].waitForExistence(timeout: 3),
                      "two MENU presses did not return home")

        // From selection 6 the Recents binaural row is 5 ticks away
        // (Settings, Shuffle All, Now Playing, Recents header, row).
        for _ in 0..<5 { tick(wheelEl) }
        XCTAssertTrue(app.staticTexts["Recents"].exists, "Recents header not reached on home")
        wheelCenterTap(wheelEl)
        // A fresh BinauralScreen shows "Off" when idle and "Stop" when
        // playing — its appearance proves the session RESUMED, not just
        // that the screen opened.
        XCTAssertTrue(app.staticTexts["Stop"].waitForExistence(timeout: 3),
                      "Recents binaural row did not resume the stopped session")
    }

    /// Launches onto home with the seeded Recents rows, guarding against
    /// the XCUI env-drop race (see launch(_:fakeLibrary:)).
    @MainActor
    private func launchSeeded() -> XCUIApplication {
        let app = XCUIApplication()
        app.terminate()
        app.launchEnvironment["RESET_DEFAULTS"] = "1"
        app.launchEnvironment["RECENTS_SEED"] = "1"
        for _ in 0..<2 {
            app.launch()
            if !app.staticTexts["The iPod, rebuilt"].waitForExistence(timeout: 2) {
                break
            }
            app.terminate()
            sleep(1)
        }
        return app
    }

    @MainActor
    func testRecentsTimerStartsWithSameDuration() throws {
        let app = launchSeeded()
        let wheelEl = wheel(app)

        // Full seed rows after the 10 fixed ones: Recents header, Book,
        // Article, Binaural, Playlist, Album, Recording, Timer — the clock
        // row is index 17, so 17 ticks down.
        for _ in 0..<17 { tick(wheelEl) }
        XCTAssertTrue(app.staticTexts["Recents"].waitForExistence(timeout: 3),
                      "Recents header missing")
        // The row shows the persisted duration (RESET_DEFAULTS → 5 min).
        XCTAssertTrue(app.staticTexts["5:00"].waitForExistence(timeout: 3),
                      "Timer row does not display its duration")

        wheelCenterTap(wheelEl)
        XCTAssertTrue(app.staticTexts["Timer"].waitForExistence(timeout: 3),
                      "Timer screen did not open from the Recents row")
        // The countdown must be RUNNING: the control row flips Start → Pause.
        XCTAssertTrue(app.staticTexts["Pause"].waitForExistence(timeout: 3),
                      "Recents Timer row did not start the countdown")
        // …started from the persisted duration (~5:00; the digits tick down
        // every second, so match the 00:05:xx → 00:04:xx window rather than
        // one exact value).
        let digits = app.staticTexts.matching(
            NSPredicate(format: "label MATCHES %@", "00:0[45]:[0-9][0-9]")
        ).firstMatch
        XCTAssertTrue(digits.waitForExistence(timeout: 3),
                      "Timer digits do not reflect the persisted 5:00 duration")
    }

    @MainActor
    func testRecentsRecordingRowRespectsVoiceModelGate() throws {
        let app = launchSeeded()
        let wheelEl = wheel(app)

        // The recording row is index 16 (see the row list in
        // testRecentsTimerStartsWithSameDuration) — 16 ticks down.
        for _ in 0..<16 { tick(wheelEl) }
        XCTAssertTrue(app.staticTexts["Recents"].waitForExistence(timeout: 3),
                      "Recents header missing")

        // A fresh install gets the mic permission prompt on first capture —
        // an APP-level alert that blocks queries. Register the monitor only
        // now (a monitor active during the wheel drags perturbs event
        // synthesis), then tap to start the capture and let XCUI accept it.
        let monitor = addUIInterruptionMonitor(withDescription: "microphone access") { alert in
            for label in ["OK", "Allow"] {
                let button = alert.buttons[label]
                if button.exists {
                    button.tap()
                    return true
                }
            }
            return false
        }
        defer { removeUIInterruptionMonitor(monitor) }

        wheelCenterTap(wheelEl)
        app.tap() // lets XCUI evaluate the interruption monitor

        if app.staticTexts["RECORDING"].waitForExistence(timeout: 5) {
            // ASR models cached on this machine: the row jumped into Voice
            // Memos and started a capture. Stop & Save (row 1) so no capture
            // survives the test — a lingering audio session poisons the
            // next test's app launch.
            tick(wheelEl)
            wheelCenterTap(wheelEl)
            XCTAssertTrue(app.staticTexts["Record"].waitForExistence(timeout: 3),
                          "Stop & Save did not end the capture")
        } else {
            // Model-less install (setup download skipped): the gate must
            // refuse the jump — stay on home, never start a capture.
            XCTAssertTrue(app.staticTexts["Recents"].exists,
                          "gated recording row must stay on home")
        }
    }

    @MainActor
    func testReaderReachableFromHome() throws {
        let app = launch(start: "home")
        let wheel = app.otherElements["clickwheel"]
        XCTAssertTrue(wheel.waitForExistence(timeout: 5))
        let origin = wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))

        // Home rows: Music, Photos, Camera, Voice Memos, Notes, Reader, …
        // Five ticks down selects Reader; center opens it.
        func tick() {
            origin.withOffset(CGVector(dx: 64, dy: 64))
                .press(forDuration: 0.02, thenDragTo: origin.withOffset(CGVector(dx: 45, dy: 78)))
        }
        for _ in 0..<5 { tick() }
        origin.withOffset(CGVector(dx: 0, dy: 0)).tap()

        // Reader is a Books/Articles selector now — Books opens the list
        // with its "Add from Files" row.
        XCTAssertTrue(app.staticTexts["Books"].waitForExistence(timeout: 3),
                      "Home → Reader selector failed")
        origin.withOffset(CGVector(dx: 0, dy: 0)).tap()
        XCTAssertTrue(app.staticTexts["Add from Files"].waitForExistence(timeout: 3),
                      "Home → Reader → Books navigation failed")
    }


    // MARK: Search / Now Playing

    @MainActor
    func testSearchEmptyStateRenders() throws {
        let app = launch(start: "search", fakeLibrary: true)
        XCTAssertTrue(app.staticTexts["Type to search"].waitForExistence(timeout: 5),
                      "Search screen did not render")
    }

    @MainActor
    func testNowPlayingIdleStateRenders() throws {
        let app = launch(start: "nowplaying")
        XCTAssertTrue(app.staticTexts["Not Playing"].waitForExistence(timeout: 5),
                      "Now Playing idle state missing")
    }

    // MARK: Camera ↔ Photos cross-navigation

    /// Camera Options carries an "Open Photos" row that pushes the photo
    /// grid; popping returns to the camera. Runs on the simulator — the
    /// options panel and route push don't need camera hardware (the
    /// preview shows the unavailable prompt, the panel still works).
    @MainActor
    func testCameraOptionsJumpsToPhotos() throws {
        let app = launch(start: "camera")
        let wheelEl = wheel(app)

        // MENU opens the Camera Options panel.
        menu(wheelEl)
        XCTAssertTrue(app.staticTexts["Camera Options"].waitForExistence(timeout: 3),
                      "camera options panel did not open")

        // "Open Photos" is the last row (7th) — six ticks down, activate.
        // isHittable (not just exists): a row can sit in the element tree
        // while being CLIPPED off the panel — that shipped once and read
        // to the user as "the feature doesn't exist".
        let openRow = app.staticTexts["Open Photos"]
        XCTAssertTrue(openRow.waitForExistence(timeout: 2),
                      "Open Photos row missing from the camera options panel")
        XCTAssertTrue(openRow.isHittable,
                      "Open Photos row is clipped off the panel — not visible")
        for _ in 0..<6 { tick(wheelEl) }
        wheelCenterTap(wheelEl)

        // The photo grid is pushed: title bar "All Photos" (with
        // permission it renders the grid; without, the access prompt —
        // either way the route landed).
        XCTAssertTrue(app.staticTexts["All Photos"].waitForExistence(timeout: 3),
                      "Open Photos did not push the photo grid")

        // First time on a simulator, pushing the grid raises the photo
        // permission prompt. Grant it BEFORE tapping again: an unhandled
        // alert is auto-cancelled by XCTest on the next tap, which denies
        // photo access for every later test (see PermissionAlertHelpers).
        grantPendingPermissionAlert()

        // MENU pops the grid back to the camera.
        menu(wheelEl)
        XCTAssertTrue(app.staticTexts["Camera"].waitForExistence(timeout: 3),
                      "MENU did not pop back to the camera screen")
    }

    // MARK: Songs list hold (queue)

    @MainActor
    func testSongsListRendersWithFakeLibrary() throws {
        let app = launch(start: "songs", fakeLibrary: true)
        XCTAssertTrue(app.staticTexts["Song 000"].waitForExistence(timeout: 5),
                      "Songs list did not load seed data")
        let wheel = app.otherElements["clickwheel"]
        let origin = wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        func tick() {
            origin.withOffset(CGVector(dx: 64, dy: 64))
                .press(forDuration: 0.02, thenDragTo: origin.withOffset(CGVector(dx: 45, dy: 78)))
        }
        // Walk past the three header rows onto the first song row, then
        // hold center: the queue-options panel must open. Without playback
        // nothing can be queued and nothing may navigate — the screen must
        // stay put (no crash, no push).
        for _ in 0..<3 { tick() }
        let center = wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.8)
        XCTAssertTrue(app.staticTexts["Play Next"].waitForExistence(timeout: 3),
                      "hold on a song row did not open the queue options panel")
        XCTAssertTrue(app.staticTexts["Add to Queue"].exists, "queue options panel missing Add to Queue")

        // Select "Play Next" (row 0): nothing is playing under FAKE_LIBRARY,
        // so it must toast "Nothing Playing" and close without navigating.
        center.tap()
        XCTAssertTrue(app.staticTexts["Nothing Playing"].waitForExistence(timeout: 3),
                      "Play Next without playback should toast Nothing Playing")
        XCTAssertTrue(app.staticTexts["Song 000"].waitForExistence(timeout: 2),
                      "hold on a song row kicked us off the songs screen")
        XCTAssertFalse(app.staticTexts["Not Playing"].exists || app.buttons["Done"].exists,
                       "hold on a song row unexpectedly navigated")
    }

    /// The full alarm lifecycle that produced the "alarm says on but never
    /// rings" bug: grant notification permission, arm, BACKGROUND the app
    /// (keep-alive path), let the alarm minute pass so checkFire handles
    /// the ring in-app — then confirm the repeating schedule SURVIVED
    /// (checkFire used to remove the repeating requests permanently).
}
