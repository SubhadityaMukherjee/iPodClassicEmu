import SwiftUI
import MusicKit
import AVKit

/// Classic Now Playing: artwork on the left, track info on the right (title
/// marquees when too long), progress bar below; wheel adjusts volume.
/// Hold center opens Song Options (Add to Playlist, …).
struct NowPlayingScreen: View {
    @Environment(AppModel.self) private var model
    @EnvironmentObject private var settings: AppSettings
    /// True while the volume bar temporarily replaces the progress bar.
    @State private var volumeFlash = false
    /// True while the Song Options modal panel is up.
    @State private var menuOpen = false
    /// Highlighted row in the main options list.
    @State private var menuSelection = 0
    /// True while the Add-to-Playlist sub-panel is showing.
    @State private var playlistMode = false
    /// Highlighted row in the playlist picker.
    @State private var playlistSelection = 0
    /// True while the Up Next sub-panel is showing.
    @State private var queueMode = false
    /// Highlighted row in the Up Next list.
    @State private var queueSelection = 0
    /// True while the AirPlay route-picker sub-panel is showing.
    @State private var airplayMode = false
    /// Transient confirmation message at the bottom.
    @State private var toast = ""

    /// The app's player model (from AppModel).
    private var player: PlayerModel { model.player }
    /// The track now playing, nil when the queue is empty.
    private var song: Song? { player.currentSong }
    /// Playlists offered by Add to Playlist.
    private var playlists: [Playlist] { model.music.playlists }

    /// QA screenshot support (FAKE_LIBRARY): a convincing static preview
    /// when nothing is really playing.
    private var qaInfo: (title: String, artist: String, album: String)? {
        song == nil && ProcessInfo.processInfo.environment["FAKE_LIBRARY"] == "1"
            ? QASeed.previewSong : nil
    }
    /// QA screenshot values for time/duration/playing (FAKE_LIBRARY only).
    private var qaPlayback: (time: Double, duration: Double, playing: Bool)? {
        song == nil && ProcessInfo.processInfo.environment["FAKE_LIBRARY"] == "1"
            ? (QASeed.previewTime, QASeed.previewDuration, true) : nil
    }

