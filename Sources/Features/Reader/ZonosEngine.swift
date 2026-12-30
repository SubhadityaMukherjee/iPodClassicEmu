import AVFoundation
import Foundation
import MLX
import NaturalLanguage
import OSLog
import Zonos3Core

/// Custom Read Aloud voices for the ZONOS3 engine. A voice is a 192-number
/// speaker vector distilled on this device from a reference recording
/// (`ZonosEngine.embedding(fromAudio:)`), stored as JSON under
/// `Documents/Voices/` so it is visible through Finder file sharing and can
/// be deleted from the Settings → Read Aloud → Voices panel (hold center).
/// Nothing is bundled: every voice comes from a file the user picked.
///
/// Concept: FileManager and the sandbox → docs/concepts/filemanager-and-sandbox.md
enum ZonosVoices {
    /// File extension of a stored voice.
    static let fileExtension = "json"

    /// Marker written into every voice file; a JSON file without it is
    /// refused on import/load so unrelated files dropped into the folder
    /// can't be mistaken for voices.
    static let formatMarker = "ipodclassic.zonos-voice/1"

    /// Test seam: when set, `directory` resolves here instead of Documents
    /// (the same `rootOverride` pattern `NotesStore` uses).
    static var directoryOverride: URL?

    /// `Documents/Voices/` (created on first use).
    static var directory: URL {
        let url = directoryOverride ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Voices", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Stored voice names, alphabetically. Only files that parse as voices
    /// count — anything else dropped into the folder is ignored.
    static func names() -> [String] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls
            .filter { $0.pathExtension == fileExtension }
            .map { $0.deletingPathExtension().lastPathComponent }
            .filter { embedding(named: $0) != nil }
            .sorted()
    }

    /// The speaker vector stored under `name`, or nil when the file is
    /// missing or not a voice file.
    static func embedding(named name: String) -> [Float]? {
        let url = directory.appendingPathComponent("\(name).\(fileExtension)")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["format"] as? String == formatMarker,
              let numbers = object["embedding"] as? [NSNumber]
        else { return nil }
        return numbers.map { $0.floatValue }
    }

    /// Deletes a stored voice; silent when it doesn't exist.
    static func delete(named name: String) {
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent("\(name).\(fileExtension)"))
    }

    /// Writes `embedding` under a name derived from `preferredName` (the
    /// picked file's name), uniquified with a number when taken.
    ///
    /// - Returns: the name the voice was stored under.
    static func store(_ embedding: [Float], preferredName: String) throws -> String {
        let base = sanitized(preferredName)
        var name = base
        var counter = 2
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(name).\(fileExtension)").path) {
            name = "\(base) \(counter)"
            counter += 1
        }
        let object: [String: Any] = ["format": formatMarker, "embedding": embedding]
        let data = try JSONSerialization.data(withJSONObject: object)
        try data.write(to: directory.appendingPathComponent("\(name).\(fileExtension)"), options: .atomic)
        return name
    }

    /// File name → voice name: extension dropped, underscores/hyphens and
    /// stray whitespace collapsed to single spaces, trimmed.
    private static func sanitized(_ fileName: String) -> String {
        let base = (fileName as NSString).deletingPathExtension
        let collapsed = base.split(whereSeparator: { $0 == "_" || $0 == "-" || $0.isWhitespace })
        let name = collapsed.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "Voice" : name
    }
}

/// Turns the model library's fatal error path into a recorded, recoverable
/// failure. MLX reports every internal error (a Metal command buffer that
/// failed, a shape mismatch) through ONE global C callback whose default
/// traps the process — on the 16e, locking the screen mid-synthesis killed
/// the app that way (SIGTRAP in `_mlx_error`, 2026-12-30) instead of letting
/// the audiobook's auto-restart retry. The replacement handler stores the
/// message and returns; `ZonosEngine` checks the record after each step and
/// rethrows it as a Swift error. The task-local `MLX.withError` can't be
/// used here: the error is raised from `asyncEval`'s own queue.
enum MLXFaultRecorder {
    /// A recorded fault: its sequence number and the library's message.
    struct Fault: Error, LocalizedError, Equatable {
        let sequence: Int
        let message: String
        var errorDescription: String? { message }
    }

