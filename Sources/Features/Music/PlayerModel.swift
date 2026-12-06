import Foundation
import MusicKit
import UIKit

/// Playback over ApplicationMusicPlayer: queue bookkeeping, transport
/// controls, volume, and scrubbing, with a timer polling player state.
///
/// The player owns the real queue (including MusicKit's internal shuffle
/// order); `queue`/`queueIndex` are bookkeeping that follows
/// `player.queue.currentEntry`, so auto-advance — including in the
/// background — keeps the UI in sync.
@Observable
final class PlayerModel {
    /// The system application music player: plays in-process and owns the
    /// real queue (including MusicKit's shuffle order). Background audio
    /// works because the app activates one AVAudioSession (.playback) at
    /// launch and never deactivates it.
    private let player = ApplicationMusicPlayer.shared

    /// Settings the mode rows persist through. Injectable so unit tests
    /// (`PlayerModeTests`) run against a hermetic `UserDefaults` suite
    /// instead of the shared one — which, in a hosted test run, is the
    /// LIVE app's domain, polluted by earlier runs and concurrently
    /// touched by the app itself. The app always uses `.shared`.
    var settings: AppSettings = .shared

    /// The queue as our bookkeeping knows it; the real queue lives in
    /// `player.queue` and `syncFromPlayer()` keeps the two aligned.
    private(set) var queue: [Song] = []
    /// Index into `queue` of the entry believed current.
    private(set) var queueIndex = 0
    /// Mirrors the player's playback status (polled, written only on change).
    private(set) var isPlaying = false
    /// Playback position in the current track, in seconds.
    private(set) var playbackTime: Double = 0
    /// App-audible volume 0–1, applied through MediaVolumeController.
    private(set) var volume: Double = 0.5

    /// The queue entry at `queueIndex`, or nil when no queue is loaded.
    var currentSong: Song? {
        queue.indices.contains(queueIndex) ? queue[queueIndex] : nil
    }

    /// Current track's duration; `Song.duration` is optional in MusicKit,
    /// so a missing value reads as 0.
    var duration: Double { currentSong?.duration ?? 0 }

    /// The 0.5 s state-poll timer (see `startTimer()` for why polling).
    private var timer: Timer?
    /// Poll tick counter; throttles session saves to ~every 2 s.
    private var ticks = 0
    /// Memoized `upNext` rows, keyed by entry count + current entry ID.
    private var upNextCache: (key: String, items: [UpNextItem]) = ("", [])

    /// Seeds `volume` from the real system volume so the first wheel nudge
    /// moves it relatively instead of snapping it to the stored default.
    init() {
        // Start from the real system volume so the wheel doesn't snap it.
        let sys = MediaVolumeController.shared.systemVolume
        volume = Double(min(max(sys, 0), 1))
    }

    // MARK: Queue

    /// Replaces the queue and starts playing at `index`.
    ///
    /// Local bookkeeping is set eagerly so the UI shows the track at once;
    /// the player calls are async and run in a detached Task.
    /// - Parameters:
    ///   - songs: Songs to queue, in play order.
    ///   - index: Index of the track to start from (clamped to bounds).
    func play(_ songs: [Song], startingAt index: Int = 0) {
        guard !songs.isEmpty else { return }
        queue = songs
        queueIndex = min(max(0, index), songs.count - 1)
        guard let start = currentSong else { return }
        applyPlaybackSettings()
        player.queue = ApplicationMusicPlayer.Queue(for: songs, startingAt: start)
        Task {
            try? await player.play()
            self.isPlaying = true
        }
        startTimer()
    }

    /// Applies the Settings choices (shuffle/repeat) to the player state.
    private func applyPlaybackSettings() {
        let s = settings
        player.state.repeatMode = {
            switch s.repeatMode {
            case 1: return .all
            case 2: return .one
            default: return .none
            }
        }()
        player.state.shuffleMode = s.shuffle ? .songs : .off
    }

