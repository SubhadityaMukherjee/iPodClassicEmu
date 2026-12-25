import Foundation

/// Pure reading-position, progress, and settings math for `BookScreen`,
/// extracted from the view so the rules are unit-testable without a view
/// hierarchy. The view keeps rendering and wheel wiring; this type owns
/// the arithmetic — view-mode field routing, the Back-to-Page anchor
/// lifecycle, page-count estimation, and the setting-value mappings.
///
/// Everything here is deterministic: no web view, no PDFKit, no state.
enum ReaderBookkeeping {
    // MARK: Position fields (view-mode independence)

    /// Reading chapter of the ACTIVE view mode: reflow tracks its own
    /// fields so switching PDF view modes never moves the page view —
    /// and vice versa.
    ///
    /// - Parameters:
    ///   - book: the persisted record to read.
    ///   - reflow: whether reflowed-text mode is active (PDF only).
    /// - Returns: reflow chapter index, or spine/page index.
    static func chapter(of book: ReaderStore.Book, reflow: Bool) -> Int {
        reflow ? book.reflowChapter : book.chapterIndex
    }

    /// In-chapter position (0–1) of the ACTIVE view mode — the reflow
    /// companion of `chapter(of:reflow:)`.
    static func fraction(of book: ReaderStore.Book, reflow: Bool) -> Double {
        reflow ? book.reflowFraction : book.scrollFraction
    }

    /// Writes the chapter index into the ACTIVE view mode's field,
    /// leaving the other mode's field untouched (that independence is
    /// the point — see `chapter(of:reflow:)`).
    static func setChapter(_ v: Int, on book: inout ReaderStore.Book, reflow: Bool) {
        if reflow { book.reflowChapter = v } else { book.chapterIndex = v }
    }

    /// Writes the in-chapter position into the ACTIVE view mode's field
    /// — the write-side companion of `fraction(of:reflow:)`.
    static func setFraction(_ v: Double, on book: inout ReaderStore.Book, reflow: Bool) {
        if reflow { book.reflowFraction = v } else { book.scrollFraction = v }
    }

    // MARK: Setting-value mappings

    /// Wheel tick size: pages turned per tick for each Scroll Step
    /// setting (0 Small = 1, 1 Medium = 2, 2 Large = 3), clamped for
    /// corrupt persisted values.
    static func pagesPerTick(scrollStep: Int) -> Int {
        [1, 2, 3][min(max(scrollStep, 0), 2)]
    }

    /// Black-overlay opacity per Screen setting (0 Bright, 1 Dim,
    /// 2 Darker), clamped for corrupt persisted values — a bad `dim`
    /// decodes unclamped, so the render path must clamp here.
    static func dimOverlayOpacity(_ dim: Int) -> Double {
        dimOverlayOpacities[min(max(dim, 0), 2)]
    }

    /// Backing table for `dimOverlayOpacity(_:)` (index = dim level).
    static let dimOverlayOpacities: [Double] = [0, 0.18, 0.38]

    /// PDF View setting cycle: Continuous → One Page → Reflowed →
    /// Continuous (clamped for corrupt values).
    static func cycledPDFMode(_ current: Int) -> Int {
        (min(max(current, 0), 2) + 1) % 3
    }

    /// Next Font Size setting value, wrapping past the largest; an
    /// out-of-range current value (corrupt registry JSON) enters the
    /// list at the 15 px default — the row DISPLAYS 15 px for unknown
    /// values, so cycling must step forward from 15, not stick.
    ///
    /// The old inline code fell back to index 1 here but index 2 in the
    /// panel display, so a corrupt size showed "15 px" and cycling
    /// re-selected 15 — the setting appeared dead.
    static func cycledFontSize(_ current: Int) -> Int {
        let sizes = ReaderStore.Book.selectableFontSizes
        let idx = sizes.firstIndex(of: current) ?? 2
        return sizes[(idx + 1) % sizes.count]
    }

    // MARK: Back to Page

    /// Snapshot of one read position: chapter (or PDF page) plus
    /// in-chapter fraction. PDF page views record `fraction` 0 — pages
    /// have no in-chapter position.
    struct ReadingAnchor: Equatable {
        /// Chapter index (EPUB/reflow) or PDF page index.
        let chapter: Int
        /// In-chapter position 0–1 (always 0 for PDF page-view anchors).
        let fraction: Double
    }

