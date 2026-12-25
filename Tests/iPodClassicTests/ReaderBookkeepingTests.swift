import XCTest
@testable import iPodClassic

/// Reader position/progress math extracted from `BookScreen`:
/// view-mode field routing (reflow independence), the Back-to-Page
/// anchor lifecycle, page-count estimation and recalibration, progress
/// math, and the setting-value mappings (every user-selectable variant
/// plus out-of-range inputs).
final class ReaderBookkeepingTests: XCTestCase {
    private func book(chapter: Int = 3, fraction: Double = 0.3,
                      reflowChapter: Int = 5, reflowFraction: Double = 0.7) -> ReaderStore.Book {
        ReaderStore.Book(id: "t", kind: .pdf, title: "T",
                         chapterIndex: chapter, scrollFraction: fraction,
                         pdfMode: 2, reflowChapter: reflowChapter, reflowFraction: reflowFraction)
    }

    // MARK: Position routing (reflow independence)

    func testPositionRoutingReadsActiveModeFields() {
        let b = book()
        XCTAssertEqual(ReaderBookkeeping.chapter(of: b, reflow: true), 5)
        XCTAssertEqual(ReaderBookkeeping.fraction(of: b, reflow: true), 0.7, accuracy: 0.0001)
        XCTAssertEqual(ReaderBookkeeping.chapter(of: b, reflow: false), 3)
        XCTAssertEqual(ReaderBookkeeping.fraction(of: b, reflow: false), 0.3, accuracy: 0.0001)
    }

    /// The core reflow contract: writing one mode's position never
    /// moves the other's — switching PDF view modes must not teleport
    /// the reader when it switches back.
    func testPositionRoutingWritesOnlyActiveModeFields() {
        var b = book()
        ReaderBookkeeping.setChapter(9, on: &b, reflow: true)
        ReaderBookkeeping.setFraction(0.9, on: &b, reflow: true)
        XCTAssertEqual(b.reflowChapter, 9)
        XCTAssertEqual(b.reflowFraction, 0.9, accuracy: 0.0001)
        XCTAssertEqual(b.chapterIndex, 3, "page-view chapter must not move when reflow writes")
        XCTAssertEqual(b.scrollFraction, 0.3, accuracy: 0.0001, "page-view fraction must not move when reflow writes")

        ReaderBookkeeping.setChapter(1, on: &b, reflow: false)
        ReaderBookkeeping.setFraction(0.1, on: &b, reflow: false)
        XCTAssertEqual(b.chapterIndex, 1)
        XCTAssertEqual(b.scrollFraction, 0.1, accuracy: 0.0001)
        XCTAssertEqual(b.reflowChapter, 9, "reflow chapter must not move when the page view writes")
        XCTAssertEqual(b.reflowFraction, 0.9, accuracy: 0.0001)
    }

    // MARK: Back-to-Page anchor

    func testAnchorConsumeIsOneShotAndRebuilds() {
        var back = ReaderBookkeeping.BackToPageAnchor()
        XCTAssertNil(back.anchor, "freshly opened book has no anchor")
        XCTAssertNil(back.consume(), "consuming an unset anchor yields nil")

        back.record(ReaderBookkeeping.ReadingAnchor(chapter: 2, fraction: 0.4))
        XCTAssertEqual(back.anchor, ReaderBookkeeping.ReadingAnchor(chapter: 2, fraction: 0.4))

        XCTAssertEqual(back.consume(), ReaderBookkeeping.ReadingAnchor(chapter: 2, fraction: 0.4),
                       "consume returns the recorded anchor")
        XCTAssertNil(back.anchor, "consume clears the anchor one-shot")
        XCTAssertNil(back.consume(), "a second activation can't bounce back to the same spot")

        // The anchor rebuilds as reading continues after a restore.
        back.record(ReaderBookkeeping.ReadingAnchor(chapter: 4, fraction: 0.8))
        XCTAssertEqual(back.anchor, ReaderBookkeeping.ReadingAnchor(chapter: 4, fraction: 0.8))
    }

    func testAnchorRecordOverwritesWithLatestPageTurn() {
        var back = ReaderBookkeeping.BackToPageAnchor()
        back.record(ReaderBookkeeping.ReadingAnchor(chapter: 1, fraction: 0.2))
        back.record(ReaderBookkeeping.ReadingAnchor(chapter: 1, fraction: 0.5))
        XCTAssertEqual(back.anchor?.fraction ?? 0, 0.5, accuracy: 0.0001,
                       "the latest wheel page turn wins")
    }

