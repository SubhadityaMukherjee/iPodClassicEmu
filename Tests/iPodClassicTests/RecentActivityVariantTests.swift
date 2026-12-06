import XCTest
@testable import iPodClassic

/// Recents variant coverage: last-wins per type (EVERY type, not just
/// books), the book/article split rule (articles never clobber the book
/// entry and vice versa), clock-screen switching, and decoding blobs
/// saved before the Article row existed.
final class RecentActivityVariantTests: XCTestCase {
    private var store: RecentActivity!
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        suiteName = "recents-variant-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        store = RecentActivity(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testLastWinsForEveryType() {
        store.record(book: .init(id: "b1", title: "First Book"))
        store.record(book: .init(id: "b2", title: "Second Book"))
        store.record(article: .init(id: "a1", title: "First Article"))
        store.record(article: .init(id: "a2", title: "Second Article"))
        store.record(playlist: .init(id: "p1", title: "First Playlist"))
        store.record(playlist: .init(id: "p2", title: "Second Playlist"))
        store.record(album: .init(id: "al1", title: "First Album"))
        store.record(album: .init(id: "al2", title: "Second Album"))
        store.record(recording: .init(id: "r1", title: "First Memo"))
        store.record(recording: .init(id: "r2", title: "Second Memo"))
        store.record(binaural: .init(id: "Delta", title: "Delta"))
        store.record(binaural: .init(id: "Gamma", title: "Gamma"))
        store.record(clock: "timer")
        store.record(clock: "stopwatch")

        XCTAssertEqual(store.book?.id, "b2", "the last book wins")
        XCTAssertEqual(store.article?.id, "a2")
        XCTAssertEqual(store.playlist?.id, "p2")
        XCTAssertEqual(store.album?.id, "al2")
        XCTAssertEqual(store.recording?.id, "r2")
        XCTAssertEqual(store.binaural?.id, "Gamma")
        XCTAssertEqual(store.clock, "stopwatch", "the last clock screen opened wins")
    }

    /// The 2026-11-28 split rule: articles (reader books with a source
    /// URL) get their OWN row and must never overwrite the book entry —
    /// and reading books must never clobber the article row.
    func testBookAndArticleEntriesAreIndependent() {
        store.record(book: .init(id: "b1", title: "A Book"))
        store.record(article: .init(id: "art1", title: "An Article"))
        XCTAssertEqual(store.book?.title, "A Book")
        XCTAssertEqual(store.article?.title, "An Article")

        store.record(book: .init(id: "b2", title: "Another Book"))
        XCTAssertEqual(store.article?.title, "An Article",
                       "recording a book never overwrites the article entry")
        store.record(article: .init(id: "art2", title: "Another Article"))
        XCTAssertEqual(store.book?.title, "Another Book",
                       "recording an article never overwrites the book entry")

        // Both survive a reload from the same persisted blob.
        let again = RecentActivity(defaults: defaults)
        XCTAssertEqual(again.book?.title, "Another Book")
        XCTAssertEqual(again.article?.title, "Another Article")
    }

    /// Blobs saved before the `article` field existed (2026-11-28) decode
    /// with it nil — the optional-key decode that keeps old installs
    /// working.
    func testPreArticleBlobsDecodeWithArticleNil() {
        let json = """
        {"book":{"id":"b1","title":"Old Book"},"playlist":{"id":"p1","title":"Chill"},
         "album":{"id":"a1","title":"Album"},"recording":{"id":"r.m4a","title":"Memo"},
         "binaural":{"id":"Delta","title":"Delta"},"clock":"timer"}
        """.data(using: .utf8)!
        defaults.set(json, forKey: "recents.activity")
        let loaded = RecentActivity(defaults: defaults)
        XCTAssertEqual(loaded.book?.title, "Old Book", "the old fields still decode")
        XCTAssertNil(loaded.article, "a blob saved before the article field decodes with it nil")
        XCTAssertEqual(loaded.clock, "timer")
    }

    func testUnrelatedTypesNeverClobberEachOther() {
        store.record(binaural: .init(id: "Theta", title: "Theta"))
        store.record(recording: .init(id: "memo.m4a", title: "Memo"))
        store.record(clock: "timer")
        XCTAssertEqual(store.binaural?.title, "Theta")
        XCTAssertEqual(store.recording?.title, "Memo")
        XCTAssertEqual(store.clock, "timer")
        XCTAssertEqual(store.book, nil)
        XCTAssertEqual(store.article, nil)
    }
}
