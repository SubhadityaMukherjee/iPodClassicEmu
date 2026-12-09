import SwiftUI
import UIKit
import UserNotifications
import AVFoundation

/// App entry point (`@main`). `init` runs the one-time bootstrap — audio
/// session, QA reset hooks, caches, terminate observer — and `body` hosts
/// the full-device UI and reacts to scene lifecycle.
///
/// Concept: swiftui-views-and-state → docs/concepts/swiftui-views-and-state.md
@main
struct iPodClassicApp: App {
    /// Root model, built once in `init` and owned for the app's whole
    /// lifetime. `@State` at App level is SwiftUI's owner-storage: the
    /// value exists before the first `body` evaluation and is never
    /// recreated across re-renders.
    ///
    /// Concept: swift-property-wrappers → docs/concepts/swift-property-wrappers.md
    @State private var model: AppModel
    /// System lifecycle signal (.active/.inactive/.background), observed
    /// to save state on background and heal alarms on foreground.
    @Environment(\.scenePhase) private var scenePhase

    /// One-shot bootstrap, ordered deliberately: the audio session must be
    /// active before any model reads volume, and RESET_DEFAULTS must clear
    /// storage before the model singletons are built (they would otherwise
    /// capture the stale values). Also sizes the shared URLCache for
    /// artwork, registers a terminate-time session save, and enables
    /// battery monitoring for the status-bar icon.
    ///
    /// Concept: AVAudioSession → docs/concepts/avfoundation-audio-session.md
    init() {
        // ApplicationMusicPlayer runs in-process and needs an active
        // .playback audio session or playback dies when the app
        // backgrounds. Configure once, before any model reads volume.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)

        // QA hook: RESET_DEFAULTS must run BEFORE AppModel (and the
        // settings/alarms singletons it holds) are created, or they would
        // read the stale persisted values.
        if ProcessInfo.processInfo.environment["RESET_DEFAULTS"] == "1",
           let bundle = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundle)
        }
        // QA hook: DIM_AFTER forces the idle-dim threshold in seconds
        // (screenshots / UI tests; the sim ignores injected defaults).
        if let s = ProcessInfo.processInfo.environment["DIM_AFTER"], let v = Int(s) {
            AppSettings.shared.dimAfterSeconds = v
        }
        _model = State(initialValue: AppModel())

        // Force-quit / crash insurance: scenePhase .background doesn't run
        // when the app is swiped away or killed, so persist the session on
        // terminate too. saveSession is idempotent. The observer block is
        // delivered on the main queue but isn't actor-isolated, and the
        // player model is @MainActor — hence the assertion.
        let sessionPlayer = model.player
        NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { sessionPlayer.saveSession() } }
        // Apple's artwork CDN serves long-lived cache headers, but the
        // default shared URLCache is tiny — album grids re-downloaded
        // covers on every scroll round-trip and relaunch. Give it room
        // (decoded bitmaps stay bounded by ArtworkLoader's NSCache).
        URLCache.shared = URLCache(
            memoryCapacity: 16 * 1024 * 1024,
            diskCapacity: 96 * 1024 * 1024,
            diskPath: "artwork-urlcache"
        )

        TimerNotifications.configureDelegate()
        AppModelRouter.shared.model = self.model
        UIDevice.current.isBatteryMonitoringEnabled = true

        // QA hook: QA_HEARTBEAT=1 starts a background-thread heartbeat
        // (Documents/.heartbeat.log, 0.5 s ticks + a main-response
        // probe). If main ever deadlocks, background ticks CONTINUE
        // while the main-alive lines stop — the file then proves
        // "process alive, main stuck" with a timeline (2026-12-06: the
        // camera→photos push froze the phone; the sim couldn't
        // reproduce it and there was no on-device evidence). Runs AFTER
        // all stored properties are initialized — `self` is off limits
        // before that.
        if ProcessInfo.processInfo.environment["QA_HEARTBEAT"] == "1" {
            startHeartbeatDiagnostic()
        }
    }

    /// QA_HEARTBEAT=1 diagnostic: a Foundation thread appends
    /// `tick <date>` to `Documents/.heartbeat.log` every 0.5 s, and each
    /// tick also schedules a `main-alive <date>` write onto the main
    /// queue. A healthy app logs both; a main-thread deadlock keeps the
    /// ticks coming while the main-alive lines stop — proof of a stuck
    /// main with a timeline, pulled via `devicectl copy`.
    private func startHeartbeatDiagnostic() {
        Thread.detachNewThread {
            let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(".heartbeat.log")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try? FileHandle(forWritingTo: url)
            guard let handle else { return }
            handle.seekToEndOfFile()
            while true {
                let stamp = ISO8601DateFormatter().string(from: Date())
                handle.write(Data("tick \(stamp)\n".utf8))
                DispatchQueue.main.async {
                    handle.write(Data("main-alive \(ISO8601DateFormatter().string(from: Date()))\n".utf8))
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }

    /// The single window: the full-device iPod UI plus scene-phase
    /// handling — persist the playback session on background; mark
    /// activity and refresh the music library on foreground.
    var body: some Scene {
        WindowGroup {
            DeviceView()
                .environment(model)
                .environmentObject(model.settings)
                .preferredColorScheme(.dark)
                .persistentSystemOverlays(.hidden)
                .statusBarHidden()
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .background:
                        // Persist what's playing so a relaunch restores it
                        // (queue, current track, position).
                        model.player.saveSession()
                    case .active:
                        // Returning to the foreground is activity. The
                        // process stays alive in the background (playback
                        // audio session), so idleSeconds keeps growing
                        // while away — without this the screen would come
                        // back already dimmed.
                        model.markActivity()
                        // Library may have changed while we were gone.
                        Task { await model.music.refreshIfStale() }
                        // URLs shared into "Add to Reader" while we were
                        // away become articles now.
                        Task { await ArticleIngest.ingestPending(into: model.reader) }
                    default:
                        break
                    }
                }
        }
    }
}