    func testAnchorSeedKeepsFirstJumpOriginAcrossHoldRepeat() {
        var back = ReaderBookkeeping.BackToPageAnchor()
        // A held prev/next fires every ~0.18 s: only the FIRST jump may
        // seed, so the anchor keeps pointing at the page the user was
        // reading before the mis-tap run began.
        back.seedIfEmpty(ReaderBookkeeping.ReadingAnchor(chapter: 3, fraction: 0.7))
        back.seedIfEmpty(ReaderBookkeeping.ReadingAnchor(chapter: 2, fraction: 0))
        back.seedIfEmpty(ReaderBookkeeping.ReadingAnchor(chapter: 1, fraction: 0))
        XCTAssertEqual(back.anchor, ReaderBookkeeping.ReadingAnchor(chapter: 3, fraction: 0.7),
                       "repeated jumps keep the first jump's origin")
        // A wheel page turn after the run is deliberate reading again.
        back.record(ReaderBookkeeping.ReadingAnchor(chapter: 1, fraction: 0.5))
        XCTAssertEqual(back.anchor?.chapter, 1, "wheel turns still overwrite the seed")
    }

    func testRestoreNeedsLiveScrollOnlyForSameChapter() {
        let anchor = ReaderBookkeeping.ReadingAnchor(chapter: 2, fraction: 0.5)
        XCTAssertTrue(ReaderBookkeeping.restoreNeedsLiveScroll(anchor, wasChapter: 2),
                      "same chapter: the web view won't reload — restore through the DOM")
        XCTAssertFalse(ReaderBookkeeping.restoreNeedsLiveScroll(anchor, wasChapter: 3),
                       "different chapter: the reload restores the position itself")
    }

    // MARK: Setting mappings — every user-selectable variant

    func testPagesPerTickCoversAllScrollSteps() {
        XCTAssertEqual(ReaderBookkeeping.pagesPerTick(scrollStep: 0), 1, "Small = 1 page/tick")
        XCTAssertEqual(ReaderBookkeeping.pagesPerTick(scrollStep: 1), 2, "Medium = 2 pages/tick")
        XCTAssertEqual(ReaderBookkeeping.pagesPerTick(scrollStep: 2), 3, "Large = 3 pages/tick")
        XCTAssertEqual(ReaderBookkeeping.pagesPerTick(scrollStep: -1), 1, "out-of-range low clamps to Small")
        XCTAssertEqual(ReaderBookkeeping.pagesPerTick(scrollStep: 9), 3, "out-of-range high clamps to Large")
    }

    func testDimOverlayOpacityCoversAllLevels() {
        XCTAssertEqual(ReaderBookkeeping.dimOverlayOpacity(0), 0, "Bright = no overlay")
        XCTAssertEqual(ReaderBookkeeping.dimOverlayOpacity(1), 0.18, accuracy: 0.0001, "Dim")
        XCTAssertEqual(ReaderBookkeeping.dimOverlayOpacity(2), 0.38, accuracy: 0.0001, "Darker")
        XCTAssertEqual(ReaderBookkeeping.dimOverlayOpacity(-3), 0, "out-of-range low clamps to Bright")
        XCTAssertEqual(ReaderBookkeeping.dimOverlayOpacity(99), 0.38, accuracy: 0.0001,
                       "out-of-range high clamps to Darker (dim decodes unclamped)")
    }

    func testPDFModeCycleCoversAllViewModes() {
        XCTAssertEqual(ReaderBookkeeping.cycledPDFMode(0), 1, "Continuous → One Page")
        XCTAssertEqual(ReaderBookkeeping.cycledPDFMode(1), 2, "One Page → Reflowed")
        XCTAssertEqual(ReaderBookkeeping.cycledPDFMode(2), 0, "Reflowed → Continuous")
        XCTAssertEqual(ReaderBookkeeping.cycledPDFMode(-1), 1, "out-of-range clamps before cycling")
        XCTAssertEqual(ReaderBookkeeping.cycledPDFMode(7), 0)
    }

    func testPDFPageViewContinuityPerMode() {
        XCTAssertTrue(ReaderBookkeeping.pdfPageViewIsContinuous(0), "Continuous scrolls")
        XCTAssertFalse(ReaderBookkeeping.pdfPageViewIsContinuous(1), "One Page pins single pages")
        XCTAssertTrue(ReaderBookkeeping.pdfPageViewIsContinuous(2),
                      "Reflowed keeps the continuous shape (it never reaches the PDF view)")
    }

