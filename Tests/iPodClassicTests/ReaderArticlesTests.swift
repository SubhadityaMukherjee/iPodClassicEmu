import XCTest
@testable import iPodClassic

/// Read Later article plumbing: the sourceURL classification rule
/// (article vs book), registry-loss healing for saved articles (the
/// meta.json sidecar), folder-ID slugs and uniquifying, the QA seed's
/// rewrite-vs-register rules, and healed-title edge cases. All disk
/// work goes through the real Books/ root (same pattern as
/// ReaderStoreTests) and cleans up in tearDown.
final class ReaderArticlesTests: XCTestCase {
    private var store: ReaderStore { ReaderStore.shared }

    override func tearDown() {
        for book in store.books { store.remove(book) }
        super.tearDown()
    }

    private func writeArticle(id: String, title: String, url: String?) throws -> URL {
        let dir = ReaderStore.booksRoot.appendingPathComponent(id, isDirectory: true)
        let x = ArticleExtractor.xhtml(title: title, paragraphs: ["Article body text."])
        try ArticleExtractor.writeMiniEpub(dir: dir, title: title, xhtml: x, sourceURL: url)
        return dir
    }

    // MARK: Classification

    /// The classification rule: `sourceURL != nil` = article. A healed
    /// article (sidecar URL) lands in `articles` and NOT in the Books
    /// list; a plain book folder heals as a book.
    func testHealedArticleKeepsArticleClassification() throws {
        let id = "heal-article-\(UUID().uuidString)"
        try writeArticle(id: id, title: "Healed Article", url: "https://example.com/story")

        store.healOrphans()

        let healed = store.book(id: id)
        XCTAssertEqual(healed?.kind, .epub)
        XCTAssertEqual(healed?.sourceURL, "https://example.com/story",
                       "the meta.json sidecar restores the article classification")
        XCTAssertTrue(store.articles.contains { $0.id == id },
                      "a healed article must list under Articles")
        XCTAssertFalse(store.books.filter { $0.sourceURL == nil }.contains { $0.id == id },
                       "a healed article must not appear in the Books list")
        // Healing is idempotent.
        store.healOrphans()
        XCTAssertEqual(store.books.filter { $0.id == id }.count, 1)
    }

    /// Mini-EPUBs saved without a source URL (plain books, and articles
    /// from before the sidecar existed) heal as plain books — backward
    /// compatible with every folder already on disk.
    func testFolderWithoutSidecarHealsAsPlainBook() throws {
        let id = "heal-plain-\(UUID().uuidString)"
        try writeArticle(id: id, title: "Plain Book", url: nil)

        store.healOrphans()

        let healed = store.book(id: id)
        XCTAssertNil(healed?.sourceURL)
        XCTAssertFalse(store.articles.contains { $0.id == id },
                       "no sidecar → not an article")
        XCTAssertTrue(store.books.filter { $0.sourceURL == nil }.contains { $0.id == id })
    }

