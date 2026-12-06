# Ambient light — a free room-brightness proxy

The device's fake lighting (glass glare on the LCD, the wheel's sheen,
the silver body's specular) should react to the room, like a real iPod
photographed in different rooms. The problem: iOS gives third-party
apps no ambient-light-sensor API. The solution this project uses costs
nothing: **read the screen brightness**.

## Why `UIScreen.brightness` works

On an iPhone with **auto-brightness enabled** (the default), iOS's own
hardware ambient-light sensor continuously adjusts the screen
brightness to match the room. That means:

```
room brightness  →  (hardware sensor, owned by iOS)  →  UIScreen.brightness
```

By the time we look at it, `UIScreen.brightness` (0…1) is already a
system-maintained, sensor-driven estimate of the ambient light. We're
not adding a sensor — we're reading the output of the one that already
runs.

```swift
let scenes = UIApplication.shared.connectedScenes
    .compactMap { $0 as? UIWindowScene }
let brightness = scenes.first?.screen.brightness ?? 0.5
```

## The zero-battery rule

The hard constraint on this feature was **zero added battery cost**: no
new timers, no CoreMotion, no camera-based luminance, no polling
beyond what already runs. So the only signal is one property read of
`UIScreen.brightness`, taken inside the **existing 2-second heartbeat**
that `DeviceView` already runs for idle-dim (`Timer.publish(every: 2)`
→ `model.tickIdle()` → now also `model.ambient.sample()`). A property
fetch once per 2 s is effectively free — and the value only feeds
overlay opacities, which SwiftUI recomputes in the render pass that the
heartbeat already triggers.

## How the estimate is smoothed

Raw brightness jitters as auto-brightness hunts. `AmbientLight` keeps
an exponential moving average:

```swift
level = level * 0.6 + raw * 0.4   // clamped to 0…1
```

A step every 2 s settles within a handful of samples, and every
consumer animates over ~1 s (`.animation(.easeInOut(duration: 1.0),
value: level)`) so the lighting glides instead of stepping. The pure
math lives in the `Ambient` enum (mapping, smoothing, override parsing)
so it's unit-testable without UIKit; the @Observable `AmbientLight`
class is only the thin, main-actor state holder.

## The mapping contract

`Ambient.lighting(level:enabled:)` returns opacity-scale components
(glare, washout, wheelDefinition, sheen). The project's visuals are
user-tuned, so the one non-negotiable is: **the feature switched off
renders exactly the pre-feature look** (no additive overlays, wheel
detail multiplier exactly 1.0). With it on:

- `glare` and `sheen` are **bilateral** — they track the level itself:
  glass and metal reflect in *any* light, so the midpoint already shows
  a midline reflection and sunlight shows a strong one. (They were
  bright-room-only at first, which read as "it does nothing" in the
  black theme's median room — changed 2026-12-06.)
- `washout` is **bright-only** — LCD contrast loss is genuinely a
  strong-light effect; a dark room must not wash the screen.
- `wheelDefinition` is the level itself: dark rooms flatten the
  seams/rim (multiplier 0.55), bright rooms sharpen them (1.45), and
  0.5 is exactly today's tuned opacities.

Everything stays additive-overlay-only (white glare, washout, sheen) or
detail-opacity scaling — no layout, no repositioning, no recoloring of
the tuned base.

## Trade-offs

- **Auto-brightness off** → the level tracks the user's manual
  brightness slider, not the room. A manual low-brightness setting
  reads as "dark room". Acceptable: it's still the best proxy an app
  can get.
- **Simulator** → brightness is fixed (no sensor), so screenshots and
  QA pin the level with the `AMBIENT_LEVEL` environment variable
  (parsed once at init; `sample()` then never touches UIScreen).
- **User dims the screen** → our idle-dim overlay covers the LCD only;
  the brightness property doesn't change with it, so glass glare
  correctly persists (it's room light, not screen light).

## Gotchas

- `UIScreen.main` is **deprecated** — and wrong in a multi-scene world.
  Get the screen from the key window scene:
  `UIApplication.shared.connectedScenes` → first `UIWindowScene` →
  `.screen`.
- `UIApplication.shared` is main-actor isolated, so the read lives in
  the @MainActor `AmbientLight.sample()`; unit tests drive the EMA
  through the pure `Ambient.smooth`/`step(raw:)` seam instead.
- In a unit-test process there is no window scene — the fallback is
  the neutral 0.5, which is why tests never exercise the UIKit path.
- Writing `level` without any view reading it would silently do
  nothing; every consumer (glass overlay, wheel face, body sheen) reads
  `model.ambient.level` in its `body`, so @Observable tracking
  invalidates them on change.

## Where to look

- `Sources/Device/AmbientLight.swift` — `AmbientLight` (the @Observable
  estimate + QA pin), `Ambient` (pure mapping/smoothing/parse),
  `AmbientLighting` (the component struct).
- `Sources/Device/DeviceView.swift` — heartbeat sampling, silver body
  sheen.
- `Sources/Device/ScreenView.swift` — `AmbientGlassOverlay` (glare band
  + washout, above the CRT overlay).
- `Sources/Wheel/ClickWheelView.swift` — seam/rim detail scaling and
  the silver specular.
- `Sources/Features/Settings/SettingsScreens.swift` — the Ambient
  Light On/Off row under Display.

## Related

[swiftui-views-and-state.md](swiftui-views-and-state.md) — why the
overlays must *read* the level in `body` to re-render.
