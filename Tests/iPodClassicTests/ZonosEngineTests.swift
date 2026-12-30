import XCTest
@testable import iPodClassic

/// ZONOS3 engine bookkeeping that needs no model: page → sentence groups,
/// the text-derived seed, and the stored-voice files.
final class ZonosEngineTests: XCTestCase {
    /// Per-test voice folder (the `directoryOverride` seam).
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("zonos-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        ZonosVoices.directoryOverride = root
    }

    override func tearDownWithError() throws {
        ZonosVoices.directoryOverride = nil
        try? FileManager.default.removeItem(at: root)
    }

    func testGroupsKeepWholeSentencesWithinLimit() {
        let sentences = (1...20).map { "Sentence number \($0) says something reasonably long about the weather today." }
        let groups = ZonosEngine.groups(in: sentences.joined(separator: " "))
        XCTAssertEqual(groups.joined(separator: " "), sentences.joined(separator: " "))
        XCTAssertGreaterThan(groups.count, 1)
        XCTAssertTrue(groups.allSatisfy { $0.count <= ZonosEngine.maxGroupChars })
        // No group ends mid-sentence: each ends with a period.
        XCTAssertTrue(groups.allSatisfy { $0.hasSuffix(".") })
    }

    func testGroupsJoinWrappedLinesAndHandleShortText() {
        XCTAssertEqual(ZonosEngine.groups(in: "A line\nbroken mid\nsentence."), ["A line broken mid sentence."])
        XCTAssertEqual(ZonosEngine.groups(in: "  \n "), [])
        XCTAssertEqual(ZonosEngine.groups(in: "One."), ["One."])
    }

    func testSeedIsStableAndTextSensitive() {
        XCTAssertEqual(ZonosEngine.seed(for: "same page"), ZonosEngine.seed(for: "same page"))
        XCTAssertNotEqual(ZonosEngine.seed(for: "same page"), ZonosEngine.seed(for: "other page"))
        XCTAssertNotEqual(ZonosEngine.seed(for: ""), 0)
    }

    func testVoiceStoreLoadDeleteAndUniqueNames() throws {
        XCTAssertTrue(ZonosVoices.names().isEmpty)
        XCTAssertNil(ZonosVoices.embedding(named: "clip_A"))
        let vector = (0..<192).map { Float($0) / 192 }
        XCTAssertEqual(try ZonosVoices.store(vector, preferredName: "clip_A.wav"), "clip A")
        XCTAssertEqual(try ZonosVoices.store(vector, preferredName: "clip_A.wav"), "clip A 2")
        XCTAssertEqual(try ZonosVoices.store(vector, preferredName: "___"), "Voice")
        XCTAssertEqual(ZonosVoices.names(), ["Voice", "clip A", "clip A 2"])
        XCTAssertEqual(ZonosVoices.embedding(named: "clip A"), vector)
        // A file that isn't a voice can't be loaded as one.
        try Data("{\"hello\": 1}".utf8).write(to: root.appendingPathComponent("stray.json"))
        XCTAssertEqual(ZonosVoices.names().count, 3)
        XCTAssertNil(ZonosVoices.embedding(named: "stray"))
        ZonosVoices.delete(named: "clip A")
        XCTAssertNil(ZonosVoices.embedding(named: "clip A"))
        XCTAssertEqual(ZonosVoices.names(), ["Voice", "clip A 2"])
    }

    func testEngineIsListedAndNeverVoiceless() {
        XCTAssertEqual(ReadAloudVoiceStore.Engine.zonos.rawValue, "zonos3")
        XCTAssertEqual(ReadAloudVoiceStore.Engine.zonos.expectedBytes, ZonosEngine.expectedBytes)
        XCTAssertEqual(ReadAloudVoiceStore.Engine.zonos.voices, ["No voice yet"])
    }
}