    /// The sidecar round-trips exactly what addArticle writes.
    func testArticleMetaSidecarRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("article-meta-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try ArticleExtractor.writeMiniEpub(dir: dir, title: "T", xhtml: "<html/>",
                                           sourceURL: "https://example.com/a?b=c")
        let data = try Data(contentsOf: dir.appendingPathComponent(ArticleMeta.filename))
        let meta = try JSONDecoder().decode(ArticleMeta.self, from: data)
        XCTAssertEqual(meta.sourceURL, "https://example.com/a?b=c")
        // And without a URL, no sidecar is written at all.
        let plain = FileManager.default.temporaryDirectory
            .appendingPathComponent("article-meta-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: plain) }
        try ArticleExtractor.writeMiniEpub(dir: plain, title: "T", xhtml: "<html/>")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: plain.appendingPathComponent(ArticleMeta.filename).path))
    }

    // MARK: Folder IDs

    func testArticleSlugRules() {
        XCTAssertEqual(ReaderStore.articleID(for: "My Great Article! #42"),
                       "my-great-article-42", "punctuation → dashes, collapsed")
        XCTAssertEqual(ReaderStore.articleID(for: "Title--With!!Extra"),
                       "title-with-extra", "leading/trailing dashes trimmed")
        XCTAssertEqual(ReaderStore.articleID(for: "   "),
                       "article", "nothing left after slugifying → generic ID")
        XCTAssertEqual(ReaderStore.articleID(for: String(repeating: "a", count: 60)),
                       String(repeating: "a", count: 48), "IDs cap at 48 chars")
    }

    /// "slug", "slug 2", "slug 3"… — never overwrites an existing
    /// article/book, whether the collision is a folder or a PDF file.
    func testUniqueArticleIDSuffixes() throws {
        let fm = FileManager.default
        let base = "uniq-\(UUID().uuidString)"
        let dir1 = ReaderStore.booksRoot.appendingPathComponent(base, isDirectory: true)
        try fm.createDirectory(at: dir1, withIntermediateDirectories: true)
        XCTAssertEqual(ReaderStore.uniqueArticleID(base: base), "\(base) 2")

        let dir2 = ReaderStore.booksRoot.appendingPathComponent("\(base) 2", isDirectory: true)
        try fm.createDirectory(at: dir2, withIntermediateDirectories: true)
        XCTAssertEqual(ReaderStore.uniqueArticleID(base: base), "\(base) 3")

        try fm.removeItem(at: dir1)
        try fm.removeItem(at: dir2)
        // A PDF file with the same stem collides too.
        let pdf = ReaderStore.booksRoot.appendingPathComponent(base).appendingPathExtension("pdf")
        try Data("%PDF".utf8).write(to: pdf)
        XCTAssertEqual(ReaderStore.uniqueArticleID(base: base), "\(base) 2")
        try? fm.removeItem(at: pdf)
    }

    // MARK: QA seed

    /// The seed rewrites its FILES on every call (a stale dir from a
    /// previous QA run must never shadow the current seed) but only
    /// REGISTERS once.
    func testSeedQABookRewritesFilesAndRegistersOnce() throws {
        store.seedQABook()
        store.seedQABook()
        XCTAssertEqual(store.books.filter { $0.id == "qa-seed-book" }.count, 1,
                       "double seeding must not duplicate the registry entry")

        let ch1 = ReaderStore.booksRoot.appendingPathComponent("qa-seed-book/OEBPS/ch1.xhtml")
        try FileManager.default.removeItem(at: ch1)
        store.seedQABook()
        XCTAssertTrue(FileManager.default.fileExists(atPath: ch1.path),
                      "missing seed files are rewritten on every call")
    }

    // MARK: Healed titles

    /// Healed-title edge cases through the heal seam: a `<dc:title>`
    /// carrying attributes, root-level OPF placement, mixed case, and
    /// empty titles falling back to the folder name.
    func testHealedTitleEdgeCases() throws {
        let fm = FileManager.default
        // Attributes on the title tag, OPF at the book ROOT.
        let a = ReaderStore.booksRoot.appendingPathComponent("Heal Edge A")
        try fm.createDirectory(at: a.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
        try "container".write(to: a.appendingPathComponent("META-INF/container.xml"), atomically: true, encoding: .utf8)
        try "<package><metadata><dc:title id='t' xmlns:dc='x'>Attributed &amp; Root</dc:title></metadata></package>".write(
            to: a.appendingPathComponent("content.opf"), atomically: true, encoding: .utf8)
        // Mixed-case tags with an empty title → folder-name fallback.
        let b = ReaderStore.booksRoot.appendingPathComponent("Heal Edge B")
        try fm.createDirectory(at: b.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
        try fm.createDirectory(at: b.appendingPathComponent("OEBPS"), withIntermediateDirectories: true)
        try "container".write(to: b.appendingPathComponent("META-INF/container.xml"), atomically: true, encoding: .utf8)
        try "<package><metadata><DC:TITLE>   </DC:TITLE></metadata></package>".write(
            to: b.appendingPathComponent("OEBPS/content.opf"), atomically: true, encoding: .utf8)

        store.healOrphans()

        XCTAssertEqual(store.book(id: "Heal Edge A")?.title, "Attributed & Root",
                       "title-tag attributes are skipped; root-level OPF is searched")
        XCTAssertEqual(store.book(id: "Heal Edge B")?.title, "Heal Edge B",
                       "an empty title falls back to the folder name")
    }
}