    /// The recording target the C callback writes into (pointer-passed).
    final class Box {
        private let lock = NSLock()
        private var count = 0
        private var last: Fault?

        /// The most recent fault.
        var latest: Fault? {
            lock.lock(); defer { lock.unlock() }
            return last
        }

        func record(_ message: String) {
            lock.lock()
            count += 1
            last = Fault(sequence: count, message: message)
            lock.unlock()
            ReadAloudLog.log("MLX error #\(count): \(message)")
        }
    }

    /// The fault sequence number when a synthesis call started — a fault
    /// with a higher number happened during that call.
    private static var box = Box()
    private static var installed = false
    private static let installLock = NSLock()

    /// True once the handler is in place.
    static var isInstalled: Bool {
        installLock.lock(); defer { installLock.unlock() }
        return installed
    }

    /// Installs the non-fatal handler (idempotent) and returns the recorder.
    static func install() -> Box {
        installLock.lock(); defer { installLock.unlock() }
        if !installed {
            MLX.setErrorHandler(faultTrampoline, data: Unmanaged.passUnretained(box).toOpaque())
            installed = true
        }
        return box
    }

    /// Throws the fault recorded after `since`, if any.
    static func check(_ box: Box, since sequence: Int) throws {
        if let fault = box.latest, fault.sequence > sequence {
            throw fault
        }
    }

    /// C callback: `data` is the `Box`.
    private static let faultTrampoline: @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void =
        { message, data in
            let text = message.map { String(cString: $0) } ?? "unknown MLX error"
            if let data {
                Unmanaged<Box>.fromOpaque(data).takeUnretainedValue().record(text)
            }
        }
}

/// Chooses where ZONOS3 runs. iOS refuses GPU work from a background app —
/// locking the screen mid-synthesis gives "[METAL] Command buffer execution
/// failed: Insufficient Permission (to submit GPU work from background)
/// …BackgroundExecutionNotPermitted" even while audio is playing (device
/// log 2026-12-30) — and that is exactly when Read Aloud needs the model.
/// So the engine runs on the GPU while the app is active (≈ 2.4× real time
/// on a 16e) and on the CPU once it is backgrounded/locked (≈ 1.2×, still
/// faster than playback). The flag flips at `willResignActive`, before the
/// background transition completes, so no GPU evaluation STARTS during it;
/// one already in flight may fault, and the fault path retries on the CPU.
enum ZonosDevicePolicy {
    private static let lock = NSLock()
    private static var backgrounded = false

    /// QA hook `ZONOS_CPU=1`: CPU everywhere (the locked-screen behavior
    /// with the screen on).
    private static var forcedCPU: Bool {
        ProcessInfo.processInfo.environment["ZONOS_CPU"] == "1"
    }

    /// True when synthesis should run on the CPU.
    static var prefersCPU: Bool {
        if forcedCPU { return true }
        lock.lock(); defer { lock.unlock() }
        return backgrounded
    }

    /// Updates the lifecycle flag (app resigning active / entering
    /// background → true; becoming active → false).
    static func setBackground(_ background: Bool) {
        lock.lock(); defer { lock.unlock() }
        if backgrounded != background {
            backgrounded = background
            ReadAloudLog.log("ZONOS device → \(background ? "CPU (background)" : "GPU (active)")")
        }
    }
}