    /// Enables or disables shuffle for the CURRENT queue (Now Playing →
    /// Song Options). Persists the choice so later queues start shuffled
    /// too, and applies it to the live player immediately — MusicKit
    /// reshuffles the queue's remaining entries in place.
    /// - Parameter on: True to shuffle the queue.
    func setShuffle(_ on: Bool) {
        settings.shuffle = on
        applyPlaybackSettings()
    }

    /// Cycles repeat Off → All → One → Off for the CURRENT queue (Now
    /// Playing → Song Options). Persists the choice and applies it to the
    /// live player immediately, so the running queue starts repeating
    /// without being re-queued.
    func cycleRepeat() {
        let s = settings
        s.repeatMode = (s.repeatMode + 1) % 3
        applyPlaybackSettings()
    }

    /// Shuffles `songs` and plays from the shuffled first track.
    func shufflePlay(_ songs: [Song]) {
        let shuffled = songs.shuffled()
        play(shuffled, startingAt: 0)
    }

    /// Index in `items` of the queue entry MusicKit says is current: an
    /// exact title+artist match wins (song titles repeat across
    /// artists), then the first title-only match (the entry's artist
    /// string can differ from the queue's credit, e.g. "Feat." forms).
    /// Static + closure-based so the matching ladder is unit-testable —
    /// the live path needs a playing MusicKit queue.
    /// - Parameters:
    ///   - title: Current entry's title.
    ///   - artist: Current entry's subtitle (empty when MusicKit omits
    ///     it — then only the title-only pass can match).
    ///   - items: The bookkeeping queue.
    ///   - itemTitle: Reads an item's title.
    ///   - itemArtist: Reads an item's artist.
    /// - Returns: The best matching index, or nil when nothing matches.
    nonisolated static func currentEntryIndex<Item>(
        title: String, artist: String, in items: [Item],
        itemTitle: (Item) -> String, itemArtist: (Item) -> String
    ) -> Int? {
        items.firstIndex { itemTitle($0) == title && itemArtist($0) == artist }
            ?? items.firstIndex { itemTitle($0) == title }
    }

    /// Reconciles the UI bookkeeping with what's actually playing.
    ///
    /// Entries churn their IDs while MusicKit resolves them (transient →
    /// regular) and `item` may be nil in that window, so entry-ID or item
    /// matching is unreliable — but `title`/`subtitle` are always
    /// populated, and the subtitle is the artist for songs. Match on those.
    private func syncFromPlayer() {
        guard let current = player.queue.currentEntry else { return }
        let title = current.title
        let artist = current.subtitle ?? ""
        let qi = Self.currentEntryIndex(
            title: title, artist: artist, in: queue,
            itemTitle: { $0.title }, itemArtist: { $0.artistName }
        )
        guard let qi, qi != queueIndex else { return }
        queueIndex = qi
        playbackTime = player.playbackTime
        // Track changed (auto-advance or jump): refresh the persisted
        // session right away so a backgrounded kill doesn't lose it.
        saveSession()
    }

    // MARK: Queue feature ("hold to add to queue")

    /// One row of the Up Next list (queue entries in play order).
    struct UpNextItem: Identifiable {
        let id: String
        let title: String
        let artist: String
        let isCurrent: Bool
    }

    /// Everything in the play queue, current entry first highlighted.
    ///
    /// Maps every entry (and unwraps each `.item`); the Now Playing screen
    /// reads this on every poll tick, so it's cached until the entry count
    /// or current entry actually changes.
    var upNext: [UpNextItem] {
        let entries = player.queue.entries
        let currentID = player.queue.currentEntry?.id
        let key = "\(entries.count)|\(currentID ?? "")"
        if key == upNextCache.key { return upNextCache.items }
        let items = entries.map { entry in
            let title: String
            let artist: String
            if case .song(let song) = entry.item {
                title = song.title
                artist = song.artistName
            } else {
                title = entry.title
                artist = entry.subtitle ?? ""
            }
            return UpNextItem(id: entry.id, title: title, artist: artist, isCurrent: entry.id == currentID)
        }
        upNextCache = (key, items)
        return items
    }

