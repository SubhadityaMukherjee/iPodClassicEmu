import XCTest
import SwiftUI
@testable import iPodClassic

/// Wheel input state-machine tests: tap-vs-hold classification, hold
/// firing and repeat, press→scroll conversion, and scroll-lift silence.
///
/// These drive `WheelCoordinator` through its point-based seam
/// (`touchChanged(at:center:radius:)` / `endTouch()`) because
/// `DragGesture.Value` cannot be constructed outside a real gesture.
/// Real time drives the hold timers: the main run loop is spun (not
/// blocked) so the DispatchSourceTimers fire, then the emitted events
/// are asserted.
///
/// Geometry conventions (matching the coordinator): 0° = east, angles
/// positive clockwise; MENU = top, prev = left, next = right, play =
/// bottom; center button = 36.5% of the wheel radius.
///
/// @MainActor: the coordinator's hold timers fire on the main queue,
/// the run-loop spin below drains them on the main thread, and the
/// shared recorded-events array is only ever touched from main.
@MainActor
final class WheelInputTests: XCTestCase {
    /// Wheel center/radius for every test: a 200×200 wheel.
    private let center = CGPoint(x: 100, y: 100)
    private let radius: CGFloat = 100

    /// Point at `angle`° in the COORDINATOR's convention (0° = east,
    /// positive clockwise — plain atan2 of the offset) at `r` points
    /// from the center.
    private func point(_ angle: Double, _ r: Double = 80) -> CGPoint {
        let rad = angle * .pi / 180
        return CGPoint(x: center.x + r * cos(rad), y: center.y + r * sin(rad))
    }

    /// Coordinator wired to record every emitted event.
    private func makeCoordinator() -> (coordinator: WheelCoordinator, events: () -> [ControlEvent]) {
        let coordinator = WheelCoordinator()
        var recorded: [ControlEvent] = []
        coordinator.send = { recorded.append($0) }
        return (coordinator, { recorded })
    }

    /// Spins the main run loop (NOT Thread.sleep — that would block the
    /// hold timers) so main-queue DispatchSourceTimers fire.
    private func runMainLoop(seconds: Double) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    // MARK: Tap classification

    /// A fast touch on the center button taps: `.select`.
    func testCenterTapEmitsSelect() {
        let (coordinator, events) = makeCoordinator()
        coordinator.touchChanged(at: center, center: center, radius: radius)
        runMainLoop(seconds: 0.05)
        coordinator.endTouch()
        XCTAssertEqual(events(), [.select])
    }

    /// Fast taps on each button quadrant emit that button's event —
    /// every quadrant, not just one (variant coverage).
    func testEachButtonQuadrantTaps() {
        let cases: [(Double, ControlEvent, String)] = [
            (270, .menu, "MENU top"), (180, .prev, "prev left"),
            (0, .next, "next right"), (90, .playPause, "play bottom"),
        ]
        for (angle, expected, name) in cases {
            let (coordinator, events) = makeCoordinator()
            coordinator.touchChanged(at: point(angle), center: center, radius: radius)
            runMainLoop(seconds: 0.05)
            coordinator.endTouch()
            XCTAssertEqual(events(), [expected], "\(name) tap")
        }
    }

    /// A touch that lifts between 0.45 s and the 0.55 s hold threshold
    /// is NEITHER a tap (too slow) NOR a hold (too quick): silence.
    /// This boundary is the classic off-by-a-bug zone.
    func testLiftBetweenTapAndHoldThresholdsEmitsNothing() {
        let (coordinator, events) = makeCoordinator()
        coordinator.touchChanged(at: point(270), center: center, radius: radius)
        // 0.5 s: past the 0.45 tap window, before the 0.55 hold timer.
        runMainLoop(seconds: 0.5)
        coordinator.endTouch()
        XCTAssertEqual(events(), [], "dead-zone lift must be silent")
    }

    // MARK: Holds

    /// Holding MENU past the 0.55 s threshold fires `.menuHold` once,
    /// and the lift then sends `.holdEnded` — no tap.
    func testMenuHoldFiresOnceThenHoldEnded() {
        let (coordinator, events) = makeCoordinator()
        coordinator.touchChanged(at: point(270), center: center, radius: radius)
        runMainLoop(seconds: 0.7)
        coordinator.endTouch()

        let menuHolds = events().filter { $0 == .menuHold }
        XCTAssertEqual(menuHolds.count, 1, "single-shot hold: \(events())")
        XCTAssertEqual(events().last, .holdEnded)
        XCTAssertFalse(events().contains(.menu), "a held button must not also tap")
    }

    /// Held prev/next REPEAT (~0.18 s) — track-scrubbing. Two or more
    /// repeats within a second; a MENU hold does NOT repeat.
    func testPrevHoldRepeatsButMenuHoldDoesNot() {
        let (prev, prevEvents) = makeCoordinator()
        prev.touchChanged(at: point(180), center: center, radius: radius)
        runMainLoop(seconds: 1.0)
        prev.endTouch()
        // 0.55 fire + repeats at ~0.73, ~0.91 → ≥ 3 total.
        XCTAssertGreaterThanOrEqual(prevEvents().filter { $0 == .prevHold }.count, 3,
                                    "prev hold repeats: \(prevEvents())")

        let (menu, menuEvents) = makeCoordinator()
        menu.touchChanged(at: point(270), center: center, radius: radius)
        runMainLoop(seconds: 1.0)
        menu.endTouch()
        XCTAssertEqual(menuEvents().filter { $0 == .menuHold }.count, 1,
                       "menu hold is single-shot: \(menuEvents())")
    }