/// The ZONOS3-Mini speech model behind the `zonos3` Read Aloud engine:
/// weights on disk under `Application Support/FluidAudio/TTS/zonos3-mini/`,
/// downloaded file by file from a PINNED revision of
/// `mlx-community/ZONOS3-Mini-swift-ptq` (the Swift-port layout — ~1.28 GB).
///
/// Every method blocks and is meant to run off the main actor; one instance
/// serves one call at a time (a lock serializes load/embed/synthesize —
/// MLX evaluation is not concurrent here). `isLoaded` and `unload` never
/// touch that lock: they run on the main actor, and the synthesis thread
/// can hold the lock for a whole page (or a 60 s fault-retry wait) — the
/// main thread blocking on it twice got the app killed by the watchdog
/// (0x8BADF00D, 2026-12-30, screen locked mid-synthesis).
///
/// Device facts (16e, 2026-12-30): load ≈ 0.8 s, voice embedding ≈ 0.9 s,
/// steady synthesis 2.4–2.8× real time, peak ≈ 1.6 GB. With MLX's buffer
/// cache left uncapped the process is killed mid-synthesis at ≈ 2.6 GB, so
/// the cache is capped at launch of the first engine.
final class ZonosEngine {
    /// Hugging Face repository holding the Swift-port weights.
    static let repository = "mlx-community/ZONOS3-Mini-swift-ptq"

    /// Pinned revision (commit) of `repository` — a moving `main` could
    /// change `config.json` under weights this code no longer understands.
    static let revision = "6cfab0bb03478def1ac81efdf01735b96679417c"

    /// Every file of the checkpoint, relative to the model directory.
    static let files = [
        "config.json",
        "tokenizer.json",
        "lm/model.safetensors",
        "lm/text_rows.safetensors",
        "codec/model.safetensors",
        "speaker_encoder/model.safetensors",
    ]

    /// Total checkpoint size — the store's download-progress denominator
    /// (bytes on disk / this).
    static let expectedBytes: Int64 = 1_276_400_000

    /// MLX buffer-cache ceiling. The port's own measurements assume an
    /// uncapped pool on a Mac; on the phone that pool is what pushes the
    /// process over its memory limit during a long synthesis.
    static let cacheLimitBytes = 64 << 20

    /// Character ceiling for one synthesis call. A page is cut into groups
    /// of whole sentences at most this long: ~40 s of speech each, well
    /// under the model's 2 000-row (133 s) output limit, while keeping
    /// prosody continuous across several sentences.
    static let maxGroupChars = 900

    /// Gap inserted between groups (seconds).
    static let groupGapSeconds: Double = 0.1

    /// What a synthesis call does when the model library reports a fault:
    /// re-run its current group on the CPU after `faultSwitchDelaySeconds`
    /// (a GPU evaluation refused because the app was just backgrounded),
    /// and from then on re-try every `faultRetrySeconds` until
    /// `faultPatienceSeconds` are spent — only then does it throw, so the
    /// audiobook's own 5/10/15 s auto-restart ladder follows a full minute
    /// of patience instead of giving up seconds after a lock.
    static let faultPatienceSeconds: Double = 60
    static let faultRetrySeconds: Double = 5
    static let faultSwitchDelaySeconds: Double = 1

    /// The model directory for the pinned revision, under the store's TTS root.
    static func modelDirectory(root: URL) -> URL {
        root.appendingPathComponent("zonos3-mini/\(revision.prefix(12))", isDirectory: true)
    }

    /// True when every checkpoint file exists in `directory` (a `.part`
    /// file is an interrupted download, not a file).
    static func isComplete(in directory: URL) -> Bool {
        files.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    /// Download URL of one checkpoint file at the pinned revision.
    static func downloadURL(for file: String) -> URL {
        URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file)")!
    }

    private let lock = NSLock()
    private var tts: Zonos3TTS?
    private var cacheCapped = false
    /// The GPU as the default device (captured outside any CPU scope).
    private let gpuDevice = Device.defaultDevice()
    /// Guards the loaded flag and the load generation — never held long.
    private let flagLock = NSLock()
    private var loadedFlag = false
    /// Bumped by every `unload`; a `load` that started before the bump
    /// discards its result instead of installing a model that was just
    /// thrown away.
    private var loadGeneration = 0

    /// One instance per `ReadAloudVoiceStore` (plus tests).
    init() {}

    /// True once `load` succeeded (lock-free with respect to synthesis).
    var isLoaded: Bool {
        flagLock.lock(); defer { flagLock.unlock() }
        return loadedFlag
    }

