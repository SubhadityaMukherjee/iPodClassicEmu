import SwiftUI
import MusicKit

/// One row in an iPod-style menu.
struct MenuItem: Identifiable, Equatable {
    /// Stable row identity for ForEach/diffing (route name or row key).
    let id: String
    /// Row title text.
    let title: String
    /// Second line (e.g. artist under a song title).
    var subtitle: String? = nil
    /// Right-aligned value text ("On", "Medium", …).
    var detail: String? = nil
    /// Trailing SF Symbol replacing the chevron (Shuffle, Cover Flow…).
    var symbol: String? = nil
    /// Whether to draw the trailing ">" chevron (off for leaf/value rows).
    var showsChevron: Bool = true
    /// Action rows (Play All, Shuffle All, Sort By) sit on a grey band.
    var isActionRow: Bool = false
    /// Greyed-out row: rendered dimmed; activation is the handler's job
    /// to refuse (e.g. Voice Memos with no voice model downloaded).
    var isDisabled: Bool = false

    /// Memberwise initializer with iPod defaults (chevron shown, plain row).
    ///
    /// - Parameters:
    ///   - id: Stable row identity.
    ///   - title: Row title text.
    ///   - subtitle: Optional second line under the title.
    ///   - detail: Optional right-aligned value text ("On", "Medium", …).
    ///   - symbol: Optional trailing SF Symbol replacing the chevron.
    ///   - showsChevron: Whether the ">" chevron is drawn.
    ///   - isActionRow: Whether the row sits on a grey action band.
    ///   - isDisabled: Whether the row is greyed out and inert.
    init(id: String, title: String, subtitle: String? = nil, detail: String? = nil, symbol: String? = nil, showsChevron: Bool = true, isActionRow: Bool = false, isDisabled: Bool = false) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.detail = detail
        self.symbol = symbol
        self.showsChevron = showsChevron
        self.isActionRow = isActionRow
        self.isDisabled = isDisabled
    }

    /// Compares every field, not just `id`, so a row whose detail/symbol text
    /// changed counts as different and re-renders.
    ///
    /// - Parameters:
    ///   - lhs: Left row.
    ///   - rhs: Right row.
    static func == (lhs: MenuItem, rhs: MenuItem) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.subtitle == rhs.subtitle
            && lhs.detail == rhs.detail && lhs.symbol == rhs.symbol && lhs.showsChevron == rhs.showsChevron
            && lhs.isActionRow == rhs.isActionRow && lhs.isDisabled == rhs.isDisabled
    }
}

/// Row height for two-line or thumbnail rows.
enum MenuRowStyle {
    case normal      // single line, bold
    case twoLine     // title + subtitle
    case thumbnail   // artwork + title + subtitle
}

/// Moves a list selection with wheel ticks, honoring the Infinite Tick and
/// Rubber Band Tick settings. Returns true when the selection changed.
@discardableResult
func moveListSelection(_ selection: inout Int, count: Int, delta: Int, settings: AppSettings) -> Bool {
    guard count > 0 else { return false }
    let next = selection + delta
    if next >= 0 && next < count {
        selection = next
        WheelFeedback.tick(dir: delta)
        return true
    }
    if settings.infiniteTick {
        selection = (next + count) % count
        WheelFeedback.tick(dir: delta)
        return true
    }
    // End of list: stop silently (no overscroll sound).
    return false
}

/// The classic list: bold rows, blue gradient on the selected row, chevrons
/// and right-aligned detail values. Rows keep the selection pinned near the
/// middle once the list scrolls, like the original.
struct MenuList: View {
    /// Rows to display.
    let items: [MenuItem]
    /// Index of the highlighted row.
    let selection: Int
    /// Tighter row spacing for embedded lists (split layouts).
    var compact = false
    /// Message shown when there are no items.
    var emptyText = "No Items"
    /// Show 1-based row numbers (Cover Flow track list).
    var numbered = false
    /// Row layout style.
    var style: MenuRowStyle = .normal

    @EnvironmentObject private var settings: AppSettings

