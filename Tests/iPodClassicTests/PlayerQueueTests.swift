import XCTest
@testable import iPodClassic

/// Queue-add bookkeeping (`PlayerModel.inserted`, behind the
/// hold-center "Play Next" / "Add to Queue" panel) across the queue
/// shapes the panel can meet: `.next` lands right after the current
/// entry, `.end` appends behind everything up next. MusicKit `Song`s
/// can't be constructed in tests, so these drive the extracted static.
final class QueueInsertionTests: XCTestCase {
    private let abc = ["a", "b", "c"]

    // MARK: Play Next (`.next` — after the current entry)

    func testNextWithCurrentAtHeadInsertsAfterIt() {
        XCTAssertEqual(PlayerModel.inserted("x", mode: .next, into: abc, currentIndex: 0),
                       ["a", "x", "b", "c"])
    }

    func testNextWithCurrentInMiddleInsertsAfterIt() {
        XCTAssertEqual(PlayerModel.inserted("x", mode: .next, into: abc, currentIndex: 1),
                       ["a", "b", "x", "c"])
    }

    func testNextWithCurrentAtEndClampsToAppend() {
        // The current entry is the queue's last: "after the current
        // entry" degenerates to a plain append.
        XCTAssertEqual(PlayerModel.inserted("x", mode: .next, into: abc, currentIndex: 2),
                       ["a", "b", "c", "x"])
    }

    func testNextIntoEmptyQueueInsertsAtHead() {
        XCTAssertEqual(PlayerModel.inserted("x", mode: .next, into: [], currentIndex: 0),
                       ["x"])
    }

    func testNextWithOutOfBoundsIndexNeverCrashes() {
        // Defensive: a stale index past the end must clamp, not trap.
        XCTAssertEqual(PlayerModel.inserted("x", mode: .next, into: abc, currentIndex: 99),
                       ["a", "b", "c", "x"])
    }

    // MARK: Add to Queue (`.end` — behind everything up next)

    func testEndAppendsBehindEverything() {
        XCTAssertEqual(PlayerModel.inserted("x", mode: .end, into: abc, currentIndex: 0),
                       ["a", "b", "c", "x"])
        XCTAssertEqual(PlayerModel.inserted("x", mode: .end, into: abc, currentIndex: 2),
                       ["a", "b", "c", "x"],
                       "the current index is irrelevant for .end")
    }

    func testEndIntoEmptyQueueAppends() {
        XCTAssertEqual(PlayerModel.inserted("x", mode: .end, into: [], currentIndex: 0),
                       ["x"])
    }

    // MARK: Both modes keep the rest of the queue intact

    func testInsertionsNeverDropOrReorderNeighbors() {
        for mode in [PlayerModel.QueueAddMode.next, .end] {
            let out = PlayerModel.inserted("x", mode: mode, into: abc, currentIndex: 1)
            XCTAssertEqual(out.count, 4, "mode \(mode) must add exactly one row")
            XCTAssertEqual(out.filter { $0 == "b" }.count, 1, "mode \(mode) keeps existing rows")
        }
    }
}

/// Queue-sync matching (`PlayerModel.currentEntryIndex`): how the poll
/// tick finds which bookkeeping entry MusicKit's current entry maps to.
/// Matching is title+artist first, title-only as fallback — the ladder
/// the auto-advance sync relies on (entry IDs churn mid-resolution).
final class QueueSyncMatchTests: XCTestCase {
    /// One bookkeeping queue row: title + artist.
    private struct Row {
        let title: String
        let artist: String
    }

    /// Runs the production matcher over titled rows.
    private func match(_ rows: [Row], _ title: String, _ artist: String) -> Int? {
        PlayerModel.currentEntryIndex(
            title: title, artist: artist, in: rows,
            itemTitle: { $0.title }, itemArtist: { $0.artist }
        )
    }

    private let rows = [
        Row(title: "Alpha", artist: "Toto"),
        Row(title: "Beta", artist: "Queen"),
        Row(title: "Alpha", artist: "Queen"),
    ]

    func testExactTitleAndArtistMatch() {
        XCTAssertEqual(match(rows, "Beta", "Queen"), 1)
    }

    func testExactPassBeatsEarlierTitleOnlyMatch() {
        // Two "Alpha"s by different artists: the exact-artist row wins
        // even though a title-only candidate appears earlier.
        XCTAssertEqual(match(rows, "Alpha", "Queen"), 2)
    }

    func testTitleOnlyFallbackWhenArtistDiffers() {
        // MusicKit subtitles can differ from the queue's credit string;
        // the title-only pass must still find the row.
        XCTAssertEqual(match(rows, "Alpha", "Queen feat. Someone"), 0)
    }

    func testEmptyArtistFallsBackToTitleOnly() {
        // A missing entry subtitle reads as "" — only the title pass
        // can match then.
        XCTAssertEqual(match(rows, "Beta", ""), 1)
    }

    func testDuplicateExactRowsReturnTheFirstIndex() {
        let dup = [Row(title: "Alpha", artist: "Toto"), Row(title: "Alpha", artist: "Toto")]
        XCTAssertEqual(match(dup, "Alpha", "Toto"), 0)
    }

    func testNoTitleMatchReturnsNil() {
        XCTAssertNil(match(rows, "Gamma", "Toto"))
        XCTAssertNil(match(rows, "alpha", "Toto"),
                     "matching is case-sensitive (titles come from the same source strings)")
    }

    func testEmptyQueueReturnsNil() {
        XCTAssertNil(match([], "Alpha", "Toto"))
    }
}