    /// Back-to-Page anchor lifecycle: WHEEL page turns record the
    /// position the user last READ; chapter jumps (prev/next, Contents
    /// picks) and the rolling autosave deliberately do NOT — they would
    /// overwrite the reading spot with wherever a mis-tap landed. The
    /// one exception is a jump from a spot with NO anchor: the FIRST
    /// prev/next tap seeds the pre-jump position (hold-repeat then
    /// fires the button every ~0.18 s — without the seed, a held
    /// button left nothing to go back to). Activation consumes
    /// one-shot so repeated holds can't bounce between two positions.
    /// `anchor` is read-only outside this type; `record` and
    /// `seedIfEmpty` are its only writers.
    struct BackToPageAnchor {
        /// The snapshot; nil until the first wheel page turn after the
        /// book opens (or after a jump seeds it, or after a restore
        /// consumed the previous one).
        private(set) var anchor: ReadingAnchor?

        /// Records a wheel page turn — overwrites unconditionally,
        /// because a wheel turn IS reading.
        mutating func record(_ newAnchor: ReadingAnchor) {
            anchor = newAnchor
        }

        /// Records a jump's ORIGIN, but only when no anchor exists — a
        /// run of mis-taps (hold-repeat fires every ~0.18 s) must keep
        /// pointing at the page BEFORE the first tap, not chase the
        /// jumps. Wheel turns after the run overwrite it as normal,
        /// because that is deliberate reading again.
        mutating func seedIfEmpty(_ origin: ReadingAnchor) {
            if anchor == nil { anchor = origin }
        }

        /// Takes the anchor for a restore. One-shot: clears it, so a
        /// second activation gets nil instead of bouncing back.
        ///
        /// - Returns: the recorded anchor, or nil when none exists.
        mutating func consume() -> ReadingAnchor? {
            defer { anchor = nil }
            return anchor
        }
    }

    /// Whether a restore must scroll the live DOM directly: when the
    /// anchor's chapter equals the chapter currently shown, the web
    /// view will NOT reload (updateUIView only reacts to a changed
    /// chapter URL), so the position has to be restored through the
    /// DOM instead.
    ///
    /// - Parameters:
    ///   - anchor: the consumed anchor being applied.
    ///   - wasChapter: chapter index shown before the restore.
    /// - Returns: true when the chapter is unchanged (DOM scroll).
    static func restoreNeedsLiveScroll(_ anchor: ReadingAnchor, wasChapter: Int) -> Bool {
        anchor.chapter == wasChapter
    }

    // MARK: Page-count estimation

    /// Pages a chapter of `chars` characters occupies at the given
    /// typography — calibrated per book once a real count is known,
    /// otherwise a 0.44 em average-glyph-advance prior. Pure twin of
    /// `BookScreen.pageCapacity()`; `vPad` uses integer division
    /// (half the font size plus 8 px), matching the CSS the web view
    /// injects.
    ///
    /// - Parameters:
    ///   - fontSize: body font size in px (clamped by the caller).
    ///   - margin: 0 narrow / 1 normal / 2 wide (side padding table).
    ///   - lineSpacing: 0 compact / 1 normal / 2 wide (line-height table).
    ///   - viewWidth: reading-area width in px (fallback 384).
    ///   - viewHeight: reading-area height in px (fallback 251).
    ///   - calibratedCharsPerPage: chars-per-page prior once a real
    ///     page count calibrated it (0 = still the built-in prior).
    /// - Returns: estimated characters per page (≥ 50).
    static func pageCapacity(fontSize: Int, margin: Int, lineSpacing: Int,
                             viewWidth: Double, viewHeight: Double,
                             calibratedCharsPerPage: Double) -> Double {
        if calibratedCharsPerPage > 0 { return calibratedCharsPerPage }
        let sides = [10.0, 16.0, 24.0]
        let side = sides[min(max(margin, 0), 2)]
        let lineHeights = [1.4, 1.55, 1.75]
        let lineHeight = lineHeights[min(max(lineSpacing, 0), 2)]
        let vPad = Double(fontSize / 2 + 8)
        let pageW = max(120, viewWidth - 2 * side)
        let pageH = max(120, viewHeight - 2 * vPad)
        let charsPerLine = max(8, pageW / (Double(fontSize) * 0.44))
        let linesPerPage = max(4, pageH / (Double(fontSize) * lineHeight))
        return max(50, charsPerLine * linesPerPage)
    }

