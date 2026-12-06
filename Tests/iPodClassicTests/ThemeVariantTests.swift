import XCTest
import SwiftUI
@testable import iPodClassic

/// Theme color variants: both user-selectable device themes (black and
/// silver) across every themed color, the wheel edge-shade ramp, and
/// MenuItem's isDisabled flag participating in equality (a row that
/// un-greys must count as changed so it re-renders).
final class ThemeVariantTests: XCTestCase {

    func testThemeNamesMatchSelectableIds() {
        XCTAssertEqual(Theme.themeNames, ["Black", "Silver"])
        // Every selectable theme id resolves to concrete colors.
        for id in 0..<Theme.themeNames.count {
            _ = Theme.body(id)
            _ = Theme.wheelFace(id)
            _ = Theme.wheelCenter(id)
            _ = Theme.wheelEdge(id)
            _ = Theme.wheelLabel(id)
            _ = Theme.wheelRim(id)
            _ = Theme.wheelEdgeShade(id, 0.5)
        }
    }

    func testBlackThemeUsesTheClassicConstants() {
        // The accessors are func+property pairs that share names
        // (wheelFace(let)/wheelFace(func)), so the constants are pinned
        // through the constructor values they produce at theme 0.
        XCTAssertEqual(Theme.body(0), Theme.bodyColor)
        XCTAssertEqual(Theme.wheelFace(0), Color(red: 0.125, green: 0.125, blue: 0.130))
        XCTAssertEqual(Theme.wheelCenter(0), Color(red: 0.07, green: 0.07, blue: 0.074))
        XCTAssertEqual(Theme.wheelEdge(0), Color(red: 0.175, green: 0.175, blue: 0.180))
        XCTAssertEqual(Theme.wheelLabel(0), Color(red: 0.560, green: 0.560, blue: 0.575))
        XCTAssertEqual(Theme.wheelRim(0), Color(white: 0.055))
    }

    func testSilverThemeUsesItsOwnColors() {
        XCTAssertNotEqual(Theme.body(1), Theme.body(0), "the silver body is not the black body")
        XCTAssertNotEqual(Theme.wheelFace(1), Theme.wheelFace(0))
        XCTAssertNotEqual(Theme.wheelCenter(1), Theme.wheelCenter(0))
        XCTAssertNotEqual(Theme.wheelEdge(1), Theme.wheelEdge(0))
        XCTAssertNotEqual(Theme.wheelLabel(1), Theme.wheelLabel(0))
        XCTAssertNotEqual(Theme.wheelRim(1), Theme.wheelRim(0))
    }

    /// Out-of-range ids (settings drift, decode) fall back to black —
    /// the cycling UI only ever produces 0/1, but decode must not trap.
    func testUnknownThemeIdsFallBackToBlack() {
        XCTAssertEqual(Theme.body(2), Theme.body(0))
        XCTAssertEqual(Theme.wheelFace(-1), Theme.wheelFace(0))
        XCTAssertEqual(Theme.wheelRim(7), Theme.wheelRim(0))
        XCTAssertEqual(Theme.wheelEdgeShade(9, 0), Theme.wheelEdgeShade(0, 0))
    }

    /// The rim-falloff ramp darkens monotonically with the level, and the
    /// per-theme endpoint tones are pinned (black 0.175 → 0.075, silver
    /// 0.66 → 0.46) with the production formulas' inputs.
    func testWheelEdgeShadeRampPerTheme() {
        for theme in 0...1 {
            XCTAssertNotEqual(Theme.wheelEdgeShade(theme, 0), Theme.wheelEdgeShade(theme, 1),
                              "theme \(theme): the ramp actually darkens")
            var previous = Theme.wheelEdgeShade(theme, 0)
            for level in stride(from: 0.3, through: 1.0, by: 0.3) {
                let current = Theme.wheelEdgeShade(theme, level)
                XCTAssertNotEqual(previous, current,
                                  "theme \(theme): each level step darkens (level \(level))")
                previous = current
            }
        }
        // Endpoint tones pinned with the production formulas' inputs
        // (identical expressions — the exact gray the ramp produces).
        XCTAssertEqual(Theme.wheelEdgeShade(0, 0), Color(white: 0.175 - 0.10 * 0))
        XCTAssertEqual(Theme.wheelEdgeShade(0, 1), Color(white: 0.175 - 0.10 * 1))
        XCTAssertEqual(Theme.wheelEdgeShade(1, 0), Color(white: 0.66 - 0.20 * 0))
        XCTAssertEqual(Theme.wheelEdgeShade(1, 1), Color(white: 0.66 - 0.20 * 1))
    }

    // MARK: MenuItem disabled rows

    /// Greyed rows dim (MenuRow) and activation handlers refuse them —
    /// the REFUSAL lives in the screens. What is testable here is that
    /// the disabled flag participates in equality: a row whose greyed
    /// state changed must count as a different row so the un-greying
    /// re-render actually happens (the gating rows un-grey live via the
    /// @Observable download state read).
    func testMenuItemEqualitySeesTheDisabledFlag() {
        let plain = MenuItem(id: "memos", title: "Voice Memos")
        var greyed = plain
        greyed.isDisabled = true
        XCTAssertNotEqual(plain, greyed,
                          "un-greying a row must count as a change, or the row never re-renders")
        XCTAssertEqual(plain, MenuItem(id: "memos", title: "Voice Memos"))

        // Cheap pin that the custom == covers every field it claims.
        var withDetail = plain
        withDetail.detail = "3 ✓"
        XCTAssertNotEqual(plain, withDetail)
        var withSubtitle = plain
        withSubtitle.subtitle = "artist"
        XCTAssertNotEqual(plain, withSubtitle)
        var action = plain
        action.isActionRow = true
        XCTAssertNotEqual(plain, action)
        var chevron = plain
        chevron.showsChevron = false
        XCTAssertNotEqual(plain, chevron)
    }
}
