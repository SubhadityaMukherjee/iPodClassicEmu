import XCTest
@testable import iPodClassic

/// `TrackSort` — the comparator behind the "Sort By" row above Shuffle on
/// album and playlist pages. MusicKit `Song`s can't be constructed in
/// tests, so these drive the generic static over plain structs.
/// Days since 1970 — readable fixture dates.
private func day(_ n: Int) -> Date {
    Date(timeIntervalSince1970: Double(n) * 86_400)
}

final class TrackSortTests: XCTestCase {
    /// One stand-in track; every key `TrackSort` reads.
    private struct Row {
        let id: String
        let title: String
        let artist: String
        let duration: TimeInterval?
        let added: Date?
        let played: Date?
    }


    /// Runs the production comparator and returns the ids in result order.
    private func order(_ rows: [Row], by sort: Int) -> [String] {
        TrackSort.sorted(rows, by: sort,
                         id: { $0.id }, title: { $0.title }, artist: { $0.artist },
                         duration: { $0.duration }, added: { $0.added }, played: { $0.played }
        ).map(\.id)
    }

    private let rows = [
        Row(id: "r3", title: "zebra", artist: "Toto", duration: 300, added: day(1), played: day(9)),
        Row(id: "r1", title: "Apple", artist: "acdc", duration: nil, added: nil, played: nil),
        Row(id: "r2", title: "apple", artist: "Queen", duration: 120, added: day(5), played: day(3)),
    ]

    // MARK: Natural order

    func testNaturalOrderReturnsTheInputUntouched() {
        XCTAssertEqual(order(rows, by: 0), ["r3", "r1", "r2"],
                       "index 0 is album / playlist order — no sorting at all")
    }

    func testOutOfRangeSortsFallBackToNaturalOrder() {
        XCTAssertEqual(order(rows, by: -1), ["r3", "r1", "r2"])
        XCTAssertEqual(order(rows, by: 99), ["r3", "r1", "r2"])
    }

    // MARK: Text sorts

    func testTitleSortIsCaseInsensitive() {
        // "Apple" and "apple" tie case-insensitively — the id tiebreaker
        // (r1 before r2) decides; "zebra" sorts after both.
        XCTAssertEqual(order(rows, by: 1), ["r1", "r2", "r3"])
        XCTAssertEqual(order([rows[0], Row(id: "r9", title: "aardvark", artist: "Zed",
                                           duration: nil, added: nil, played: nil)], by: 1),
                       ["r9", "r3"], "a lower-case title sorts by letter, not code point")
    }

    func testEqualTitlesBreakTiesOnId() {
        let a = Row(id: "b", title: "Same", artist: "X", duration: nil, added: nil, played: nil)
        let b = Row(id: "a", title: "Same", artist: "Y", duration: nil, added: nil, played: nil)
        for input in [[a, b], [b, a]] {
            XCTAssertEqual(order(input, by: 1), ["a", "b"],
                           "Swift's sort isn't stable — the id tiebreaker pins the order")
        }
    }

    func testArtistSortKeysOnArtistNotTitle() {
        XCTAssertEqual(order(rows, by: 2), ["r1", "r2", "r3"],
                       "acdc < Queen < Toto, case-insensitively")
    }

    // MARK: Numeric and date sorts

    func testDurationSortsShortestFirstWithMissingAsZero() {
        XCTAssertEqual(order(rows, by: 3), ["r1", "r2", "r3"])
    }

    func testRecentlyAddedSortsNewestFirstWithMissingLast() {
        XCTAssertEqual(order(rows, by: 4), ["r2", "r3", "r1"])
    }

    func testRecentlyPlayedSortsNewestFirstWithMissingLast() {
        XCTAssertEqual(order(rows, by: 5), ["r3", "r2", "r1"])
    }

    // MARK: Labels

    func testLabelZeroIsTheScreenSpecificNaturalName() {
        XCTAssertEqual(TrackSort.label(0, natural: "Track Order"), "Track Order")
        XCTAssertEqual(TrackSort.label(0, natural: "Playlist Order"), "Playlist Order")
    }

    func testOtherLabelsComeFromTheSharedTable() {
        XCTAssertEqual(TrackSort.label(1, natural: "Track Order"), "Title")
        XCTAssertEqual(TrackSort.label(5, natural: "Playlist Order"), "Recently Played")
    }

    func testLabelClampsOutOfRangeIndexes() {
        XCTAssertEqual(TrackSort.label(-2, natural: "Track Order"), "Track Order",
                       "below the range reads as the natural order")
        XCTAssertEqual(TrackSort.label(42, natural: "Playlist Order"), "Recently Played",
                       "above the range clamps to the last label")
    }

    func testMaxIndexMatchesTheLabelTable() {
        XCTAssertEqual(TrackSort.maxIndex, TrackSort.labels.count - 1,
                       "the settings clamp and the cycle modulus read this")
        XCTAssertEqual(Set(TrackSort.labels.dropFirst()).count, TrackSort.labels.count - 1,
                       "every non-natural label is distinct — the cycle never repeats a name")
    }
}
