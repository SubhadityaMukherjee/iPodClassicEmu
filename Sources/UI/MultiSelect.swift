import SwiftUI

/// Shared multi-select mode for the list screens (notes, voice memos,
/// books): one value per screen in a `@State`, mutated in place.
///
/// The owning screen drives input itself — this type only owns the
/// state and the row decoration so the three features don't each grow
/// a private copy of the same bookkeeping.
struct MultiSelectMode {
    /// Whether the screen is currently in select mode (checkmark rows,
    /// center toggles instead of activating).
    var isActive = false
    /// Row ids the user has picked so far.
    var picked: Set<String> = []
    /// Highlighted row (0/1) inside the trash-or-cancel hold panel.
    var panelSelection = 0

    /// Number of rows picked — drives the panel's confirm-row label.
    var count: Int { picked.count }

    /// Enters select mode with a clean slate (also the reset used when
    /// the trashed items leave the list).
    mutating func begin() {
        isActive = true
        picked = []
        panelSelection = 0
    }

    /// Exits select mode and forgets the picks (panel Cancel / MENU).
    mutating func end() {
        isActive = false
        picked = []
        panelSelection = 0
    }

    /// Flips one row's picked state, with the button haptic so a pick
    /// feels like a press. - Returns: true when the row is now picked.
    mutating func toggle(_ id: String) -> Bool {
        WheelHaptics.shared.ensureRunning()
        WheelHaptics.shared.buttonPress(strength: 0.6)
        if picked.contains(id) {
            picked.remove(id)
            return false
        }
        picked.insert(id)
        return true
    }

    /// Decorates a list row for select mode: a checkmark symbol on
    /// picked rows, no trailing chevron on any (they no longer push).
    /// Outside select mode the row is returned untouched.
    func decorate(_ item: MenuItem) -> MenuItem {
        guard isActive else { return item }
        var copy = item
        copy.showsChevron = false
        copy.symbol = picked.contains(item.id) ? "checkmark" : nil
        return copy
    }
}

/// The hold-center panel shown while selecting: a confirm row ("Trash
/// 3 Items") and Cancel. Shared by every multi-select screen so the
/// gesture vocabulary stays identical across features.
struct MultiSelectPanel: View {
    /// How many rows are picked (label + gating).
    let count: Int
    /// Confirm-row verb: "Trash" for the recoverable stores, "Delete"
    /// for books, which remove permanently.
    let confirmTitle: String
    /// Highlighted panel row index.
    let selection: Int
    /// Runs when the confirm row is activated with count > 0.
    let onConfirm: () -> Void
    /// Closes the panel without touching the picks.
    let onCancel: () -> Void

    /// Renders the two-row panel; the confirm row is greyed while
    /// nothing is picked (activation is refused by the caller anyway).
    var body: some View {
        ModalPanel(title: "Select Multiple", onClose: onCancel) {
            VStack(spacing: 0) {
                MenuRow(item: MenuItem(id: "ms.confirm", title: "\(confirmTitle) \(count) Item\(count == 1 ? "" : "s")",
                                       showsChevron: false, isDisabled: count == 0),
                        selected: selection == 0)
                    .frame(height: 30.5)
                    .onTapGesture { if count > 0 { onConfirm() } }
                MenuRow(item: MenuItem(id: "ms.cancel", title: "Cancel", showsChevron: false),
                        selected: selection == 1)
                    .frame(height: 30.5)
                    .onTapGesture { onCancel() }
            }
            .padding(.top, 2)
        }
    }
}

/// Confirmation panel behind the "Delete All" row on the Trash screens
/// (notes, voice memos). Emptying the trash is permanent and bulk, so
/// it gets this second step; Cancel is row 0 so a stray press destroys
/// nothing. Shared by both screens — only the sentence differs.
struct DeleteAllConfirmPanel: View {
    /// One-line warning above the rows, e.g. "All 3 notes will be
    /// deleted forever."
    let message: String
    /// Highlighted row: 0 = Cancel, 1 = Delete All.
    let selection: Int
    /// Called when the ✕ button is tapped (dismisses without deleting).
    let onClose: () -> Void

    /// Renders the warning over the Cancel / Delete All rows.
    var body: some View {
        ModalPanel(title: "Delete All", onClose: onClose) {
            VStack(spacing: 8) {
                Text(message)
                    .font(Theme.font(13, .medium))
                    .foregroundStyle(Theme.inkDim)
                MenuList(
                    items: [MenuItem(id: "cancel", title: "Cancel"),
                            MenuItem(id: "delete", title: "Delete All")],
                    selection: selection, compact: true
                )
            }
        }
    }
}
