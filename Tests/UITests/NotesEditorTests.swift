import XCTest

/// Notes editor E2E: the click wheel scrolls the note body (proving the
/// UITextView probe + scroll path), and the Done capsule drops the keyboard.
final class NotesEditorTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testWheelScrollsNoteAndDoneDismissesKeyboard() throws {
        let app = XCUIApplication()
        app.launchEnvironment["RESET_DEFAULTS"] = "1"
        app.launchEnvironment["START_ROUTE"] = "noteEditor"
        app.launchEnvironment["NOTES_QA"] = "1"
        app.launch()

        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5), "Note editor did not open")

        // QA readout: the backing UITextView's content offset ("y=…").
        let readout = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "y=")
        ).firstMatch
        XCTAssertTrue(readout.waitForExistence(timeout: 3), "QA scroll readout missing")
        let startY = Int(readout.label.dropFirst(2)) ?? -999

        // Three clockwise ticks on the scroll sector must scroll the note.
        let wheel = app.otherElements["clickwheel"]
        XCTAssertTrue(wheel.waitForExistence(timeout: 5))
        let origin = wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        for _ in 0..<3 {
            origin.withOffset(CGVector(dx: 64, dy: 64))
                .press(forDuration: 0.02, thenDragTo: origin.withOffset(CGVector(dx: 45, dy: 78)))
        }

        var scrolledY = -999
        for _ in 0..<10 {
            if readout.exists, let y = Int(readout.label.dropFirst(2)), y > startY {
                scrolledY = y
                break
            }
            usleep(200_000)
        }
        XCTAssertTrue(scrolledY > startY,
                      "Wheel ticks did not scroll the note (start y=\(startY), end y=\(scrolledY))")

        // Typing mode: tap into the text view → keyboard → Done appears.
        editor.tap()
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 6), "Done button did not appear with the keyboard")

        // Done must drop the keyboard (probe → resignFirstResponder).
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5), "Done did not dismiss the keyboard")

        // Regression: SwiftUI may recreate the backing UITextView across
        // keyboard transitions; the wheel must still scroll afterwards.
        let postKeyboardY = Int(readout.label.dropFirst(2)) ?? -999
        for _ in 0..<3 {
            origin.withOffset(CGVector(dx: 64, dy: 64))
                .press(forDuration: 0.02, thenDragTo: origin.withOffset(CGVector(dx: 45, dy: 78)))
        }
        var rescrolledY = -999
        for _ in 0..<10 {
            if readout.exists, let y = Int(readout.label.dropFirst(2)), y > postKeyboardY {
                rescrolledY = y
                break
            }
            usleep(200_000)
        }
        XCTAssertTrue(rescrolledY > postKeyboardY,
                      "Wheel ticks stopped scrolling after a keyboard cycle (y=\(postKeyboardY) → \(rescrolledY))")
    }

    /// Regression (audit 2026-11-16): with the trash empty, center (and
    /// hold-center) subscripted trashItems before the empty guard — a
    /// crash. The trash screen stays up after the last note is restored
    /// or deleted forever, so this is trivially reachable.
    @MainActor
    func testEmptyTrashCenterTapDoesNotCrash() throws {
        let app = XCUIApplication()
        app.launchEnvironment["RESET_DEFAULTS"] = "1"
        app.launchEnvironment["START_ROUTE"] = "noteTrash"
        app.launch()

        XCTAssertTrue(app.staticTexts["Trash Empty"].waitForExistence(timeout: 5),
                      "Trash screen (empty) did not open")

        // Center press on the empty trash must be a harmless no-op.
        let wheel = app.otherElements["clickwheel"]
        XCTAssertTrue(wheel.waitForExistence(timeout: 5))
        wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()

        XCTAssertTrue(app.staticTexts["Trash Empty"].exists, "App crashed or left the trash screen on empty center press")
        XCTAssertEqual(app.state, .runningForeground)
    }

    // MARK: Wheel helpers

    /// One outward drag on the wheel's right side = one positive tick.
    @MainActor
    private func tick(_ wheel: XCUIElement) {
        let origin = wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        origin.withOffset(CGVector(dx: 64, dy: 64))
            .press(forDuration: 0.02, thenDragTo: origin.withOffset(CGVector(dx: 45, dy: 78)))
    }

    /// Selects the click wheel and asserts it exists.
    @MainActor
    private func wheel(_ app: XCUIApplication) -> XCUIElement {
        let wheel = app.otherElements["clickwheel"]
        XCTAssertTrue(wheel.waitForExistence(timeout: 5), "clickwheel element not found")
        return wheel
    }

    /// Relaunches with the given route (terminating first so the launch
    /// environment always lands).
    @MainActor
    private func launch(_ route: String, extra: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        app.terminate()
        app.launchEnvironment["RESET_DEFAULTS"] = "1"
        app.launchEnvironment["START_ROUTE"] = route
        for (k, v) in extra { app.launchEnvironment[k] = v }
        app.launch()
        return app
    }

    /// Select Multiple on the notes list and Delete All on its Trash.
    /// The fixture is made here: opening the QA note and leaving with
    /// MENU writes "QA Note" to disk, newest in the list.
    @MainActor
    func testSelectMultipleTrashesPickedNotesThenDeleteAll() throws {
        // 1. Fixture: create the QA note.
        let editor = launch("noteEditor", extra: ["NOTES_QA": "1"])
        let center = wheel(editor).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        XCTAssertTrue(editor.textViews.firstMatch.waitForExistence(timeout: 5), "note editor did not open")
        // MENU pops the editor, which writes the note to disk. (The
        // popped route can linger in the accessibility tree, so the
        // proof the fixture landed is the next launch's list.)
        center.withOffset(CGVector(dx: 0, dy: -96)).tap()
        sleep(1)

        // 2. Select Multiple: hold the note row (below "New Note").
        let list = launch("notes")
        XCTAssertTrue(list.staticTexts["QA Note"].waitForExistence(timeout: 5), "QA note missing from the list")
        tick(wheel(list))
        center.press(forDuration: 1.0)
        XCTAssertTrue(list.staticTexts["Select Multiple"].waitForExistence(timeout: 3),
                      "Note Options panel did not show Select Multiple")
        list.staticTexts["Select Multiple"].firstMatch.tap()

        // Select mode starts on the newest note (the QA note): center
        // picks it, hold center opens the panel, confirm by wheel.
        center.tap()
        center.press(forDuration: 1.0)
        XCTAssertTrue(list.staticTexts["Trash 1 Item"].waitForExistence(timeout: 3),
                      "multi-select panel did not show the picked count")
        center.tap()
        XCTAssertTrue(list.staticTexts["QA Note"].waitForNonExistence(timeout: 5),
                      "trashed note must leave the list")

        // 3. It is recoverable, and the Trash offers Delete All on top.
        let trash = launch("noteTrash")
        XCTAssertTrue(trash.staticTexts["QA Note"].waitForExistence(timeout: 5),
                       "multi-trashed note missing from the Trash")
        XCTAssertTrue(trash.staticTexts["Delete All"].exists, "Delete All row missing from a non-empty trash")
        let wheelTrash = wheel(trash)
        let centerTrash = wheelTrash.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        centerTrash.tap()
        let warning = trash.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "deleted forever")).firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 3), "Delete All confirm panel did not open")
        // Cancel is preselected: tick onto Delete All, confirm.
        tick(wheelTrash)
        centerTrash.tap()
        XCTAssertTrue(trash.staticTexts["Trash Empty"].waitForExistence(timeout: 5),
                      "the trash did not empty")
    }
}
