import XCTest
@testable import iPodClassic

/// Multi-select mode (Select Multiple): toggle bookkeeping, row
/// decoration, and the batch-entry/exit resets — the state three list
/// screens share.
final class MultiSelectModeTests: XCTestCase {
    func testBeginStartsCleanAndEndClears() {
        var mode = MultiSelectMode()
        mode.toggle("a")
        XCTAssertTrue(mode.isActive == false, "idle until begun")
        mode.begin()
        XCTAssertTrue(mode.isActive)
        XCTAssertTrue(mode.picked.isEmpty, "begin forgets earlier picks")
        mode.toggle("a")
        mode.end()
        XCTAssertFalse(mode.isActive)
        XCTAssertTrue(mode.picked.isEmpty, "end forgets the picks")
        XCTAssertEqual(mode.count, 0)
    }

    func testToggleFlipsAndCounts() {
        var mode = MultiSelectMode()
        mode.begin()
        XCTAssertTrue(mode.toggle("a"), "first toggle picks")
        XCTAssertTrue(mode.toggle("b"))
        XCTAssertEqual(mode.count, 2)
        XCTAssertFalse(mode.toggle("a"), "second toggle unpicks")
        XCTAssertEqual(mode.count, 1)
        XCTAssertTrue(mode.picked.contains("b"))
    }

    func testDecorateOnlyAppliesInSelectMode() {
        var mode = MultiSelectMode()
        let plain = MenuItem(id: "a", title: "A", symbol: "book", showsChevron: true)
        XCTAssertEqual(mode.decorate(plain), plain, "idle rows are untouched")

        mode.begin()
        mode.toggle("a")
        let decorated = mode.decorate(MenuItem(id: "a", title: "A", showsChevron: true))
        XCTAssertEqual(decorated.symbol, "checkmark", "picked row carries a checkmark")
        XCTAssertFalse(decorated.showsChevron, "select rows never push")
        let unpicked = mode.decorate(MenuItem(id: "z", title: "Z", showsChevron: true))
        XCTAssertNil(unpicked.symbol)
        XCTAssertFalse(unpicked.showsChevron)
    }
}

/// Delete All on the trash screens: every trashed note/memo (and its
/// transcript sidecar entry) is removed for good. Both stores run
/// against a temp Documents root so the runner's own files are never
/// touched.
final class EmptyTrashTests: XCTestCase {
    /// Fresh temp Documents root per test.
    private var root: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("emptytrash-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func testNotesEmptyTrashRemovesEverything() {
        let store = NotesStore(rootOverride: root)
        store.write("note-a", "one")
        store.write("note-b", "two")
        store.trash("note-a")
        store.trash("note-b")
        XCTAssertEqual(store.trash.count, 2)

        store.emptyTrash()

        XCTAssertTrue(store.trash.isEmpty)
        XCTAssertEqual(try! FileManager.default.contentsOfDirectory(atPath: store.trashURL.path), [],
                       "the .trash folder itself stays but holds nothing")
        XCTAssertEqual(store.notes.count, 0)
    }

    func testRecordingsEmptyTrashRemovesFilesAndTranscripts() {
        let recorder = RecorderModel(rootOverride: root)
        let fm = FileManager.default
        for name in ["rec-a", "rec-b"] {
            let url = recorder.trashURL.appendingPathComponent(name).appendingPathExtension("m4a")
            try? Data([0, 0, 0, 1]).write(to: url)
            TranscriptStore.save(TranscriptEntry(file: url.lastPathComponent, text: "x",
                                                 state: "done", date: Date(), secondsDone: 0.1))
        }
        recorder.loadTrash()
        XCTAssertEqual(recorder.trash.count, 2)

        recorder.emptyTrash()

        XCTAssertTrue(recorder.trash.isEmpty)
        XCTAssertEqual(try! fm.contentsOfDirectory(atPath: recorder.trashURL.path), [])
        XCTAssertNil(TranscriptStore.entry(for: "rec-a.m4a"), "sidecar entries are dropped too")
        XCTAssertNil(TranscriptStore.entry(for: "rec-b.m4a"))
        TranscriptStore.remove(for: "rec-a.m4a")
        TranscriptStore.remove(for: "rec-b.m4a")
    }
}
