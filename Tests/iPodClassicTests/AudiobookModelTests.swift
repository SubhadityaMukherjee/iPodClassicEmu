import AVFoundation
import XCTest
@testable import iPodClassic

/// Audiobook mode state machine: playback order, page sync, seek on wheel,
/// chapter advance, book end, pause/resume, and the language heuristic.
/// The audio backend is a controllable mock so no AVAudioEngine runs.
@MainActor
final class AudiobookModelTests: XCTestCase {

    // MARK: Mocks

    /// Always "ready"; distinct frame counts per text so assertions can
    /// tell buffers apart. `feedsWholePages` selects which render path
    /// the test drives (false = the speechUnits pipeline, true = the
    /// whole-page single call).
    private final class MockSynth: AudiobookSynthesizerType {
        var feedsWholePages = false
        private(set) var synthesized: [String] = []
        /// While true the NEXT synthesis call blocks until `release()` —
        /// holds the loop inside the warm-up window so tests can inspect it.
        var holdNext = false
        private var released = false
        func release() { released = true }

        var isReady: Bool { true }
        func ensureReady() async throws {}
        func synthesize(_ text: String, language: String, voiceName: String) async throws -> (samples: [Float], sampleRate: Int) {
            if holdNext {
                holdNext = false
                while !released { try await Task.sleep(nanoseconds: 5_000_000) }
            }
            synthesized.append(text)
            return (Array(repeating: Float(0.1), count: max(8, text.count * 2)), 24_000)
        }
    }

    /// Pages render until `finishPage()` marks the current one done —
    /// the loop polls isPlaying, exactly like the real AVAudioPlayer.
    private final class MockEngine: AudiobookAudioEngineType {
        var rate: Float = 1
        var onDebug: ((String) -> Void)?
        private(set) var played: [Int] = []      // frame lengths per play
        private(set) var pauseCount = 0
        private(set) var stopSeeks: [Bool] = []
        private(set) var stopCount = 0
        private(set) var playing = false
        private(set) var interrupted = false

        func ensureStarted() throws {}

        var isPlaying: Bool { playing }
        /// Non-zero so the loop's "audio actually rendered" guard passes.
        /// Non-zero so the loop's "audio actually rendered" guard passes.
        var fakePlaybackSeconds: Double = 30
        var playbackSeconds: Double { fakePlaybackSeconds }
        /// How many upcoming `start`s behave like a DEAD backend: start
        /// reports success but the page never renders and `resume` can't
        /// revive it. Each such start consumes one, so a test can make
        /// the backend heal after N failed attempts.
        var deadStarts = 0
        private var dead = false
        var seekRequested: Bool {
            get { interrupted }
            set { interrupted = newValue }
        }

        func start(_ buffer: AVAudioPCMBuffer) -> Bool {
            played.append(Int(buffer.frameLength))
            dead = deadStarts > 0
            if dead { deadStarts -= 1 }
            playing = !dead
            return true
        }

        /// Marks the current page finished (natural end).
        func finishPage() {
            playing = false
        }

        func pause() {
            pauseCount += 1
            playing = false
        }

        /// A dead page stays dead — that is what makes the loop's
        /// in-place recovery fail and fall through to a restart.
        func resume() {
            if !dead { playing = true }
        }

        func stopPlayback() {
            stopCount += 1
            playing = false
        }
    }

    /// Mutable fake of the book screen's provider side.
    private final class FakeProvider {
        var chapters: [[AudiobookSegment]]
        var chapter = 0
        var shownPage = 0

        init(chapters: [[AudiobookSegment]]) {
            self.chapters = chapters
        }

        func provider() -> AudiobookPageProvider {
            AudiobookPageProvider(
                segments: { [unowned self] in
                    chapters.indices.contains(chapter) ? chapters[chapter] : []
                },
                showPage: { [unowned self] in shownPage = $0 },
                currentPage: { [unowned self] in shownPage },
                stepChapter: { [unowned self] delta in
                    let next = chapter + delta
                    guard chapters.indices.contains(next) else { return false }
                    chapter = next
                    shownPage = 0
                    return true
                },
                language: { "en" }
            )
        }
    }

    private func seg(_ page: Int, _ text: String) -> AudiobookSegment {
        AudiobookSegment(page: page, text: text)
    }

    private func makeModel(_ engine: MockEngine, _ box: FakeProvider) -> AudiobookModel {
        let model = AudiobookModel(engine: engine, synthesis: MockSynth())
        model.start(provider: box.provider())
        return model
    }