    /// Loads the checkpoint in `directory` into memory (≈ 0.8 s warm on a
    /// 16e; the first launch after a download also pays file-cache reads).
    ///
    /// - Throws: `Zonos3Error` when a file is missing or malformed.
    func load(directory: URL) throws {
        flagLock.lock()
        let generation = loadGeneration
        flagLock.unlock()
        lock.lock(); defer { lock.unlock() }
        guard tts == nil else { return }
        if !cacheCapped {
            MLX.Memory.cacheLimit = Self.cacheLimitBytes
            cacheCapped = true
        }
        let recorder = MLXFaultRecorder.install()
        let loaded = try Zonos3TTS(directory: directory)
        MLX.Memory.clearCache()
        try MLXFaultRecorder.check(recorder, since: 0)
        flagLock.lock()
        let current = generation == loadGeneration
        if current { loadedFlag = true }
        flagLock.unlock()
        if current {
            tts = loaded
        } else {
            MLX.Memory.clearCache()
        }
    }

    /// Drops the loaded model (engine switch, Delete Model, a failed load).
    func unload() {
        flagLock.lock()
        loadedFlag = false
        loadGeneration += 1
        let generation = loadGeneration
        flagLock.unlock()
        // Dropping the model needs the synthesis lock — take it off the main thread.
        DispatchQueue.global(qos: .utility).async { [self] in
            lock.lock(); defer { lock.unlock() }
            flagLock.lock()
            let current = generation == loadGeneration
            flagLock.unlock()
            if current {
                tts = nil
                MLX.Memory.clearCache()
            }
        }
    }

