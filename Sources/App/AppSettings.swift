import Foundation
import SwiftUI

/// All user preferences, UserDefaults-backed. Rendered under Settings.
///
/// ObservableObject (not the newer @Observable macro) on purpose: these
/// are computed properties over UserDefaults, which macro-based tracking
/// cannot observe — so every setter fires `objectWillChange.send()` by
/// hand and views subscribe with `@EnvironmentObject`.
///
/// Concept: userdefaults → docs/concepts/userdefaults.md
final class AppSettings: ObservableObject {
    /// App-wide singleton so every screen reads and writes the same store.
    static let shared = AppSettings()

    /// Standard user defaults, kept as a one-letter shorthand below.
    private let d: UserDefaults

    /// Creates a settings view over a defaults store.
    ///
    /// The default parameter covers the app (the shared singleton over
    /// `.standard`); unit tests inject a private `UserDefaults(suiteName:)`
    /// so they never touch the simulator's accumulated app domain — a
    /// hosted test run shares that domain with the LIVE app, where
    /// stale keys from earlier runs made remove-then-read assertions
    /// racy (the same class of problem as the documented stale-sim-
    /// defaults gotcha). Same seam pattern as `RecentActivity`.
    ///
    /// - Parameter defaults: the backing store.
    init(defaults: UserDefaults = .standard) {
        self.d = defaults
    }

    /// Reads a Bool, returning `def` when the key is unset (first launch).
    private func bool(_ key: String, _ def: Bool) -> Bool { d.object(forKey: key) as? Bool ?? def }
    /// Reads an Int, returning `def` when the key is unset (first launch).
    private func int(_ key: String, _ def: Int) -> Int { d.object(forKey: key) as? Int ?? def }
    /// Writes the value under its key.
    private func store(_ v: Any, _ key: String) { d.set(v, forKey: key) }

    /// UserDefaults key strings gathered as constants — one namespace,
    /// no typo'd magic strings at call sites; the trailing comments
    /// document each value's encoding.
    private enum K {
        static let crt = "display.crt"
        static let scanlines = "display.scanlines"
        static let dimAfter = "display.dimAfter"      // seconds; 0 = never
        static let ambient = "display.ambient"        // ambient-light rendering on/off
        static let haptics = "wheel.haptics"
        static let scrollHaptics = "wheel.scrollHaptics" // 0 off 1 light 2 medium 3 strong
        static let buttonHaptics = "wheel.buttonHaptics" // 0 light 1 medium 2 heavy
        static let tickSounds = "wheel.tickSounds"
        static let infiniteTick = "wheel.infiniteTick"
        static let rubberBand = "wheel.rubberBand"
        static let tickType = "wheel.tickType"        // 0 classic 1 soft
        static let shuffle = "playback.shuffle"
        static let repeatMode = "playback.repeat"     // 0 off 1 all 2 one
        static let volumeSteps = "playback.volumeSteps"
        static let cameraFlash = "camera.flash"       // 0 off 1 on 2 auto
        static let cameraAspect = "camera.aspect"     // index into aspect list
        static let cameraLens = "camera.lens"         // 0 back 1 front
        static let theme = "device.theme"             // 0 black 1 silver
        static let fontScale = "display.fontScale"    // 0 small 1 standard 2 large
        static let songSort = "music.sort.songs"      // 0 title 1 artist 2 duration 3 recent
        static let albumSort = "music.sort.albums"    // 0 title 1 artist 2 recent
        static let albumTrackSort = "music.sort.albumTracks"          // 0 track order, then TrackSort.labels
        static let playlistTrackSort = "music.sort.playlistTracks"    // 0 playlist order, then TrackSort.labels
        static let noteFont = "notes.fontSize"        // points; note editor text
        static let audiobookVoicePrefix = "audiobook.voice."  // + engine id → per-engine voice
        static let audiobookSpeed = "audiobook.speed"     // index into AudiobookModel.speeds
        static let readAloudEngine = "readaloud.engine"  // "paradee" default; "pocket18"|"pocket100"
    }

    // MARK: Display