    /// Where a held song lands in the Up Next queue.
    enum QueueAddMode {
        case next  // immediately after the current entry
        case end   // after everything already queued
    }

    /// Where a queue-add lands in the bookkeeping queue (the insertion
    /// semantics behind "Play Next" / "Add to Queue"): `.next` inserts
    /// right after the current entry, `.end` appends. Pure static so the
    /// placement is unit-testable — `Song` values can't be constructed
    /// app-side, which makes `addToQueue` itself unreachable from the
    /// unit-test target.
    /// - Parameters:
    ///   - item: The queued item (a `Song` in production).
    ///   - mode: `.next` for Play Next, `.end` for Add to Queue.
    ///   - items: The bookkeeping queue in play order.
    ///   - currentIndex: Index into `items` of the entry believed current.
    /// - Returns: `items` with the addition applied at the mode's spot.
    nonisolated static func inserted<Item>(
        _ item: Item, mode: QueueAddMode, into items: [Item], currentIndex: Int
    ) -> [Item] {
        switch mode {
        case .next:
            // `min` clamps "after the current entry" to a plain append
            // when the current entry is the queue's last — the same
            // position MusicKit's `.afterCurrentEntry` lands on there.
            var out = items
            out.insert(item, at: min(currentIndex + 1, out.count))
            return out
        case .end:
            return items + [item]
        }
    }

    /// Adds a song to the queue: `.next` plays right after the current
    /// one, `.end` queues behind everything already up next.
    /// Returns false when no queue exists (nothing to attach to).
    ///
    /// Guards on the QUEUE, not on `isPlaying`: a restored session is
    /// armed PAUSED by design, and a manual pause keeps the queue —
    /// both are legitimate "Up Next lists songs" states where Play
    /// Next / Add to Queue must keep working. The old `isPlaying` guard
    /// refused them ("Nothing Playing" toast while Up Next was visibly
    /// populated).
    /// - Parameter song: The song to queue.
    /// - Parameter mode: `.next` (Play Next) or `.end` (Add to Queue).
    @discardableResult
    func addToQueue(_ song: Song, mode: QueueAddMode = .next) -> Bool {
        guard !queue.isEmpty else { return false }
        // Mirror the addition into the bookkeeping queue so a saved
        // session keeps it (the real insert happens MusicKit-side).
        queue = Self.inserted(song, mode: mode, into: queue, currentIndex: queueIndex)
        Task {
            try? await player.queue.insert(
                song,
                position: mode == .next ? .afterCurrentEntry : .tail
            )
        }
        return true
    }

    /// Jumps playback to an entry (Up Next selection).
    func jump(to entryID: String) {
        let entries = player.queue.entries
        guard let idx = entries.firstIndex(where: { $0.id == entryID }) else { return }
        player.queue.currentEntry = entries[idx]
        Task {
            try? await player.play()
            self.syncFromPlayer()
        }
    }

    // MARK: Transport

    /// Toggles playback, updating `isPlaying` after the async player call.
    func togglePlayPause() {
        if isPlaying {
            Task {
                try? await player.pause()
                self.isPlaying = false
            }
        } else {
            Task {
                try? await player.play()
                self.isPlaying = true
            }
        }
        startTimer()
    }

    /// Skips to the next queue entry; at the queue end the call throws and
    /// nothing happens (harmless by design). UI sync comes from the poll.
    func next() {
        // skipToNextEntry is the proven transport path (it advanced audio
        // reliably); the polling tick syncs the UI via title matching.
        // At the queue end it simply throws and nothing happens.
        Task { try? await player.skipToNextEntry() }
    }

    /// Classic iPod rule: past 3 s into the track, "previous" restarts it;
    /// earlier, it skips to the previous track.
    func previous() {
        if playbackTime > 3 {
            scrub(to: 0)
            return
        }
        Task { try? await player.skipToPreviousEntry() }
    }

