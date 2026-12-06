import XCTest
@testable import iPodClassic

/// Ambient-light feature: the pure mapping (bounds, monotonicity,
/// disabled → neutral), the EMA smoothing convergence + clamp, the
/// `AMBIENT_LEVEL` override parsing/pinning, and the setting default.
/// UIScreen itself is deliberately NOT tested (no host app → no window
/// scene; the brightness read is only ever exercised on device).
final class AmbientLightTests: XCTestCase {

    // MARK: Pure mapping

    /// Neutral level: the midline look — bilateral components (glare,
    /// sheen) at 0.5, washout 0 (bright-only), wheel-definition 0.5
    /// (multiplier exactly 1.0). Bilateral since 2026-12-06: glass and
    /// metal reflect in any light, so the midpoint shows a midline
    /// reflection rather than none (a bright-only curve made the black
    /// theme look dead in a median room).
    func testMappingNeutralAtMidpoint() {
        let neutral = Ambient.lighting(level: 0.5, enabled: true)
        XCTAssertEqual(
            neutral,
            AmbientLighting(glare: 0.5, washout: 0, wheelDefinition: 0.5, sheen: 0.5)
        )
    }

    /// Disabled → the pre-feature look (no additive light, neutral wheel
    /// detail), regardless of the level: turning the feature off must
    /// render exactly what shipped before the feature existed.
    func testMappingDisabledIsPreFeature() {
        let off = AmbientLighting(glare: 0, washout: 0, wheelDefinition: 0.5, sheen: 0)
        for l in stride(from: 0.0, through: 1.0, by: 0.25) {
            XCTAssertEqual(Ambient.lighting(level: l, enabled: false), off)
        }
    }

    /// Every component is clamped to 0…1 for out-of-range levels.
    func testMappingClampsOutOfBoundsLevels() {
        let below = Ambient.lighting(level: -0.7, enabled: true)
        XCTAssertEqual(below, AmbientLighting(glare: 0, washout: 0, wheelDefinition: 0, sheen: 0))

        let above = Ambient.lighting(level: 1.7, enabled: true)
        XCTAssertEqual(above, AmbientLighting(glare: 1, washout: 1, wheelDefinition: 1, sheen: 1))
    }

    /// Bright room = full effect; full dark = flat wheel, no additive
    /// light. Exact endpoints pin the curve on both ends.
    func testMappingEndpoints() {
        XCTAssertEqual(
            Ambient.lighting(level: 1, enabled: true),
            AmbientLighting(glare: 1, washout: 1, wheelDefinition: 1, sheen: 1)
        )
        XCTAssertEqual(
            Ambient.lighting(level: 0, enabled: true),
            AmbientLighting(glare: 0, washout: 0, wheelDefinition: 0, sheen: 0)
        )
    }

    /// Monotonicity: no component may decrease as the level rises.
    func testMappingMonotonicInLevel() {
        var previous = Ambient.lighting(level: 0, enabled: true)
        for l in stride(from: 0.05, through: 1.0, by: 0.05) {
            let current = Ambient.lighting(level: l, enabled: true)
            XCTAssertGreaterThanOrEqual(current.glare, previous.glare - 1e-12, "glare not monotonic at \(l)")
            XCTAssertGreaterThanOrEqual(current.washout, previous.washout - 1e-12, "washout not monotonic at \(l)")
            XCTAssertGreaterThanOrEqual(current.wheelDefinition, previous.wheelDefinition - 1e-12, "wheelDefinition not monotonic at \(l)")
            XCTAssertGreaterThanOrEqual(current.sheen, previous.sheen - 1e-12, "sheen not monotonic at \(l)")
            previous = current
        }
    }

    // MARK: EMA smoothing

    /// The 0.6/0.4 EMA steps exactly as specified and stays clamped.
    func testSmoothArithmeticAndClamp() {
        XCTAssertEqual(Ambient.smooth(level: 0.5, raw: 1.0), 0.7, accuracy: 1e-12)
        XCTAssertEqual(Ambient.smooth(level: 0.7, raw: 0.0), 0.42, accuracy: 1e-12)
        // Out-of-range raws clamp into 0…1 instead of escaping.
        XCTAssertEqual(Ambient.smooth(level: 0.8, raw: 5.0), 1.0)
        XCTAssertEqual(Ambient.smooth(level: 0.2, raw: -5.0), 0.0)
    }

