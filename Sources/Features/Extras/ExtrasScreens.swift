import SwiftUI
import AVFoundation
import MusicKit

/// Extras menu: Clocks, Calendar, Flashlight — like the classic Extras menu.
struct ExtrasScreen: View {
    @Environment(AppModel.self) private var model
    @EnvironmentObject private var settings: AppSettings
    /// Menu row the wheel cursor is on; ticks move it through `items`.
    @State private var selection = 0

    /// Fixed Extras menu rows: Clocks, Calendar, Binaural, Flashlight.
    private var items: [MenuItem] {
        [
            MenuItem(id: "clocks", title: "Clocks"),
            MenuItem(id: "calendar", title: "Calendar"),
            MenuItem(id: "binaural", title: "Binaural", symbol: "waveform", showsChevron: false),
            MenuItem(id: "flashlight", title: "Flashlight", symbol: "flashlight.on.fill", showsChevron: false),
        ]
    }

    /// Simple scrolling menu list wired to the wheel.
    var body: some View {
        MenuList(items: items, selection: selection)
            .onWheel { handle($0) }
    }

    /// Wheel input: ticks move the selection, center opens the row's
    /// screen, MENU pops back to the parent menu.
    private func handle(_ event: ControlEvent) {
        switch event {
        case .tick(let d):
            moveListSelection(&selection, count: items.count, delta: d, settings: settings)
        case .select:
            switch items[min(selection, items.count - 1)].id {
            case "clocks": model.push(.clocks)
            case "calendar": model.push(.calendar)
            case "binaural": model.push(.binaural)
            case "flashlight": model.push(.flashlight)
            default: break
            }
        case .menu:
            model.pop()
        default:
            break
        }
    }
}

/// Torch screen: center toggles the flashlight, wheel sets the level.
struct FlashlightScreen: View {
    @Environment(AppModel.self) private var model
    @EnvironmentObject private var settings: AppSettings

    /// Whether the torch is lit; mirrors the hardware state only after a
    /// successful configuration, so it drops back to false on devices with
    /// no torch (e.g. the simulator).
    @State private var on = false
    /// Torch brightness, 0.1–1.0; the wheel steps it in 5% increments.
    @State private var level: Double = 1.0

    /// Toggle button over a level bar and a hint line.
    var body: some View {
        VStack(spacing: 10) {
            Button {
                setTorch(!on)
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(on ? AnyShapeStyle(SelectionGradient()) : AnyShapeStyle(Color(white: 0.82)))
                        .frame(width: 120, height: 120)
                    Image(systemName: on ? "flashlight.on.fill" : "flashlight.off.fill")
                        .font(Theme.font(56))
                        .foregroundStyle(on ? Color.white : Theme.inkDim)
                }
            }
            .buttonStyle(.plain)

            VStack(spacing: 4) {
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.black.opacity(0.18)).frame(height: 9)
                    Capsule()
                        .fill(LinearGradient(colors: [Theme.selMid, Theme.selTop], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(6.0, 150 * level), height: 9)
                }
                .frame(width: 150)
                Text(on ? "Level \(Int(level * 100))%" : "Center: on · Wheel: level")
                    .font(Theme.font(12, .semibold))
                    .foregroundStyle(Theme.inkDim)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onWheel { handle($0) }
        .onDisappear { setTorch(false) }
    }

    /// Lights or extinguishes the torch at the current level. Hardware
    /// torch changes must be bracketed by `lockForConfiguration()` /
    /// `unlockForConfiguration()`; a failure (no torch, lock denied)
    /// simply leaves the screen "off". A button haptic confirms each
    /// successful toggle.
    ///
    /// Concept: AVCaptureDevice → docs/concepts/avfoundation-camera.md
    private func setTorch(_ wantOn: Bool) {
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else {
            on = false
            return
        }
        do {
            try device.lockForConfiguration()
            if wantOn {
                device.torchMode = .on
                try device.setTorchModeOn(level: Float(max(0.1, level)))
            } else {
                device.torchMode = .off
            }
            device.unlockForConfiguration()
            on = wantOn
            WheelHaptics.shared.ensureRunning()
            WheelHaptics.shared.buttonPress(strength: 0.9)
        } catch {
            on = false
        }
    }