    /// Renders only the visible window of rows inside a ScrollView — whole
    /// rows only, stepping one row at a time as the selection moves, like
    /// the classic iPod.
    var body: some View {
        GeometryReader { geo in
            let m = settings.fontMultiplier
            // Exact fit: only whole rows render (a partially clipped row at
            // the bottom looks broken). The window persists across ticks and
            // steps one row at a time, like the classic.
            let visible = visibleRows(from: windowIndex, height: geo.size.height, m: m)
            let tail = max(0, items.count - visibleRows(from: max(0, items.count - 1), height: geo.size.height, m: m))
            let start = min(max(0, windowIndex), tail)
            let slice = items.dropFirst(start).prefix(visible)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    ForEach(Array(slice.enumerated()), id: \.element.id) { offset, item in
                        MenuRow(item: item, selected: start + offset == selection, compact: compact, index: numbered ? start + offset + 1 : nil, style: style, thumb: thumbProvider?(item))
                            .frame(height: rowHeight(for: item) * m)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: geo.size.width)
            .onChange(of: selection) { old, new in
                let n = visibleRows(from: start, height: geo.size.height, m: m)
                let end = start + n
                if new >= end {
                    windowIndex = start + (new - end) + 1
                } else if new < start {
                    windowIndex = new
                }
            }
            .onChange(of: items.count) { _, _ in
                // List contents changed (library refresh): keep showing
                // roughly where the user was. Resetting to 0 teleported
                // the viewport to the top while the selection stayed deep
                // — one wasted tick, and the blue row vanished.
                let n = visibleRows(from: windowIndex, height: geo.size.height, m: m)
                windowIndex = min(max(0, windowIndex), max(0, items.count - n))
            }
        }
        .overlay {
            if items.isEmpty {
                Text(emptyText)
                    .font(.system(size: compact ? 14 : 16, weight: .semibold))
                    .foregroundStyle(Theme.inkDim)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// Optional artwork lookup for thumbnail-style rows (album art, photos).
    var thumbProvider: ((MenuItem) -> Artwork?)? = nil

    /// Row height for a specific item (action rows stay single-line bands).
    private func rowHeight(for item: MenuItem) -> CGFloat {
        if item.isActionRow {
            return compact ? 28 : 33
        }
        switch style {
        case .normal: return compact ? 28 : 33
        case .twoLine: return compact ? 38 : 43
        case .thumbnail: return compact ? 40 : 47
        }
    }

    /// The tallest unscaled row height for the current style.
    private var styleMaxRowHeight: CGFloat {
        switch style {
        case .normal: return 33
        case .twoLine: return 43
        case .thumbnail: return 47
        }
    }

    /// How many whole rows starting at `start` fit in `height`.
    private func visibleRows(from start: Int, height: CGFloat, m: CGFloat) -> Int {
        var total: CGFloat = 0
        var n = 0
        var i = max(0, start)
        while i < items.count {
            let h = rowHeight(for: items[i]) * m
            if total + h > height + 0.5 { break }
            total += h
            n += 1
            i += 1
        }
        return max(1, n)
    }

    /// First row index of the visible window; steps as the selection moves
    /// so the highlighted row stays on screen. Persisting across ticks is
    /// what makes the list scroll one row per tick instead of re-centering.
    ///
    /// Concept: swiftui-views-and-state → docs/concepts/swiftui-views-and-state.md
    @State private var windowIndex = 0
}

/// Grey band behind action rows (Play All / Shuffle All / Sort By), like the
/// original iPod's album action strip.
struct ActionBand: View {
    /// Renders the grey gradient band with top/bottom hairlines.
    var body: some View {
        LinearGradient(
            colors: [Color(white: 0.85), Color(white: 0.79)],
            startPoint: .top, endPoint: .bottom
        )
        .overlay(
            VStack(spacing: 0) {
                Rectangle().fill(Color.black.opacity(0.10)).frame(height: 0.7)
                Spacer()
                Rectangle().fill(Color.black.opacity(0.10)).frame(height: 0.7)
            }
        )
    }
}

/// A single menu row.
struct MenuRow: View {
    /// Row content.
    let item: MenuItem
    /// Whether this is the highlighted (blue) row.
    let selected: Bool
    /// Tighter spacing variant.
    var compact = false
    /// 1-based row number to show, if any.
    var index: Int? = nil
    /// Row layout style.
    var style: MenuRowStyle = .normal
    /// Artwork for thumbnail-style rows.
    var thumb: Artwork? = nil

    @EnvironmentObject private var settings: AppSettings

    /// Renders one row: optional number/thumbnail, title (+subtitle), and
    /// trailing detail/symbol/chevron; the selected row sits on the blue
    /// selection gradient.
    var body: some View {
        let m = settings.fontMultiplier
        let effectiveStyle: MenuRowStyle = item.isActionRow ? .normal : style
        HStack(spacing: 0) {
            if effectiveStyle == .thumbnail {
                thumbnail
                    .padding(.leading, 3)
                    .padding(.trailing, 5)
            }
            if let index, effectiveStyle != .thumbnail {
                Text("\(index)")
                    .font(.system(size: compact ? 12 : 13, weight: .semibold))
                    .foregroundStyle(selected ? Color.white.opacity(0.85) : Theme.inkDim)
                    .frame(width: compact ? 18 : 22, alignment: .center)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(item.title)
                    .font(Theme.row((compact ? 16.5 : (effectiveStyle == .normal ? 18.5 : 17)) * m))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if item.subtitle != nil && effectiveStyle != .normal {
                    Text(item.subtitle!)
                        .font(.system(size: (compact ? 12.5 : 13.5) * m, weight: .medium))
                        .foregroundStyle(selected ? Color.white.opacity(0.82) : Theme.inkDim)
                        .lineLimit(1)
                        .padding(.top, 1)
                }
            }
            .padding(.leading, index == nil && effectiveStyle == .normal ? 6 : 2)
            Spacer(minLength: 4)
            if let detail = item.detail {
                Text(detail)
                    .font(Theme.row((compact ? 15 : 17.5) * m))
                    .lineLimit(1)
                    .padding(.trailing, 6)
            }
            if let symbol = item.symbol {
                Image(systemName: symbol)
                    .font(.system(size: compact ? 14 : 16, weight: .semibold))
                    .padding(.trailing, 4)
            }
            if item.showsChevron && item.symbol == nil {
                Image(systemName: "chevron.right")
                    .font(.system(size: compact ? 12 : 14, weight: .bold))
                    .padding(.trailing, 5)
            }
        }
        .foregroundStyle(selected ? Color.white : Theme.ink)
        // Greyed-out rows: content dimmed regardless of selection — the
        // selection band still moves onto them (indices can't skip) but
        // activation handlers refuse them.
        .opacity(item.isDisabled ? 0.38 : 1)
        .background {
            ZStack {
                if item.isActionRow {
                    ActionBand()
                }
                if selected {
                    SelectionGradient()
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Theme.selEdge.opacity(0.9), lineWidth: 0.7))
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .contentShape(Rectangle())
    }

    /// The 34×34 artwork square, or a grey fallback with a note glyph when
    /// the row has no artwork.
    @ViewBuilder
    private var thumbnail: some View {
        if let thumb {
            ArtworkView(artwork: thumb, width: 34, height: 34)
                .frame(width: 34, height: 34)
                .clipShape(RoundedRectangle(cornerRadius: 3))
                .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.black.opacity(0.2), lineWidth: 0.5))
        } else {
            RoundedRectangle(cornerRadius: 3)
                .fill(Color(white: 0.82))
                .frame(width: 34, height: 34)
                .overlay(Image(systemName: "music.note").font(.system(size: 13)).foregroundStyle(Theme.inkDim))
        }
    }
}

/// Left menu column + right preview pane, like the Music menu screens.
struct SplitMenuLayout<Preview: View>: View {
    /// Left-column menu rows.
    let items: [MenuItem]
    /// Highlighted row index in the left column.
    let selection: Int
    /// Right-pane contents for the current selection.
    @ViewBuilder var preview: () -> Preview

    @EnvironmentObject private var settings: AppSettings

    /// Renders the compact menu on the left (52% width) and the preview pane
    /// on the right, separated by a divider with a drop shadow cast onto the
    /// pane.
    var body: some View {
        GeometryReader { geo in
            let menuW = geo.size.width * 0.52
            HStack(alignment: .top, spacing: 0) {
                MenuList(items: items, selection: selection, compact: true)
                    .frame(width: menuW, height: geo.size.height)
                Rectangle()
                    .fill(Color.black.opacity(0.16))
                    .frame(width: 1, height: geo.size.height)
                ZStack {
                    // Silver theme: the preview pane reads as recessed grey.
                    if settings.theme == 1 {
                        LinearGradient(
                            colors: [Color(white: 0.80), Color(white: 0.74)],
                            startPoint: .leading, endPoint: .trailing
                        )
                    }
                    PaperBackground()
                    preview()
                }
                .frame(maxWidth: .infinity, maxHeight: geo.size.height)
                .clipped()
                .overlay(alignment: .leading) {
                    // Drop shadow cast from the menu onto the pane.
                    Rectangle()
                        .fill(Color.black.opacity(0.22))
                        .frame(width: 7)
                        .blur(radius: 4)
                        .allowsHitTesting(false)
                }
            }
        }
    }
}

/// iPod-style modal panel (Camera Options, confirmations…).
struct ModalPanel<Content: View>: View {
    /// Panel heading.
    let title: String
    /// Called when the ✕ button is tapped.
    var onClose: () -> Void
    /// Panel body rendered below the title bar.
    @ViewBuilder var content: () -> Content

    /// Renders the panel: title bar with a close button over the content,
    /// on paper with a stroke and shadow.
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title)
                    .font(Theme.barTitle(19))
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Theme.ink)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .overlay(alignment: .bottom) { Rectangle().fill(Color.black.opacity(0.14)).frame(height: 1) }

            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .background(PaperBackground().clipShape(RoundedRectangle(cornerRadius: 6)))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.black.opacity(0.35), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
    }
}

/// Overlay container for modal panels inside the screen.
struct ModalHost<Panel: View>: View {
    /// The panel to present.
    @ViewBuilder var panel: () -> Panel

    /// Hosts a modal panel over a scrim, with a combined opacity/scale
    /// transition for show/hide.
    var body: some View {
        ZStack {
            Color.black.opacity(0.30)
            panel()
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.94)))
    }
}

/// Small capsule toast pinned near the bottom of the screen ("Added to
/// Queue", errors). Show it with a transition, clear the text after a beat.
struct ToastCapsule: View {
    /// Message to show.
    let text: String

    /// Renders the capsule pinned near the bottom of the screen; hit-testing
    /// is disabled so it never blocks the content behind it.
    var body: some View {
        VStack {
            Spacer()
            Text(text)
                .font(Theme.font(12, .bold))
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color(white: 0.85)))
                .padding(.bottom, 30)
        }
        .transition(.opacity)
        .allowsHitTesting(false)
    }
}