    /// Info row and bottom bar, with the options panel and toast layered
    /// above.
    var body: some View {
        ZStack {
            VStack(spacing: 6) {
                // Centered in the space above the progress bar, like the
                // classic Now Playing layout.
                Spacer(minLength: 0)

                statusRow

                infoRow
                    .padding(.horizontal, 8)

                Spacer(minLength: 0)

                bottomBar
            }
            .padding(.bottom, 8)

            if menuOpen {
                ModalHost { optionsPanel }
                    .zIndex(2)
            }

            if !toast.isEmpty {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(Theme.font(12, .bold))
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color(white: 0.85)))
                        .padding(.bottom, 30)
                }
                .transition(.opacity)
                .zIndex(3)
            }
        }
        .onWheel { handle($0) }
        .onChange(of: player.notice, initial: false) { _, text in
            // A start that failed outright ("Couldn't Play") — shown once
            // here, where every song click lands.
            guard let text else { return }
            showToast(text)
            player.clearNotice()
        }
        .onAppear {
            // QA hook: open the song-options panel for screenshots.
            if ProcessInfo.processInfo.environment["NOW_PLAYING_PANEL"] == "1" {
                menuSelection = 0
                menuOpen = true
            }
        }
    }

    // MARK: Layout

    /// Shuffle/repeat glyphs, top-right like the classic Now Playing
    /// status area. Fixed height so the row never reflows the layout
    /// when the flags turn on/off mid-song; hidden glyphs take no space.
    private var statusRow: some View {
        HStack(spacing: 6) {
            Spacer()
            if settings.shuffle {
                Image(systemName: "shuffle")
            }
            switch min(max(settings.repeatMode, 0), 2) {
            case 1: Image(systemName: "repeat")
            case 2: Image(systemName: "repeat.1")
            default: EmptyView()
            }
        }
        .font(Theme.font(11, .semibold))
        .foregroundStyle(Theme.inkDim)
        .padding(.horizontal, 12)
        .frame(height: 14)
    }

    /// Artwork left, track text right — the text column marquees the title
    /// when it overflows.
    @ViewBuilder
    private var infoRow: some View {
        HStack(alignment: .top, spacing: 10) {
            artwork
                .frame(width: 132, alignment: .top)

            VStack(alignment: .leading, spacing: 3) {
                MarqueeText(text: qaInfo?.title ?? song?.title ?? "Not Playing",
                            font: Theme.font(16.5, .bold),
                            color: Theme.ink)
                MarqueeText(text: qaInfo?.artist ?? song?.artistName ?? "",
                            font: Theme.font(14, .medium),
                            color: Theme.inkDim)
                MarqueeText(text: qaInfo?.album ?? song?.albumTitle ?? "",
                            font: Theme.font(13, .medium),
                            color: Theme.inkDim.opacity(0.85))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// QA (FAKE_LIBRARY): draw a fake cover so simulator screenshots show
    /// the real artwork treatment (incl. the reflection) without a library.
    private var qaArtwork: Bool {
        song == nil && ProcessInfo.processInfo.environment["FAKE_LIBRARY"] == "1"
    }

    /// The cover with a fading mirror image below it — the classic iPod's
    /// glass-shelf look. No artwork: plain placeholder, no reflection.
    @ViewBuilder
    private var artwork: some View {
        if song?.artwork != nil || qaArtwork {
            VStack(spacing: 2) {
                artworkFace
                    .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                artworkFace
                    .scaleEffect(y: -1)
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .black.opacity(0.45), location: 0),
                                .init(color: .clear, location: 0.6),
                            ],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
                    .frame(height: 44, alignment: .top)
                    .clipped()
            }
        } else {
            RoundedRectangle(cornerRadius: 2)
                .fill(Color(white: 0.85))
                .frame(width: 132, height: 132)
                .overlay(
                    Image(systemName: "music.note")
                        .font(Theme.font(30))
                        .foregroundStyle(Theme.inkDim)
                )
                .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.black.opacity(0.2), lineWidth: 0.8))
        }
    }

    /// One cover face: the real artwork, or the QA gradient cover when
    /// faking.
    @ViewBuilder
    private var artworkFace: some View {
        if let aw = song?.artwork {
            cover(for: aw)
        } else {
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.78, green: 0.36, blue: 0.20), Color(red: 0.42, green: 0.10, blue: 0.08)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                Image(systemName: "music.note")
                    .font(Theme.font(44))
                    .foregroundStyle(Color.white.opacity(0.9))
            }
            .frame(width: 132, height: 132)
            .clipShape(RoundedRectangle(cornerRadius: 2))
            .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.black.opacity(0.35), lineWidth: 0.8))
        }
    }

    /// Real artwork at cover scale, corner-clipped with a hairline border.
    private func cover(for aw: Artwork) -> some View {
        ArtworkView(artwork: aw, width: 300, height: 300)
            .frame(width: 132, height: 132)
            .clipShape(RoundedRectangle(cornerRadius: 2))
            .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.black.opacity(0.35), lineWidth: 0.8))
    }

    /// Progress bar normally; the volume bar for ~1.4 s after a wheel tick.
    @ViewBuilder
    private var bottomBar: some View {
        if volumeFlash {
            volumeBar
                .padding(.horizontal, 14)
                .transition(.opacity)
        } else {
            progressBar
                .padding(.horizontal, 14)
        }
    }

    /// Elapsed / remaining times over the classic blue progress capsule;
    /// QA (FAKE_LIBRARY) substitutes preview values so screenshots show a
    /// believable mid-track state.
    private var progressBar: some View {
        GeometryReader { geo in
            let qa = qaPlayback
            let time = qa?.time ?? player.playbackTime
            let duration = qa?.duration ?? player.duration
            let playing = qa?.playing ?? player.isPlaying
            let progress = duration > 0 ? time / duration : 0
            VStack(spacing: 3) {
                HStack {
                    Text(TimeFormat.mss(time))
                        .monospacedDigit()
                    Spacer()
                    Text(playing ? "-\(TimeFormat.mss(max(0, duration - time)))" : TimeFormat.mss(duration))
                        .monospacedDigit()
                }
                .font(Theme.font(12.5, .semibold))
                .foregroundStyle(Theme.inkDim)

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.black.opacity(0.22))
                        .frame(height: 10)
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [Theme.selMid, Theme.selTop],
                                startPoint: .leading, endPoint: .trailing
                            )
                        )
                        .frame(width: max(6, geo.size.width * progress), height: 10)
                }
            }
        }
        .frame(height: 38)
    }

    /// Speaker icon + percent over a volume capsule (same visual language
    /// as the progress bar).
    private var volumeBar: some View {
        GeometryReader { geo in
            VStack(spacing: 3) {
                HStack {
                    Image(systemName: "speaker.fill").font(Theme.font(12))
                    Spacer()
                    Text("\(Int(player.volume * 100))")
                        .font(Theme.font(12.5, .bold))
                        .monospacedDigit()
                }
                .foregroundStyle(Theme.inkDim)

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.black.opacity(0.22))
                        .frame(height: 10)
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [Theme.selMid, Theme.selTop],
                                startPoint: .leading, endPoint: .trailing
                            )
                        )
                        .frame(width: max(6, geo.size.width * player.volume), height: 10)
                }
            }
        }
        .frame(height: 38)
    }

    // MARK: Song options

    /// Display strings for the Off/All/One repeat modes (same labels as
    /// Settings → Playback).
    private static let repeatLabels = ["Off", "All", "One"]

    /// Song Options rows; the Up Next title carries the live queue count.
    /// Shuffle/Repeat act on the CURRENT queue (center toggles/cycles,
    /// applied live — no re-queue needed).
    private var optionItems: [MenuItem] {
        [
            MenuItem(id: "shuffle", title: "Shuffle",
                     detail: settings.shuffle ? "On" : "Off", showsChevron: false),
            MenuItem(id: "repeat", title: "Repeat",
                     detail: Self.repeatLabels[min(max(settings.repeatMode, 0), 2)], showsChevron: false),
            MenuItem(id: "playlist", title: "Add to Playlist"),
            MenuItem(id: "queue", title: "Up Next (\(player.upNext.count))"),
            MenuItem(id: "artist", title: "Go to Artist"),
            MenuItem(id: "album", title: "Go to Album"),
            MenuItem(id: "airplay", title: "AirPlay"),
        ]
    }

    /// Up Next rows, "Playing" as the subtitle of the current entry.
    private var upNextItems: [MenuItem] {
        player.upNext.map {
            MenuItem(id: $0.id, title: $0.title, subtitle: $0.isCurrent ? "Playing" : $0.artist, showsChevron: false)
        }
    }

    /// The modal panel; its content follows the active sub-mode (playlist
    /// picker, Up Next list, AirPlay picker, or the main options list).
    /// Sub-modes swap inside one panel rather than pushing routes so MENU
    /// always returns to Now Playing in a single step.
    private var optionsPanel: some View {
        ModalPanel(title: panelTitle, onClose: { closeMenu() }) {
            if playlistMode {
                MenuList(
                    items: playlists.map { MenuItem(id: $0.id.rawValue, title: $0.name) },
                    selection: playlistSelection,
                    compact: true,
                    emptyText: "No Playlists"
                )
                .padding(.top, 2)
            } else if queueMode {
                MenuList(
                    items: upNextItems,
                    selection: queueSelection,
                    compact: true,
                    emptyText: "Queue Empty"
                )
                .padding(.top, 2)
            } else if airplayMode {
                AirPlayPicker()
                    .frame(width: 220, height: 60)
                    .padding(.top, 4)
            } else {
                MenuList(items: optionItems, selection: menuSelection, compact: true)
                    .padding(.top, 2)
            }
        }
    }

    /// Panel header matching the active sub-mode.
    private var panelTitle: String {
        playlistMode ? "Add to Playlist"
            : queueMode ? "Up Next"
            : airplayMode ? "AirPlay"
            : "Song Options"
    }

    /// Closes the panel and resets every sub-mode.
    private func closeMenu() {
        withAnimation(.easeIn(duration: 0.15)) {
            menuOpen = false
            playlistMode = false
            queueMode = false
            airplayMode = false
        }
    }

    /// Opens the Add-to-Playlist sub-panel at the top row.
    private func showPlaylistPicker() {
        playlistSelection = 0
        withAnimation(.easeOut(duration: 0.18)) { playlistMode = true }
    }

    /// Shows a transient toast, auto-hiding after 1.6 s.
    private func showToast(_ text: String) {
        withAnimation(.easeOut(duration: 0.2)) { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation(.easeIn(duration: 0.3)) { toast = "" }
        }
    }

    /// Adds the current song to a MusicKit playlist through MusicLibrary,
    /// toasting either outcome and closing the panel.
    /// - Parameter playlist: The target playlist.
    private func addToPlaylist(_ playlist: Playlist) async {
        guard let song else { return }
        do {
            _ = try await MusicLibrary.shared.add(song, to: playlist)
            showToast("Added to \(playlist.name)")
        } catch {
            showToast("Couldn't add to playlist")
        }
        closeMenu()
    }

    /// Closes the panel and pushes the current song's album page; toasts
    /// when no album matches.
    private func goToAlbum() async {
        guard let song, let album = model.music.album(forSong: song) else {
            toast = "Album not found"
            closeMenu()
            return
        }
        closeMenu()
        model.push(.albumDetail(album.id.rawValue))
    }

    /// Closes the panel and pushes the song's artist page — exact
    /// case-insensitive name match first, then a substring match.
    private func goToArtist() async {
        guard let song else { return }
        let name = song.artistName
        guard let artist = model.music.artists.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
                ?? model.music.artists.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) else {
            toast = "Artist not found"
            closeMenu()
            return
        }
        closeMenu()
        model.push(.artistDetail(artist.id.rawValue))
    }

    // MARK: Input

    /// Wheel input. With the panel open, ticks and center route to the
    /// active sub-mode's list (AirPlay has no rows); closed, ticks nudge
    /// volume and flash the volume bar, and center toggles play/pause.
    /// Center-hold opens Song Options; MENU closes the panel before
    /// popping the screen.
    private func handle(_ event: ControlEvent) {
        switch event {
        case .tick(let d):
            if menuOpen {
                if playlistMode {
                    moveListSelection(&playlistSelection, count: playlists.count, delta: d, settings: settings)
                } else if queueMode {
                    moveListSelection(&queueSelection, count: player.upNext.count, delta: d, settings: settings)
                } else if airplayMode {
                    // No rows to move in the route picker.
                } else {
                    moveListSelection(&menuSelection, count: optionItems.count, delta: d, settings: settings)
                }
            } else {
                player.bumpVolume(Double(d) * settings.volumeStep)
                withAnimation(.easeOut(duration: 0.15)) { volumeFlash = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    withAnimation(.easeIn(duration: 0.3)) { volumeFlash = false }
                }
            }
        case .select:
            if menuOpen {
                if playlistMode {
                    if playlists.indices.contains(playlistSelection) {
                        Task { await addToPlaylist(playlists[playlistSelection]) }
                    }
                } else if queueMode {
                    let items = player.upNext
                    if items.indices.contains(queueSelection) {
                        player.jump(to: items[queueSelection].id)
                        showToast("Playing \(items[queueSelection].title)")
                    }
                } else {
                    switch optionItems[min(menuSelection, optionItems.count - 1)].id {
                    case "shuffle":
                        // Read the label BEFORE the flip (settings is the
                        // source of truth once setShuffle runs).
                        let turningOn = !settings.shuffle
                        player.setShuffle(turningOn)
                        showToast(turningOn ? "Shuffle On" : "Shuffle Off")
                    case "repeat":
                        player.cycleRepeat()
                        showToast("Repeat \(Self.repeatLabels[min(max(settings.repeatMode, 0), 2)])")
                    case "playlist": showPlaylistPicker()
                    case "queue":
                        queueSelection = 0
                        withAnimation(.easeOut(duration: 0.18)) { queueMode = true }
                    case "artist": Task { await goToArtist() }
                    case "album": Task { await goToAlbum() }
                    case "airplay":
                        withAnimation(.easeOut(duration: 0.18)) { airplayMode = true }
                    default: break
                    }
                }
            } else {
                player.togglePlayPause()
            }
        case .centerHold:
            guard song != nil else { return }
            WheelHaptics.shared.ensureRunning()
            WheelHaptics.shared.buttonPress(strength: 0.9)
            menuSelection = 0
            playlistMode = false
            queueMode = false
            airplayMode = false
            withAnimation(.easeOut(duration: 0.18)) { menuOpen = true }
        case .menu:
            if menuOpen {
                closeMenu()
            } else {
                model.pop()
            }
        case .menuHold:
            if menuOpen { closeMenu() }
            model.popToRoot()
        default:
            break
        }
    }
}