    /// Torch brightness after a wheel step of `delta` detents (5% per
    /// detent), clamped to 0.1–1.0: the bar never reads 0% (that is
    /// torch-off) and never exceeds full brightness. Static + internal
    /// so the clamp math is unit-testable.
    /// - Parameters:
    ///   - level: current brightness level.
    ///   - delta: wheel detents stepped (negative dims).
    /// - Returns: The stepped, clamped level.
    static func steppedLevel(_ level: Double, by delta: Int) -> Double {
        min(1, max(0.1, level + Double(delta) * 0.05))
    }

    /// Applies `level` to an already-lit torch without touching on/off.
    private func updateLevel() {
        guard on, let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            try device.setTorchModeOn(level: Float(max(0.1, level)))
            device.unlockForConfiguration()
        } catch {}
    }

    /// Wheel input: ticks step the brightness (with tick feedback and a
    /// 0.1 floor); center toggles; MENU turns the torch off before popping
    /// so it can never be left burning behind the screen.
    private func handle(_ event: ControlEvent) {
        switch event {
        case .tick(let d):
            level = Self.steppedLevel(level, by: d)
            WheelFeedback.tick(dir: d)
            updateLevel()
        case .select:
            setTorch(!on)
        case .menu:
            setTorch(false)
            model.pop()
        default:
            break
        }
    }
}

/// Library search: type with the keyboard, results live-update.
struct MusicSearchScreen: View {
    @Environment(AppModel.self) private var model
    @EnvironmentObject private var settings: AppSettings
    /// Current search text; every keystroke re-derives `results` live.
    @State private var query = ""
    /// Result row the wheel cursor is on (kept in range by `onChange`).
    @State private var selection = 0
    /// Whether the center-hold options panel is up.
    @State private var holdOpen = false
    /// Row highlighted inside the hold panel.
    @State private var holdSelection = 0
    /// Keyboard focus for the search field. Tracked separately so MENU can
    /// dismiss the keyboard first and only pop the screen on a second press.
    ///
    /// Concept: @FocusState → docs/concepts/swiftui-views-and-state.md
    @FocusState private var focused: Bool

    /// Options offered when center-holding a result row.
    private var holdItems: [MenuItem] {
        [
            MenuItem(id: "artist", title: "Go to Artist"),
            MenuItem(id: "album", title: "Go to Album"),
        ]
    }

    /// The highlighted result the hold panel acts on (nil when the result
    /// list is empty).
    private var holdSong: Song? {
        results.indices.contains(selection) ? results[selection] : nil
    }

