import XCTest

/// System permission-alert handling for the UI tests.
///
/// Why this matters: when a UI test taps the app while a permission
/// alert is blocking it and no interruption handler is registered,
/// XCTest dismisses the alert itself by pressing its CANCEL button — for
/// a permission alert that is "Don't Allow". The permission is then
/// denied for good on that simulator (no prompt ever shows again), and
/// every later Photos test sees an empty gallery. That is exactly how
/// `testCameraOptionsJumpsToPhotos` used to break `PhotosE2ETests`.
///
/// Rule: after anything that can raise a permission prompt (pushing the
/// photo grid, opening the camera, starting a capture), call
/// `grantPendingPermissionAlert` BEFORE the next tap or drag.
extension XCTestCase {
    /// Grants a system permission alert if one is on screen.
    ///
    /// - Parameter timeout: How long to wait for an alert to appear. The
    ///   photo prompt lands ~1–2 s after the grid is pushed; when the
    ///   permission is already decided no alert ever comes, so this is
    ///   also the cost of the call in that case — keep it short.
    /// - Returns: True if an alert was found and its allow button tapped.
    @MainActor
    @discardableResult
    func grantPendingPermissionAlert(timeout: TimeInterval = 3) -> Bool {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = springboard.alerts.firstMatch
        guard alert.waitForExistence(timeout: timeout) else { return false }
        // Photos (iOS 18+): full-library access; older labels kept so the
        // helper also clears camera / microphone prompts.
        for label in ["Allow Full Access", "Allow Access to All Photos", "Allow", "OK"] {
            let inAlert = alert.buttons[label]
            if inAlert.exists {
                inAlert.tap()
                return true
            }
            let loose = springboard.buttons[label]
            if loose.exists {
                loose.tap()
                return true
            }
        }
        return false
    }
}
