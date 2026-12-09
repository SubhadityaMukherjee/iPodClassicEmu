import Foundation
import MusicKit
import UIKit
import os

/// One-shot result hand-off for a MusicKit call that may never return.
/// Lock-protected so the waiter can poll it from any executor — nothing
/// ever blocks a thread on this.
private final class CallResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: String?

    /// The call's outcome, once `set` has run.
    var value: String? {
        lock.lock(); defer { lock.unlock() }
        return result
    }

    /// Records the outcome and releases the waiter on its next poll.
    func set(_ result: String) {
        lock.lock(); self.result = result; lock.unlock()
    }
}

/// Playback over ApplicationMusicPlayer: queue bookkeeping, transport
/// controls, volume, and scrubbing, with a timer polling player state.
///
/// The player owns the real queue (including MusicKit's internal shuffle
/// order); `queue`/`queueIndex` are bookkeeping that follows
/// `player.queue.currentEntry`, so auto-advance — including in the
/// background — keeps the UI in sync.
///
/// Two invariants shape everything here (device-diagnosed 2026-12-09):
/// 1. `queue.insert` is only ever issued while the player demonstrably
///    holds our queue with a current entry (`queueLive`). Inserting into a
///    queue the player no longer holds — one that played out with no
///    current entry — aborts Apple's RemotePlayerService (an uncaught
///    NSException in `_componentsForContentItemID:`), after which every
///    `play()` throws until the app is relaunched. That was the "hangs
///    when I add to the queue / songs stop playing" report.
/// 2. Whenever the player does NOT hold the queue (restored at launch,
///    played out, a start that failed, service reclaimed while the app
///    was suspended), the bookkeeping is the source of truth: adds are
///    mirrored into it and the whole queue is re-sent on the next start.
///    Assigning `player.queue` is safe in every player state.
///
/// `@MainActor` because every field is `@Observable` state read by
/// SwiftUI, and it serializes the player calls with the poll's reads —
/// the old background tasks raced the main-thread poll inside MusicKit.
@Observable
@MainActor
final class PlayerModel {
    /// The system application music player: plays in-process and owns the
    /// real queue (including MusicKit's shuffle order). Background audio
    /// works because the app activates one AVAudioSession (.playback) at
    /// launch and never deactivates it.
    private let player = ApplicationMusicPlayer.shared

    /// Diagnostic log for every player call that fails or never returns
    /// (category "player") — `try?` used to hide these completely.
    private static let log = Logger(subsystem: "com.ipodclassic.app", category: "player")

    /// Settings the mode rows persist through. Injectable so unit tests
    /// (`PlayerModeTests`) run against a hermetic `UserDefaults` suite
    /// instead of the shared one — which, in a hosted test run, is the
    /// LIVE app's domain, polluted by earlier runs and concurrently
    /// touched by the app itself. The app always uses `.shared`.
    var settings: AppSettings = .shared

    /// The queue as our bookkeeping knows it; while the player holds the
    /// queue, `syncFromPlayer()` keeps the two aligned.
    private(set) var queue: [Song] = []
    /// Index into `queue` of the entry believed current.
    private(set) var queueIndex = 0
    /// Mirrors the player's playback status (polled, written only on change).
    private(set) var isPlaying = false
    /// Playback position in the current track, in seconds. While the
    /// player does NOT hold the queue this is the position the next start
    /// seeks back to (the player reports 0 then).
    private(set) var playbackTime: Double = 0
    /// App-audible volume 0–1, applied through MediaVolumeController.
    private(set) var volume: Double = 0.5

    /// True while the real player holds `queue` with a current entry — the
    /// ONLY state in which `queue.insert` is issued (see the type comment).
    /// Set by a successful start and by the poll observing playback; cleared
    /// by `restore`, a failed start, and a `.stopped` status (the queue
    /// played out, or the playback service was reclaimed while the app sat
    /// suspended in the background).
    private(set) var queueLive = false

    /// Failure the user should see ("Couldn't Play"). Now Playing toasts
    /// it and clears it through `clearNotice()`.
    private(set) var notice: String?