    /// Feeding a steady raw reading converges toward it, monotonically
    /// and without overshoot.
    func testSmoothConvergesTowardSteadyReading() {
        var level = 0.5
        for _ in 0..<20 { level = Ambient.smooth(level: level, raw: 1.0) }
        XCTAssertGreaterThan(level, 0.99)

        for _ in 0..<20 { level = Ambient.smooth(level: level, raw: 0.0) }
        XCTAssertLessThan(level, 0.01)
    }

    /// The class-level seam: `step(raw:)` drives the same EMA from the
    /// neutral start (an unpinned instance).
    @MainActor
    func testStepMovesLevelTowardRaw() {
        let ambient = AmbientLight(environment: [:])
        XCTAssertEqual(ambient.level, 0.5, "estimate starts neutral")
        ambient.step(raw: 1.0)
        XCTAssertEqual(ambient.level, 0.7, accuracy: 1e-12)
        for _ in 0..<20 { ambient.step(raw: 1.0) }
        XCTAssertGreaterThan(ambient.level, 0.99)
    }

    // MARK: AMBIENT_LEVEL override

    /// The override parses decimal numbers, tolerates whitespace, and
    /// rejects garbage/empty (nil = no override).
    func testParseLevelOverride() {
        XCTAssertNil(Ambient.parseLevelOverride(nil))
        XCTAssertNil(Ambient.parseLevelOverride(""))
        XCTAssertNil(Ambient.parseLevelOverride("   "))
        XCTAssertNil(Ambient.parseLevelOverride("bright"))
        XCTAssertEqual(Ambient.parseLevelOverride("0.8") ?? -1, 0.8, accuracy: 1e-12)
        XCTAssertEqual(Ambient.parseLevelOverride(" 0.6 ") ?? -1, 0.6, accuracy: 1e-12)
        // Out-of-range numbers parse (clamping happens at the pin).
        XCTAssertEqual(Ambient.parseLevelOverride("1.5") ?? -1, 1.5, accuracy: 1e-12)
        XCTAssertEqual(Ambient.parseLevelOverride("-0.2") ?? -1, -0.2, accuracy: 1e-12)
    }

    /// A numeric `AMBIENT_LEVEL` pins the level (clamped) so QA and
    /// screenshots can force a room; a pinned sample is a no-op.
    @MainActor
    func testOverridePinsLevel() {
        let pinned = AmbientLight(environment: ["AMBIENT_LEVEL": "0.9"])
        XCTAssertEqual(pinned.level, 0.9, accuracy: 1e-12)
        pinned.sample()
        pinned.step(raw: 0.0)
        XCTAssertEqual(pinned.level, 0.9, accuracy: 1e-12, "pinned level must never move")

        // Out-of-range override clamps at the pin.
        XCTAssertEqual(AmbientLight(environment: ["AMBIENT_LEVEL": "1.7"]).level, 1.0, accuracy: 1e-12)
        XCTAssertEqual(AmbientLight(environment: ["AMBIENT_LEVEL": "-0.3"]).level, 0.0, accuracy: 1e-12)

        // Garbage is ignored entirely: neutral start, unpinned.
        let unpinned = AmbientLight(environment: ["AMBIENT_LEVEL": "bright"])
        XCTAssertEqual(unpinned.level, 0.5, accuracy: 1e-12)
        unpinned.step(raw: 1.0)
        XCTAssertEqual(unpinned.level, 0.7, accuracy: 1e-12, "garbage override must not pin")
    }

    // MARK: Setting default

    /// Ambient Light defaults ON (the brief's factory preference).
    func testAmbientSettingDefaultsOn() {
        UserDefaults.standard.removeObject(forKey: "display.ambient")
        XCTAssertTrue(AppSettings.shared.ambientEnabled, "ambient light should default to On")
    }
}
