import SwiftUI
import UIKit

// The feature in one line: the device's fake lighting (LCD glass glare,
// wheel sheen, body specular) reacts to the room's ambient brightness.
// The ONLY input is UIScreen brightness — auto-brightness already keeps
// it in sync with the hardware ambient-light sensor — sampled from the
// EXISTING 2 s DeviceView heartbeat. No new timers, no motion sensors,
// no camera: zero added battery cost.
//
// Layout: the @Observable `AmbientLight` (UIKit-touching, main-actor) is
// kept separate from the pure `Ambient` mapping/parse/smooth helpers so
// everything render-affecting is unit-testable without a host app.

/// The ambient-light estimate: a smoothed 0…1 room-brightness level,
// sampled once per heartbeat tick from the key screen's brightness.
///
/// @Observable because views read `level` directly in their bodies (the
/// glass-glare overlay, the wheel face, the body sheen) and must
/// re-render when a sample moves it. @MainActor because the heartbeat
/// timer fires on the main thread and `sample()` reads UIKit.
///
/// The zero-battery contract (explicit user requirement): this class
/// NEVER polls hardware itself. `DeviceView`'s existing 2 s heartbeat
/// calls `sample()`, which does one cheap `UIScreen.brightness` read —
/// a property fetch, effectively free.
///
/// Concept: Ambient Light → docs/concepts/ambient-light.md
@Observable
@MainActor
final class AmbientLight {
    /// Smoothed ambient estimate, 0…1. Views read this; only `sample()`
    /// and `step(_:)` write it.
    private(set) var level: Double = Ambient.neutralLevel

    /// QA pin: when the `AMBIENT_LEVEL` environment variable holds a
    /// number, `level` is pinned to it and `sample()` never touches
    /// UIScreen (the simulator's brightness is fixed, so screenshots
    /// and QA need the override).
    private let pinned: Double?

    /// Reads the environment once (so `sample()` stays allocation-free)
    /// and pins the level when the QA override is present.
    ///
    /// - Parameter environment: process environment; injectable so unit
    ///   tests can exercise the override without env surgery.
    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let value = Ambient.parseLevelOverride(environment["AMBIENT_LEVEL"]) {
            let pin = Ambient.clamped(value)
            pinned = pin
            level = pin
        } else {
            pinned = nil
        }
    }

    /// One heartbeat step: blends the key screen's brightness into the
    /// smoothed level. Called from `DeviceView`'s existing 2 s heartbeat
    /// (right after `model.tickIdle()`) — never from a new timer. With
    /// the QA pin active this is a no-op that never touches UIScreen.
    func sample() {
        guard pinned == nil else { return }
        level = Ambient.smooth(level: level, raw: Self.currentBrightness())
    }

    /// EMA step with an injected raw reading — the testable seam behind
    /// `sample()` (unit tests drive convergence and clamping without
    /// UIKit). Honors the QA pin like `sample()` does.
    ///
    /// - Parameter raw: raw screen brightness, 0…1 (out-of-range values
    ///   are clamped by the smoothing function).
    func step(raw: Double) {
        guard pinned == nil else { return }
        level = Ambient.smooth(level: level, raw: raw)
    }

    /// The key window scene's screen brightness, 0…1; the neutral level
    /// when no window scene exists yet (app launch, unit tests).
    ///
    /// Deliberately NOT `UIScreen.main` — deprecated, and wrong in a
    /// multi-scene world. The scene's own `screen` is the modern
    /// equivalent.
    private static func currentBrightness() -> Double {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let screen = scenes.first?.screen else { return Ambient.neutralLevel }
        return Double(screen.brightness)
    }
}

/// Pure ambient-light math — no UIKit, no isolation, fully unit-testable.
/// Everything the renderer needs is derived through `lighting(level:enabled:)`.
///
/// Concept: Ambient Light → docs/concepts/ambient-light.md
enum Ambient {
    /// Level at which nothing changes — `AmbientLight` starts here, and
    /// the disabled mapping resolves here, so neutral/disabled render
    /// exactly the pre-feature look.
    static let neutralLevel: Double = 0.5