    /// What the user last asked for with play/pause. Flips the moment the
    /// button is pressed, so a second press while the first call is still
    /// in flight inverts the request instead of repeating it (two "play"s
    /// used to swallow a pause). The poll re-syncs it to the player once
    /// no command is in flight.
    private var wantsPlaying = false
    /// True once the loaded queue ran to its end — play then continues
    /// with what was queued after the end instead of replaying the
    /// finished track (see `reachedEnd` / `resumeIndex`).
    private var playedOut = false
    /// Bumped by every start: a superseded start's completion must not
    /// publish state for a queue that is no longer current.
    private var startGeneration = 0
    /// True while a start's `play()` call is in flight.
    private var startInFlight = false
    /// True while a pause/resume command is in flight (the poll must not
    /// overwrite `wantsPlaying` underneath it).
    private var intentInFlight = false
    /// Startup grace: right after a successful start the player can
    /// sample `.paused` for a few hundred ms. Flipping `isPlaying` off on
    /// that noise made Now Playing flicker to paused and back.
    private var settleUntil = Date.distantPast
    /// Last position sampled while playing — the end-of-queue detector
    /// compares it with the track's duration.
    private var lastPlayingTime: Double = 0

    /// The 0.5 s state-poll timer (see `startTimer()` for why polling).
    private var timer: Timer?
    /// Poll tick counter; throttles session saves to ~every 2 s.
    private var ticks = 0
    /// Memoized `upNext` rows, keyed by entry count + current entry ID.
    private var upNextCache: (key: String, items: [UpNextItem]) = ("", [])
    /// Tail of the serialized command lane (see `enqueue`).
    private var lane: Task<Void, Never>?

    /// Seeds `volume` from the real system volume so the first wheel nudge
    /// moves it relatively instead of snapping it to the stored default.
    init() {
        // Start from the real system volume so the wheel doesn't snap it.
        let sys = MediaVolumeController.shared.systemVolume
        volume = Double(min(max(sys, 0), 1))
    }

    /// The queue entry at `queueIndex`, or nil when no queue is loaded.
    var currentSong: Song? {
        queue.indices.contains(queueIndex) ? queue[queueIndex] : nil
    }

    /// Current track's duration; `Song.duration` is optional in MusicKit,
    /// so a missing value reads as 0.
    var duration: Double { currentSong?.duration ?? 0 }

    /// Clears the failure toast (Now Playing calls this after showing it).
    func clearNotice() { notice = nil }

    // MARK: Queue

    /// Replaces the queue and starts playing at `index`.
    ///
    /// Local bookkeeping is set eagerly so the UI shows the track at once;
    /// the player calls run on the command lane.
    /// - Parameters:
    ///   - songs: Songs to queue, in play order.
    ///   - index: Index of the track to start from (clamped to bounds).
    func play(_ songs: [Song], startingAt index: Int = 0) {
        guard !songs.isEmpty else { return }
        wantsPlaying = true
        start(songs, at: index, seekTo: nil)
    }

    /// Shuffles `songs` and plays from the shuffled first track.
    func shufflePlay(_ songs: [Song]) {
        play(songs.shuffled(), startingAt: 0)
    }

    /// Sends `songs` to the player and begins playback at `index` — the
    /// single entry point for every start: a song click, Play All, the
    /// play/pause button on a queue the player no longer holds, an Up Next
    /// jump on such a queue.
    /// - Parameters:
    ///   - songs: The queue, in play order.
    ///   - index: Index of the track to start from (clamped to bounds).
    ///   - seekTo: Position to seek to once playback has actually begun
    ///     (a seek before the first play is silently dropped by MusicKit —
    ///     device-verified), or nil to start from 0.
    private func start(_ songs: [Song], at index: Int, seekTo seek: Double?) {
        startGeneration += 1
        let myGeneration = startGeneration
        queue = songs
        queueIndex = min(max(0, index), songs.count - 1)
        playedOut = false
        notice = nil
        queueLive = false
        guard let first = currentSong else { return }
        startInFlight = true
        applyPlaybackSettings()
        // Synchronous, and safe in every player state seen on device
        // (pristine, paused, played out, after a failed start).
        player.queue = ApplicationMusicPlayer.Queue(for: songs, startingAt: first)
        startTimer()
        // A new start never queues behind an older one: the queue it was
        // about to play is gone. Its generation check keeps it from
        // publishing anything.
        enqueue(preempt: true) { [weak self] in
            await self?.runStart(songs, first: first, seek: seek, generation: myGeneration)
        }
    }