    /// Ranked matches: title-starts-with > title-contains > artist > album.
    private var results: [Song] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        var titleStart: [Song] = []
        var titleContains: [Song] = []
        var artistMatch: [Song] = []
        var albumMatch: [Song] = []
        for s in model.music.songs {
            let t = s.title.lowercased()
            if t.hasPrefix(q) {
                titleStart.append(s)
            } else if t.contains(q) {
                titleContains.append(s)
            } else if s.artistName.lowercased().contains(q) {
                artistMatch.append(s)
            } else if (s.albumTitle ?? "").lowercased().contains(q) {
                albumMatch.append(s)
            }
        }
        return titleStart + titleContains + artistMatch + albumMatch
    }

    /// Search field on top, live result list beneath, hold panel overlaid.
    var body: some View {
        ZStack {
            VStack(spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(Theme.font(13, .semibold))
                    .foregroundStyle(Theme.inkDim)
                TextField("Search songs, artists, albums", text: $query)
                    .focused($focused)
                    .font(Theme.font(15, .medium))
                    .foregroundStyle(Theme.ink)
                    .submitLabel(.search)
                    .padding(.vertical, 4)
                    // Dark keyboard without global appearance proxies
                    // (those crash the input assistant's layout engine).
                    .environment(\.colorScheme, .dark)
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(Theme.font(13))
                            .foregroundStyle(Theme.inkDim)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(white: 0.92))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.black.opacity(0.18), lineWidth: 0.8))
            )
            .padding(.horizontal, 6)
            .onTapGesture { focused = true }
            // Keep the selection inside the shrinking result list, or the
            // wheel would be stuck at an out-of-range index (could not scroll).
            .onChange(of: query) {
                if selection >= results.count {
                    selection = max(0, results.count - 1)
                }
            }

            MenuList(
                items: results.map { s in
                    MenuItem(id: s.id.rawValue, title: s.title, subtitle: s.artistName, showsChevron: false)
                },
                selection: selection,
                emptyText: query.isEmpty ? "Type to search" : "No Results",
                style: .twoLine
            )
            .frame(maxHeight: .infinity)
            }
            .padding(.top, 4)

            if holdOpen {
                ModalHost { holdPanel }
                    .zIndex(2)
            }
        }
        .onWheel { handle($0) }
        .onAppear {
            // Focusing during the push transition corrupts the layout engine
            // (SIGABRT in NSISEngine) — wait for the transition to settle.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                focused = true
            }
        }
        .onDisappear { focused = false }
    }

    /// Modal panel listing `holdItems` for the held song.
    private var holdPanel: some View {
        ModalPanel(title: holdSong?.title ?? "Search Result", onClose: { closeHold() }) {
            MenuList(items: holdItems, selection: holdSelection, compact: true)
                .padding(.top, 2)
        }
    }

    /// Dismisses the hold panel with the standard quick fade.
    private func closeHold() {
        withAnimation(.easeIn(duration: 0.15)) { holdOpen = false }
    }

    /// Artist page for the held song; falls back to the album page.
    private func goToArtist() {
        guard let song = holdSong else { return }
        let name = song.artistName
        let artist = model.music.artists.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
            ?? model.music.artists.first(where: { $0.name.localizedCaseInsensitiveContains(name) })
        if let artist {
            closeHold()
            model.push(.artistDetail(artist.id.rawValue))
        } else {
            goToAlbum()
        }
    }

    /// Album page for the held song; the panel closes either way.
    private func goToAlbum() {
        guard let song = holdSong, let album = model.music.album(forSong: song) else {
            closeHold()
            return
        }
        closeHold()
        model.push(.albumDetail(album.id.rawValue))
    }

    /// Wheel input. Ticks drive whichever list is frontmost (hold panel or
    /// results); center plays the highlighted result from the main list or
    /// activates the panel row; center-hold opens the panel (dismissing
    /// the keyboard so it is visible); MENU closes panel, then keyboard,
    /// then pops the screen.
    private func handle(_ event: ControlEvent) {
        switch event {
        case .tick(let d):
            if holdOpen {
                moveListSelection(&holdSelection, count: holdItems.count, delta: d, settings: settings)
            } else {
                guard !query.isEmpty else { return }
                moveListSelection(&selection, count: results.count, delta: d, settings: settings)
            }
        case .select:
            if holdOpen {
                switch holdItems[min(holdSelection, holdItems.count - 1)].id {
                case "artist": goToArtist()
                case "album": goToAlbum()
                default: break
                }
            } else {
                let list = results
                guard list.indices.contains(selection) else { return }
                model.player.play(list, startingAt: selection)
                model.push(.nowPlaying)
            }
        case .centerHold:
            guard holdSong != nil else { break }
            WheelHaptics.shared.ensureRunning()
            WheelHaptics.shared.buttonPress(strength: 0.85)
            focused = false  // dismiss the keyboard so the panel is visible
            holdSelection = 0
            withAnimation(.easeOut(duration: 0.18)) { holdOpen = true }
        case .menu:
            if holdOpen {
                closeHold()
            } else if focused {
                focused = false
            } else {
                model.pop()
            }
        default:
            break
        }
    }
}