    private func waitUntil(
        _ condition: @escaping () -> Bool, timeout: TimeInterval = 5, _ message: String = ""
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting: \(message)")
    }

    // MARK: Playback order + page sync

    func testPlaysSegmentsInOrderAndAdvancesChaptersToEnd() async throws {
        let engine = MockEngine()
        let box = FakeProvider(chapters: [
            [seg(0, "One sentence."), seg(1, "Two sentence."), seg(2, "Three sentence.")],
            [seg(0, "Chapter two sentence.")],
        ])
        let model = makeModel(engine, box)
        try await waitUntil({ model.state == .playing }, "loop started")

        // Page 0 first; the reader follows the spoken page.
        try await waitUntil({ engine.played.count == 1 }, "first play")
        XCTAssertEqual(box.shownPage, 0)
        engine.finishPage()

        try await waitUntil({ engine.played.count == 2 }, "second play")
        XCTAssertEqual(box.shownPage, 1)
        engine.finishPage()

        try await waitUntil({ engine.played.count == 3 }, "third play")
        XCTAssertEqual(box.shownPage, 2)
        engine.finishPage()

        // Chapter walked forward, its first page spoken, then book end → idle.
        try await waitUntil({ engine.played.count == 4 }, "chapter two play")
        XCTAssertEqual(box.chapter, 1)
        engine.finishPage()

        try await waitUntil({ model.state == .idle }, "book end")
        XCTAssertEqual(box.chapter, 2 - 1) // stayed on last chapter
        XCTAssertFalse(engine.played.contains(0))
    }

    func testEmptyChapterSkipsForward() async throws {
        let engine = MockEngine()
        let box = FakeProvider(chapters: [
            [],                       // blank chapter (image-only span)
            [seg(0, "Real sentence text.")],
        ])
        let model = makeModel(engine, box)
        try await waitUntil({ engine.played.count == 1 }, "skipped to chapter 1")
        XCTAssertEqual(box.chapter, 1)
        model.stop()
    }

    func testPauseResumeDoesNotStopLoop() async throws {
        let engine = MockEngine()
        let box = FakeProvider(chapters: [[seg(0, "A sentence."), seg(1, "B sentence.")]])
        let model = makeModel(engine, box)
        try await waitUntil({ engine.played.count == 1 }, "playing")

        model.togglePlayPause()
        XCTAssertEqual(model.state, .paused)
        XCTAssertEqual(engine.pauseCount, 1)

        model.togglePlayPause()
        XCTAssertEqual(model.state, .playing)
        model.stop()
    }

    // MARK: Seek (wheel while reading aloud)

    func testWheelSeekJumpsToShownPage() async throws {
        let engine = MockEngine()
        let box = FakeProvider(chapters: [[seg(0, "A sentence."), seg(1, "B sentence."), seg(2, "C sentence.")]])
        let model = makeModel(engine, box)
        try await waitUntil({ engine.played.count == 1 }, "playing page 0")

        // Wheel scrolls to the last page while the buffer is playing.
        box.shownPage = 2
        model.readerMoved()
        XCTAssertEqual(engine.interrupted, true)

        // The poll loop sees the seek request; the loop re-syncs to p2.
        try await waitUntil({ engine.played.count == 2 }, "resynced play")
        XCTAssertEqual(box.shownPage, 2)
        model.stop()
    }

    /// A model with millisecond timing, so the recovery paths (in-place
    /// resumes, the interruption grace, back-to-back auto-restarts) finish
    /// in well under a second instead of minutes.
    private func makeFastModel(_ engine: MockEngine, _ box: FakeProvider) -> AudiobookModel {
        let model = AudiobookModel(engine: engine, synthesis: MockSynth())
        model.pollInterval = 1_000_000
        model.restartDelay = { _ in 1_000_000 }
        model.start(provider: box.provider())
        return model
    }

