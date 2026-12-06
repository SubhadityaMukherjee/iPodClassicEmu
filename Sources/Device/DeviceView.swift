import SwiftUI
import MediaPlayer

/// The whole device: black body, LCD screen block, hold switch, click wheel.
struct DeviceView: View {
    /// App model: hold state, ringer, idle tracking, control bus.
    @Environment(AppModel.self) private var model
    /// User preferences (device theme, dim timing).
    @EnvironmentObject private var settings: AppSettings

    /// Lays out the device from top to bottom — hold switch, recessed LCD
    /// block, floating click wheel — inside a GeometryReader so every
    /// proportion derives from the body size. Also hosts the dim/hold/ringer
    /// LCD overlays, the full-black sleep overlay, and the 2 s idle heartbeat.
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let wheelSize = w * 0.66
            // Space left in the body below the LCD (hold switch 24 + screen
            // top padding 2 + screen height).
            let free = max(0, h - (h * 0.016 + 26 + w * 0.955 * 0.75 + wheelSize))
            ZStack {
                Theme.body(settings.theme).ignoresSafeArea()

                // Ambient room light: a faint diagonal sheen over the
                // SILVER body only (white lift on the black body reads
                // as dust, not light). Sits behind the LCD and wheel so
                // it lights just the exposed metal.
                if settings.theme == 1 {
                    AmbientBodySheen()
                }

                VStack(spacing: 0) {
                    HoldSwitchView()
                        .frame(width: w * 0.955, height: 24)
                        .padding(.top, h * 0.016)

                    ScreenView()
                        .frame(width: w * 0.955, height: w * 0.955 * 0.75)
                        .overlay {
                            // Idle dim covers ONLY the LCD — the wheel and
                            // body are hardware, not part of the lit screen.
                            if isDimmed { dimOverlay }
                            // Hold: LCD fades out, playing art centered.
                            if model.holdActive {
                                HoldScreenOverlay()
                                    .transition(.opacity)
                            }
                            // Ringer confined to the LCD — the click wheel
                            // stays visible and drives Snooze/Stop.
                            if let ringer = model.ringer {
                                RingerOverlay(context: ringer)
                                    .transition(.opacity)
                            }
                        }
                        // Subtle inset: soft shadow + dark bevel so the LCD
                        // reads as recessed into the body.
                        .overlay(
                            RoundedRectangle(cornerRadius: 2)
                                .stroke(Color.black.opacity(0.55), lineWidth: 1.2)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 2))
                        .shadow(color: .black.opacity(0.35), radius: 5, x: 0, y: 1)
                        .padding(.top, 2)

                    // The wheel floats in the lower body like the classic's
                    // face — wheel center lands at ~71% of screen height,
                    // clear of both the LCD and the bottom edge.
                    Spacer(minLength: 0)
                        .frame(height: free * 0.55)

                    ClickWheelView()
                        .frame(width: wheelSize, height: wheelSize)
                    // No halo behind the wheel: the wheel's own solid rim
                    // edge + tight contact shadows define the seat (user
                    // correction 2026-11-28 — the outer gradient halo read
                    // as blur around the whole wheel).

                    Spacer(minLength: 0)
                        .frame(height: free * 0.45)
                }
            }
        }
        .overlay {
            if model.screenAsleep { sleepOverlay }
        }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
            model.tickIdle()
            // Ambient light rides the SAME heartbeat — one cheap
            // UIScreen.brightness read per 2 s, no new timer, no extra
            // hardware polling (the zero-battery requirement).
            model.ambient.sample()
        }
        .onReceive(model.controlBus.map { _ in () }) { _ in
            // Input ends the dim immediately rather than waiting for the tick.
            model.tickIdle()
        }
    }

    /// True when the idle dim should cover the LCD. Reading `clockTick`
    /// first is deliberate: SwiftUI only re-renders when `body` reads
    /// observable state, and the heartbeat timer writes `clockTick` so this
    /// check re-evaluates every 2 s. Playing audio or a ringing alarm keeps
    /// the backlight on, like a classic iPod.
    ///
    /// Concept: swiftui-views-and-state → docs/concepts/swiftui-views-and-state.md
    private var isDimmed: Bool {
        // Reading the heartbeat (not just writing it) is what invalidates
        // the view — SwiftUI ignores writes to state body never reads.
        _ = model.clockTick
        let after = TimeInterval(settings.dimAfterSeconds)
        guard after > 0 else { return false }
        // Playing audio keeps the backlight on (classic iPod behavior).
        return model.idleSeconds > after && model.ringer == nil && !model.audiobook.isActive
    }

    /// The idle-dim cover: 62% black over the LCD only (never the wheel or
    /// body — those are hardware). Tapping anywhere counts as activity and
    /// wakes the screen.
    private var dimOverlay: some View {
        Color.black.opacity(0.62)
            .contentShape(Rectangle())
            .onTapGesture { model.markActivity() }
            .transition(.opacity)
            .animation(.easeIn(duration: 0.3), value: isDimmed)
    }

    /// Full-black screen-asleep cover; a tap wakes the screen.
    private var sleepOverlay: some View {
        Color.black
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeIn(duration: 0.15)) { model.screenAsleep = false }
            }
    }
}