    /// The `play()` half of a start, with one clean retry: a failed first
    /// attempt re-sends the queue, waits a beat, and plays again.
    private func runStart(_ songs: [Song], first: Song, seek: Double?, generation myGeneration: Int) async {
        var outcome = await call("play") { try await self.player.play() }
        if outcome != .ok, myGeneration == startGeneration {
            try? await Task.sleep(for: .milliseconds(500))
            guard myGeneration == startGeneration else { return }
            player.queue = ApplicationMusicPlayer.Queue(for: songs, startingAt: first)
            outcome = await call("play (retry)") { try await self.player.play() }
        }
        guard myGeneration == startGeneration else { return }
        startInFlight = false
        switch outcome {
        case .ok:
            queueLive = true
            isPlaying = true
            wantsPlaying = true
            settleUntil = Date().addingTimeInterval(1.2)
            lastPlayingTime = 0
            if let seek, seek > 1 {
                player.playbackTime = seek
                playbackTime = seek
            }
        case .failed:
            queueLive = false
            isPlaying = false
            wantsPlaying = false
            notice = "Couldn't Play"
        case .timedOut:
            // `play()` never returned — most likely still loading. Leave
            // the verdict to the poll: it flips everything the moment the
            // player reports playback.
            queueLive = false
        }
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
    /// While the player holds the queue this maps its entries (and
    /// unwraps each `.item`); the Now Playing screen reads this on every
    /// poll tick, so it's cached until the entry count or current entry
    /// changes. When the player does NOT hold the queue — restored at
    /// launch, played out, service reclaimed — MusicKit reports no
    /// entries, so the bookkeeping list stands in (and `jump` starts the
    /// bookkeeping queue).
    var upNext: [UpNextItem] {
        if !playerHoldsQueue() {
            let key = "book|\(queue.count)|\(queueIndex)|\(queue.first?.id.rawValue ?? "")|\(queue.last?.id.rawValue ?? "")"
            if key == upNextCache.key { return upNextCache.items }
            let items = queue.enumerated().map { i, song in
                UpNextItem(id: song.id.rawValue, title: song.title, artist: song.artistName, isCurrent: i == queueIndex)
            }
            upNextCache = (key, items)
            return items
        }
        let entries = player.queue.entries
        let currentID = player.queue.currentEntry?.id
        let key = "live|\(entries.count)|\(currentID ?? "")"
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

    /// Whether the player currently holds our queue — the gate for every
    /// `queue.insert` and for trusting the player's clock. Pure: `upNext`
    /// reads it during SwiftUI body evaluation, where mutating state is
    /// undefined behavior, so a stale `queueLive` is cleared by the poll.
    private func playerHoldsQueue() -> Bool {
        Self.holdsQueue(queueLive, status: player.state.playbackStatus)
    }

    /// The liveness rule, on its own so it's unit-testable: a queue is held
    /// only while flagged live AND the player is not stopped.
    /// - Parameters:
    ///   - live: The bookkeeping's "player holds the queue" flag.
    ///   - status: The player's current playback status.
    /// - Returns: True when `queue.insert` is safe to issue.
    nonisolated static func holdsQueue(_ live: Bool, status: MusicPlayer.PlaybackStatus) -> Bool {
        live && status != .stopped
    }

    /// True when a held queue just ran to its end: playback stopped at
    /// 0:00 right after the final seconds of a track were playing. A user
    /// pause is never at 0:00 with the playhead near the end.
    ///
    /// Device-verified: a finished queue parks `.paused` at 0:00 (or
    /// `.stopped` with no current entry), and plain `play()` then
    /// RESTARTS the finished track — so `togglePlayPause` starts from
    /// `resumeIndex` instead.
    /// - Parameters:
    ///   - lastPlayingTime: Last position sampled while playing.
    ///   - duration: The current track's duration (0 when unknown).
    ///   - status: The player's playback status now.
    ///   - time: The player's playback time now.
    /// - Returns: True when this is the end of the queue, not a pause.
    nonisolated static func reachedEnd(
        lastPlayingTime: Double, duration: Double,
        status: MusicPlayer.PlaybackStatus, time: Double
    ) -> Bool {
        guard status != .playing, duration > 0 else { return false }
        return time < 0.5 && lastPlayingTime >= duration - 3
    }

    /// Where a start resumes when the player no longer holds the queue:
    /// the current track — except after the queue played out, where the
    /// next entry (the first thing queued after the end) continues, or a
    /// wrap to the top when nothing follows.
    /// - Parameters:
    ///   - currentIndex: Bookkeeping index of the track believed current.
    ///   - count: Size of the bookkeeping queue.
    ///   - playedOut: Whether the queue ran to its end.
    /// - Returns: A valid index into the queue (0 when it is empty).
    nonisolated static func resumeIndex(currentIndex: Int, count: Int, playedOut: Bool) -> Int {
        guard count > 0 else { return 0 }
        let current = min(max(0, currentIndex), count - 1)
        guard playedOut else { return current }
        return current + 1 < count ? current + 1 : 0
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
    /// armed PAUSED by design, and a manual pause keeps the queue — both
    /// are legitimate "Up Next lists songs" states where Play Next /
    /// Add to Queue must keep working.
    ///
    /// The mirror into the bookkeeping happens at once, so a saved
    /// session keeps the addition whatever the player does. The MusicKit
    /// insert is issued ONLY when the player holds the queue with a
    /// current entry; otherwise the mirrored queue is what the next start
    /// sends (an armed, unplayed player is re-armed so its lock-screen
    /// play button agrees with the list). Inserting into a queue the
    /// player doesn't hold is what aborted RemotePlayerService.
    /// - Parameter song: The song to queue.
    /// - Parameter mode: `.next` (Play Next) or `.end` (Add to Queue).
    @discardableResult
    func addToQueue(_ song: Song, mode: QueueAddMode = .next) -> Bool {
        guard !queue.isEmpty else { return false }
        queue = Self.inserted(song, mode: mode, into: queue, currentIndex: queueIndex)
        enqueue { [weak self] in
            guard let self else { return }
            // The lane already let any start in flight settle.
            guard self.playerHoldsQueue() else {
                if !self.playedOut { self.rearm() }
                return
            }
            _ = await self.call("queue.insert") { [self] in
                try await self.player.queue.insert(
                    song,
                    position: mode == .next ? .afterCurrentEntry : .tail
                )
            }
        }
        return true
    }

    /// Re-sends the bookkeeping queue to the player WITHOUT starting it —
    /// the same assignment `restore` makes — so a paused-but-armed player
    /// and the list stay the same queue.
    private func rearm() {
        guard !queue.isEmpty, let start = currentSong else { return }
        player.queue = ApplicationMusicPlayer.Queue(for: queue, startingAt: start)
    }

    /// Jumps playback to an Up Next row. On a held queue that's the
    /// player's own entry; on a queue only the bookkeeping holds (restored,
    /// played out), the row is a song ID and the jump starts the
    /// bookkeeping queue from that song.
    /// - Parameter id: The `UpNextItem.id` that was selected.
    func jump(to id: String) {
        if playerHoldsQueue(), let idx = player.queue.entries.firstIndex(where: { $0.id == id }) {
            player.queue.currentEntry = player.queue.entries[idx]
            wantsPlaying = true
            intentInFlight = true
            enqueue { [weak self] in
                guard let self else { return }
                defer { intentInFlight = false }
                let outcome = await call("play") { try await self.player.play() }
                self.settlePlay(outcome)
                self.syncFromPlayer()
            }
        } else if let idx = queue.firstIndex(where: { $0.id.rawValue == id }) {
            wantsPlaying = true
            start(queue, at: idx, seekTo: nil)
        }
    }

    /// Publishes the outcome of a play/pause-button `play()` on a held queue.
    private func settlePlay(_ outcome: CallResult) {
        switch outcome {
        case .ok:
            queueLive = true
            isPlaying = true
            wantsPlaying = true
            settleUntil = Date().addingTimeInterval(1.2)
        case .failed:
            queueLive = false
            isPlaying = false
            wantsPlaying = false
            notice = "Couldn't Play"
        case .timedOut:
            // Still loading, most likely — the poll decides.
            queueLive = false
        }
    }

    // MARK: Transport

    /// Toggles playback. Pausing is direct. Resuming goes through the
    /// player only while it still holds the queue; otherwise (restored at
    /// launch, played out, service reclaimed, failed start) the
    /// bookkeeping queue is re-sent and playback starts at `resumeIndex`,
    /// seeking back to the remembered position — plain `play()` throws on
    /// such a queue, which read as "pressing play does nothing".
    func togglePlayPause() {
        wantsPlaying.toggle()
        if !wantsPlaying {
            intentInFlight = true
            enqueue { [weak self] in
                guard let self else { return }
                defer { intentInFlight = false }
                player.pause()
                isPlaying = false
            }
        } else if playerHoldsQueue(), !playedOut {
            intentInFlight = true
            enqueue { [weak self] in
                guard let self else { return }
                defer { intentInFlight = false }
                let outcome = await call("play") { try await self.player.play() }
                self.settlePlay(outcome)
            }
        } else {
            // Not held, or played out (the player still reports a held,
            // paused queue then, but plain play() would restart the
            // finished track).
            let index = Self.resumeIndex(currentIndex: queueIndex, count: queue.count, playedOut: playedOut)
            start(queue, at: index, seekTo: playedOut ? nil : playbackTime)
        }
        startTimer()
    }

    /// Skips to the next queue entry. On a held queue that's MusicKit's
    /// skip (at the queue end it parks paused on the first entry);
    /// otherwise the bookkeeping cursor moves, so the next start begins
    /// one track later.
    func next() {
        if playerHoldsQueue() {
            enqueue { [weak self] in
                guard let self else { return }
                _ = await self.call("skipToNextEntry") { [self] in
                    try await self.player.skipToNextEntry()
                }
            }
        } else {
            queueIndex = min(queueIndex + 1, max(0, queue.count - 1))
            playbackTime = 0
            if !playedOut { rearm() }
        }
    }

    /// Classic iPod rule: past 3 s into the track, "previous" restarts it;
    /// earlier, it skips to the previous track. Without a held queue it
    /// just moves the bookkeeping cursor.
    func previous() {
        if !playerHoldsQueue() {
            queueIndex = max(queueIndex - 1, 0)
            playbackTime = 0
            if !playedOut { rearm() }
            return
        }
        if playbackTime > 3 {
            scrub(to: 0)
            return
        }
        enqueue { [weak self] in
            guard let self else { return }
            _ = await self.call("skipToPreviousEntry") { [self] in
                try await self.player.skipToPreviousEntry()
            }
        }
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

    // MARK: Command lane

    /// How one MusicKit call ended.
    private enum CallResult: Equatable {
        /// The call returned without throwing.
        case ok
        /// The call threw; the raw error is logged.
        case failed(String)
        /// The call never returned within its limit.
        case timedOut
    }

    /// Serializes every player command: `op` runs once the previous
    /// command has settled, so an insert never interleaves with a start
    /// and two transports never race. Each command's own call has a time
    /// limit, so waiting here is bounded — a call that never returns (the
    /// playback service died mid-call) can't wedge the lane.
    /// - Parameters:
    ///   - preempt: Skip waiting for the previous command (a fresh start
    ///     replaces whatever it was about to play anyway).
    ///   - op: The command, already on the main actor.
    private func enqueue(preempt: Bool = false, _ op: @escaping @MainActor () async -> Void) {
        let previous = lane
        lane = Task { @MainActor in
            if !preempt, let previous { await previous.value }
            await op()
        }
    }

    /// Runs one MusicKit call with a hard time limit and reports how it
    /// ended. The call runs as its own task on the main actor (so it
    /// suspends, never blocks, the UI); this awaits its result by polling
    /// a lock-protected box, so a hung call costs nothing but the wait.
    /// Failures and timeouts are logged on category "player".
    /// - Parameters:
    ///   - label: Logged name of the call ("play", "queue.insert", …).
    ///   - limit: Seconds to wait before giving up on the call.
    ///   - body: The MusicKit call.
    /// - Returns: `.ok`, `.failed`, or `.timedOut`.
    private func call(_ label: String, limit: TimeInterval = 10, _ body: @escaping @MainActor () async throws -> Void) async -> CallResult {
        let box = CallResultBox()
        let started = Date()
        Task { @MainActor in
            do { try await body(); box.set("ok") } catch { box.set("error: \(String(describing: error))") }
        }
        let result = await Self.awaitResult(box, limit: limit)
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        if result == "ok" { return .ok }
        Self.log.error("player \(label, privacy: .public) — \(result, privacy: .public) after \(ms) ms")
        return result == "timed out" ? .timedOut : .failed(result)
    }

    /// Polls `box` every 50 ms until the call reports or `limit` passes.
    /// Nonisolated so the waiting suspends off the main actor.
    private nonisolated static func awaitResult(_ box: CallResultBox, limit: TimeInterval) async -> String {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if let result = box.value { return result }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return box.value ?? "timed out"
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
            playbackTime: playbackTime
        ))
    }

    /// Arms the persisted playback after relaunch: rebuilds the
    /// bookkeeping queue at the saved index and assigns the real MusicKit
    /// queue PAUSED. Nothing auto-plays — like every other app, the user
    /// resumes with play/pause, which re-sends the queue and seeks back to
    /// `playbackTime` (a seek before the first play is dropped, so the
    /// position is kept here instead of pushed at the player).
    /// `songs` comes from `MusicService.songs(withIDs:)` in the saved order.
    func restore(_ songs: [Song], index: Int, time: Double) {
        guard queue.isEmpty, !songs.isEmpty else { return }
        queue = songs
        queueIndex = min(max(0, index), songs.count - 1)
        guard let start = currentSong else { return }
        queueLive = false
        playedOut = false
        // Clamp the saved position into the track's duration — but a
        // NIL duration (rare, but MusicKit allows it) must not zero the
        // position: songs without a known duration restored at 0 and
        // silently lost the listener's place. With no duration to clamp
        // against, keep the saved offset as-is.
        playbackTime = start.duration.map { min(max(0, time), $0) } ?? max(0, time)
        player.queue = ApplicationMusicPlayer.Queue(for: songs, startingAt: start)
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
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    /// One poll: reconcile liveness, playing state, and position with the
    /// player; follow auto-advance; detect the end of the queue.
    private func tick() {
        ticks += 1
        let status = player.state.playbackStatus
        let wasLive = queueLive
        // `.stopped` while flagged live: the queue played out or the
        // playback service was reclaimed — the player no longer holds it.
        if !Self.holdsQueue(queueLive, status: status) { queueLive = false }
        let held = queueLive
        let playing = status == .playing
        // Playback the app did not start itself (lock-screen play) proves
        // the player holds our queue.
        if playing { queueLive = true }
        let time = player.playbackTime
        // End of queue: a held queue stopped at 0:00 right after the
        // final seconds of a track were playing.
        if wasLive, !playing,
           Self.reachedEnd(lastPlayingTime: lastPlayingTime, duration: duration,
                           status: status, time: time) {
            playedOut = true
        }
        // Startup grace (see `settleUntil`): only `.stopped` counts
        // inside the window — a `.paused` sample there is noise.
        let settled = status == .stopped || Date() >= settleUntil
        if settled, playing != isPlaying { isPlaying = playing }
        // With no command in flight the player is the truth about intent
        // (lock-screen pause, headphones, an interruption) — once settled.
        if settled, !startInFlight && !intentInFlight { wantsPlaying = playing }
        // While the player holds the queue its clock is ours; otherwise
        // `playbackTime` is the position to seek back to on resume.
        if held, playbackTime != time { playbackTime = time }
        if playing { lastPlayingTime = playbackTime }
        // Auto-advance sync and session saves only matter while
        // playing; skip the queue scan when paused.
        guard playing else { return }
        // Follow MusicKit's auto-advance (works while backgrounded too).
        syncFromPlayer()
        // Keep the persisted session fresh while playing (the position
        // drifts); every 4th tick ≈ every 2 s.
        if ticks % 4 == 0 { saveSession() }
    }
}