    /// The 192-d speaker vector of a reference recording — any duration,
    /// sample rate or channel layout (the first 60 s are used, resampled to
    /// the model's 44.1 kHz mono through `AVAudioConverter`).
    ///
    /// - Throws: when the file can't be read or the model isn't loaded.
    func embedding(fromAudio url: URL) throws -> [Float] {
        lock.lock(); defer { lock.unlock() }
        guard let tts else {
            throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: "engine not ready"])
        }
        let samples = try Self.mono44k1Samples(fromAudio: url)
        let recorder = MLXFaultRecorder.install()
        let since = recorder.latest?.sequence ?? 0
        let vector = try Device.withDefaultDevice(Self.computeDevice()) {
            try tts.embedSpeaker(pcm44100: samples)
        }
        MLX.Memory.clearCache()
        try MLXFaultRecorder.check(recorder, since: since)
        return vector
    }

    /// Synthesizes `text` as 44.1 kHz mono PCM in `voice` (nil = the model
    /// picks a speaker). Long text is cut into sentence groups (see
    /// `maxGroupChars`) and the groups' audio joined with a short gap.
    ///
    /// The sampler seed is derived from the text, so the same page renders
    /// the same take every time (a re-render after a seek doesn't change
    /// voice delivery mid-page).
    ///
    /// - Throws: when the model isn't loaded or generation fails.
    func synthesize(text: String, voice: [Float]?) throws -> [Float] {
        lock.lock(); defer { lock.unlock() }
        guard let tts else {
            throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: "engine not ready"])
        }
        let recorder = MLXFaultRecorder.install()
        var options = SynthesisOptions()
        options.seed = Self.seed(for: text)
        var samples: [Float] = []
        let gap = [Float](repeating: 0, count: Int(Self.groupGapSeconds * 44_100))
        for (index, group) in Self.groups(in: text).enumerated() {
            if index > 0 { samples.append(contentsOf: gap) }
            var waited = 0.0
            var onCPU = ZonosDevicePolicy.prefersCPU
            ReadAloudLog.log("ZONOS synthesizing \(group.count) chars on the \(onCPU ? "CPU" : "GPU")")
            while true {
                let since = recorder.latest?.sequence ?? 0
                do {
                    let device = onCPU ? Device.cpu : gpuDevice
                    let result = try Device.withDefaultDevice(device) {
                        try tts.synthesize(
                            text: group, speakerEmbedding: voice, options: options,
                            onRow: { _ in try MLXFaultRecorder.check(recorder, since: since) })
                    }
                    // Stop on a fault rather than hand back half a page of garbage.
                    try MLXFaultRecorder.check(recorder, since: since)
                    samples.append(contentsOf: result.pcm)
                    MLX.Memory.clearCache()
                    break
                } catch let fault as MLXFaultRecorder.Fault {
                    MLX.Memory.clearCache()
                    let logger = Logger(subsystem: "com.ipodclassic.app", category: "tts")
                    // A GPU fault is the background refusal: switch, don't wait.
                    let switching = !onCPU
                    let delay = switching ? Self.faultSwitchDelaySeconds : Self.faultRetrySeconds
                    guard waited + delay <= Self.faultPatienceSeconds else {
                        logger.notice("zonos fault (giving up after \(Int(waited))s): \(fault.message, privacy: .public)")
                        ReadAloudLog.log("ZONOS fault, giving up after \(Int(waited))s: \(String(fault.message.prefix(160)))")
                        throw fault
                    }
                    logger.notice("zonos fault (retrying on \(switching ? "CPU" : "same device", privacy: .public) in \(Int(delay))s): \(fault.message, privacy: .public)")
                    ReadAloudLog.log("ZONOS fault, retrying on \(switching ? "CPU" : "the same device") in \(Int(delay))s: \(String(fault.message.prefix(160)))")
                    Thread.sleep(forTimeInterval: delay)
                    waited += delay
                    onCPU = true
                }
            }
        }
        return samples
    }

    /// The device a fresh call starts on under the current policy.
    private static func computeDevice() -> Device {
        ZonosDevicePolicy.prefersCPU ? .cpu : Device.defaultDevice()
    }

    /// Groups `text` into whole-sentence windows of at most `maxGroupChars`
    /// (a longer single sentence stands alone). Sentence boundaries come
    /// from `NLTokenizer`, which knows "Mr." is not an end.
    static func groups(in text: String) -> [String] {
        let normalized = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = normalized
        var sentences: [String] = []
        var start = normalized.startIndex
        tokenizer.enumerateTokens(in: normalized.startIndex..<normalized.endIndex) { range, _ in
            let piece = String(normalized[start..<range.upperBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { sentences.append(piece) }
            start = range.upperBound
            return true
        }
        let tail = String(normalized[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { sentences.append(tail) }

        var groups: [String] = []
        var current = ""
        for sentence in sentences {
            if current.isEmpty {
                current = sentence
            } else if current.count + 1 + sentence.count <= maxGroupChars {
                current += " " + sentence
            } else {
                groups.append(current)
                current = sentence
            }
        }
        if !current.isEmpty { groups.append(current) }
        return groups
    }

    /// Stable 64-bit seed from the text (FNV-1a) — same text, same take.
    static func seed(for text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash == 0 ? 1 : hash
    }

    /// Reads an audio file as 44.1 kHz mono Float32 (first 60 s).
    static func mono44k1Samples(fromAudio url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false),
            let converter = AVAudioConverter(from: file.processingFormat, to: target)
        else {
            throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: "Unsupported audio format"])
        }
        let maxFrames = AVAudioFrameCount(44_100 * 60)
        let totalFrames = AVAudioFrameCount(min(file.length, AVAudioFramePosition(maxFrames)))
        guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: max(totalFrames, 1)) else {
            throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: "Out of memory"])
        }
        try file.read(into: input, frameCount: totalFrames)
        let ratio = 44_100 / file.processingFormat.sampleRate
        let outCapacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 4_096
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outCapacity) else {
            throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: "Out of memory"])
        }
        var fed = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if fed { inputStatus.pointee = .endOfStream; return nil }
            fed = true
            inputStatus.pointee = .haveData
            return input
        }
        if status == .error {
            throw conversionError ?? CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: "Couldn't convert audio"])
        }
        guard let channel = output.floatChannelData?[0] else {
            throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: "Couldn't convert audio"])
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }
}
