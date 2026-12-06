import XCTest
@testable import iPodClassic

/// Reader factory defaults: fresh books open with the Dim screen overlay
/// (user preference, 2026-11-28), and books persisted before the dim
/// field existed decode to Dim too — while an explicit Bright choice
/// survives an encode/decode round-trip untouched.
final class ReaderDefaultsTests: XCTestCase {
    func testNewBookDefaultsToDim() {
        let book = ReaderStore.Book(id: "t", kind: .epub, title: "T")
        XCTAssertEqual(book.dim, 1, "fresh books should open with the Dim screen overlay")
    }

    func testDecodeWithoutDimKeyDefaultsToDim() throws {
        // A pre-dim registry entry carries no "dim" key at all.
        let json = #"{"id":"t","kind":"epub","title":"T"}"#
        let book = try JSONDecoder().decode(ReaderStore.Book.self, from: Data(json.utf8))
        XCTAssertEqual(book.dim, 1, "books persisted before the dim field should adopt the Dim default")
    }

    func testExplicitBrightRoundTrips() throws {
        let book = ReaderStore.Book(id: "t", kind: .epub, title: "T", dim: 0)
        let data = try JSONEncoder().encode([book])
        let back = try JSONDecoder().decode([ReaderStore.Book].self, from: data)
        XCTAssertEqual(back.first?.dim, 0, "an explicit Bright choice must survive encode/decode")
    }

    /// pdfMode decodes clamped into 0…2 — a corrupt registry value lands
    /// on the nearest real mode instead of indexing off the settings
    /// arrays (Continuous / One Page / Reflowed all survive unchanged).
    func testPDFModeDecodeClamps() throws {
        let high = try JSONDecoder().decode(ReaderStore.Book.self,
            from: Data(#"{"id":"p","kind":"pdf","title":"P","pdfMode":7}"#.utf8))
        XCTAssertEqual(high.pdfMode, 2, "out-of-range high clamps to Reflowed")
        let low = try JSONDecoder().decode(ReaderStore.Book.self,
            from: Data(#"{"id":"p","kind":"pdf","title":"P","pdfMode":-2}"#.utf8))
        XCTAssertEqual(low.pdfMode, 0, "out-of-range low clamps to Continuous")
        for mode in 0...2 {
            let book = try JSONDecoder().decode(ReaderStore.Book.self,
                from: Data(#"{"id":"p","kind":"pdf","title":"P","pdfMode":\#(mode)}"#.utf8))
            XCTAssertEqual(book.pdfMode, mode, "each real view mode decodes unchanged")
        }
    }
}