/// System AirPlay route picker. AVRoutePickerView normally needs a
/// literal tap on its internal button; there's no programmatic API, so
/// we send the button's own touch action shortly after it mounts.
struct AirPlayPicker: UIViewRepresentable {
    /// Creates the picker and, 0.45 s after mount, synthesizes a tap on
    /// its internal UIButton to open the route list — AVRoutePickerView
    /// has no programmatic open API and the wheel-only UI can't tap it.
    ///
    /// Concept: UIViewRepresentable → docs/concepts/uiviewrepresentable.md
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView(frame: CGRect(x: 0, y: 0, width: 220, height: 60))
        v.prioritizesVideoDevices = false
        v.tintColor = UIColor(Theme.ink)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            if let button = v.firstSubview(ofType: UIButton.self) {
                button.sendActions(for: .touchUpInside)
            }
        }
        return v
    }

    /// No-op; the picker is autonomous once created.
    func updateUIView(_ v: AVRoutePickerView, context: Context) {}
}

/// Depth-first subview search (finds AVRoutePickerView's inner button).
extension UIView {
    /// First descendant view of the given class, searching depth-first.
    /// - Parameter type: The view class to find.
    /// - Returns: The first matching descendant, or nil.
    func firstSubview<T: UIView>(ofType type: T.Type) -> T? {
        if let found = subviews.compactMap({ $0 as? T }).first { return found }
        for s in subviews { if let f = s.firstSubview(ofType: type) { return f } }
        return nil
    }
}