    func testFontSizeCycleEdges() {
        XCTAssertEqual(ReaderBookkeeping.cycledFontSize(11), 13, "smallest steps up")
        XCTAssertEqual(ReaderBookkeeping.cycledFontSize(25), 11, "largest wraps to smallest")
        XCTAssertEqual(ReaderBookkeeping.cycledFontSize(15), 17)
        XCTAssertEqual(ReaderBookkeeping.cycledFontSize(99), 17,
                       "corrupt size displays as 15 px → cycling must step FORWARD from 15, not stick")
        XCTAssertEqual(ReaderBookkeeping.cycledFontSize(5), 17,
                       "corrupt low size likewise enters at the 15 px default")
    }

    // MARK: Page-count estimation

    func testPageCapacityPrefersCalibration() {
        let calibrated = ReaderBookkeeping.pageCapacity(fontSize: 15, margin: 1, lineSpacing: 1,
                                                        viewWidth: 384, viewHeight: 251,
                                                        calibratedCharsPerPage: 500)
        XCTAssertEqual(calibrated, 500, accuracy: 0.0001,
                       "a real measured count always wins over the prior")
    }

    /// Pins the 0.44 em glyph prior at the default typography
    /// (15 px, normal spacing/margins, 384×251 reading area):
    /// vPad = 15/2 + 8 = 15 (integer division), page 352×221,
    /// ≈ 53.3 chars/line × ≈ 9.5 lines/page ≈ 507 chars/page.
    func testPageCapacityPriorAtDefaultTypography() {
        let capacity = ReaderBookkeeping.pageCapacity(fontSize: 15, margin: 1, lineSpacing: 1,
                                                      viewWidth: 384, viewHeight: 251,
                                                      calibratedCharsPerPage: 0)
        XCTAssertEqual(capacity, 507, accuracy: 0.5)
    }

    func testPageCapacityScalesWithTypographyVariants() {
        let defaultCapacity = ReaderBookkeeping.pageCapacity(fontSize: 15, margin: 1, lineSpacing: 1,
                                                             viewWidth: 384, viewHeight: 251,
                                                             calibratedCharsPerPage: 0)
        // Smaller font → more glyphs per page (both axes).
        XCTAssertGreaterThan(ReaderBookkeeping.pageCapacity(fontSize: 11, margin: 1, lineSpacing: 1,
                                                            viewWidth: 384, viewHeight: 251,
                                                            calibratedCharsPerPage: 0),
                             defaultCapacity)
        // Larger font → fewer.
        XCTAssertLessThan(ReaderBookkeeping.pageCapacity(fontSize: 25, margin: 1, lineSpacing: 1,
                                                         viewWidth: 384, viewHeight: 251,
                                                         calibratedCharsPerPage: 0),
                          defaultCapacity)
        // Wide margins shrink the column → fewer chars.
        XCTAssertLessThan(ReaderBookkeeping.pageCapacity(fontSize: 15, margin: 2, lineSpacing: 1,
                                                         viewWidth: 384, viewHeight: 251,
                                                         calibratedCharsPerPage: 0),
                          defaultCapacity)
        // Compact line spacing fits more lines → more chars.
        XCTAssertGreaterThan(ReaderBookkeeping.pageCapacity(fontSize: 15, margin: 1, lineSpacing: 0,
                                                            viewWidth: 384, viewHeight: 251,
                                                            calibratedCharsPerPage: 0),
                             defaultCapacity)
    }

    func testEstimatedPagesMinimumOnePerPage() {
        XCTAssertEqual(ReaderBookkeeping.estimatedPages(chapterChars: [0, 999, 1400, 2500, 3000],
                                                        capacity: 1000),
                       [1, 1, 1, 3, 3],
                       "0 chars still occupies a page; 2500/1000 rounds to 3")
    }

    func testChapterPageEstimatesFallbackRules() {
        // Measured chapters lend their average to unmeasured ones.
        XCTAssertEqual(ReaderBookkeeping.chapterPageEstimates(chapterPages: [0, 10, 0], chapterCount: 3),
                       [10, 10, 10])
        XCTAssertEqual(ReaderBookkeeping.chapterPageEstimates(chapterPages: [4, 0], chapterCount: 2),
                       [4, 4])
        // Nothing measured at all → the built-in 12-page prior.
        XCTAssertEqual(ReaderBookkeeping.chapterPageEstimates(chapterPages: [], chapterCount: 2),
                       [12, 12])
        XCTAssertEqual(ReaderBookkeeping.chapterPageEstimates(chapterPages: [0, 0], chapterCount: 2),
                       [12, 12])
    }