    /// CRT screen glow effect on/off.
    var crtEnabled: Bool {
        get { bool(K.crt, true) } set { objectWillChange.send(); store(newValue, K.crt) }
    }
    /// Scanline intensity 0–3 (off, subtle, medium, strong). Clamped at
    /// the read boundary (UserDefaults is untrusted input — a stale
    /// out-of-range value must not silently fall into a different
    /// intensity branch: a stored 7 used to render "medium" via
    /// CRTOverlay's default case instead of "strong") and on write.
    var scanlineIntensity: Int {
        get { min(3, max(0, int(K.scanlines, 2))) } set { objectWillChange.send(); store(min(3, max(0, newValue)), K.scanlines) }
    }
    /// Seconds of inactivity before the screen dims; 0 = never. Never
    /// negative on read or write — a negative would make every heartbeat
    /// read as "already dimmed".
    var dimAfterSeconds: Int {
        get { max(0, int(K.dimAfter, 0)) } set { objectWillChange.send(); store(max(0, newValue), K.dimAfter) }
    }
    /// Ambient-light rendering on/off: the device's fake lighting (LCD
    /// glass glare, wheel sheen, body specular) reacts to room
    /// brightness. Default on; sampling rides the existing heartbeat so
    /// it costs nothing extra.
    var ambientEnabled: Bool {
        get { bool(K.ambient, true) } set { objectWillChange.send(); store(newValue, K.ambient) }
    }

    // MARK: Audiobook (read aloud)

    /// Read Aloud TTS engine ("paradee" default — device-verified
    /// 2026-11-19, af_heart voice; "pocket18"/"pocket100" selectable).
    var readAloudEngine: String {
        get { d.string(forKey: K.readAloudEngine) ?? "paradee" }
        set { objectWillChange.send(); store(newValue, K.readAloudEngine) }
    }
    /// Read Aloud voice preset for ONE engine (key `audiobook.voice.<engine>`)
    /// so each engine remembers its own choice; "" = not chosen yet (use
    /// the engine's first preset).
    func audiobookVoice(engine: String) -> String {
        d.string(forKey: K.audiobookVoicePrefix + engine) ?? ""
    }
    /// Persists the chosen voice for an engine (see `audiobookVoice(engine:)`).
    func setAudiobookVoice(_ name: String, engine: String) {
        objectWillChange.send()
        store(name, K.audiobookVoicePrefix + engine)
    }
    /// Read-aloud speed index, clamped into `AudiobookModel.speeds` at
    /// the read boundary AND on write (the model WRAPS when cycling in
    /// the panel, but a stale stored index must never subscript out of
    /// range at restore time).
    var audiobookSpeedIndex: Int {
        get { min(max(0, int(K.audiobookSpeed, 1)), AudiobookModel.speeds.count - 1) }
        set {
            objectWillChange.send()
            store(min(max(0, newValue), AudiobookModel.speeds.count - 1), K.audiobookSpeed)
        }
    }

    // MARK: Clickwheel

    /// Master switch for wheel haptics.
    var hapticsEnabled: Bool {
        get { bool(K.haptics, true) } set { objectWillChange.send(); store(newValue, K.haptics) }
    }
    /// Scroll-tick haptic strength: 0 off, 1 light, 2 medium, 3 strong.
    /// Clamped at read (UserDefaults is untrusted — `WheelFeedback`
    /// indexes its intensity table with this value) and on write.
    var scrollingHaptics: Int {
        get { min(3, max(0, int(K.scrollHaptics, 3))) } set { objectWillChange.send(); store(min(3, max(0, newValue)), K.scrollHaptics) }
    }
    /// Button-press haptic strength: 0 light, 1 medium, 2 heavy. Clamped
    /// at read and write like its siblings.
    var buttonHaptics: Int {
        get { min(2, max(0, int(K.buttonHaptics, 2))) } set { objectWillChange.send(); store(min(2, max(0, newValue)), K.buttonHaptics) }
    }
    /// Audible click on each wheel detent.
    var tickSounds: Bool {
        get { bool(K.tickSounds, false) } set { objectWillChange.send(); store(newValue, K.tickSounds) }
    }
    /// Allow the wheel to keep ticking past the end of a list (list wraps).
    /// Off by default: lists stop at the ends like a real iPod.
    var infiniteTick: Bool {
        get { bool(K.infiniteTick, false) } set { objectWillChange.send(); store(newValue, K.infiniteTick) }
    }
    /// Play the rubber-band sound when ticking past the end of a list.
    var rubberBandTick: Bool {
        get { bool(K.rubberBand, true) } set { objectWillChange.send(); store(newValue, K.rubberBand) }
    }
    /// Use the softer tick sound variant while scrolling (vs. the regular tick).
    var softTick: Bool {
        get { int(K.tickType, 0) == 1 } set { objectWillChange.send(); store(newValue ? 1 : 0, K.tickType) }
    }

    // MARK: Playback

