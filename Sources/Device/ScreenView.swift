import SwiftUI

/// The LCD screen: title bar on top, routed content below, CRT effect over
/// everything, all inside a thin dark bezel.
struct ScreenView: View {
    /// Renders the LCD contents: title bar on top, routed screen below, CRT
    /// effect and bezel overlays on top of both.
    var body: some View {
        VStack(spacing: 0) {
            TitleBarView()
            ScreenRouter()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(PaperBackground())
        // The LCD is always light — force it so system text (TextEditor,
        // .primary labels in panels) can never render white-on-white.
        .environment(\.colorScheme, .light)
        .overlay(CRTOverlay())
        // Ambient glass light sits ABOVE the CRT effect (light lands on
        // the glass, not under the scanlines) and below the bezel/rim.
        .overlay(AmbientGlassOverlay())
        .overlay(
            RoundedRectangle(cornerRadius: 2)
                .stroke(Color.black.opacity(0.85), lineWidth: 2)
        )
        // Recessed LCD: dark rim just inside every edge, strongest at the
        // top (the bezel above casts into the glass) — reads as an inset
        // screen seated into the body.
        .overlay(
            ZStack {
                LinearGradient(colors: [.black.opacity(0.38), .clear],
                               startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.16))
                LinearGradient(colors: [.black.opacity(0.16), .clear],
                               startPoint: .bottom, endPoint: UnitPoint(x: 0.5, y: 0.92))
                LinearGradient(colors: [.black.opacity(0.15), .clear],
                               startPoint: .leading, endPoint: UnitPoint(x: 0.06, y: 0.5))
                LinearGradient(colors: [.black.opacity(0.15), .clear],
                               startPoint: .trailing, endPoint: UnitPoint(x: 0.94, y: 0.5))
            }
            .allowsHitTesting(false)
        )
        .clipShape(RoundedRectangle(cornerRadius: 2))
    }
}

/// Ambient glass light over the LCD: a soft diagonal glare band plus a
/// uniform white washout, both driven by the smoothed ambient level.
/// Reads as light ON the glass — additive white only, never a dim or
/// recolor of the screen content — and stays invisible at the neutral
/// level so the tuned look is untouched. Hit-test-transparent.
///
/// Concept: Ambient Light → docs/concepts/ambient-light.md
private struct AmbientGlassOverlay: View {
    /// App model: owns the ambient-light estimate.
    @Environment(AppModel.self) private var model
    /// User preferences: the Ambient Light on/off setting.
    @EnvironmentObject private var settings: AppSettings

    /// Renders the glare band and washout at their ambient-scaled
    /// opacities, gliding over 1 s so the 2 s samples don't step.
    var body: some View {
        let lighting = Ambient.lighting(level: model.ambient.level, enabled: settings.ambientEnabled)
        ZStack {
            // Uniform contrast loss: a bright room washes the whole LCD.
            Color.white.opacity(0.05 * lighting.washout)
            // Diagonal glare band from the top-leading corner — a
            // window reflected in the glass, not a brighten of content.
            LinearGradient(
                stops: [
                    .init(color: .white.opacity(0.08 * lighting.glare), location: 0.1),
                    .init(color: .white.opacity(0.055 * lighting.glare), location: 0.3),
                    .init(color: .white.opacity(0), location: 0.55),
                ],
                startPoint: UnitPoint(x: 0, y: 0),
                endPoint: UnitPoint(x: 1, y: 1)
            )
        }
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 1.0), value: model.ambient.level)
    }
}

/// Title bar: screen title, clock, battery (and a tiny play glyph while
/// music is playing) — brushed metal like the original.
struct TitleBarView: View {
    /// App model: hold flag, player state, battery.
    @Environment(AppModel.self) private var model
    /// Current time, re-read every second by the timer below.
    @State private var now = Date()