    /// Maps a smoothed ambient level to the render-facing lighting
    /// components. Pure and monotonic: every component is zero-effect
    /// at level 0, never decreases as the level rises, and stays
    /// clamped to 0…1 for any input. `enabled: false` returns the
    /// all-off/pre-feature look regardless of the level.
    ///
    /// - `glare` and `sheen` are BILATERAL (they track the level
    ///   itself, not just the bright excess): glass and metal reflect
    ///   in ANY light — near-nothing in a dark room, visible at the
    ///   midpoint, strong in sunlight. A bright-only curve made the
    ///   black theme look dead in a median room (user feedback
    ///   2026-12-06: "not entirely sure it did anything").
    /// - `washout` stays BRIGHT-ONLY (LCD contrast loss is genuinely a
    ///   strong-light effect; a dark room shouldn't wash the screen).
    /// - `wheelDefinition` is the level itself: below 0.5 the wheel's
    ///   seams/rim flatten (dark room, flatter hardware), above 0.5
    ///   they sharpen. The wheel consumption scales so 0.5 = today's
    ///   exact opacity values.
    ///
    /// - Parameters:
    ///   - level: ambient estimate, 0…1 (values outside are clamped).
    ///   - enabled: the Ambient Light setting; false forces the
    ///     pre-feature look (no glare/sheen, neutral wheel detail).
    /// - Returns: clamped lighting components.
    static func lighting(level: Double, enabled: Bool) -> AmbientLighting {
        guard enabled else {
            return AmbientLighting(glare: 0, washout: 0, wheelDefinition: neutralLevel, sheen: 0)
        }
        let l = clamped(level)
        // Bright-room excess: 0 at/below neutral, 1 at full brightness.
        let bright = max(0, 2 * (l - neutralLevel))
        return AmbientLighting(
            glare: l,
            washout: bright,
            wheelDefinition: l,
            sheen: l
        )
    }

    /// One exponential-moving-average step of the level estimate:
    /// `level = level*0.6 + raw*0.4`, clamped to 0…1. The 0.6/0.4 blend
    /// settles in a handful of 2 s samples without tracking every flick
    /// of auto-brightness. Pure so tests can verify convergence.
    ///
    /// - Parameters:
    ///   - level: current smoothed estimate.
    ///   - raw: fresh raw reading (screen brightness).
    /// - Returns: the new smoothed, clamped level.
    static func smooth(level: Double, raw: Double) -> Double {
        clamped(level * 0.6 + raw * 0.4)
    }

    /// Parses the `AMBIENT_LEVEL` QA-override string. Accepts any
    /// decimal number (clamping happens where the value is used);
    /// whitespace is tolerated, garbage and empty strings return nil.
    ///
    /// - Parameter raw: the raw environment-variable text (nil when
    ///   unset).
    /// - Returns: the parsed number, or nil when there is no usable
    ///   override.
    static func parseLevelOverride(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        return Double(raw.trimmingCharacters(in: .whitespaces))
    }

    /// Clamps a value into 0…1.
    ///
    /// - Parameter v: any double.
    /// - Returns: `v` limited to the 0…1 range.
    static func clamped(_ v: Double) -> Double {
        min(1, max(0, v))
    }
}

/// The render-facing lighting components produced by
/// `Ambient.lighting(level:enabled:)`. Each field is 0…1; 0 (or 0.5 for
/// `wheelDefinition`) means "no effect".
struct AmbientLighting: Equatable {
    /// LCD glass-reflection strength — the diagonal glare band on the
    /// screen glass. Zero in the dark and at neutral.
    let glare: Double
    /// LCD contrast loss in bright light — a uniform white washout over
    /// the screen. Zero in the dark and at neutral.
    let washout: Double
    /// Wheel seam/rim visibility: 0.5 keeps today's opacities exactly;
    /// lower flattens the wheel (dark room), higher sharpens it.
    let wheelDefinition: Double
    /// Body specular strength on the silver theme (the black body
    /// renders no sheen). Zero in the dark and at neutral.
    let sheen: Double
}
