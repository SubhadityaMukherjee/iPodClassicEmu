import Foundation
import MusicKit
import os

/// Apple Music library access: one-time library fetch, cached in memory,
/// plus per-item lookups used by screens and the title bar.
/// MainActor-isolated so refreshes mutate the observable arrays on the
/// main thread — off-main mutations can leave mounted views stale (the
/// list shows old data while direct array readers see the new items).
@MainActor
@Observable
final class MusicService {
    /// Current MusicKit authorization status (drives the Connect prompt).
    ///
    /// Concept: MusicKit → docs/concepts/musickit.md
    private(set) var status: MusicAuthorization.Status = MusicAuthorization.currentStatus
    /// Cached library albums, published once per completed load.
    private(set) var albums: [Album] = []
    /// Cached library artists, published once per completed load.
    private(set) var artists: [Artist] = []
    /// Cached library songs, published once per completed load.
    private(set) var songs: [Song] = []
    /// Cached library playlists, published once per completed load.
    private(set) var playlists: [Playlist] = []
    /// True once a load has completed (including the QA seed path).
    private(set) var loaded = false
    /// True while a library load is in flight; guards re-entry.
    private(set) var loading = false
    /// When the cache was last filled; drives `isStale`.
    private var lastLoaded: Date?

    /// Constructible anywhere (AppModel builds it in its own init); every
    /// other method is MainActor-isolated.
    nonisolated init() {}

    /// The library goes stale while the app stays resident (iOS keeps it
    /// in memory for days) — new songs/albums wouldn't appear otherwise.
    private static let staleAfter: TimeInterval = 120

    /// True when nothing is cached yet or the cache is older than
    /// `staleAfter` — iOS keeps the app resident for days, so an
    /// unrefreshed cache would hide newly added music.
    var isStale: Bool {
        guard loaded, let lastLoaded else { return true }
        return Date().timeIntervalSince(lastLoaded) > Self.staleAfter
    }

    /// Re-fetches the library only when the cached copy is stale.
    func refreshIfStale() async {
        guard isStale else { return }
        await loadLibrary()
    }

    /// Convenience: MusicKit access has been granted.
    var isAuthorized: Bool { status == .authorized }

    /// Re-reads the authorization status so screens pick up changes made
    /// in Settings while the app runs.
    func refreshStatus() {
        status = MusicAuthorization.currentStatus
    }

    /// Runs the MusicKit permission prompt and loads the library on grant.
    ///
    /// Concept: MusicKit → docs/concepts/musickit.md
    func requestAccess() async {
        status = await MusicAuthorization.request()
        if isAuthorized { await loadLibrary() }
    }

    /// Loads the whole library once. Screens filter/slice the cached arrays.
    func loadLibrary() async {
        // QA hook: seed a deterministic fake library for simulator testing.
        let qaEnv = ProcessInfo.processInfo.environment["FAKE_LIBRARY"]
        Logger(subsystem: "com.ipodclassic.app", category: "qa").notice("loadLibrary entered, FAKE_LIBRARY=\(qaEnv ?? "nil", privacy: .public)")
        if qaEnv == "1" {
            seedFakeLibrary()
            loaded = true
            lastLoaded = Date()
            return
        }
        guard isAuthorized, !loading else { return }
        loading = true
        defer { loading = false }

        // Fetch all four sections CONCURRENTLY (each request enumerates
        // the whole library — serial fetching stretched the reload out to
        // the SUM of the requests), sort off-main, and publish only once:
        // assigning the @Observable arrays mid-load re-rendered every
        // music screen four times per reload AND left mixed-state windows
        // (albums filled while songs was still empty — the same class of
        // bug that made artist Shuffle All silently no-op).
        async let albumItems = Self.fetchItems(Album.self)
        async let artistItems = Self.fetchItems(Artist.self)
        async let songItems = Self.fetchItems(Song.self)
        async let playlistItems = Self.fetchItems(Playlist.self)
        let (albumsRaw, artistsRaw, songsRaw, playlistsRaw) =
            await (albumItems, artistItems, songItems, playlistItems)

        async let sortedAlbums = Task.detached(priority: .userInitiated) {
            Self.sortAlbums(albumsRaw)
        }.value
        async let sortedArtists = Task.detached(priority: .userInitiated) {
            Self.sortArtists(artistsRaw)
        }.value
        async let sortedSongs = Task.detached(priority: .userInitiated) {
            Self.sortSongs(songsRaw)
        }.value
        async let sortedPlaylists = Task.detached(priority: .userInitiated) {
            Self.sortPlaylists(playlistsRaw)
        }.value
        albums = await sortedAlbums
        artists = await sortedArtists
        songs = await sortedSongs
        playlists = await sortedPlaylists

        clearMenuCaches()
        loaded = true
        lastLoaded = Date()
    }

