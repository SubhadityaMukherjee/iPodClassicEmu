import AVFoundation
import CoreML
import FluidAudio
import Foundation
import Observation
import os
import UIKit

/// Read Aloud voice engines, selected in Settings → Read Aloud. All three
/// are English-only (user decision 2026-11-19) and all three chunk text at
/// SENTENCE level internally, so `AudiobookModel.render` feeds them whole
/// pages (`feedsWholePages`).
///
/// - **paradee** (default — device-verified on the 16e 2026-11-19):
///   Paradee-8M v1.2 (Kokoro-82M distilled) — 12 MB models + the Kokoro
///   English G2P frontend (~50 MB total), CPU-only by design, four voices
///   (bm_fable default, af_heart, bf_isabella, am_puck).
/// - **pocketSmall**: Kyutai Pocket TTS 18m (Oct 2026) — ~145 MB,
///   FlowLM on the Neural Engine via one MLState package, 21 English
///   "literary" voices, 24 kHz. Sentence chunks of ≤50 tokens.
/// - **pocket**: Kyutai Pocket TTS 100M, `english_2026-10` pack, int8 —
///   ~550 MB, richer prosody than the small models, same 26 voices.
/// - **zonos**: Zyphra ZONOS3-Mini via the Swift-MLX port vendored in
///   `Vendor/Zonos3Core` — ~1.28 GB, 44.1 kHz, on the GPU through MLX;
///   NO preset voices: every voice is a speaker vector the user distills
///   on this device from a reference recording (Settings → Read Aloud →
///   Voices → Add Voice). Device-verified 2026-12-30 on the 16e: loads in
///   ~0.8 s, synthesizes 2.4–2.8× real time, peaks ≈ 1.6 GB — but ONLY
///   with MLX's buffer cache capped (`ZonosEngine.cacheLimitBytes`); the
///   port's uncapped default gets the process killed mid-synthesis at
///   ≈ 2.6 GB, the same death as the removed MLX engines below. It has no
///   text normalizer on iOS (the port ships Zyphra's as a macOS-only
///   binary), so numbers and symbols are read as written.
///
/// History — engines that are GONE and why (do not re-add without new
/// evidence):
/// - **Supertonic3** (removed 2026-11-19): its CoreML text window caps
///   every synthesis chunk at 70 Latin characters
///   (`Supertonic3Constants.maxChunkLengthLatin` — WER degrades near the
///   128-token window), and each chunk is an independent inference with
///   ~0.4–0.7 s of baked leading/trailing silence. Any sentence longer
///   than ~70 chars is cut mid-sentence with ~1 s of dead air — it can
///   never read books smoothly.
/// - **Chatterbox Nano** (removed 2026-11-19): the pack downloads fine,
///   but CoreML fails to build the model executable on the 16e/iOS 27.3
///   ("failed to build model executable" with a complete pack) — the
///   T3/GPT2 GPU graphs don't build on A18-class hardware; same
///   graveyard as Kokoro. Also ~711 MB, over the user's size budget,
///   and its ~9.9 s/call output bucket would have forced the small-unit
///   pipeline.
/// - **Kokoro (FluidAudio KokoroAne)**: on iOS 27 both CoreML routes
///   terminate the process (libBNNS/MPSGraph, FluidAudio #889); "there is
///   currently no OS version or routing on iOS that is demonstrated safe
///   for long sessions".
/// - **MLX engines (qwen/breeze)**: SIGKILL at synthesis start on the
///   16e/iOS 27.3 (removed 2026-11-19) — uncapped MLX memory; the zonos
///   engine survives the same chip with the cache capped.
///
/// The store's `init` sweeps the caches of the dead engines (supertonic,
/// MLX, and the lowercase-rooted chatterbox tree).
@Observable
@MainActor
final class ReadAloudVoiceStore {
    static let shared = ReadAloudVoiceStore()