    /// Lifting after a hold cancels the repeat timer: no stray events
    /// arrive after the lift.
    func testLiftAfterHoldStopsRepeats() {
        let (coordinator, events) = makeCoordinator()
        coordinator.touchChanged(at: point(0), center: center, radius: radius)
        runMainLoop(seconds: 0.8)
        coordinator.endTouch()
        let countAfterLift = events().count
        runMainLoop(seconds: 0.4)
        XCTAssertEqual(events().count, countAfterLift,
                       "repeat timer must be cancelled on lift; events drifted: \(events())")
    }

    /// The center button holds (`.centerHold` fires) — same threshold
    /// as the ring buttons.
    func testCenterHoldFires() {
        let (coordinator, events) = makeCoordinator()
        coordinator.touchChanged(at: center, center: center, radius: radius)
        runMainLoop(seconds: 0.7)
        coordinator.endTouch()
        XCTAssertTrue(events().contains(.centerHold), "center hold: \(events())")
        XCTAssertFalse(events().contains(.select), "held center must not tap")
    }

    // MARK: Press → scroll conversion

    /// A button press rotated > 28° away becomes a scroll: ticks fire,
    /// and the lift emits NO button event (neither tap nor hold).
    func testPressConvertedToScrollEmitsTicksAndNoButtonEvent() {
        let (coordinator, events) = makeCoordinator()
        // Begin the press on MENU (270°)…
        coordinator.touchChanged(at: point(270), center: center, radius: radius)
        runMainLoop(seconds: 0.05)
        // …then rotate 50° away (past the 28° conversion threshold).
        coordinator.touchChanged(at: point(320), center: center, radius: radius)
        // Keep rotating clockwise to accumulate ≥ one 15° detent.
        coordinator.touchChanged(at: point(350), center: center, radius: radius)
        coordinator.endTouch()

        let ticks = events().filter { if case .tick = $0 { return true } else { return false } }
        XCTAssertGreaterThanOrEqual(ticks.count, 1, "conversion must scroll: \(events())")
        // All ticks clockwise (the rotation direction).
        XCTAssertTrue(ticks.allSatisfy { if case .tick(let dir) = $0 { return dir > 0 } else { return false } })
        XCTAssertFalse(events().contains(.menu), "converted press must not tap")
        XCTAssertFalse(events().contains(.menuHold), "converted press must not fire the hold")
    }

    /// Rotating WITHIN the 28° conversion window keeps the press a
    /// press: the lift still taps the button.
    func testSmallRotationWithinButtonStillTaps() {
        let (coordinator, events) = makeCoordinator()
        coordinator.touchChanged(at: point(270), center: center, radius: radius)
        // 20° wobble — under the 28° threshold.
        coordinator.touchChanged(at: point(290), center: center, radius: radius)
        coordinator.endTouch()
        XCTAssertEqual(events(), [.menu], "small wobble keeps the tap")
    }

    /// A touch that starts in a diagonal scroll sector scrolls directly:
    /// ticks per detent, and the lift is silent (no button events).
    func testScrollSectorEmitsTicksAndSilentLift() {
        let (coordinator, events) = makeCoordinator()
        // 225° = upper-left diagonal scroll sector.
        coordinator.touchChanged(at: point(225), center: center, radius: radius)
        for angle in stride(from: 235.0, through: 285.0, by: 10.0) {
            coordinator.touchChanged(at: point(angle), center: center, radius: radius)
        }
        coordinator.endTouch()

        let ticks = events().filter { if case .tick = $0 { return true } else { return false } }
        XCTAssertGreaterThanOrEqual(ticks.count, 1, "scroll must tick: \(events())")
        XCTAssertEqual(events().filter { $0 != .tick(1) && $0 != .tick(-1) }.count, 0,
                       "scroll lift must be silent: \(events())")
    }

    // MARK: State hygiene

    /// After a completed touch the coordinator is reset: a second touch
    /// classifies fresh (no leaked mode, no leaked hold timer).
    func testSecondTouchStartsClean() {
        let (coordinator, events) = makeCoordinator()
        // First: a scroll gesture.
        coordinator.touchChanged(at: point(225), center: center, radius: radius)
        coordinator.touchChanged(at: point(245), center: center, radius: radius)
        coordinator.endTouch()
        // Second: a plain center tap — must NOT be influenced by the
        // first gesture's scroll mode.
        coordinator.touchChanged(at: center, center: center, radius: radius)
        runMainLoop(seconds: 0.05)
        coordinator.endTouch()
        XCTAssertEqual(events().last, .select)
        XCTAssertEqual(events().filter { $0 == .select }.count, 1)
    }
}