/// Single-line text that marquees like the classic iPod: fixed width, and
/// when it overflows it scrolls continuously right-to-left, wrapping around
/// with a gap — no bouncing.
struct MarqueeText: View {
    let text: String
    let font: Font
    let color: Color

    /// Measured width of one text copy (overflow test + loop distance).
    @State private var textWidth: CGFloat = 0
    /// True while the scroll animation is running.
    @State private var scrolling = false
    /// Current horizontal offset of the two-copy loop.
    @State private var offset: CGFloat = 0
    /// Gap between the two copies in the loop, in points.
    private let gap: CGFloat = 30

    /// Static single-line text when it fits; a clipped two-copy scrolling
    /// loop when it overflows.
    var body: some View {
        GeometryReader { geo in
            let overflows = textWidth > geo.size.width + 1
            ZStack(alignment: .leading) {
                if overflows {
                    HStack(spacing: gap) {
                        tickerText
                        tickerText  // second copy closes the loop seamlessly
                    }
                    .background(
                        // Measure one copy's width to size the loop.
                        tickerText.hidden().background(
                            GeometryReader { g in
                                Color.clear.onAppear { textWidth = g.size.width }
                                    .onChange(of: g.size.width) { textWidth = $1 }
                            }
                        )
                    )
                    .offset(x: offset)
                } else {
                    Text(text)
                        .font(font)
                        .foregroundStyle(color)
                        .lineLimit(1)
                }
            }
            .frame(width: geo.size.width, alignment: .leading)
            .clipped()
            .onChange(of: geo.size.width) { _ in restartIfNeeded(overflows: overflows) }
            .onChange(of: overflows) { newOverflows in
                restartIfNeeded(overflows: newOverflows)
            }
            .onAppear { restartIfNeeded(overflows: overflows) }
            .onDisappear { stop() }
        }
        .frame(height: 22)
    }

    /// One fixed-size copy of the text (measured for width, reused twice).
    private var tickerText: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
    }

    /// Starts the loop when the text overflows: two copies spaced `gap`
    /// apart, animated left by exactly one copy + gap per cycle at a
    /// classic ~32 pt/s, so the wrap-around is seamless. No-op while
    /// already scrolling or when the text fits.
    /// - Parameter overflows: Whether the text is wider than the frame.
    private func restartIfNeeded(overflows: Bool) {
        guard overflows, textWidth > 0, !scrolling else { return }
        scrolling = true
        offset = 0
        let distance = textWidth + gap
        let duration = Double(distance) / 32.0  // ~32 pt/s, classic pace
        withAnimation(.linear(duration: duration).repeatForever(autoreverses: false)) {
            offset = -distance
        }
    }

    /// Resets the animation state (view gone or text now fits).
    private func stop() {
        scrolling = false
        offset = 0
    }
}