    /// The selectable TTS engines (see the class doc for sizes/status).
    enum Engine: String, CaseIterable {
        case pocketSmall = "pocket18"
        case pocket = "pocket100"
        case paradee = "paradee"
        case zonos = "zonos3"

        /// Settings-row label.
        var title: String {
            switch self {
            case .pocketSmall: return "Pocket 18m"
            case .pocket: return "Pocket 100M"
            case .paradee: return "Paradee 8M"
            case .zonos: return "ZONOS3-Mini"
            }
        }

        /// Approximate download size — progress denominator and labels.
        var expectedBytes: Int64 {
            switch self {
            case .pocketSmall: return 145_000_000
            case .pocket: return 550_000_000
            case .paradee: return 30_000_000  // 12 MB models + Kokoro G2P
            case .zonos: return ZonosEngine.expectedBytes
            }
        }

        /// Download button label with the engine's approximate size.
        var downloadLabel: String {
            let mb = expectedBytes / 1_000_000
            return "Download Now (~\(mb) MB)"
        }

        /// Voice presets of the engine (the store validates on use).
        var voices: [String] {
            switch self {
            case .pocketSmall, .pocket:
                // The 21 English "literary" voices shared by every Kyutai
                // pack (default "alba").
                return [
                    "alba", "anna", "azelma", "bill_boerst", "caro_davy",
                    "charles", "cosette", "eponine", "eve", "fantine",
                    "george", "jane", "javert", "jean", "marius", "mary",
                    "michael", "paul", "peter_yearsley", "stuart_bell", "vera",
                ]
            case .paradee:
                // bm_fable first = the default voice (user preference
                // 2026-11-19).
                return ["bm_fable", "af_heart", "bf_isabella", "am_puck"]
            case .zonos:
                // The user's distilled voices; never empty (callers index
                // [0]) — with none stored the row says so and synthesis
                // runs without a speaker (the model picks one).
                let names = ZonosVoices.names()
                return names.isEmpty ? ["No voice yet"] : names
            }
        }

        /// True when the engine chunks at sentence level internally and
        /// keeps prosody/audio state across its own chunks — `render`
        /// feeds them whole pages. False for engines with a small
        /// PER-CALL OUTPUT budget that need our `speechUnits` path with
        /// a reduced unit size.
        var feedsWholePages: Bool { true }

        /// Character ceiling for one synthesis call on the units path
        /// (200 fits every current engine; a future output-budgeted
        /// engine can lower it).
        var maxUnitChars: Int { 200 }
    }

    /// Download/load lifecycle, mirrored into the Settings screen and
    /// the download Live Activity.
    enum DownloadState: Equatable {
        /// Nothing on disk and no attempt made.
        case notStarted
        /// Weights arriving; the optional fraction (0…1) is nil when the
        /// engine gives no measurable progress yet.
        case downloading(progress: Double?)  // nil = indeterminate
        /// Files complete; weights being loaded/compiled into memory.
        case loading                          // weights into memory
        /// Ready to synthesize.
        case ready
        /// Download or load failed; the message is user-facing.
        case failed(String)
    }

    /// Selected engine (persisted; defaults to paradee — device-verified
    /// 2026-11-19). Switching drops whatever is in memory — the new
    /// engine downloads/loads on next use.
    var engine: Engine {
        get { Engine(rawValue: AppSettings.shared.readAloudEngine) ?? .paradee }
        set {
            guard newValue != engine else { return }
            AppSettings.shared.readAloudEngine = newValue.rawValue
            pocketSmallBackend = nil
            pocketBackend = nil
            paradeeBackend = nil
            zonosBackend = nil
            readyTask = nil
            stopProgressPolling()
            state = Self.hasCachedModel(newValue) ? .ready : .notStarted
        }
    }

    /// Current engine's state. Initialized from a DISK PROBE at store
    /// creation (not "notStarted") so an already-downloaded model never
    /// shows a bogus "Downloading…" — the fix for warm starts being
    /// mislabeled as downloads.
    private(set) var state: DownloadState =
        ReadAloudVoiceStore.hasCachedModel(
            Engine(rawValue: AppSettings.shared.readAloudEngine) ?? .paradee) ? .ready : .notStarted