    /// One whole-library fetch (nonisolated so the four `async let`
    /// fetches run truly in parallel; sorting is detached — localized
    /// collation over a whole library takes hundreds of milliseconds per
    /// section).
    private nonisolated static func fetchItems<T: MusicLibraryRequestable>(_ type: T.Type) async -> [T] {
        (try? await MusicLibraryRequest<T>().response().items.compactMap { $0 }) ?? []
    }

    /// Albums by artist name, then title (localized, case-insensitive).
    private nonisolated static func sortAlbums(_ items: [Album]) -> [Album] {
        items.sorted { a, b in
            if a.artistName.localizedCaseInsensitiveCompare(b.artistName) != .orderedSame {
                return a.artistName.localizedCaseInsensitiveCompare(b.artistName) == .orderedAscending
            }
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        }
    }

    /// Artists by name (localized, case-insensitive).
    private nonisolated static func sortArtists(_ items: [Artist]) -> [Artist] {
        items.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Songs by artist, then album title, then track number — library order.
    private nonisolated static func sortSongs(_ items: [Song]) -> [Song] {
        items.sorted { a, b in
            if a.artistName.localizedCaseInsensitiveCompare(b.artistName) != .orderedSame {
                return a.artistName.localizedCaseInsensitiveCompare(b.artistName) == .orderedAscending
            }
            if (a.albumTitle ?? "").localizedCaseInsensitiveCompare(b.albumTitle ?? "") != .orderedSame {
                return (a.albumTitle ?? "").localizedCaseInsensitiveCompare(b.albumTitle ?? "") == .orderedAscending
            }
            return (a.trackNumber ?? 0) < (b.trackNumber ?? 0)
        }
    }

    /// Playlists by name (localized, case-insensitive).
    private nonisolated static func sortPlaylists(_ items: [Playlist]) -> [Playlist] {
        items.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Deterministic fake library for wheel/scroll QA in the simulator.
    /// Song is immutable MusicKit data, so we can't construct real songs;
    /// QA uses the raw list shape instead via the UI. We instead fake the
    /// *screen-level* data path: titles/artists come from a JSON the tests
    /// can assert against. (Songs themselves stay empty — the songs screen
    /// builds MenuItems from `songs`, so for QA we construct Song-like
    /// placeholders is impossible; instead the fake library only fills
    /// albums/artists names. The scroll test asserts on row scrolling.)
    private func seedFakeLibrary() {
        QASeed.songs = (0..<300).map { i in
            QASeed.FakeSong(
                id: "qa.song.\(i)",
                title: String(format: "Song %03d", i),
                artist: "Artist \(i % 12)",
                album: "Album \(i / 10)",
                duration: Double(90 + i % 200)
            )
        }
        UserDefaults.standard.set(QASeed.songs.count, forKey: "qa.seed.count")
        loaded = true
    }

    // MARK: Lookups (used by ScreenRouter for titles)

    /// Album by raw ID, or nil when it isn't (or no longer is) cached.
    func album(_ id: String) -> Album? { albums.first { $0.id.rawValue == id } }
    /// Artist by raw ID, or nil when it isn't (or no longer is) cached.
    func artist(_ id: String) -> Artist? { artists.first { $0.id.rawValue == id } }
    /// Playlist by raw ID, or nil when it isn't (or no longer is) cached.
    func playlist(_ id: String) -> Playlist? { playlists.first { $0.id.rawValue == id } }

    /// Album title for the title bar, "Album" when the lookup misses.
    func albumTitle(_ id: String) -> String { album(id)?.title ?? "Album" }
    /// Artist name for the title bar, "Artist" when the lookup misses.
    func artistName(_ id: String) -> String { artist(id)?.name ?? "Artist" }
    /// Playlist name for the title bar, "Playlist" when the lookup misses.
    func playlistName(_ id: String) -> String { playlist(id)?.name ?? "Playlist" }

    /// Best-effort album lookup for a song (songs don't carry album ids; we
    /// match by title + artist).
    func album(forSong song: Song) -> Album? {
        albums.first { $0.title == song.albumTitle && $0.artistName == song.artistName }
            ?? albums.first { $0.title == song.albumTitle }
    }

    // MARK: Cached menu lists
    // Sorting + MenuItem construction over a whole library is expensive;
    // doing it per wheel tick froze scrolling on large libraries. Caches
    // are keyed by the library generation (bumped on every reload) plus
    // their sort option, so a refresh always rebuilds.

    /// Library generation; bumped on every reload so stale caches rebuild.
    private var generation = 0
    /// Album ID → its ordered tracks (see `tracks(forAlbum:)`).
    private var albumTracksCache: [String: [Song]] = [:]
    /// Memoized Songs rows, valid for one (generation, sort) pair.
    private var songsMenuCache: (generation: Int, sort: Int, items: [MenuItem])?
    /// Memoized Albums rows, valid for one (generation, sort) pair.
    private var albumsMenuCache: (generation: Int, sort: Int, items: [MenuItem])?
    /// Memoized Artists rows, valid for one generation.
    private var artistsMenuCache: (generation: Int, items: [MenuItem])?
    /// Memoized Playlists rows, valid for one generation.
    private var playlistsMenuCache: (generation: Int, items: [MenuItem])?
    /// Memoized Genres rows, valid for one generation.
    private var genresMenuCache: (generation: Int, items: [MenuItem])?
    /// Memoized Recently Added rows, valid for one generation.
    private var recentMenuCache: (generation: Int, items: [MenuItem])?

    /// Invalidates every menu cache by bumping `generation`; runs after
    /// each successful library load so menus rebuild with fresh data.
    func clearMenuCaches() {
        generation += 1
        albumTracksCache = [:]
        songsMenuCache = nil
        albumsMenuCache = nil
        artistsMenuCache = nil
        playlistsMenuCache = nil
        genresMenuCache = nil
        recentMenuCache = nil
    }

    /// Songs sorted by 0 Title / 1 Artist / 2 Duration / 3 Recently Added
    /// (by libraryAddedDate — releaseDate is the ORIGINAL release year, so
    /// freshly added old tracks would sort deep into the list), with an id
    /// tiebreaker (Swift's sort is not stable).
    func songsSorted(by sort: Int) -> [Song] {
        let list = songs
        /// Sort by `key` (case-insensitive), breaking ties by song id so
        /// identical keys keep one deterministic order (Swift's `sorted`
        /// is not stable).
        func stable(_ key: (Song) -> String) -> [Song] {
            list.sorted { a, b in
                let ka = key(a).lowercased(), kb = key(b).lowercased()
                if ka == kb { return a.id.rawValue < b.id.rawValue }
                return ka < kb
            }
        }
        switch sort {
        case 1: return stable { $0.artistName }
        case 2: return list.sorted { ($0.duration ?? 0) != ($1.duration ?? 0) ? ($0.duration ?? 0) < ($1.duration ?? 0) : $0.id.rawValue < $1.id.rawValue }
        case 3: return list.sorted { ($0.libraryAddedDate ?? .distantPast) != ($1.libraryAddedDate ?? .distantPast) ? ($0.libraryAddedDate ?? .distantPast) > ($1.libraryAddedDate ?? .distantPast) : $0.id.rawValue < $1.id.rawValue }
        default: return stable { $0.title }
        }
    }

    /// Albums sorted by 0 Title / 1 Artist / 2 Recently Added.
    func albumsSorted(by sort: Int) -> [Album] {
        let list = albums
        /// Sort by `key` (case-insensitive), ties broken by album id —
        /// the album twin of the song `stable` above.
        func stable(_ key: (Album) -> String) -> [Album] {
            list.sorted { a, b in
                let ka = key(a).lowercased(), kb = key(b).lowercased()
                if ka == kb { return a.id.rawValue < b.id.rawValue }
                return ka < kb
            }
        }
        switch sort {
        case 1: return stable { $0.artistName }
        case 2: return list.sorted { ($0.libraryAddedDate ?? .distantPast) != ($1.libraryAddedDate ?? .distantPast) ? ($0.libraryAddedDate ?? .distantPast) > ($1.libraryAddedDate ?? .distantPast) : $0.id.rawValue < $1.id.rawValue }
        default: return stable { $0.title }
        }
    }

    /// Songs menu rows for a sort, memoized per (generation, sort).
    /// - Parameter sort: 0 Title / 1 Artist / 2 Duration / 3 Recently Added.
    /// - Returns: Rows in sorted order, artist as subtitle.
    func songsMenuItems(sort: Int) -> [MenuItem] {
        if let c = songsMenuCache, c.generation == generation, c.sort == sort { return c.items }
        let items = songsSorted(by: sort).map { MenuItem(id: $0.id.rawValue, title: $0.title, subtitle: $0.artistName, showsChevron: false) }
        songsMenuCache = (generation, sort, items)
        return items
    }

    /// Albums menu rows for a sort, memoized per (generation, sort).
    /// - Parameter sort: 0 Title / 1 Artist / 2 Recently Added.
    /// - Returns: Rows in sorted order, artist as subtitle.
    func albumsMenuItems(sort: Int) -> [MenuItem] {
        if let c = albumsMenuCache, c.generation == generation, c.sort == sort { return c.items }
        let items = albumsSorted(by: sort).map { MenuItem(id: $0.id.rawValue, title: $0.title, subtitle: $0.artistName) }
        albumsMenuCache = (generation, sort, items)
        return items
    }

    /// Artists menu rows, memoized per generation.
    /// - Returns: Rows in name order.
    func artistsMenuItems() -> [MenuItem] {
        if let c = artistsMenuCache, c.generation == generation { return c.items }
        let items = artists
            .sorted { $0.name.lowercased() != $1.name.lowercased() ? $0.name.lowercased() < $1.name.lowercased() : $0.id.rawValue < $1.id.rawValue }
            .map { MenuItem(id: $0.id.rawValue, title: $0.name) }
        artistsMenuCache = (generation, items)
        return items
    }

    /// Playlist menu rows, memoized per generation.
    /// - Returns: Rows in name order.
    func playlistsMenuItems() -> [MenuItem] {
        if let c = playlistsMenuCache, c.generation == generation { return c.items }
        let items = playlists
            .sorted { $0.name.lowercased() != $1.name.lowercased() ? $0.name.lowercased() < $1.name.lowercased() : $0.id.rawValue < $1.id.rawValue }
            .map { MenuItem(id: $0.id.rawValue, title: $0.name) }
        playlistsMenuCache = (generation, items)
        return items
    }

    /// Genre menu rows, memoized per generation.
    /// - Returns: Rows in alphabetical order.
    func genresMenuItems() -> [MenuItem] {
        if let c = genresMenuCache, c.generation == generation { return c.items }
        let items = genres
            .sorted { $0.lowercased() != $1.lowercased() ? $0.lowercased() < $1.lowercased() : $0 < $1 }
            .map { MenuItem(id: $0, title: $0) }
        genresMenuCache = (generation, items)
        return items
    }

    /// Recently Added album rows, memoized per generation.
    /// - Returns: Rows newest-first.
    func recentMenuItems() -> [MenuItem] {
        if let c = recentMenuCache, c.generation == generation { return c.items }
        let items = recentlyAdded.map { MenuItem(id: $0.id.rawValue, title: $0.title, subtitle: $0.artistName) }
        recentMenuCache = (generation, items)
        return items
    }

    // MARK: Collections

    /// The artist's albums from the cached library (case-insensitive
    /// artist-credit match).
    func albums(byArtist artist: Artist) -> [Album] {
        albums.filter { $0.artistName.caseInsensitiveCompare(artist.name) == .orderedSame }
    }

    /// Albums tagged with `genre`, artist-sorted.
    func albums(inGenre genre: String) -> [Album] {
        albums.filter { $0.genreNames.contains(genre) }
            .sorted { $0.artistName.localizedCaseInsensitiveCompare($1.artistName) == .orderedAscending }
    }

    /// Every song for one artist page's Play All / Shuffle All: songs
    /// credited to the artist plus the songs of their albums (guest
    /// features whose credit string differs), deduped by ID. When the
    /// in-memory cache can't answer — e.g. the page opens before
    /// `loadLibrary` has published the songs — it falls back to a filtered
    /// library request, so a mid-load Play All never silently no-ops.
    func songs(forArtist artist: Artist) async -> [Song] {
        var list = songs.filter { $0.artistName.caseInsensitiveCompare(artist.name) == .orderedSame }
        var seen = Set(list.map { $0.id.rawValue })
        for album in albums(byArtist: artist) {
            for song in cachedTracks(forAlbum: album) where seen.insert(song.id.rawValue).inserted {
                list.append(song)
            }
        }
        guard list.isEmpty else { return list }
        var req = MusicLibraryRequest<Song>()
        req.filter(matching: \.artistName, equalTo: artist.name)
        let fetched = (try? await req.response().items.compactMap { $0 }) ?? []
        return fetched.sorted { a, b in
            let ta = a.albumTitle ?? "", tb = b.albumTitle ?? ""
            if ta.localizedCaseInsensitiveCompare(tb) != .orderedSame {
                return ta.localizedCaseInsensitiveCompare(tb) == .orderedAscending
            }
            return (a.trackNumber ?? 0) < (b.trackNumber ?? 0)
        }
    }

    /// Songs behind a genre page's Play All / Shuffle All: the cached
    /// songs of every album in the genre, deduped by ID; albums the cache
    /// can't answer yet (library still loading) fall back to per-album
    /// track fetches.
    func tracks(forGenre genre: String) async -> [Song] {
        var list: [Song] = []
        var seen = Set<String>()
        for album in albums(inGenre: genre) {
            let cached = cachedTracks(forAlbum: album)
            let source = cached.isEmpty ? await tracks(forAlbum: album) : cached
            for song in source where seen.insert(song.id.rawValue).inserted {
                list.append(song)
            }
        }
        return list
    }

    /// Re-orders fetched songs into the persisted ID order (the restore
    /// path's ordering rules, extracted so they're unit-testable —
    /// MusicKit requests can't run in the no-host unit target): missing
    /// IDs drop out (the song left the library) and repeated IDs keep
    /// their multiplicity (a song can legitimately sit in the queue
    /// twice after Add to Queue).
    /// - Parameters:
    ///   - fetched: Songs the library request returned, any order.
    ///   - ids: Persisted queue IDs in play order.
    ///   - id: Reads an item's raw ID.
    /// - Returns: `fetched` re-ordered to `ids`, minus unfound IDs.
    nonisolated static func orderedByID<Item>(
        _ fetched: [Item], ids: [String], id: (Item) -> String
    ) -> [Item] {
        let byID = Dictionary(fetched.map { (id($0), $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }

    /// Fetches library songs by ID, preserving the given order (playback
    /// restore reads persisted IDs at launch — Song objects can't be
    /// constructed app-side, and the full library may not be cached yet).
    func songs(withIDs ids: [String]) async -> [Song] {
        guard !ids.isEmpty else { return [] }
        var req = MusicLibraryRequest<Song>()
        req.filter(matching: \.id, memberOf: ids.map { MusicItemID(rawValue: $0) })
        let fetched = (try? await req.response().items.compactMap { $0 }) ?? []
        return Self.orderedByID(fetched, ids: ids, id: { $0.id.rawValue })
    }

    /// Distinct genre names across all cached albums, alphabetized.
    var genres: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for album in albums {
            for genre in album.genreNames where !seen.contains(genre) {
                seen.insert(genre)
                out.append(genre)
            }
        }
        return out.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// All albums newest-first by libraryAddedDate (artist name as the
    /// tiebreaker) — the Recents list's source.
    var recentlyAdded: [Album] {
        albums.sorted { a, b in
            let ad = a.libraryAddedDate ?? .distantPast
            let bd = b.libraryAddedDate ?? .distantPast
            if ad != bd { return ad > bd }
            return a.artistName.localizedCaseInsensitiveCompare(b.artistName) == .orderedAscending
        }
    }

    /// Album tracks via the album relation (correct order, includes guests).
    /// Cached per album ID — `with([.tracks])` is a MusicKit roundtrip, and
    /// revisits (Go to Album, artist Play All) shouldn't repeat it. The
    /// fallback path is deliberately NOT cached: the `songs` array it
    /// filters may still be filling during a library load.
    func tracks(forAlbum album: Album) async -> [Song] {
        if let cached = albumTracksCache[album.id.rawValue] { return cached }
        if let detailed = try? await album.with([.tracks]) {
            let list = Self.songs(from: detailed.tracks)
            if !list.isEmpty {
                albumTracksCache[album.id.rawValue] = list
                return list
            }
        }
        // Fallback: filter the cached song list by album title.
        return songs.filter { ($0.albumTitle ?? "") == album.title }
            .sorted { ($0.trackNumber ?? 0) < ($1.trackNumber ?? 0) }
    }

    /// Playlist tracks in order. A playlist's `.tracks` only materializes
    /// on a detailed fetch, so we hydrate the cached object first and fall
    /// back to re-fetching the playlist by ID.
    /// - Parameter playlist: The playlist to expand.
    /// - Returns: Its songs in playlist order (empty when both fetches
    ///   fail).
    func tracks(forPlaylist playlist: Playlist) async -> [Song] {
        if let detailed = try? await playlist.with([.tracks]) {
            let list = Self.songs(from: detailed.tracks)
            if !list.isEmpty { return list }
        }
        // Fallback: re-fetch from the library with tracks included.
        var req = MusicLibraryRequest<Playlist>()
        req.filter(matching: \.id, equalTo: playlist.id)
        if let found = try? await req.response().items.first,
           let detailed = try? await found.with([.tracks]) {
            return Self.songs(from: detailed.tracks)
        }
        return []
    }

    /// Playlist.Track / Album.Track is an enum (song | musicVideo) — the
    /// `as? Song` cast NEVER matches; pattern-match instead.
    private static func songs(from tracks: MusicItemCollection<Track>?) -> [Song] {
        tracks?.compactMap { track in
            if case let .song(song) = track { return song }
            return nil
        } ?? []
    }

    /// Songs of an album from the cached library (used by Cover Flow overlay).
    func cachedTracks(forAlbum album: Album) -> [Song] {
        songs.filter { ($0.albumTitle ?? "") == album.title }
            .sorted { ($0.trackNumber ?? 0) < ($1.trackNumber ?? 0) }
    }
}
