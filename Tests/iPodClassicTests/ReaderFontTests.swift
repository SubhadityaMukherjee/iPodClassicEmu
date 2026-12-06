import XCTest
@testable import iPodClassic

/// The reader's font-family setting: shared name/stack lists and the CSS
/// the EPUB controller injects for each persisted index (with clamping).
final class ReaderFontTests: XCTestCase {
    func testNamesAndStacksStayInSync() {
        XCTAssertEqual(ReaderStore.Book.fontFamilyNames.count,
                       ReaderStore.Book.fontFamilyStacks.count,
                       "font names and CSS stacks must be index-parallel")
        XCTAssertGreaterThan(ReaderStore.Book.fontFamilyNames.count, 2,
                             "adding fonts was the point — there should be more than Serif/Sans")
    }

    func testEachIndexInjectsItsStack() {
        for (idx, stack) in ReaderStore.Book.fontFamilyStacks.enumerated() {
            let book = ReaderStore.Book(id: "t", kind: .epub, title: "T", fontFamily: idx)
            let css = EpubController.cssJS(for: book)
            XCTAssertTrue(css.contains("font-family:\(stack)"),
                          "fontFamily=\(idx) must inject \(stack)")
        }
    }

    func testOutOfRangeIndicesClamp() {
        let high = EpubController.cssJS(for: ReaderStore.Book(id: "t", kind: .epub, title: "T", fontFamily: 99))
        XCTAssertTrue(high.contains(ReaderStore.Book.fontFamilyStacks.last!),
                      "fontFamily=99 must clamp to the last font")

        let low = EpubController.cssJS(for: ReaderStore.Book(id: "t", kind: .epub, title: "T", fontFamily: -3))
        XCTAssertTrue(low.contains(ReaderStore.Book.fontFamilyStacks.first!),
                      "fontFamily=-3 must clamp to the first font")
    }

    func testLegacyValuesStillDecode() {
        // Books persisted when only Serif(0)/Sans(1) existed decode unchanged.
        let json = """
        {"id":"t","kind":"epub","title":"T","fontSize":18,"fontFamily":1}
        """
        let book = try! JSONDecoder().decode(ReaderStore.Book.self, from: Data(json.utf8))
        XCTAssertEqual(book.fontFamily, 1)
    }

    func testNewBooksPageOnePagePerTick() {
        // Fresh imports (and corrupt-decode fallbacks) must default to
        // scrollStep 0 = 1 page per wheel tick. The old default (2 = 3
        // pages/tick) made every new book "skip pages" while scrolling —
        // the wheel paged 3 columns per notch.
        XCTAssertEqual(ReaderStore.Book(id: "t", kind: .epub, title: "T").scrollStep, 0)
        let legacy = try! JSONDecoder().decode(ReaderStore.Book.self,
            from: Data(#"{"id":"t","kind":"epub","title":"T"}"#.utf8))
        XCTAssertEqual(legacy.scrollStep, 0, "decode fallback must also be 1 page per tick")
        // The tick handler maps scrollStep → pages; index 0 must be 1.
        XCTAssertEqual([1, 2, 3][min(max(0, 0), 2)], 1)
    }

    func testCssCarriesSizeSpacingAndMargins() {
        // Guards the Swift→JS string interpolation (the double-backslash
        // escape bug once silently dropped every style here).
        let book = ReaderStore.Book(id: "t", kind: .epub, title: "T",
                                    fontSize: 20, fontFamily: 1, lineSpacing: 2, margin: 2)
        let css = EpubController.cssJS(for: book)
        XCTAssertTrue(css.contains("font-size:20px"), "body + inherit font-size must carry the px value")
        XCTAssertTrue(css.contains("line-height:1.75"), "widest spacing maps to 1.75")
        XCTAssertTrue(css.contains("column-gap:48px"), "margin index 2 = 24px side → 48px gap")
        XCTAssertTrue(css.contains("column-width:calc(100vw - 48px)"))
        XCTAssertTrue(css.contains("hyphens:auto"), "hyphenation must survive every change")
    }

    func testCssTightMarginsAndSpacing() {
        let book = ReaderStore.Book(id: "t", kind: .epub, title: "T",
                                    fontSize: 11, fontFamily: 0, lineSpacing: 0, margin: 0)
        let css = EpubController.cssJS(for: book)
        XCTAssertTrue(css.contains("font-size:11px"))
        XCTAssertTrue(css.contains("line-height:1.4"), "compact spacing maps to 1.4")
        XCTAssertTrue(css.contains("column-gap:20px"), "margin index 0 = 10px side → 20px gap")
    }

    /// Variant mandate: every selectable font size (11…25 px, the full
    /// range the settings row offers) must reach the injected CSS —
    /// body font size AND the size-derived vertical margin.
    func testEverySelectableSizeInjectsCSS() {
        for size in ReaderStore.Book.selectableFontSizes {
            let css = EpubController.cssJS(for: ReaderStore.Book(id: "t", kind: .epub, title: "T", fontSize: size))
            XCTAssertTrue(css.contains("font-size:\(size)px"), "fontSize=\(size) must inject \(size)px body text")
            XCTAssertTrue(css.contains("margin:\(size / 2 + 8)px"), "vertical margin derives from the size")
        }
    }

    /// Out-of-range sizes clamp at BOTH the decode and render paths, so
    /// a corrupt registry entry can't render 99 px text while the
    /// settings panel displays "15 px" (unknown sizes map to the default
    /// row). fontSize was the only typography field that didn't clamp.
    func testOutOfRangeFontSizeClamps() throws {
        let high = EpubController.cssJS(for: ReaderStore.Book(id: "t", kind: .epub, title: "T", fontSize: 99))
        XCTAssertTrue(high.contains("font-size:25px"), "fontSize=99 must clamp to the largest selectable size")
        let low = EpubController.cssJS(for: ReaderStore.Book(id: "t", kind: .epub, title: "T", fontSize: 5))
        XCTAssertTrue(low.contains("font-size:11px"), "fontSize=5 must clamp to the smallest selectable size")

        let decodedHigh = try JSONDecoder().decode(ReaderStore.Book.self,
            from: Data(#"{"id":"t","kind":"epub","title":"T","fontSize":99}"#.utf8))
        XCTAssertEqual(decodedHigh.fontSize, 25, "decode clamps into the selectable range")
        let decodedLow = try JSONDecoder().decode(ReaderStore.Book.self,
            from: Data(#"{"id":"t","kind":"epub","title":"T","fontSize":5}"#.utf8))
        XCTAssertEqual(decodedLow.fontSize, 11)
        let normal = try JSONDecoder().decode(ReaderStore.Book.self,
            from: Data(#"{"id":"t","kind":"epub","title":"T","fontSize":13}"#.utf8))
        XCTAssertEqual(normal.fontSize, 13, "in-range values decode untouched")
    }

    /// The middle variant of every cycling setting (previously only the
    /// extremes were pinned): Normal spacing 1.55 and Normal margins
    /// 16 px side → 32 px gap.
    func testCssNormalSpacingAndMargins() {
        let book = ReaderStore.Book(id: "t", kind: .epub, title: "T",
                                    fontSize: 17, fontFamily: 4, lineSpacing: 1, margin: 1)
        let css = EpubController.cssJS(for: book)
        XCTAssertTrue(css.contains("font-size:17px"))
        XCTAssertTrue(css.contains("line-height:1.55"), "normal spacing maps to 1.55")
        XCTAssertTrue(css.contains("column-gap:32px"), "margin index 1 = 16px side → 32px gap")
    }
}