    /// Renders the brushed-metal bar: screen title, hold lock, clock, play
    /// glyph, and battery. The 1 s timer drives the clock.
    var body: some View {
        HStack(spacing: 0) {
            Text(title)
                .font(Theme.barTitle(16.5))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            if model.holdActive {
                Image(systemName: "lock.fill")
                    .font(Theme.font(10.5, .bold))
                    .foregroundStyle(Color(red: 0.55, green: 0.30, blue: 0.10))
                    .padding(.trailing, 6)
            }

            Text(TimeFormat.clock(now))
                .font(Theme.barClock(14))
                .foregroundStyle(Theme.ink)
                .monospacedDigit()

            Spacer(minLength: 10)

            readAloudDot
            playGlyph

            BatteryIcon(level: model.batteryLevel, charging: model.batteryCharging)
        }
        .padding(.horizontal, 7)
        .frame(height: 23)
        .background(BrushedMetal())
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.barBorder).frame(height: 0.7)
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { now = $0 }
    }

    /// Mac-style "something is speaking" dot for Read Aloud only (music
    /// keeps its own ▶/❙❙ glyphs): solid while the book is being read
    /// aloud, a hollow ring while paused mid-book, nothing when idle.
    /// The dot is the at-a-glance proof on ANY screen that read-aloud
    /// is running — including the auto-restart's "recovering" window.
    @ViewBuilder
    private var readAloudDot: some View {
        switch model.audiobook.state {
        case .playing, .downloading, .loading:
            if model.audiobook.isWarmingUp {
                // Warm-up window (engine load, first page's synthesis, an
                // auto-restart's backoff): nothing sounds yet, so the dot
                // breathes instead of sitting solid as if it were reading.
                PulsingDot(color: readingDotColor)
            } else {
                Circle().fill(readingDotColor)
                    .frame(width: 7, height: 7)
                    .padding(.trailing, 5)
            }
        case .paused:
            Circle().strokeBorder(readingDotColor, lineWidth: 1.5)
                .frame(width: 7, height: 7)
                .padding(.trailing, 5)
        case .failed, .idle:
            EmptyView()
        }
    }

    /// Dot ink: the title bar's blue, matching the play/pause glyphs.
    private var readingDotColor: Color { Color(red: 0.18, green: 0.38, blue: 0.80) }

    /// Classic status glyphs: ▶ while playing, ❙❙ when paused mid-song.
    @ViewBuilder
    private var playGlyph: some View {
        if model.player.isPlaying {
            PlayTriangle()
                .foregroundStyle(Color(red: 0.18, green: 0.38, blue: 0.80))
                .padding(.trailing, 5)
        } else if model.player.currentSong != nil {
            HStack(spacing: 1.5) {
                Capsule().frame(width: 2.5, height: 9)
                Capsule().frame(width: 2.5, height: 9)
            }
            .foregroundStyle(Color(red: 0.18, green: 0.38, blue: 0.80))
            .padding(.trailing, 5)
        }
    }

    /// The title-bar string for the current top of the navigation stack.
    private var title: String { ScreenRouter.title(for: model) }
}

/// Equilateral play triangle for the title bar.
struct PlayTriangle: View {
    /// Draws the triangle in a Canvas — a crisp two-path fill at a fixed
    /// 9×10 frame, cheaper and sharper than scaling an SF Symbol.
    var body: some View {
        Canvas { ctx, size in
            var path = Path()
            path.move(to: CGPoint(x: 0, y: 0))
            path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
            path.addLine(to: CGPoint(x: 0, y: size.height))
            path.closeSubpath()
            ctx.fill(path, with: .color(Theme.ink))
        }
        .frame(width: 9, height: 10)
    }
}

/// Blue-fill battery, classic style (bolt overlay while charging).
struct BatteryIcon: View {
    let level: Double  // 0…1; < 0 = unknown
    /// Show the charging bolt overlay.
    var charging = false

    /// Renders the classic outline battery: a blue/green fill proportional
    /// to `level` (green when charging, red at ≤ 20%), a nub cap, and a
    /// bolt while charging.
    var body: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5)
                .stroke(Color(white: 0.25), lineWidth: 1)
                .frame(width: 22, height: 10)
            Capsule()
                .fill(Color(white: 0.35))
                .frame(width: 2.5, height: 5)
                .offset(x: 22)
            Group {
                if level >= 0 {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(charging ? Color(red: 0.20, green: 0.68, blue: 0.30) : level <= 0.2 ? Color(red: 0.9, green: 0.25, blue: 0.2) : Color(red: 0.30, green: 0.62, blue: 0.24))
                        .frame(width: max(1.5, 20 * level), height: 8)
                }
            }
            .padding(.leading, 1)
            if charging {
                Image(systemName: "bolt.fill")
                    .font(Theme.font(7.5, .black))
                    .foregroundStyle(Color(white: 0.95))
                    .shadow(color: .black.opacity(0.5), radius: 0.5)
                    .frame(width: 22, alignment: .center)
            }
        }
    }
}

/// Status-bar dot that fades between full ink and a ghost, forever, while
/// it is on screen — the "working, not stuck" indicator for Read Aloud's
/// warm-up window. Its own view type so SwiftUI gives it a fresh identity
/// (and restarts the animation) each time the warm-up opens.
struct PulsingDot: View {
    /// Ink at full strength (the ghost phase is 25% of it).
    let color: Color
    /// Animation driver; `body` reads it, so the fade re-renders.
    @State private var ghost = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .padding(.trailing, 5)
            .opacity(ghost ? 0.25 : 1)
            .onAppear {
                ghost = false
                withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) {
                    ghost = true
                }
            }
    }
}
