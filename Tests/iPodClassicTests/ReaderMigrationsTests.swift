import XCTest
@testable import iPodClassic

/// One-time default migrations (`ReaderStore.migrate*`): the trigger
/// rules — which books each migration touches and which it leaves
/// alone — plus idempotency. The flag wiring in `init` is process-once
/// over the shared store, so these tests pin the bodies the flags gate;
/// the wiring itself is exercised only by first launch.
final class ReaderMigrationsTests: XCTestCase {
    private func epub(id: String = "m\(UUID().uuidString)", _ mutate: (inout ReaderStore.Book) -> Void = { _ in }) -> ReaderStore.Book {
        var b = ReaderStore.Book(id: id, kind: .epub, title: "M")
        mutate(&b)
        return b
    }

    private func pdf(id: String = "p\(UUID().uuidString)", _ mutate: (inout ReaderStore.Book) -> Void = { _ in }) -> ReaderStore.Book {
        var b = ReaderStore.Book(id: id, kind: .pdf, title: "P")
        mutate(&b)
        return b
    }

    // MARK: Scroll-step migrations

    func testPageStepMigratesOnlyMediumEPUBs() {
        var books = [
            epub { $0.scrollStep = 1 },   // the old default ("70% of a screen") → page-stepped
            epub { $0.scrollStep = 0 },   // already page-based → untouched
            epub { $0.scrollStep = 2 },   // already page-stepped → untouched
            pdf { $0.scrollStep = 1 },    // PDFs are outside scroll-step migrations
        ]
        XCTAssertTrue(ReaderStore.migratePageStep(&books), "a matching book must report a change")
        XCTAssertEqual(books[0].scrollStep, 2)
        XCTAssertEqual(books[1].scrollStep, 0)
        XCTAssertEqual(books[2].scrollStep, 2)
        XCTAssertEqual(books[3].scrollStep, 1, "PDFs must keep their scrollStep")
        XCTAssertFalse(ReaderStore.migratePageStep(&books), "second pass: nothing left to migrate")
    }

    func testLinePageResetsEveryEPUBToSmall() {
        var books = [
            epub { $0.scrollStep = 0 },
            epub { $0.scrollStep = 1 },
            epub { $0.scrollStep = 2 },
            pdf { $0.scrollStep = 2 },
        ]
        XCTAssertTrue(ReaderStore.migrateLinePage(&books))
        XCTAssertEqual(books[0].scrollStep, 0)
        XCTAssertEqual(books[1].scrollStep, 0, "Small resets even a user-chosen Medium (documented one-time reset)")
        XCTAssertEqual(books[2].scrollStep, 0, "Small resets even a user-chosen Large (documented one-time reset)")
        XCTAssertEqual(books[3].scrollStep, 2, "PDFs must keep their scrollStep")
        XCTAssertFalse(ReaderStore.migrateLinePage(&books))
    }

    func testNewBookStepHealsLargeEPUBsOnly() {
        var books = [
            epub { $0.scrollStep = 2 },   // "Large" default-era book skipped pages → healed
            epub { $0.scrollStep = 1 },   // a real Medium choice → untouched
            epub { $0.scrollStep = 0 },   // already healed → untouched
            pdf { $0.scrollStep = 2 },
        ]
        XCTAssertTrue(ReaderStore.migrateNewBookStep(&books))
        XCTAssertEqual(books[0].scrollStep, 0)
        XCTAssertEqual(books[1].scrollStep, 1)
        XCTAssertEqual(books[2].scrollStep, 0)
        XCTAssertEqual(books[3].scrollStep, 2, "PDFs must keep their scrollStep")
        XCTAssertFalse(ReaderStore.migrateNewBookStep(&books))
    }

    // MARK: Typography default migration

    func testFontDefaultMigratesOnlyOldDefaultTypography() {
        var books = [
            epub { $0.fontSize = 17; $0.fontFamily = 0 },  // old default (17 px Serif) → 15 px Iowan
            epub { $0.fontSize = 17; $0.fontFamily = 3 },  // 17 px Baskerville = user choice → untouched
            epub { $0.fontSize = 12; $0.fontFamily = 0 },  // 12 px Serif = user choice → untouched
            epub { $0.fontSize = 15; $0.fontFamily = 2 },  // already the new default → untouched
            pdf { $0.fontSize = 17; $0.fontFamily = 0 },   // reflowed PDFs share the EPUB typography pipeline
        ]
        XCTAssertTrue(ReaderStore.migrateFontDefault(&books))
        XCTAssertEqual(books[0].fontSize, 15)
        XCTAssertEqual(books[0].fontFamily, 2)
        XCTAssertEqual(books[1].fontSize, 17)
        XCTAssertEqual(books[1].fontFamily, 3)
        XCTAssertEqual(books[2].fontSize, 12)
        XCTAssertEqual(books[2].fontFamily, 0)
        XCTAssertEqual(books[3].fontSize, 15)
        XCTAssertEqual(books[3].fontFamily, 2)
        // Kind-agnostic by design: a reflowed PDF renders through the
        // web view too, so its old-default typography heals as well.
        XCTAssertEqual(books[4].fontSize, 15)
        XCTAssertEqual(books[4].fontFamily, 2)
        XCTAssertFalse(ReaderStore.migrateFontDefault(&books))
    }

    // MARK: Screen-dim default migration

    func testDimDefaultMigratesBrightBooksOnly() {
        var books = [
            epub { $0.dim = 0 },  // old Bright default → Dim
            epub { $0.dim = 1 },  // already Dim → untouched
            epub { $0.dim = 2 },  // explicit Darker → untouched
            pdf { $0.dim = 0 },   // PDFs read too — migration is kind-agnostic
        ]
        XCTAssertTrue(ReaderStore.migrateDimDefault(&books))
        XCTAssertEqual(books[0].dim, 1)
        XCTAssertEqual(books[1].dim, 1)
        XCTAssertEqual(books[2].dim, 2, "Darker choices must survive")
        XCTAssertEqual(books[3].dim, 1)
        XCTAssertFalse(ReaderStore.migrateDimDefault(&books))
    }

    /// The whole chain applied to a registry from the oldest builds
    /// converges every EPUB on the current defaults (scroll Small,
    /// 15 px Iowan, Dim) — the order the flags fire in `init`.
    func testMigrationChainConvergesOnCurrentDefaults() {
        var books = [
            epub { $0.scrollStep = 1; $0.fontSize = 17; $0.fontFamily = 0; $0.dim = 0 },
            epub { $0.scrollStep = 2; $0.fontSize = 12; $0.fontFamily = 0; $0.dim = 2 },
        ]
        ReaderStore.migratePageStep(&books)
        ReaderStore.migrateLinePage(&books)
        ReaderStore.migrateNewBookStep(&books)
        ReaderStore.migrateFontDefault(&books)
        ReaderStore.migrateDimDefault(&books)
        XCTAssertEqual(books[0].scrollStep, 0)
        XCTAssertEqual(books[0].fontSize, 15)
        XCTAssertEqual(books[0].fontFamily, 2)
        XCTAssertEqual(books[0].dim, 1)
        // The second book's genuine 12 px / Darker choices survive the
        // chain; only its scroll step heals.
        XCTAssertEqual(books[1].scrollStep, 0)
        XCTAssertEqual(books[1].fontSize, 12)
        XCTAssertEqual(books[1].dim, 2)
    }
}