    /// A dead backend (start succeeds, nothing ever renders) must NOT
    /// race through the book. It retries — in place, then three
    /// auto-restarts — and only then gives up with the failure, still on
    /// the page it died on.
    func testNoRenderedAudioRetriesThenFailsWithoutSkipping() async throws {
        let engine = MockEngine()
        engine.fakePlaybackSeconds = 0 // backend plays nothing
        engine.deadStarts = .max        // …and never heals
        let box = FakeProvider(chapters: [[seg(0, "A sentence."), seg(1, "B sentence.")]])
        let model = makeFastModel(engine, box)
        try await waitUntil({ engine.played.count == 1 }, "first play")
        try await waitUntil({ model.state == .failed("Audio playback failed") }, "restart budget exhausts")
        // Four starts, all of them the page it died on (page 0) — the
        // three auto-restarts re-play it; page 1 was never reached.
        XCTAssertEqual(engine.played.count, 4)
        XCTAssertEqual(box.shownPage, 0)
        model.stop()
    }

    /// The reason auto-restart exists: a backend that renders nothing
    /// once and then works again must recover on its own, resume the
    /// page it died on, and carry on — with no failure surfaced.
    func testNoRenderedAudioRecoversWhenBackendHeals() async throws {
        let engine = MockEngine()
        engine.fakePlaybackSeconds = 0
        engine.deadStarts = 1          // first start is dead, the next is fine
        let box = FakeProvider(chapters: [[seg(0, "A sentence."), seg(1, "B sentence.")]])
        let model = makeFastModel(engine, box)
        try await waitUntil({ engine.played.count == 1 }, "first play")
        // The backend heals: from here pages render normally.
        engine.fakePlaybackSeconds = 30
        try await waitUntil({ engine.played.count == 2 }, "restart re-played the dead page")
        XCTAssertEqual(box.shownPage, 0, "the restart resumes the page it died on, not the book's start")
        engine.finishPage()
        try await waitUntil({ engine.played.count == 3 }, "carried on to the next page")
        XCTAssertEqual(box.shownPage, 1)
        if case .failed = model.state { XCTFail("a healed backend must not surface a failure") }
        model.stop()
    }

    func testStopExitsToIdle() async throws {        let engine = MockEngine()
        let box = FakeProvider(chapters: [[seg(0, "A sentence.")]])
        let model = makeModel(engine, box)
        try await waitUntil({ engine.played.count == 1 }, "playing")
        model.stop()
        XCTAssertEqual(model.state, .idle)
        try await waitUntil({ engine.played.count == 1 }, "no further plays after stop")
    }

    // MARK: Settings cycling

    func testSpeedCyclesWrapAround() {
        let model = AudiobookModel(engine: MockEngine(), synthesis: MockSynth())
        model.speedIndex = AudiobookModel.speeds.count - 1
        model.speedIndex += 1
        XCTAssertEqual(model.speedIndex, 0)
        model.speedIndex -= 1
        XCTAssertEqual(model.speedIndex, AudiobookModel.speeds.count - 1)
        XCTAssertEqual(model.speedLabel, "2×")
    }

    /// The Settings per-engine voice is the single source of truth: a
    /// model created after the preference is set must adopt it, and an
    /// unknown/empty stored name falls back to the first preset.
    func testVoiceComesFromSettingsPerEngine() {
        let engineID = AppSettings.shared.readAloudEngine
        let presets = AudiobookModel.voices
        AppSettings.shared.setAudiobookVoice(presets.last!, engine: engineID)
        let model = AudiobookModel(engine: MockEngine(), synthesis: MockSynth())
        XCTAssertEqual(model.voiceName, presets.last!)
        AppSettings.shared.setAudiobookVoice("no-such-voice", engine: engineID)
        let fallback = AudiobookModel(engine: MockEngine(), synthesis: MockSynth())
        XCTAssertEqual(fallback.voiceName, presets[0])
        AppSettings.shared.setAudiobookVoice("", engine: engineID)
    }

    func testSpeedIndexAppliesRateToEngine() {
        let model = AudiobookModel(engine: MockEngine(), synthesis: MockSynth())
        model.speedIndex = 3 // 1.5×
        XCTAssertEqual(model.rate, 1.5, accuracy: 0.001)
    }

    // MARK: Sentence chunking (long-page synthesis)

    func testSentenceChunksShortTextStaysWhole() {
        let text = "One two three. Four five six."
        XCTAssertEqual(AudiobookModel.sentenceChunks(text), [text])
    }