    /// Seeks within the current track, clamped to its duration, and mirrors
    /// the position into the polled bookkeeping.
    /// - Parameter time: Target position in seconds.
    func scrub(to time: Double) {
        let t = min(max(0, time), duration)
        player.playbackTime = t
        playbackTime = t
    }

    /// Sets the volume (clamped to 0–1). ApplicationMusicPlayer has no
    /// volume of its own, so this goes through MediaVolumeController's
    /// hidden MPVolumeView slider.
    ///
    /// Concept: MPVolumeView → docs/concepts/mpvolumeview.md
    /// - Parameter v: Target volume.
    func setVolume(_ v: Double) {
        volume = min(1, max(0, v))
        MediaVolumeController.shared.setVolume(Float(volume))
    }

    /// Nudges the volume by `delta` — what a wheel tick translates to.
    /// - Parameter delta: Signed change; the result is clamped.
    func bumpVolume(_ delta: Double) {
        setVolume(volume + delta)
    }

    // MARK: Session persistence

    /// Persists the queue bookkeeping (song IDs in play order, current
    /// index, position) so a relaunch can restore what was playing.
    /// Called on background/terminate, on track changes, and throttled
    /// from the poll tick while playing.
    func saveSession() {
        guard !queue.isEmpty else { return }
        PlaybackSessionStore.save(PersistedPlayback(
            songIDs: queue.map { $0.id.rawValue },
            index: queueIndex,
            playbackTime: player.playbackTime
        ))
    }

    /// Arms the persisted playback after relaunch: rebuilds the
    /// bookkeeping queue at the saved index and assigns the real MusicKit
    /// queue PAUSED at the saved position. Nothing auto-plays — like every
    /// other app, the user resumes with play/pause. `songs` comes from
    /// `MusicService.songs(withIDs:)` in the saved order.
    func restore(_ songs: [Song], index: Int, time: Double) {
        guard queue.isEmpty, !songs.isEmpty else { return }
        queue = songs
        queueIndex = min(max(0, index), songs.count - 1)
        guard let start = currentSong else { return }
        // Clamp the saved position into the track's duration — but a
        // NIL duration (rare, but MusicKit allows it) must not zero the
        // position: songs without a known duration restored at 0 and
        // silently lost the listener's place. With no duration to clamp
        // against, keep the saved offset as-is.
        playbackTime = start.duration.map { min(max(0, time), $0) } ?? max(0, time)
        player.queue = ApplicationMusicPlayer.Queue(for: songs, startingAt: start)
        player.playbackTime = playbackTime
    }

    // MARK: State polling

    /// Starts the single 0.5 s poll timer (idempotent; runs forever once
    /// started).
    ///
    /// MusicKit's queue posts events before its state settles (entry IDs
    /// churn, `item` can be nil), so — per project convention — we poll
    /// `player.state` and `player.queue.currentEntry` instead of trusting
    /// events. Each tick also syncs auto-advances (works while
    /// backgrounded) and saves the session every 4th tick (~2 s) while
    /// playing.
    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.ticks += 1
            // @Observable fires on EVERY write (no equality check), so
            // writing unchanged values re-rendered Now Playing 2×/s
            // forever — even paused. Only publish real changes.
            let playing = self.player.state.playbackStatus == .playing
            if playing != self.isPlaying { self.isPlaying = playing }
            let time = self.player.playbackTime
            if self.playbackTime != time { self.playbackTime = time }
            // Auto-advance sync and session saves only matter while
            // playing; skip the queue scan when paused.
            guard playing else { return }
            // Follow MusicKit's auto-advance (works while backgrounded too).
            self.syncFromPlayer()
            // Keep the persisted session fresh while playing (the position
            // drifts); every 4th tick ≈ every 2 s.
            if self.ticks % 4 == 0 { self.saveSession() }
        }
    }
}
