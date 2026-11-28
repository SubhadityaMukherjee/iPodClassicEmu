import XCTest
@testable import iPodClassic

/// The share-extension hand-off (PendingArticles): append → pending →
/// remove round-trips, duplicate collapsing, and persistence across
/// calls. Runs against a temp-directory override because unit tests
/// have no host-app entitlements (no real App Group container).
final class PendingArticlesTests: XCTestCase {
    private var base: URL!

    override func setUp() {
        super.setUp()
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("PendingArticlesTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        PendingArticles.containerOverride = base
    }

    override func tearDown() {
        PendingArticles.containerOverride = nil
        try? FileManager.default.removeItem(at: base)
        super.tearDown()
    }

    /// Appends land in order and survive the read (the file outlives the
    /// writing process — that's the whole point of the hand-off).
    func testAppendAndPendingRoundTrip() {
        PendingArticles.append("https://example.com/a")
        PendingArticles.append("https://example.com/b")
        XCTAssertEqual(PendingArticles.pending(),
                       ["https://example.com/a", "https://example.com/b"])
    }

    /// remove() drops every occurrence (the app unparks after ingest,
    /// and a double-shared URL may be parked twice).
    func testRemoveDropsAllOccurrences() {
        PendingArticles.append("https://example.com/a")
        PendingArticles.append("https://example.com/b")
        PendingArticles.append("https://example.com/a")
        PendingArticles.remove("https://example.com/a")
        XCTAssertEqual(PendingArticles.pending(), ["https://example.com/b"])
    }

    /// pending() collapses duplicates (share → re-share of the same page
    /// must not file the article twice once remove() runs after ingest).
    func testPendingCollapsesDuplicates() {
        PendingArticles.append("https://example.com/a")
        PendingArticles.append("https://example.com/a")
        XCTAssertEqual(PendingArticles.pending(), ["https://example.com/a"])
    }

    /// With nothing parked, pending() is empty and remove() is a safe
    /// no-op — the app calls both on every foreground.
    func testEmptyState() {
        XCTAssertEqual(PendingArticles.pending(), [])
        PendingArticles.remove("https://example.com/a")
        XCTAssertEqual(PendingArticles.pending(), [])
    }

    // MARK: Safari payload parsing

    /// URL extraction from free text: finds the http(s) link, trims
    /// trailing punctuation, ignores URL-less text.
    func testTextURLParsing() {
        XCTAssertEqual(PendingArticles.url(inText: "Check https://example.com/x now"),
                       "https://example.com/x")
        XCTAssertEqual(PendingArticles.url(inText: "Read (https://example.com/a.html)."),
                       "https://example.com/a.html")
        XCTAssertEqual(PendingArticles.url(inText: "og:url\" content=\"https://example.com/canonical\" />"),
                       "https://example.com/canonical")
        XCTAssertNil(PendingArticles.url(inText: "no link here"))
        XCTAssertNil(PendingArticles.url(inText: "ftp://example.com/not-web"))
    }

    /// Web-archive extraction: the plist's WebMainResource.WebResourceURL
    /// (what Safari delivers for "Send As: Web Archive").
    func testWebArchiveURLParsing() throws {
        let archive: [String: Any] = [
            "WebMainResource": [
                "WebResourceURL": "https://example.com/page",
                "WebResourceData": Data("html".utf8),
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: archive, format: .binary, options: 0)
        XCTAssertEqual(PendingArticles.url(inWebArchive: data), "https://example.com/page")

        // Non-web source or malformed archive → nil.
        let ftp: [String: Any] = ["WebMainResource": ["WebResourceURL": "ftp://example.com/f"]]
        XCTAssertEqual(PendingArticles.url(inWebArchive: try PropertyListSerialization.data(fromPropertyList: ftp, format: .binary, options: 0)), nil)
        XCTAssertNil(PendingArticles.url(inWebArchive: Data("junk".utf8)))
    }

    /// PDF hand-off: append parks a readable file, pendingPDFs lists it,
    /// removePDF clears it (Safari Send-As-PDF shares become books).
    func testPDFHandoff() throws {
        XCTAssertEqual(PendingArticles.pendingPDFs(), [])
        let data = Data("%PDF-1.4 test".utf8)
        XCTAssertTrue(PendingArticles.appendPDF(data))
        let parked = PendingArticles.pendingPDFs()
        XCTAssertEqual(parked.count, 1)
        XCTAssertEqual(try Data(contentsOf: parked[0]), data)
        PendingArticles.removePDF(parked[0])
        XCTAssertEqual(PendingArticles.pendingPDFs(), [])
    }
}