    /// Whole-book progress 0–1 for web-view modes: pages before the
    /// current chapter plus the live in-chapter fraction, over the
    /// total. Clamped to 1; 0 when nothing is loaded.
    ///
    /// - Parameters:
    ///   - chapter: active-mode chapter index.
    ///   - liveFraction: live in-chapter position 0–1.
    ///   - estimates: per-chapter page estimates (from
    ///     `chapterPageEstimates(chapterPages:chapterCount:)`).
    /// - Returns: progress 0–1.
    static func progressFraction(chapter: Int, liveFraction: Double, estimates: [Double]) -> Double {
        guard !estimates.isEmpty else { return 0 }
        let ch = min(chapter, estimates.count - 1)
        let before = estimates.prefix(ch).reduce(0, +)
        let total = max(estimates.reduce(0, +), 1)
        return min(1, (before + liveFraction * estimates[ch]) / total)
    }

    /// "current/total" page numbers for the progress row readout — the
    /// same numbers the bar fraction derives from, so they always
    /// agree. Current is 1-based and clamped into the total.
    ///
    /// - Returns: nil while no chapters are loaded.
    static func pageNumbers(chapter: Int, liveFraction: Double, estimates: [Double]) -> (current: Int, total: Int)? {
        guard !estimates.isEmpty else { return nil }
        let ch = min(chapter, estimates.count - 1)
        let before = estimates.prefix(ch).reduce(0, +)
        let total = max(Int(estimates.reduce(0, +).rounded()), 1)
        let current = min(max(Int((before + liveFraction * estimates[ch]).rounded()) + 1, 1), total)
        return (current, total)
    }

    /// Whole-book progress for the original PDF page view: the current
    /// page centered in its slot, over the page count.
    static func pdfProgress(page: Int, pageCount: Int) -> Double {
        guard pageCount > 0 else { return 0 }
        return (Double(min(page, pageCount - 1)) + 0.5) / Double(pageCount)
    }

    /// Per-chapter page estimates for progress: chapters the web view
    /// has measured (estimate > 0) keep their count; unmeasured ones
    /// borrow the average of the measured (12 pages before anything is
    /// measured) — converging to exact as reading progresses.
    static func chapterPageEstimates(chapterPages: [Int], chapterCount: Int) -> [Double] {
        let measured = chapterPages.filter { $0 > 0 }
        let fallback = measured.isEmpty ? 12.0 : Double(measured.reduce(0, +)) / Double(measured.count)
        return (0..<chapterCount).map { i in
            chapterPages.indices.contains(i) && chapterPages[i] > 0
                ? Double(chapterPages[i]) : fallback
        }
    }

    /// Estimates every chapter's page count from its stripped-text
    /// length at the current capacity. Estimates only — every chapter
    /// counts at least one page; exact counts arrive from the live web
    /// view via `recalibratedCharsPerPage(chapterChars:chapter:exactPages:)`.
    static func estimatedPages(chapterChars: [Int], capacity: Double) -> [Int] {
        chapterChars.map { chars in
            max(1, Int((Double(chars) / capacity).rounded()))
        }
    }

    /// Whether a live page-count report should be applied at all: the
    /// chapter must exist, the estimate array must cover it, and the
    /// count must be positive (guards the caller's array writes).
    static func exactReportIsValid(chapterChars: [Int], estimateCount: Int, chapter: Int, pages: Int) -> Bool {
        chapterChars.indices.contains(chapter) && chapter < estimateCount && pages > 0
    }

    /// Recalibration a live page-count report yields for the shared
    /// chars-per-page prior: one real (chars → pages) data point
    /// recalibrates every chapter's estimate. Degenerate chapters
    /// (≤ 300 chars — mostly-empty spans, image-cover pages) are
    /// excluded: their ratio would poison the whole book, though their
    /// exact count still overwrites their own estimate.
    ///
    /// - Returns: the new chars-per-page prior, or nil when the chapter
    ///   is degenerate or the report invalid (caller keeps the old one).
    static func recalibratedCharsPerPage(chapterChars: [Int], chapter: Int, exactPages: Int) -> Double? {
        guard chapterChars.indices.contains(chapter), exactPages > 0,
              chapterChars[chapter] > 300 else { return nil }
        return Double(chapterChars[chapter]) / Double(exactPages)
    }

    /// Whether the original PDF page view scrolls continuously for a
    /// view-mode value: Continuous (0) and Reflowed (2) both keep the
    /// scroll shape — only One Page (1) pins single pages (reflow never
    /// reaches the PDF view, but its mode still answers consistently).
    static func pdfPageViewIsContinuous(_ pdfMode: Int) -> Bool {
        pdfMode != 1
    }
}