    /// Shared cache root for every engine's downloads (the capital-case
    /// `FluidAudio` path the ASR models already use — the SDK's lowercase
    /// default collides on case-insensitive APFS).
    nonisolated static var ttsRoot: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("FluidAudio/TTS", isDirectory: true)
    }

    /// Engine weights on disk, keyed by the directories each downloader
    /// creates under `ttsRoot`. Pocket downloads land under
    /// `Models/pocket-tts-coreml/<pack>/`; Paradee splits across
    /// `paradee-8m-coreml/` (models, ~12 MB) and the shared Kokoro G2P
    /// in `kokoro/` (roughly the same again) — probing only the repo
    /// dir made a fully-downloaded Paradee read "Not downloaded"
    /// (2026-11-19).
    nonisolated private static func cacheDirs(_ engine: Engine) -> [URL] {
        switch engine {
        case .pocketSmall:
            // The SDK writes the v4 pack under `Models/pocket-tts/` even
            // though its repo id says pocket-tts-coreml — probe and purge
            // BOTH names so the row can't lie and Delete can't leak.
            return [
                ttsRoot.appendingPathComponent("Models/pocket-tts/v4/english_18m_2026-10"),
                ttsRoot.appendingPathComponent("Models/pocket-tts-coreml/v4/english_18m_2026-10"),
            ]
        case .pocket:
            return [
                ttsRoot.appendingPathComponent("Models/pocket-tts/v2.1/english_2026-10"),
                ttsRoot.appendingPathComponent("Models/pocket-tts-coreml/v2.1/english_2026-10"),
            ]
        case .paradee:
            return [
                ttsRoot.appendingPathComponent("paradee-8m-coreml"),
                ttsRoot.appendingPathComponent("kokoro"),
            ]
        case .zonos:
            return [ZonosEngine.modelDirectory(root: ttsRoot)]
        }
    }

    /// Cached = the engine's weights are mostly on disk (>50% of the
    /// expected pack size; the SDK resumes partial downloads, so a
    /// half-written pack legitimately re-enters `.downloading` later).
    nonisolated static func hasCachedModel(_ engine: Engine = selectedEngine()) -> Bool {
        cacheDirs(engine).reduce(Int64(0)) { $0 + dirBytes($1) } > engine.expectedBytes / 2
    }

    /// The persisted engine without touching actor-isolated state.
    nonisolated private static func selectedEngine() -> Engine {
        Engine(rawValue: AppSettings.shared.readAloudEngine) ?? .paradee
    }

    /// Voice presets of the currently selected engine (panel cycling).
    nonisolated static var voices: [String] { selectedEngine().voices }

    /// Download button label for the currently selected engine (wizard).
    nonisolated static var downloadLabel: String { selectedEngine().downloadLabel }

    /// Stored voice choice for an engine ("" = none; callers fall back
    /// to the engine's first preset). Per-engine so switching engines
    /// keeps each engine's chosen voice.
    nonisolated static func storedVoice(_ engine: Engine) -> String {
        AppSettings.shared.audiobookVoice(engine: engine.rawValue)
    }

    /// Persists the chosen voice for an engine (Settings → Voices panel).
    nonisolated static func setStoredVoice(_ name: String, for engine: Engine) {
        AppSettings.shared.setAudiobookVoice(name, engine: engine.rawValue)
    }

    /// Removes the selected engine's downloaded weights (frees disk) and
    /// resets state so Settings rows re-render as "Not downloaded".
    /// Paradee's delete also drops the shared Kokoro G2P (its only
    /// consumer — the Pocket engines tokenize raw text).
    func deleteDownloadedModel() {
        for dir in Self.cacheDirs(engine) {
            try? FileManager.default.removeItem(at: dir)
        }
        pocketSmallBackend = nil
        pocketBackend = nil
        paradeeBackend = nil
        zonosBackend = nil
        state = .notStarted
    }

    /// The loaded PocketTTS small backend (18m), nil until `prepare()`.
    private var pocketSmallBackend: PocketTtsSmallManager?
    /// The loaded PocketTTS 100M backend, nil until `prepare()`.
    private var pocketBackend: PocketTtsManager?
    /// The loaded Paradee backend, nil until `prepare()`.
    private var paradeeBackend: ParadeeManager?
    /// The ZONOS3 engine (weights + synthesizer), nil until `prepare()`.
    private var zonosBackend: ZonosEngine?
    /// In-flight prepare task — awaited by concurrent `prepare()` calls so
    /// the download happens once (single-flight).
    private var readyTask: Task<Void, Never>?
    /// Directory-size poller driving download progress.
    private var progressTask: Task<Void, Never>?

    /// Private: process-wide singleton (`ReadAloudVoiceStore.shared`).
    /// Sweeps the caches of the REMOVED engines — supertonic (~400 MB),
    /// the MLX engines (up to ~3.7 GB, `MLXAudio` root) and Chatterbox
    /// Nano (~711 MB, under the SDK's lowercase `fluidaudio` root) —
    /// their dirs are never written again, so deleting unconditionally
    /// hands the disk straight back to the user. QA hooks:
    /// `TTS_ENGINE=pocket18|pocket100|paradee` overrides the persisted
    /// engine at launch; `TTS_PURGE=<engine>` deletes that engine's cache
    /// at launch so a fresh download can be driven from env.
    private init() {
        if let raw = ProcessInfo.processInfo.environment["TTS_ENGINE"],
           let forced = Engine(rawValue: raw) {
            AppSettings.shared.readAloudEngine = forced.rawValue
        }
        if let raw = ProcessInfo.processInfo.environment["TTS_PURGE"],
           let purge = Engine(rawValue: raw) {
            for dir in Self.cacheDirs(purge) {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        // ZONOS3 must leave the GPU the moment the app leaves the foreground
        // (see `ZonosDevicePolicy`); willResignActive fires before the
        // background transition completes, so no GPU work starts during it.
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
            ZonosDevicePolicy.setBackground(true)
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            ZonosDevicePolicy.setBackground(true)
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            ZonosDevicePolicy.setBackground(false)
        }
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? fm.removeItem(at: Self.ttsRoot.appendingPathComponent("supertonic-3"))
        try? fm.removeItem(at: support.appendingPathComponent("MLXAudio"))
        try? fm.removeItem(at: support.appendingPathComponent("fluidaudio/Models/chatterbox-nano-coreml"))
    }

    /// Download + load the selected engine once (idempotent,
    /// single-flight). Manages state/Live Activity for all callers
    /// (reader, setup wizard, settings, QA hook). Compute routing:
    /// Pocket 18m is cpuOnly on the simulator (its ANE-MLState package
    /// can't run there — same lesson as supertonic's ANE buckets) and
    /// ANE on device; Pocket 100M keeps FluidAudio's measured defaults
    /// on device and avoids the ANE on the simulator; Paradee is
    /// cpuOnly everywhere (its LSTMs abort on the GPU).
    ///
    /// A REAL download (not cached) brackets itself with the idle timer
    /// disabled and a silent keep-alive player: a screen lock or app
    /// switch suspends the process and kills an unprotected multi-minute
    /// HuggingFace fetch (why the pocket models "didn't download" from
    /// Settings while paradee's 60 MB made it — 2026-11-19).
    func prepare() async throws {
        if isLoaded { return }
        if let readyTask {
            await readyTask.value
            if isLoaded { return }
            throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: statusMessage])
        }
        let current = engine
        let wasCached = Self.hasCachedModel(current)
        if wasCached {
            state = .loading
        } else {
            state = .downloading(progress: 0)
            LiveActivityManager.shared.downloadStarted()
            startProgressPolling(dirs: Self.cacheDirs(current))
        }
        // Suspension guards for real downloads only — cached loads take
        // seconds and don't need the screen held on.
        var downloadGuards: SilentKeepAlive?
        if !wasCached {
            await MainActor.run { UIApplication.shared.isIdleTimerDisabled = true }
            let keepAlive = SilentKeepAlive()
            keepAlive.start()
            downloadGuards = keepAlive
        }
        defer {
            if let downloadGuards {
                downloadGuards.stop()
                Task { @MainActor in UIApplication.shared.isIdleTimerDisabled = false }
            }
        }
        let log = Logger(subsystem: "com.ipodclassic.app", category: "tts")
        /// Shared success bookkeeping for the load task below.
        func succeed(_ via: String) {
            state = .ready
            if !wasCached { LiveActivityManager.shared.downloadFinished(success: true) }
            log.notice("tts \(current.rawValue, privacy: .public) ready \(via, privacy: .public) cached=\(wasCached, privacy: .public)")
        }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            do {
                try await self.loadBackend(current)
                succeed("direct")
            } catch let firstError {
                var finalError = firstError
                if wasCached {
                    // A CACHED pack that won't load is corrupt (truncated
                    // resume, half-written bundle) — purging and
                    // re-downloading from scratch is the only repair.
                    log.notice("tts \(current.rawValue, privacy: .public) cached load failed, purging: \(firstError.localizedDescription, privacy: .public)")
                    for dir in Self.cacheDirs(current) {
                        try? FileManager.default.removeItem(at: dir)
                    }
                    self.pocketSmallBackend = nil
                    self.pocketBackend = nil
                    self.paradeeBackend = nil
                    self.zonosBackend = nil
                    self.state = .downloading(progress: 0)
                    LiveActivityManager.shared.downloadStarted()
                    self.startProgressPolling(dirs: Self.cacheDirs(current))
                    do {
                        try await self.loadBackend(current)
                        succeed("after purge")
                        self.stopProgressPolling()
                        return
                    } catch let purgeError {
                        finalError = purgeError
                        Self.logDownloadFailure(current, purgeError)
                    }
                } else {
                    // A fresh download failing is usually transient
                    // (network blip, throttle); downloads resume, so one
                    // immediate retry is cheap.
                    log.notice("tts \(current.rawValue, privacy: .public) retrying after: \(firstError.localizedDescription, privacy: .public)")
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    do {
                        try await self.loadBackend(current)
                        succeed("after retry")
                        self.stopProgressPolling()
                        return
                    } catch let retryError {
                        finalError = retryError
                        Self.logDownloadFailure(current, retryError)
                    }
                }
                self.state = .failed(finalError.localizedDescription)
                if !wasCached { LiveActivityManager.shared.downloadFinished(success: false) }
                log.notice("tts \(current.rawValue, privacy: .public) failed: \(finalError.localizedDescription, privacy: .public)")
            }
            self.stopProgressPolling()
        }
        readyTask = task
        await task.value
        readyTask = nil
        if !isLoaded {
            throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: statusMessage])
        }
    }

    /// True when the selected engine's backend is resident in memory.
    private var isLoaded: Bool {
        switch engine {
        case .pocketSmall: return pocketSmallBackend != nil
        case .pocket: return pocketBackend != nil
        case .paradee: return paradeeBackend != nil
        case .zonos: return zonosBackend?.isLoaded == true
        }
    }

    /// Downloads (if needed) and loads the engine's backend. All engines
    /// cache under the shared `ttsRoot`.
    private func loadBackend(_ engine: Engine) async throws {
        switch engine {
        case .pocketSmall:
            guard pocketSmallBackend == nil else { return }
            #if targetEnvironment(simulator)
            let units: MLComputeUnits = .cpuOnly // no ANE in the simulator
            #else
            let units: MLComputeUnits = .cpuAndNeuralEngine
            #endif
            let manager = PocketTtsSmallManager(model: .english18m, computeUnits: units)
            try await manager.initialize(directory: Self.ttsRoot)
            pocketSmallBackend = manager
        case .pocket:
            guard pocketBackend == nil else { return }
            #if targetEnvironment(simulator)
            let units = PocketTtsComputeUnits.avoidNeuralEngine
            #else
            // Never schedule a stage on the GPU: the E5 compiler segfaults
            // building Pocket's GPU graphs on this A18/iOS 27.3 (4× SIGSEGV
            // inside CoreML makeProgramWithMemoryLayout, 2026-11-20, after a
            // reinstall evicted the warm compiled-model cache — the same
            // A18 failure family as Chatterbox/MLX). ANE carries the
            // transformer/flow stages, CPU carries mimi (its documented
            // fastest home).
            let units = PocketTtsComputeUnits(
                conditioner: .cpuAndNeuralEngine,
                flowLM: .cpuAndNeuralEngine,
                flowDecoder: .cpuAndNeuralEngine,
                mimiDecoder: .cpuOnly)
            #endif
            let manager = PocketTtsManager(
                defaultVoice: "alba", language: .english, directory: Self.ttsRoot,
                precision: .int8, placement: .gpu, computeUnits: units)
            try await manager.initialize()
            pocketBackend = manager
        case .paradee:
            guard paradeeBackend == nil else { return }
            let manager = ParadeeManager(
                version: .v12, variant: .int8, directory: Self.ttsRoot,
                computeUnits: .cpuOnly)
            try await manager.initialize()
            paradeeBackend = manager
        case .zonos:
            if let zonosBackend, zonosBackend.isLoaded { return }
            let directory = ZonosEngine.modelDirectory(root: Self.ttsRoot)
            if !ZonosEngine.isComplete(in: directory) {
                try await ZonosModelDownload.download(into: directory)
            }
            let engine = zonosBackend ?? ZonosEngine()
            zonosBackend = engine
            // Loading reads 1.28 GB and builds MLX graphs — off the main actor.
            try await Task.detached(priority: .userInitiated) {
                try engine.load(directory: directory)
            }.value
        }
    }

    /// Human-readable one-liner for settings/QA surfaces.
    var statusMessage: String {
        switch state {
        case .notStarted: return "Voice model not downloaded"
        case .downloading(let progress):
            return progress.map { String(format: "Downloading… %d%%", Int($0 * 100)) } ?? "Downloading…"
        case .loading: return "Loading voice model…"
        case .ready: return "Voice model ready ✓"
        case .failed(let message): return message
        }
    }

    /// The SDKs expose no download-progress callback; files stage into
    /// the cache dirs as they land, so poll their combined size against
    /// the pack's expected size. Only runs for real (non-cached)
    /// downloads.
    private func startProgressPolling(dirs: [URL]) {
        guard progressTask == nil else { return }
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                let bytes = dirs.reduce(Int64(0)) { $0 + Self.dirBytes($1) }
                let expected = Self.selectedEngine().expectedBytes
                let fraction = Double(bytes) / Double(max(expected, 1))
                await MainActor.run {
                    guard case .downloading = self?.state else { return }
                    self?.state = .downloading(progress: min(0.999, fraction))
                    LiveActivityManager.shared.downloadProgress(min(0.999, fraction))
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    /// Cancels and clears the progress poller (success, failure, or
    /// engine switch).
    private func stopProgressPolling() {
        progressTask?.cancel()
        progressTask = nil
    }

    /// Recursively sums file sizes under `dir` via a FileManager
    /// enumerator (cheap metadata walk, no file reads).
    nonisolated private static func dirBytes(_ dir: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    /// Appends a download failure to `Documents/.tts_download.log` —
    /// the Settings row is transient, so this durable line is how a
    /// user-driven failure gets diagnosed after the fact (pull the file
    /// from the device and read the exact engine error).
    nonisolated private static func logDownloadFailure(_ engine: Engine, _ error: Error) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent(".tts_download.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(stamp) \(engine.rawValue): \(error.localizedDescription)\n"
        if let handle = FileHandle(forWritingAtPath: url.path) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    /// Synthesizes one page (or speech unit) of text with the selected
    /// engine. All engines are English — `language` is accepted for the
    /// seam and applied as the pack's own English frontend.
    func synthesize(text: String, language: String, voiceName: String) async throws -> (samples: [Float], sampleRate: Int) {
        try await prepare()
        switch engine {
        case .pocketSmall:
            guard let backend = pocketSmallBackend else {
                throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: "engine not ready"])
            }
            let samples = try await backend.synthesizeSamples(text: text, voice: voiceName)
            return (samples, 24_000)
        case .pocket:
            guard let backend = pocketBackend else {
                throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: "engine not ready"])
            }
            let result = try await backend.synthesizeDetailed(text: text, voice: voiceName)
            return (result.samples, 24_000)
        case .paradee:
            guard let backend = paradeeBackend else {
                throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: "engine not ready"])
            }
            let voice = ParadeeVoice(rawValue: voiceName) ?? .bmFable
            let samples = try await backend.synthesize(text: text, voice: voice)
            return (samples, 24_000)
        case .zonos:
            guard let backend = zonosBackend else {
                throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: "engine not ready"])
            }
            // The port's API is synchronous and GPU-bound — run it off the
            // main actor. A voice file deleted after the model loaded just
            // drops to the model's own speaker.
            let voice = ZonosVoices.embedding(named: voiceName)
            let samples = try await Task.detached(priority: .userInitiated) {
                try backend.synthesize(text: text, voice: voice)
            }.value
            return (samples, 44_100)
        }
    }

    /// Distills a custom ZONOS3 voice from a picked audio file and stores
    /// it under the file's name (uniquified). Downloads/loads the engine
    /// first, like `synthesize`.
    ///
    /// - Returns: the name the voice was stored under.
    func addZonosVoice(fromAudio url: URL) async throws -> String {
        try await prepare()
        guard let backend = zonosBackend else {
            throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: "engine not ready"])
        }
        let vector = try await Task.detached(priority: .userInitiated) {
            try backend.embedding(fromAudio: url)
        }.value
        return try ZonosVoices.store(vector, preferredName: url.lastPathComponent)
    }

    /// Deletes a stored ZONOS3 voice; when it was the engine's default the
    /// default falls back to the first remaining voice.
    func deleteZonosVoice(named name: String) {
        ZonosVoices.delete(named: name)
        if ZonosVoices.embedding(named: Self.storedVoice(.zonos)) == nil {
            AppSettings.shared.setAudiobookVoice("", engine: Engine.zonos.rawValue)
        }
    }
}

/// Adapter to the audiobook seam so tests keep their mock.
///
/// `isReady` is answered from the store's state (disk-probe-initialized),
/// which is exactly the contract AudiobookModel needs to distinguish a
/// warm start from a download.
extension ReadAloudVoiceStore: AudiobookSynthesizerType {
    /// True when the engine's weights are loaded and cached — from the
    /// init-time disk probe, so warm starts never read false.
    var isReady: Bool { state == .ready }

    /// These engines chunk at sentence level themselves — the model feeds
    /// whole pages (see `Engine.feedsWholePages`).
    var feedsWholePages: Bool { engine.feedsWholePages }

    /// Units-path ceiling for the selected engine (200 for all current
    /// engines; an output-budgeted engine can lower it).
    var maxUnitChars: Int { engine.maxUnitChars }

    /// Seam counterpart of `prepare()` (download + load, idempotent).
    func ensureReady() async throws {
        try await prepare()
    }

    /// Seam counterpart of `synthesize(text:language:voiceName:)`.
    func synthesize(_ text: String, language: String, voiceName: String) async throws -> (samples: [Float], sampleRate: Int) {
        try await synthesize(text: text, language: language, voiceName: voiceName)
    }
}
