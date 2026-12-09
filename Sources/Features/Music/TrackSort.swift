import Foundation
import MusicKit

/// Sort orders for the tracks inside one album or playlist — the "Sort By"
/// header row that sits above Shuffle on both screens. Index 0 is the
/// list's natural order (album track order, playlist order); the rest
/// re-order the SAME list, so what the screen shows is also the order
/// Play All and a track tap play in.
///
/// The comparator is generic and closure-fed (like
/// `MusicService.orderedByID`) because MusicKit `Song`s can't be
/// constructed in tests — the live screens pass key-path readers, the
/// unit tests pass plain structs.
enum TrackSort {
    /// Row labels by sort index. Index 0's label is screen-specific
    /// ("Track Order" on an album, "Playlist Order" on a playlist), so
    /// screens show it through `label(_:natural:)`.
    static let labels = ["", "Title", "Artist", "Duration", "Recently Added", "Recently Played"]

    /// Highest valid sort index — the clamp bound for the persisted setting.
    static let maxIndex = labels.count - 1

    /// The detail text for a Sort By row: the natural-order name at index
    /// 0, the shared label otherwise. An out-of-range index is clamped
    /// into the table (the settings layer clamps too; this keeps a stale
    /// value from crashing a row).
    /// - Parameters:
    ///   - sort: The sort index.
    ///   - natural: Screen-specific name for index 0.
    /// - Returns: The label to show.
    static func label(_ sort: Int, natural: String) -> String {
        let i = min(max(0, sort), maxIndex)
        return i == 0 ? natural : labels[i]
    }

    /// Re-orders `items` by `sort`. Index 0 (and any out-of-range index)
    /// returns `items` untouched — natural order is whatever the album
    /// relation or playlist delivered.
    ///
    /// Text sorts compare case-insensitively; every sort breaks ties on
    /// `id`, because Swift's `sorted` is not stable and two songs sharing
    /// a title must not swap places between renders. "Recently …" sorts
    /// run newest-first with missing dates last; Duration treats a
    /// missing value as 0.
    /// - Parameters:
    ///   - items: The tracks in natural order.
    ///   - sort: The sort index (0 = natural).
    ///   - id: Reads an item's stable identity (the tiebreaker).
    ///   - title: Reads the sort title.
    ///   - artist: Reads the artist credit.
    ///   - duration: Reads the duration in seconds (nil allowed).
    ///   - added: Reads the library-added date (nil allowed).
    ///   - played: Reads the last-played date (nil allowed).
    /// - Returns: The items in the requested order.
    nonisolated static func sorted<Item>(
        _ items: [Item], by sort: Int,
        id: (Item) -> String,
        title: (Item) -> String,
        artist: (Item) -> String,
        duration: (Item) -> TimeInterval?,
        added: (Item) -> Date?,
        played: (Item) -> Date?
    ) -> [Item] {
        /// Case-insensitive text sort with the id tiebreaker.
        func byText(_ key: (Item) -> String) -> [Item] {
            items.sorted { a, b in
                let ka = key(a).lowercased(), kb = key(b).lowercased()
                if ka == kb { return id(a) < id(b) }
                return ka < kb
            }
        }
        /// Numeric/date sort on `key`, missing values as `missing`, ties
        /// on id; `ascending` picks the direction.
        func byNumber<T: Comparable>(_ key: (Item) -> T?, missing: T, ascending: Bool) -> [Item] {
            items.sorted { a, b in
                let ka = key(a) ?? missing, kb = key(b) ?? missing
                if ka == kb { return id(a) < id(b) }
                return ascending ? ka < kb : ka > kb
            }
        }
        switch sort {
        case 1: return byText(title)
        case 2: return byText(artist)
        case 3: return byNumber(duration, missing: 0, ascending: true)
        case 4: return byNumber(added, missing: .distantPast, ascending: false)
        case 5: return byNumber(played, missing: .distantPast, ascending: false)
        default: return items
        }
    }

    /// Production overload over MusicKit songs.
    /// - Parameters:
    ///   - songs: The tracks in natural order.
    ///   - sort: The sort index (0 = natural).
    /// - Returns: The songs in the requested order.
    @MainActor
    static func sorted(_ songs: [Song], by sort: Int) -> [Song] {
        sorted(songs, by: sort,
               id: { $0.id.rawValue },
               title: { $0.title },
               artist: { $0.artistName },
               duration: { $0.duration },
               added: { $0.libraryAddedDate },
               played: { $0.lastPlayedDate })
    }
}
