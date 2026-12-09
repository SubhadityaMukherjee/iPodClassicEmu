import Foundation
import MusicKit
import AVFoundation
import UIKit
import os

/// TEMPORARY QA probe (QA_PLAYER_PROBE=1): playback after the app was
/// SUSPENDED in the background while paused (the everyday
/// lock-the-phone-and-come-back case) — what the player's queue looks
/// like on wake, and whether add-to-queue / song clicks still work.
/// Device-only.
@MainActor
enum PlayerProbe {
    private static let player = ApplicationMusicPlayer.shared
    private static let logger = Logger(subsystem: "com.ipodclassic.app", category: "playerprobe")
    private static let logURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("qa_player_probe.txt")
    private static var started = Date()

    /// Appends one timestamped line to Documents/qa_player_probe.txt and os_log.
    private static func note(_ line: String) {
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        let text = "[\(ms) ms] \(line)"
        logger.notice("\(text, privacy: .public)")
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile()
            h.write(Data((text + "\n").utf8))
            try? h.close()
        }
    }

    /// Polls `predicate` every 100 ms until true or `limit` elapses.
    private static func waitUpTo(_ limit: TimeInterval, until predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return predicate()
    }

    private static func raw(_ label: String) -> String {
        "\(label): status=\(String(describing: player.state.playbackStatus)) prepared=\(player.isPreparedToPlay) time=\(Int(player.playbackTime * 10) / 10) current=\(player.queue.currentEntry?.title ?? "nil") entries=\(player.queue.entries.count)"
    }
    private static func modelState(_ model: PlayerModel) -> String {
        "model: isPlaying=\(model.isPlaying) playbackTime=\(Int(model.playbackTime * 10) / 10) queueIndex=\(model.queueIndex)/\(model.queue.count) upNext=\(model.upNext.count)"
    }
    private static func scene() -> String { String(describing: UIApplication.shared.applicationState) }

    /// Samples model + raw player state once a second.
    private static func watch(_ model: PlayerModel, _ label: String, seconds: Int) async {
        for i in 1...seconds {
            try? await Task.sleep(for: .seconds(1))
            note("\(label) +\(i) s \(modelState(model)) \(raw(""))")
        }
    }

    static func run(music: MusicService, model: PlayerModel) async {
        UIApplication.shared.isIdleTimerDisabled = true
        started = Date()
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        note("PROBE v8 START ios=\(UIDevice.current.systemVersion) \(raw("pristine"))")
        guard music.isAuthorized else { note("ABORT: not authorized"); return }
        var picks: [Song] = []
        for s in music.songs where !picks.contains(where: { $0.title == s.title }) {
            picks.append(s)
            if picks.count == 6 { break }
        }
        guard picks.count == 6 else { note("ABORT: need 6 distinct songs"); return }
        let (a, b, c, d, e) = (picks[0], picks[1], picks[2], picks[3], picks[4])
        let titles = { (items: [PlayerModel.UpNextItem]) in items.map { "\($0.title)\($0.isCurrent ? "*" : "")" } }

        // ---- L: is anything in the library streaming-only? ----
        var req = MusicLibraryRequest<Song>()
        req.includeOnlyDownloadedContent = true
        let downloaded = (try? await req.response().items.compactMap { $0 }) ?? []
        let dlIDs = Set(downloaded.map { $0.id.rawValue })
        let streamed = music.songs.filter { !dlIDs.contains($0.id.rawValue) }
        note("L0 library: \(music.songs.count) songs, \(downloaded.count) downloaded, \(streamed.count) streaming-only")

        // ---- R: restored at launch (must come first — pristine process) ----
        model.restore([a, b, c], index: 1, time: 95)
        note("R0 model.restore(idx 1, 95 s) -> \(modelState(model)) \(raw("")) upNext=\(titles(model.upNext))")
        note("R1 model.addToQueue(d, .next) -> \(model.addToQueue(d, mode: .next)) upNext=\(titles(model.upNext))")
        model.togglePlayPause()
        let r2 = await waitUpTo(20) { model.isPlaying }
        try? await Task.sleep(for: .seconds(2.5))
        note("R2 togglePlayPause -> isPlaying=\(r2) \(modelState(model)) \(raw("")) (expect ~97 s: the saved position)")
        model.jump(to: c.id.rawValue)
        let r3 = await waitUpTo(10) { model.currentSong?.id == c.id }
        try? await Task.sleep(for: .seconds(1.5))
        note("R3 jump to the restored row c -> moved=\(r3) \(modelState(model)) \(raw(""))")
        model.togglePlayPause()
        try? await Task.sleep(for: .seconds(1.5))

        // ---- S: a streaming-only song ----
        if let stream = streamed.first {
            model.play([stream], startingAt: 0)
            let t0 = Date()
            let s1 = await waitUpTo(30) { model.isPlaying }
            try? await Task.sleep(for: .seconds(2))
            note("S1 streaming-only '\(stream.title)' -> isPlaying=\(s1) after \(Int(Date().timeIntervalSince(t0) * 1000)) ms \(modelState(model)) \(raw(""))")
        } else {
            note("S1 library is fully downloaded — the streaming path is not testable")
        }

        // ---- Q: shuffle on — Play Next, then let the current track run out ----
        model.play([a, b, e], startingAt: 2)
        _ = await waitUpTo(20) { model.isPlaying }
        try? await Task.sleep(for: .seconds(2))
        note("Q0 shuffle=\(model.settings.shuffle) \(modelState(model)) \(raw(""))")
        note("Q1 model.addToQueue(pick5, .next) -> \(model.addToQueue(picks[5], mode: .next))")
        model.scrub(to: (e.duration ?? 240) - 8)
        try? await Task.sleep(for: .seconds(9))
        for i in 1...6 {
            try? await Task.sleep(for: .seconds(1))
            note("Q2 +\(i) s after the track ran out \(modelState(model)) \(raw(""))")
        }

        // ---- E: queue played out, Play Next, then play (this queue unshuffled) ----
        model.play([b], startingAt: 0)
        player.state.shuffleMode = .off
        player.state.repeatMode = .none
        _ = await waitUpTo(20) { model.isPlaying }
        try? await Task.sleep(for: .seconds(2))
        model.scrub(to: (b.duration ?? 240) - 6)
        let e1 = await waitUpTo(30) { !model.isPlaying }
        try? await Task.sleep(for: .seconds(1.5))
        note("E1 played out -> paused=\(e1) \(modelState(model)) \(raw(""))")
        note("E2 model.addToQueue(c, .next) -> \(model.addToQueue(c, mode: .next)) upNext=\(titles(model.upNext))")
        model.togglePlayPause()
        try? await Task.sleep(for: .seconds(3))
        note("E3 togglePlayPause -> \(modelState(model)) \(raw("")) (current should be c: '\(c.title)')")
        player.pause()
        note("PROBE v8 DONE")
    }
}