/// Silver-body specular under ambient light: a soft diagonal gradient
/// that strengthens as the room brightens, like light glancing off
/// polished metal. Overlay-only and hit-test-transparent; drawn BEHIND
/// the LCD and wheel inside the device ZStack.
///
/// Concept: Ambient Light → docs/concepts/ambient-light.md
private struct AmbientBodySheen: View {
    /// App model: owns the ambient-light estimate.
    @Environment(AppModel.self) private var model
    /// User preferences: the Ambient Light on/off setting.
    @EnvironmentObject private var settings: AppSettings

    /// Renders the diagonal white sheen at up to ~5.5% opacity —
    /// invisible at the neutral level, gliding over 1 s as samples
    /// arrive every 2 s.
    var body: some View {
        let lighting = Ambient.lighting(level: model.ambient.level, enabled: settings.ambientEnabled)
        LinearGradient(
            stops: [
                .init(color: .white.opacity(0.055 * lighting.sheen), location: 0),
                .init(color: .white.opacity(0.022 * lighting.sheen), location: 0.45),
                .init(color: .white.opacity(0), location: 0.8),
            ],
            startPoint: UnitPoint(x: 0.08, y: 0),
            endPoint: UnitPoint(x: 0.85, y: 1)
        )
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 1.0), value: model.ambient.level)
    }
}

/// Hold screen: display fades to near-black with the playing album art as a
/// big centered square (or a lock when nothing is playing).
struct HoldScreenOverlay: View {
    /// App model: hold flag and the now-playing song.
    @Environment(AppModel.self) private var model

    /// Fades the LCD to near-black and centers the playing album art (dimmed
    /// to match), or a lock glyph when nothing is playing.
    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(0.88)
                if let aw = model.player.currentSong?.artwork {
                    ArtworkView(artwork: aw, width: 500, height: 500)
                        .frame(width: geo.size.height * 0.66, height: geo.size.height * 0.66)
                        .clipShape(RoundedRectangle(cornerRadius: 2))
                        // Keep the art as dim as the rest of the hold screen.
                        .overlay(Color.black.opacity(0.72))
                        .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.black.opacity(0.6), lineWidth: 1))
                } else {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 58))
                        .foregroundStyle(Color.white.opacity(0.45))
                }
            }
        }
        .contentShape(Rectangle())
    }
}

/// Small padlock switch at the top of the body (the Hold switch).
struct HoldSwitchView: View {
    /// App model: the hold flag this switch toggles.
    @Environment(AppModel.self) private var model
    /// User preferences (theme picks the switch's metal colors).
    @EnvironmentObject private var settings: AppSettings

    /// Renders the small padlock switch right-aligned at the top of the
    /// body; tapping toggles Hold with a button haptic.
    var body: some View {
        let silver = settings.theme == 1
        HStack {
            Spacer()
            Button {
                model.holdActive.toggle()
                WheelHaptics.shared.ensureRunning()
                WheelHaptics.shared.buttonPress(strength: 0.6)
            } label: {
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: silver
                                    ? [Color(white: 0.66), Color(white: 0.52)]
                                    : [Color(red: 0.30, green: 0.30, blue: 0.31),
                                       Color(red: 0.16, green: 0.16, blue: 0.17)],
                                startPoint: .top, endPoint: .bottom
                            )
                        )
                        .overlay(Capsule().stroke(Color.white.opacity(0.10), lineWidth: 0.8))
                    if model.holdActive {
                        Capsule()
                            .fill(Color(red: 1.0, green: 0.55, blue: 0.10).opacity(0.85))
                            .frame(width: 26, height: 14)
                            .offset(x: 3)
                            .animation(.easeOut(duration: 0.12), value: model.holdActive)
                    }
                    Image(systemName: model.holdActive ? "lock.fill" : "lock.open.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(silver ? Color(white: 0.15) : Color(white: 0.72))
                        .frame(maxWidth: .infinity, alignment: model.holdActive ? .trailing : .leading)
                        .padding(.horizontal, 4)
                }
                .frame(width: 44, height: 18)
            }
            .buttonStyle(.plain)
        }
    }
}