    /// Shuffle the playback queue.
    var shuffle: Bool {
        get { bool(K.shuffle, false) } set { objectWillChange.send(); store(newValue, K.shuffle) }
    }
    /// 0 off, 1 all, 2 one. Clamped at read and write.
    var repeatMode: Int {
        get { min(2, max(0, int(K.repeatMode, 0))) } set { objectWillChange.send(); store(min(2, max(0, newValue)), K.repeatMode) }
    }
    /// Volume change per wheel tick, in 0…1 volume units.
    var volumeStep: Double {
        get { Double(int(K.volumeSteps, 6)) / 100.0 } set { objectWillChange.send(); store(Int(newValue * 100), K.volumeSteps) }
    }

    // MARK: Camera

    /// 0 off, 1 on, 2 auto. Clamped at read and write.
    var cameraFlash: Int {
        get { min(2, max(0, int(K.cameraFlash, 2))) } set { objectWillChange.send(); store(min(2, max(0, newValue)), K.cameraFlash) }
    }
    /// Selected capture aspect ratio; index into `aspectRatios`.
    /// Clamped into the list at read AND write so a stale index can
    /// never subscript the ratio table out of range (the QA hook and
    /// the viewfinder both index with this).
    var cameraAspectIndex: Int {
        get { min(max(0, int(K.cameraAspect, 0)), Self.aspectRatios.count - 1) }
        set { objectWillChange.send(); store(min(max(0, newValue), Self.aspectRatios.count - 1), K.cameraAspect) }
    }
    /// True when the front lens is selected (persisted as the Int 0/1).
    var cameraFront: Bool {
        get { int(K.cameraLens, 0) == 1 } set { objectWillChange.send(); store(newValue ? 1 : 0, K.cameraLens) }
    }

    /// Capture aspect choices, display label paired with width/height.
    static let aspectRatios: [(label: String, value: CGFloat)] = [
        ("1:1", 1), ("4:3", 4.0 / 3.0), ("16:9", 16.0 / 9.0),
    ]

    // MARK: Text size

    /// 0 small, 1 standard, 2 large — scales menu text and row heights.
    /// Clamped at read and write; `fontLabels` is indexed by this value.
    var fontScale: Int {
        get { min(2, max(0, int(K.fontScale, 0))) } set { objectWillChange.send(); store(min(2, max(0, newValue)), K.fontScale) }
    }
    /// Display names for the three text sizes.
    static let fontLabels = ["Small", "Standard", "Large"]
    /// Scale multipliers matching `fontLabels` by index.
    static let fontScales: [CGFloat] = [0.85, 1.0, 1.18]
    /// Ready-to-use text scale factor for the current `fontScale`
    /// (index clamped into range).
    var fontMultiplier: CGFloat {
        Self.fontScales[min(max(0, fontScale), Self.fontScales.count - 1)]
    }

    // MARK: Notes

    /// Note editor text size in points (11…24). Clamped at read and
    /// write.
    var noteFontSize: Int {
        get { min(24, max(11, int(K.noteFont, 14))) } set { objectWillChange.send(); store(min(24, max(11, newValue)), K.noteFont) }
    }

    // MARK: Music sorting

    /// Sort order for the Songs list: 0 Title, 1 Artist, 2 Duration, 3 Recently Added.
    /// Clamped at read and write.
    var songSort: Int {
        get { min(3, max(0, int(K.songSort, 0))) } set { objectWillChange.send(); store(min(3, max(0, newValue)), K.songSort) }
    }
    /// Sort order for the Albums list: 0 Title, 1 Artist, 2 Recently Added.
    /// Clamped at read and write.
    var albumSort: Int {
        get { min(2, max(0, int(K.albumSort, 0))) } set { objectWillChange.send(); store(min(2, max(0, newValue)), K.albumSort) }
    }
    /// Sort order for an album's track list (the Sort By row above
    /// Shuffle): 0 Track Order, then `TrackSort.labels` by index.
    /// Clamped at read and write.
    var albumTrackSort: Int {
        get { min(TrackSort.maxIndex, max(0, int(K.albumTrackSort, 0))) }
        set { objectWillChange.send(); store(min(TrackSort.maxIndex, max(0, newValue)), K.albumTrackSort) }
    }
    /// Sort order for a playlist's track list: 0 Playlist Order, then
    /// `TrackSort.labels` by index. Clamped at read and write.
    var playlistTrackSort: Int {
        get { min(TrackSort.maxIndex, max(0, int(K.playlistTrackSort, 0))) }
        set { objectWillChange.send(); store(min(TrackSort.maxIndex, max(0, newValue)), K.playlistTrackSort) }
    }

    /// Device theme: 0 black, 1 silver. Clamped at read and write —
    /// Theme's color tables are indexed by this value.
    var theme: Int {
        get { min(1, max(0, int(K.theme, 0))) } set { objectWillChange.send(); store(min(1, max(0, newValue)), K.theme) }
    }
}