    func testExactReportValidityRules() {
        XCTAssertTrue(ReaderBookkeeping.exactReportIsValid(chapterChars: [1000], estimateCount: 1,
                                                           chapter: 0, pages: 1))
        XCTAssertFalse(ReaderBookkeeping.exactReportIsValid(chapterChars: [1000], estimateCount: 1,
                                                            chapter: 1, pages: 1),
                       "chapter outside chapterChars is refused")
        XCTAssertFalse(ReaderBookkeeping.exactReportIsValid(chapterChars: [1000], estimateCount: 0,
                                                            chapter: 0, pages: 1),
                       "chapter outside the estimate array is refused")
        XCTAssertFalse(ReaderBookkeeping.exactReportIsValid(chapterChars: [1000], estimateCount: 1,
                                                            chapter: 0, pages: 0),
                       "zero-page reports are refused")
        XCTAssertFalse(ReaderBookkeeping.exactReportIsValid(chapterChars: [1000], estimateCount: 1,
                                                            chapter: 0, pages: -2))
    }

    func testRecalibrationExcludesDegenerateChapters() {
        // 5000 chars measured at 10 pages → 500 chars/page prior.
        XCTAssertEqual(ReaderBookkeeping.recalibratedCharsPerPage(chapterChars: [5000], chapter: 0,
                                                                  exactPages: 10) ?? 0,
                       500, accuracy: 0.0001)
        // A mostly-empty span (≤ 300 chars) must NOT recalibrate the
        // shared prior (its ratio would poison the whole book).
        XCTAssertNil(ReaderBookkeeping.recalibratedCharsPerPage(chapterChars: [100], chapter: 0,
                                                                exactPages: 1))
        // Invalid reports don't recalibrate either.
        XCTAssertNil(ReaderBookkeeping.recalibratedCharsPerPage(chapterChars: [5000], chapter: 7,
                                                                exactPages: 10))
        XCTAssertNil(ReaderBookkeeping.recalibratedCharsPerPage(chapterChars: [5000], chapter: 0,
                                                                exactPages: 0))
    }

    // MARK: Progress math

    func testProgressFractionMath() {
        let estimates: [Double] = [10, 10]
        XCTAssertEqual(ReaderBookkeeping.progressFraction(chapter: 0, liveFraction: 0, estimates: estimates),
                       0, accuracy: 0.0001)
        XCTAssertEqual(ReaderBookkeeping.progressFraction(chapter: 1, liveFraction: 0.5, estimates: estimates),
                       0.75, accuracy: 0.0001, "(10 before + 5 live) / 20")
        XCTAssertEqual(ReaderBookkeeping.progressFraction(chapter: 1, liveFraction: 1, estimates: estimates),
                       1, accuracy: 0.0001)
        XCTAssertEqual(ReaderBookkeeping.progressFraction(chapter: 1, liveFraction: 1.5, estimates: estimates),
                       1, accuracy: 0.0001, "clamped at 1")
        XCTAssertEqual(ReaderBookkeeping.progressFraction(chapter: 9, liveFraction: 0, estimates: estimates),
                       0.5, accuracy: 0.0001, "out-of-range chapter clamps to the last")
        XCTAssertEqual(ReaderBookkeeping.progressFraction(chapter: 0, liveFraction: 0, estimates: []),
                       0, accuracy: 0.0001, "nothing loaded")
    }

    func testPageNumbersMath() {
        let estimates: [Double] = [10, 10]
        let mid = ReaderBookkeeping.pageNumbers(chapter: 1, liveFraction: 0.5, estimates: estimates)
        XCTAssertEqual(mid?.current, 16, "10 pages before + 5 live + 1 (1-based)")
        XCTAssertEqual(mid?.total, 20)
        let start = ReaderBookkeeping.pageNumbers(chapter: 0, liveFraction: 0, estimates: estimates)
        XCTAssertEqual(start?.current, 1)
        // The readout can never exceed the total.
        let single = ReaderBookkeeping.pageNumbers(chapter: 0, liveFraction: 1, estimates: [1])
        XCTAssertEqual(single?.current, 1)
        XCTAssertEqual(single?.total, 1)
        XCTAssertNil(ReaderBookkeeping.pageNumbers(chapter: 0, liveFraction: 0, estimates: []),
                     "no chapters loaded → no readout")
    }

    func testPDFProgressCentersThePage() {
        XCTAssertEqual(ReaderBookkeeping.pdfProgress(page: 0, pageCount: 10), 0.05, accuracy: 0.0001)
        XCTAssertEqual(ReaderBookkeeping.pdfProgress(page: 9, pageCount: 10), 0.95, accuracy: 0.0001)
        XCTAssertEqual(ReaderBookkeeping.pdfProgress(page: 25, pageCount: 10), 0.95, accuracy: 0.0001,
                       "out-of-range page clamps to the last")
        XCTAssertEqual(ReaderBookkeeping.pdfProgress(page: 0, pageCount: 0), 0,
                       "no document → no progress")
    }
}
