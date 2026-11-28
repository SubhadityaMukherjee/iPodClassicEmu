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
}
