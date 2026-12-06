import XCTest
@testable import iPodClassic

/// Playback-restore ordering (`MusicService.orderedByID`, behind
/// `songs(withIDs:)`): the persisted ID list is the queue's play order,
/// so restore must reproduce it exactly — missing IDs drop out (the
/// song left the library), repeated IDs keep their multiplicity (a
/// song can sit in the queue twice after Add to Queue). The MusicKit
/// request itself can't run in the no-host unit target, so these drive
/// the extracted static.
final class RestoreOrderTests: XCTestCase {
    /// Plain-value stand-in for a fetched song.
    private struct Fetched {
        let id: String
        let title: String
    }

    /// Runs the production ordering over fetched stand-ins.
    private func order(_ fetched: [Fetched], _ ids: [String]) -> [String] {
        MusicService.orderedByID(fetched, ids: ids, id: { $0.id }).map(\.id)
    }

    private let fetched = [
        Fetched(id: "s1", title: "One"),
        Fetched(id: "s2", title: "Two"),
        Fetched(id: "s3", title: "Three"),
        Fetched(id: "s4", title: "Four"),
    ]

    func testRestoresPersistedPlayOrder() {
        // The library request returns arbitrary order; the persisted ID
        // list is the play order and must win.
        XCTAssertEqual(order(fetched, ["s3", "s1", "s2"]), ["s3", "s1", "s2"])
    }

    func testIdentityOrderSurvives() {
        XCTAssertEqual(order(fetched, ["s1", "s2", "s3", "s4"]),
                       ["s1", "s2", "s3", "s4"])
    }

    func testMissingIDsDropOut() {
        // "s9" left the library since the session was saved.
        XCTAssertEqual(order(fetched, ["s1", "s9", "s2"]), ["s1", "s2"])
    }

    func testRepeatedIDsKeepTheirMultiplicity() {
        // Add to Queue can legitimately enqueue the same song twice.
        XCTAssertEqual(order(fetched, ["s2", "s2", "s1"]), ["s2", "s2", "s1"])
    }

    func testDuplicateFetchEntriesResolveToTheFirst() {
        let dup = [Fetched(id: "s1", title: "One"), Fetched(id: "s1", title: "One (dup)")]
        XCTAssertEqual(order(dup, ["s1", "s1"]), ["s1", "s1"])
    }

    func testEmptySidesReturnEmpty() {
        XCTAssertEqual(order(fetched, []), [])
        XCTAssertEqual(order([], ["s1", "s2"]), [],
                       "nothing fetched (e.g. library wiped) restores nothing")
    }
}