    func testSentenceChunksSplitsLongTextOnSentenceBoundariesOnly() {
        let sentence = "The quick brown fox jumps over the lazy dog. "
        let text = String(repeating: sentence, count: 20) // ~900 chars
        let chunks = AudiobookModel.sentenceChunks(text, limit: 200)
        XCTAssertGreaterThan(chunks.count, 1)
        // Reassembly is lossless — no dropped sentences (paragraph-edge
        // whitespace is trimmed; content is exact).
        XCTAssertEqual(chunks.joined(), text.trimmingCharacters(in: .whitespacesAndNewlines))
        // Every break is at a sentence boundary. NLTokenizer sentence
        // tokens carry the trailing separator whitespace, so a chunk
        // STARTS cleanly at "The quick…" (never mid-sentence).
        for chunk in chunks.dropFirst() {
            XCTAssertTrue(chunk.hasPrefix("The quick"), "chunk started mid-sentence: \(chunk.prefix(30))")
        }
    }

    /// NO chunk may ever contain a newline — the engine reads "\n" as a
    /// hard stop and breaks prosody mid-flow ("sanitize these line
    /// breaks before hand"). Paragraph breaks end chunks instead.
    func testSentenceChunksNeverContainNewlines() {
        let paras = [
            String(repeating: "A paragraph sentence here. ", count: 8),
            String(repeating: "Second paragraph text follows. ", count: 8),
        ].joined(separator: "\n\n")
        let chunks = AudiobookModel.sentenceChunks(paras, limit: 150)
        XCTAssertGreaterThan(chunks.count, 2)
        for chunk in chunks {
            XCTAssertFalse(chunk.contains("\n"), "chunk carried a newline to the engine: \(chunk.prefix(40))…")
        }
        // Paragraph breaks are hard boundaries: no chunk spans both.
        XCTAssertFalse(chunks.contains { $0.contains("A paragraph") && $0.contains("Second paragraph") })
        // And nothing was dropped: every sentence survived.
        XCTAssertTrue(chunks.contains { $0.contains("A paragraph sentence here.") })
        XCTAssertTrue(chunks.contains { $0.contains("Second paragraph text follows.") })
    }

    /// Short pages strip newlines too (the early-return path).
    func testShortChunkAlsoStripsNewlines() {
        XCTAssertEqual(AudiobookModel.sentenceChunks("One line\nand another"),
                       ["One line and another"])
    }

    /// NLTokenizer knows "Mr."/"Dr." are not sentence ends — the old
    /// regex split chunks right after abbreviations and the voice
    /// dropped to end-of-sentence intonation mid-sentence.
    func testSentenceChunksDoesNotBreakAfterAbbreviations() {
        let text = "Mr. Smith arrived at Dr. Jones' office. He waited."
        let chunks = AudiobookModel.sentenceChunks(text, limit: 20)
        XCTAssertFalse(chunks.contains("Mr."), "chunk ended right after 'Mr.': \(chunks)")
        XCTAssertFalse(chunks.contains { $0.hasSuffix("Dr.") }, "chunk ended right after 'Dr.': \(chunks)")
        XCTAssertEqual(chunks.joined(), text)
    }

