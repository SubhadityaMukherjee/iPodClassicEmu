import XCTest
@testable import iPodClassic

/// The artist-search ranking ladder (`ArtistSearchScreen.rankedMatches`):
/// title-prefix > title-contains > album, one tier per song, query
/// trimmed + case-insensitive. MusicKit `Song`s can't be constructed in
/// tests, so these drive the extracted static through closures.
final class MusicRankingTests: XCTestCase {
    /// Plain-value stand-in for a song row in the ranked list.
    private struct Candidate {
        let title: String
        let album: String?
    }

    /// Runs the production ranking over titled candidates, returning
    /// titles in ranked order.
    private func rank(_ candidates: [Candidate], _ query: String) -> [String] {
        ArtistSearchScreen.rankedMatches(
            candidates, query: query,
            title: { $0.title }, album: { $0.album }
        ).map(\.title)
    }

    // MARK: Query normalization

    func testEmptyQueryReturnsNothing() {
        XCTAssertEqual(rank(mkList(), ""), [])
        XCTAssertEqual(rank(mkList(), "     "), [],
                       "a whitespace-only query is treated as empty")
    }

    func testQueryIsTrimmed() {
        XCTAssertEqual(rank(mkList(), "  amber  "), ["Amber"],
                       "leading/trailing spaces must not defeat the match")
    }

    // MARK: Tier order

    func testTierOrderPrefixThenContainsThenAlbum() {
        // "m": Moss prefixes, Amber/Crimson contain, Ivory's album
        // ("Moonstone LP") matches — each tier in rank order.
        XCTAssertEqual(rank(mkList(), "m"), ["Moss", "Amber", "Crimson", "Ivory"])
    }

    func testPrefixTierKeepsInputOrder() {
        XCTAssertEqual(rank(mkList(), "sa"), ["Saffron", "Sage"],
                       "within a tier the input order must be preserved")
    }

    func testContainsRanksAboveAlbumOnlyMatch() {
        // "er": Amber's title contains it; only Sage's album ("Copper
        // LP") does.
        XCTAssertEqual(rank(mkList(), "er"), ["Amber", "Sage"],
                       "title-contains beats an album-title match")
    }

    // MARK: Deduplication

    func testPrefixMatchDoesNotRepeatInAlbumTier() {
        // "mo": Moss prefixes "mo" AND sits on an album containing "mo"
        // ("Moss Garden") — it must appear exactly once, in the top
        // tier; Ivory's album ("Moonstone LP") fills the album tier.
        let out = rank(mkList(), "mo")
        XCTAssertEqual(out, ["Moss", "Ivory"])
        XCTAssertEqual(out.filter { $0 == "Moss" }.count, 1,
                       "a song lands in its highest tier only, never twice")
    }

    // MARK: Case sensitivity

    func testCaseInsensitiveBothWays() {
        XCTAssertEqual(rank(mkList(), "AMBER"), ["Amber"],
                       "an uppercase query must match lowercase titles")
        XCTAssertEqual(rank(mkList(), "moss"), ["Moss"],
                       "a lowercase query must match mixed-case titles")
    }

    // MARK: Misses

    func testNoMatchReturnsEmpty() {
        XCTAssertEqual(rank(mkList(), "zzz"), [])
    }

    func testEmptyCandidateListReturnsEmpty() {
        XCTAssertEqual(rank([], "m"), [])
    }

    // MARK: Album edge cases

    func testNilAlbumSongStillMatchesByTitle() {
        // Slate has no album; it must still rank by title and the nil
        // album must never crash the comparison.
        XCTAssertEqual(rank(mkList(), "sla"), ["Slate"])
        XCTAssertEqual(rank([Candidate(title: "X", album: nil)], "zzz"), [])
    }

    func testAlbumOnlyMatchIsStillReturned() {
        // Nothing matches "rose" by title; only Crimson's album does.
        XCTAssertEqual(rank(mkList(), "rose"), ["Crimson"])
    }

    /// Documented current behavior: comparisons are lowercased only, so
    /// diacritics are NOT folded — "cafe" does not find "Café". Pinning
    /// this so any future folding change is a conscious one.
    func testDiacriticsAreNotFolded() {
        let list = [Candidate(title: "Café", album: nil)]
        XCTAssertEqual(rank(list, "cafe"), [])
        XCTAssertEqual(rank(list, "café"), ["Café"],
                       "the accented form itself matches fine")
    }

    // MARK: Helpers

    /// A small fixed library exercising every tier (expectations were
    /// verified against the ladder, not hand-derived).
    private func mkList() -> [Candidate] {
        [
            Candidate(title: "Saffron", album: "Ruby LP"),
            Candidate(title: "Sage", album: "Copper LP"),
            Candidate(title: "Slate", album: nil),
            Candidate(title: "Moss", album: "Moss Garden"),
            Candidate(title: "Amber", album: "Honey LP"),
            Candidate(title: "Crimson", album: "Rose LP"),
            Candidate(title: "Ivory", album: "Moonstone LP"),
            Candidate(title: "Onyx", album: nil),
        ]
    }
}