    /// A single sentence longer than the limit is split at WORD
    /// boundaries under the limit — never left oversized (an oversized
    /// synthesis call truncates its tail = whole words vanish) and
    /// never split mid-word.
    func testSentenceChunksSplitsOversizedSentenceAtWordBoundaries() {
        let text = String(repeating: "word ", count: 200) // 1000 chars, no terminators
        let chunks = AudiobookModel.sentenceChunks(text, limit: 100)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertEqual(chunks.joined(), text.trimmingCharacters(in: .whitespacesAndNewlines),
                       "reassembly must be lossless")
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.count, 101, "oversized chunk left intact: \(chunk.count)")
            XCTAssertFalse(chunk.hasSuffix("wo") && !chunk.hasSuffix("word "),
                           "split mid-word: …\(chunk.suffix(10))")
        }
    }

    // MARK: Speech units (sentence-sized synthesis + pause schedule)

    /// Units are sentence-sized and carry the deliberate pause schedule:
    /// 0.2 s between sentences, 0.45 s at a paragraph end.
    func testSpeechUnitsSplitPerSentenceWithPauseSchedule() {
        let text = "He opened the door and walked into the hallway. The corridor stretched beyond what he had first expected.\n\nDownstairs the kitchen sat full of warm morning light."
        let units = AudiobookModel.speechUnits(text)
        XCTAssertEqual(units.map(\.text), [
            "He opened the door and walked into the hallway.",
            "The corridor stretched beyond what he had first expected.",
            "Downstairs the kitchen sat full of warm morning light.",
        ])
        XCTAssertEqual(units.map(\.pauseAfter), [0.2, 0.45, 0.45])
    }

    /// Very short sentences merge into the next call ("Yes." "No."
    /// alone are unnatural single-word utterances).
    func testSpeechUnitsMergeVeryShortSentences() {
        let units = AudiobookModel.speechUnits("Yes. No. Perhaps that was always the answer.")
        XCTAssertEqual(units.count, 1)
        XCTAssertEqual(units[0].text, "Yes. No. Perhaps that was always the answer.")
    }

    /// A pathological unpunctuated run still splits UNDER the engine's
    /// internal chunk size (a bigger call gets re-chunked mid-sentence
    /// by the engine itself) — and never loses a word.
    func testSpeechUnitsSplitOversizedRunsUnderEngineLimit() {
        let text = String(repeating: "word ", count: 200) // 1000 chars, no terminators
        let units = AudiobookModel.speechUnits(text, maxChars: 200)
        XCTAssertGreaterThan(units.count, 1)
        for unit in units {
            XCTAssertLessThanOrEqual(unit.text.count, 200, "oversized unit left intact: \(unit.text.count)")
        }
        let words = units.map(\.text).joined(separator: " ").split(separator: " ")
        XCTAssertEqual(words.count, 200, "reassembly must be lossless")
        XCTAssertTrue(units.contains { $0.pauseAfter == 0.08 }, "clause splits carry the short in-sentence pause")
    }

    /// An over-long sentence prefers its last clause break (comma,
    /// semicolon…) over an arbitrary space — the cut reads as a natural
    /// clause pause, not a stop.
    func testSpeechUnitsPreferClauseBreaksWhenSplitting() {
        let text = String(repeating: "plain ", count: 25) + ", " + String(repeating: "more ", count: 15) + "words."
        let units = AudiobookModel.speechUnits(text, maxChars: 200)
        XCTAssertEqual(units.count, 2)
        XCTAssertTrue(units[0].text.hasSuffix(","), "first piece should end at the clause break: …\(units[0].text.suffix(20))")
        XCTAssertTrue(units[1].text.hasPrefix("more"), "second piece starts after the break")
        XCTAssertEqual(units[0].pauseAfter, 0.08)
    }

    /// The engine bakes silence into the edges of every call — the trim
    /// removes it (keeping a pad), and all-silence input yields nothing.
    func testTrimmedStripsBakedEdgeSilence() {
        let rate = 24_000
        let lead = [Float](repeating: 0, count: rate / 2)       // 0.5 s baked silence
        let audible = [Float](repeating: 0.4, count: rate)       // 1 s speech
        let trail = [Float](repeating: 0, count: rate * 3 / 4)   // 0.75 s baked silence
        let out = AudiobookModel.trimmed(lead + audible + trail, sampleRate: rate)
        // Audible span + two 40 ms pads, within rounding of the pad math.
        XCTAssertEqual(Double(out.count), Double(rate + 2 * (rate * 40 / 1000)), accuracy: 300.0)
        XCTAssertEqual(AudiobookModel.trimmed([Float](repeating: 0, count: 1_000), sampleRate: rate), [])
    }

    /// The render path synthesizes per SENTENCE UNIT, not one giant
    /// call per page — one call per page let the engine re-chunk
    /// internally mid-sentence (the pauses-every-sentence bug).
    func testRenderSynthesizesSentenceUnitsNotWholePages() async {
        let synth = MockSynth() // feedsWholePages = false
        let engine = MockEngine()
        let model = AudiobookModel(engine: engine, synthesis: synth)
        let sentences = (0..<6).map { "Sentence number \($0) stands alone as a complete spoken sentence." }
        let provider = FakeProvider(chapters: [[AudiobookSegment(page: 0, text: sentences.joined(separator: " "))]])
        model.start(provider: provider.provider())
        for _ in 0..<150 {
            if engine.played.count == 1 { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        model.stop()
        XCTAssertGreaterThanOrEqual(synth.synthesized.count, 5,
                                    "page was synthesized as \(synth.synthesized.count) call(s)")
        for text in synth.synthesized {
            XCTAssertFalse(text.contains("\n"), "unit carried a hard newline to the engine")
            XCTAssertLessThanOrEqual(text.count, 201, "unit oversized: \(text.count)")
        }
    }

    /// Engines with a per-call output budget (Chatterbox Nano, ~9.9 s)
    /// pass a reduced unit ceiling; the splitter must honor it at
    /// clause/word boundaries, never mid-word.
    func testSpeechUnitsHonorReducedMaxChars() {
        let long = "The committee deliberated extensively, weighing every possible consequence, before concluding that nothing whatsoever could be done about the situation that had developed over the previous decade."
        let units = AudiobookModel.speechUnits(long, maxChars: 140)
        XCTAssertFalse(units.isEmpty)
        for u in units where !u.text.isEmpty {
            XCTAssertLessThanOrEqual(u.text.count, 141, "unit oversized at maxChars 140: \(u.text.count)")
        }
        XCTAssertEqual(units.map(\.text).joined(separator: " ")
            .replacingOccurrences(of: " ,", with: ","), long,
            "units must reassemble the sentence without dropping words")
    }

    /// Whole-page engines (Pocket, Paradee — sentence-level internal
    /// chunking with seamless audio state) get the ENTIRE normalized
    /// page in one call; our unit-splitting must not pre-chop their
    /// prosody.
    func testRenderFeedsWholePagesInOneCall() async {
        let synth = MockSynth()
        synth.feedsWholePages = true
        let engine = MockEngine()
        let model = AudiobookModel(engine: engine, synthesis: synth)
        let sentences = (0..<6).map { "Sentence number \($0) stands alone as a complete spoken sentence." }
        let wrapped = sentences.joined(separator: " ") + "\n\nFinal paragraph line wraps\nacross two lines."
        let provider = FakeProvider(chapters: [[AudiobookSegment(page: 0, text: wrapped)]])
        model.start(provider: provider.provider())
        for _ in 0..<150 {
            if engine.played.count == 1 { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        model.stop()
        XCTAssertEqual(synth.synthesized.count, 1, "whole-page engine got \(synth.synthesized.count) calls")
        XCTAssertEqual(synth.synthesized.first,
                       AudiobookModel.normalizeForSpeech(wrapped),
                       "engine must receive the page exactly as normalized (wrapped lines joined, paragraph break kept)")
    }

    // MARK: Speech normalization (wrapped lines are hard stops to TTS)

    func testNormalizeForSpeechJoinsWrappedLines() {
        let pdfLineWrapped = "The quick brown\nfox jumps over\nthe lazy dog."
        XCTAssertEqual(AudiobookModel.normalizeForSpeech(pdfLineWrapped),
                       "The quick brown fox jumps over the lazy dog.")
    }

    func testNormalizeForSpeechRejoinsHyphenatedWords() {
        XCTAssertEqual(AudiobookModel.normalizeForSpeech("the concen-\ntration of"),
                       "the concentration of")
    }

    func testNormalizeForSpeechPreservesParagraphBreaks() {
        XCTAssertEqual(AudiobookModel.normalizeForSpeech("First para.\n\nSecond para.\n\n\nThird."),
                       "First para.\n\nSecond para.\n\nThird.")
    }

    func testNormalizeForSpeechStripsSoftHyphensAndSpaceRuns() {
        XCTAssertEqual(AudiobookModel.normalizeForSpeech("be\u{00AD}autiful   wide     spaces"),
                       "beautiful wide spaces")
    }

    /// The synthesized text must be normalized first — a hard newline
    /// in a chunk makes the engine stop mid-sentence (PDFKit page.string
    /// wraps every visual line).
    func testSynthesisReceivesNormalizedText() async {
        let synth = MockSynth()
        let model = AudiobookModel(engine: MockEngine(), synthesis: synth)
        let wrapped = Array(repeating: "A wrapped line of text\n", count: 30).joined()
        let provider = FakeProvider(chapters: [[AudiobookSegment(page: 0, text: wrapped)]])
        model.start(provider: provider.provider())
        // Wait for the (mock) engine to synthesize, then stop the session.
        var synthesized = false
        for _ in 0..<150 {
            if !synth.synthesized.isEmpty { synthesized = true; break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        model.stop()
        XCTAssertTrue(synthesized, "synthesis never ran")
        for chunk in synth.synthesized {
            XCTAssertFalse(chunk.contains("\n"), "chunk carried a hard newline to the engine: \(chunk.prefix(40))…")
        }
    }

    // MARK: Reader-echo guard

    /// A delayed page-settling callback reporting the page the loop is
    /// ALREADY speaking must not interrupt it — that same-page echo
    /// restarted pages mid-sentence (audible break + repeat).
    func testSamePageReaderEchoIsIgnored() async {
        let engine = MockEngine()
        let model = AudiobookModel(engine: engine, synthesis: MockSynth())
        let provider = FakeProvider(chapters: [[AudiobookSegment(page: 3, text: "Page three's spoken text.")]])
        model.start(provider: provider.provider())
        // Wait until the loop is playing page 3.
        for _ in 0..<200 {
            if engine.playing, model.page == 3 { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(engine.playing, "loop never started playing")
        let stopsBefore = engine.stopCount

        model.readerMoved(to: 3)   // echo of our own page turn
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(engine.stopCount, stopsBefore, "same-page echo interrupted playback")
        XCTAssertFalse(engine.seekRequested, "same-page echo raised a seek flag")

        model.readerMoved(to: 4)   // a genuine move still seeks
        XCTAssertTrue(engine.seekRequested, "genuine page move must seek")
        model.stop()
    }

    /// Straddling sentences move wholly into the segment where they
    /// start — page buckets must not cut sentences into separate
    /// syntheses ("was <break> overwhelmed").
    func testSentenceAlignedMovesStraddlers() {
        let segs = [
            AudiobookSegment(page: 0, text: "When once he descended was"),
            AudiobookSegment(page: 1, text: "overwhelmed by tree-trunks. Whilst assisting them he was beguiled by"),
            AudiobookSegment(page: 2, text: "them. Later the story continues. And ends."),
        ]
        let out = AudiobookModel.sentenceAligned(segs)
        XCTAssertEqual(out.count, 3)
        XCTAssertEqual(out[0].text, "When once he descended was overwhelmed by tree-trunks.")
        XCTAssertEqual(out[1].text, "Whilst assisting them he was beguiled by them.")
        XCTAssertEqual(out[2].text, "Later the story continues. And ends.")
        // No mid-sentence segment tails except possibly the last.
        for seg in out.dropLast() {
            XCTAssertTrue(seg.text.hasSuffix("."), "segment ended mid-sentence: \(seg.text.suffix(30))")
        }
    }

    /// Already sentence-aligned segments pass through unchanged.
    func testSentenceAlignedIsNoOpForCleanBoundaries() {
        let segs = [
            AudiobookSegment(page: 0, text: "First full sentence."),
            AudiobookSegment(page: 1, text: "Second full sentence."),
        ]
        XCTAssertEqual(AudiobookModel.sentenceAligned(segs).map(\.text), segs.map(\.text))
    }

    /// A segment that empties out (everything moved to its predecessor)
    /// is dropped, not spoken as a silent page.
    func testSentenceAlignedDropsEmptiedSegments() {
        let segs = [
            AudiobookSegment(page: 0, text: "A sentence that runs over the page"),
            AudiobookSegment(page: 1, text: "edge entirely."),
            AudiobookSegment(page: 2, text: "Next page starts here."),
        ]
        let out = AudiobookModel.sentenceAligned(segs)
        XCTAssertEqual(out.map(\.page), [0, 2])
        XCTAssertEqual(out[0].text, "A sentence that runs over the page edge entirely.")
    }

    // MARK: Language heuristic

    func testLanguageDetection() {        let english = "The quick brown fox jumps over the lazy dog and then rests with his friends in the shade of the old tree."
        let dutch = "De hond rent door het park en de kinderen spelen met de bal in het groene gras voor het huis van hun oma."
        let german = "Der Hund läuft durch den Park und die Kinder spielen mit dem Ball auf dem grünen Rasen vor dem Haus."
        XCTAssertEqual(AudiobookLanguage.detect(english), "en")
        XCTAssertEqual(AudiobookLanguage.detect(dutch), "nl")
        XCTAssertEqual(AudiobookLanguage.detect(german), "de")
        // Too short to judge — default English.
        XCTAssertEqual(AudiobookLanguage.detect("Hello."), "en")
        // Numbers/names only — default English.
        XCTAssertEqual(AudiobookLanguage.detect("Chapter 12 page 47 1888 23 91 44"), "en")
    }

    // MARK: Warm-up window + Live Activity

    /// Records every Live Activity call in order (the model's sink seam).
    private final class RecordingSink: AudiobookActivitySink {
        private(set) var events: [String] = []
        func audiobookStarted(title: String) { events.append("started:\(title)") }
        func audiobookUpdate(status: String, title: String, paused: Bool) {
            events.append("update:\(paused ? "paused " : "")\(status)")
        }
        func audiobookEnded() { events.append("ended") }
        func audiobookFailed(reason: String, title: String) { events.append("failed:\(reason)") }
    }

    /// Opens the card and holds the first synthesis so the session sits in
    /// its warm-up window.
    private func makeWarmingModel(_ engine: MockEngine, _ sink: RecordingSink,
                                  synth: MockSynth? = nil) -> (AudiobookModel, FakeProvider) {
        let synth = synth ?? MockSynth()
        synth.holdNext = true
        let box = FakeProvider(chapters: [[seg(0, "First sentence."), seg(1, "Second sentence.")]])
        let model = AudiobookModel(engine: engine, synthesis: synth, activity: sink)
        model.start(provider: box.provider(), title: "QA Book")
        return (model, box)
    }

    func testWarmUpOpensBeforeAnythingSoundsAndClosesWhenAudioStarts() async throws {
        let engine = MockEngine()
        let synth = MockSynth()
        let sink = RecordingSink()
        let (model, box) = makeWarmingModel(engine, sink, synth: synth)

        // Synchronously after start: the card is up and the warm-up window
        // is open — before the engine has loaded or a page was rendered.
        XCTAssertTrue(model.isWarmingUp, "the gap before the first word must be labelled, not 'Reading'")
        XCTAssertEqual(model.statusText, "Warming up…")
        XCTAssertEqual(sink.events.first, "started:QA Book")

        try await waitUntil({ synth.holdNext == false }, "synthesis entered")
        XCTAssertTrue(model.isWarmingUp)
        XCTAssertTrue(sink.events.contains { $0.hasPrefix("update:") && $0.contains("Warming up") },
                      "the lock-screen card shows the warm-up, not a reading state")

        synth.release()
        try await waitUntil({ engine.played.count == 1 }, "audio started")
        XCTAssertFalse(model.isWarmingUp, "audio started — the window closes")
        XCTAssertEqual(model.statusText, "Reading page 1")
        XCTAssertEqual(box.shownPage, 0)
        model.stop()
    }

    func testPrefetchedPageStartsWithoutAWarmUpFlash() async throws {
        let engine = MockEngine()
        let synth = MockSynth()
        let sink = RecordingSink()
        let (model, box) = makeWarmingModel(engine, sink, synth: synth)
        synth.release()
        try await waitUntil({ engine.played.count == 1 }, "audio started")
        XCTAssertFalse(model.isWarmingUp)

        // The next page was prefetched while page 1 played, so it starts
        // with no warm-up at all (no breathing flash between pages).
        synth.holdNext = false
        try await waitUntil({ synth.synthesized.count == 2 }, "page 2 prefetched")
        engine.finishPage()
        try await waitUntil({ engine.played.count == 2 }, "page 2 playing")
        XCTAssertFalse(model.isWarmingUp)
        XCTAssertEqual(box.shownPage, 1)
        model.stop()
    }

    func testActivityFollowsPauseResumeStopAndNaturalEnd() async throws {
        let engine = MockEngine()
        let synth = MockSynth()
        let sink = RecordingSink()
        let (model, box) = makeWarmingModel(engine, sink, synth: synth)
        synth.release()
        try await waitUntil({ engine.played.count == 1 }, "audio started")

        model.togglePlayPause()
        XCTAssertEqual(model.state, .paused)
        XCTAssertTrue(sink.events.contains { $0.hasPrefix("update:paused ") })
        XCTAssertFalse(model.isWarmingUp)

        model.togglePlayPause()
        XCTAssertTrue(sink.events.contains { $0.contains("Reading page 1") && !$0.contains("paused") })
        XCTAssertEqual(box.shownPage, 0)

        model.stop()
        XCTAssertEqual(sink.events.last, "ended", "leaving Read Aloud dismisses the card")

        // Book read to its end: the card must not outlive the session.
        let sink2 = RecordingSink()
        let engine2 = MockEngine()
        let box2 = FakeProvider(chapters: [[seg(0, "Only sentence.")]])
        let model2 = AudiobookModel(engine: engine2, synthesis: MockSynth(), activity: sink2)
        model2.start(provider: box2.provider(), title: "Short Book")
        try await waitUntil({ engine2.played.count == 1 }, "playing")
        engine2.finishPage()
        try await waitUntil({ model2.state == .idle }, "book end")
        XCTAssertEqual(sink2.events.last, "ended")
        XCTAssertFalse(model2.isWarmingUp)
    }
}
