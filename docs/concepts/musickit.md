# MusicKit — the Apple Music library & `ApplicationMusicPlayer`

MusicKit is the framework for reading the user's Apple Music library
(songs, albums, artists, artwork) and playing it. Two very different
halves, both used here:

## 1. Reading the library — `MusicLibraryRequest`

```swift
var req = MusicLibraryRequest<Song>()
req.sort(by: \.title, ascending: true)
let resp = try await req.response()      // full library fetch
resp.items          // [Song]
```

The generic picks the entity type: `<Song>`, `<Album>`, `<Artist>` — same
request machinery. Key facts driving `MusicService`:

- **Permission**: first request triggers the Music access prompt;
  `MusicAuthorization.request()` is called during setup instead, so the
  app controls when the user sees it.
- **Cost**: a full-library fetch is not cheap. `MusicService` fetches its
  four sections concurrently (`async let`), caches all four arrays in
  memory, and publishes **once** when all are done — no mixed-state window
  where albums render but songs are still loading.
- `Song` has no `albumID` — albums are matched via `albumTitle`.
  `Song.duration` is `TimeInterval?` (optional — coalesce before math).
- The **simulator can't play** MusicKit content (`ApplicationMusicPlayer`
  is a no-op there); library UI renders, playback needs a real device.

## 2. Playing — `ApplicationMusicPlayer`

The app-scoped player: plays the user's matched library content,
integrates with system media controls / lock screen, no view needed.

```swift
let player = ApplicationMusicPlayer.shared
player.queue = ApplicationMusicPlayer.Queue(items: songs)  // or entries
try await player.play()
```

### The queue-sync trap (hard-won here)

Queue **entries are transient**: on insertion their IDs are temporary,
entries get *replaced* when the playback engine resolves them, and
`Entry.item` can be nil mid-resolution. Any code that maps state by
entry ID or item snapshot silently breaks. What's stable:
`currentEntry.title` (+ `.subtitle` = artist) at poll time.

So `PlayerModel` syncs by **matching title+artist against its own song
array**, every 0.5s poll tick:

- The queue is an `ObservableObject`, but its events fire mid-churn —
  "don't trust the event, poll."
- Transport uses `skipToNextEntry()`/`skipToPreviousEntry()` (proven to
  advance audio; they throw harmlessly at queue end).
- `player.state` is an *object* — check
  `player.state.playbackStatus == .playing`, and `state` is itself
  observable for UI.
- There is **no `volume`** on this player — see
  [mpvolumeview.md](mpvolumeview.md).

### The insert trap: only into a queue the player holds

`queue.insert(song, position: .afterCurrentEntry)` looks like an ordinary
async call. It is not safe in every state. The app's queue actually lives
in a separate Apple process, `RemotePlayerService`, and the insert names
the entry to insert *after*. When the player no longer has a current
entry, that lookup throws inside the service — an uncaught Objective-C
exception (`_componentsForContentItemID:`) that **aborts the process**.
From then on every `play()` throws until the app is relaunched.

When does the player have no current entry?

- the queue **played out** (the confirmed trigger: `.stopped`, no entry);
- a queue **armed but never played** (the restore-at-launch state) — this
  one is safe, but it is indistinguishable from the played-out state
  through the public API: `entries` reads empty and `currentEntry` is nil
  in both. (A multi-minute background stay was probed on device and the
  queue survived suspension — reclamation is not confirmed and not
  assumed.)

So `PlayerModel` never asks the player "do you have a current entry?".
It tracks its own flag, `queueLive`, set only by a successful `play()`
and cleared by `.stopped` — and issues an insert **only** while that flag
is set. In every other state the bookkeeping queue is the source of
truth: an add is mirrored into it, and the next play re-sends the whole
queue with `Queue(for:startingAt:)`, an assignment that is safe in every
player state observed on device.

Two more facts measured on device (iPhone 16e, iOS 27.3) and relied on:

- A **seek before the first `play()` is silently dropped** — a restored
  position has to be applied after playback has actually started.
- A finished queue parks `.paused` at 0:00, and plain `play()` then
  **restarts the finished track**. `PlayerModel` detects the end of the
  queue (stopped at 0:00 right after the final seconds were playing) and
  continues with whatever was queued after the end instead.

## Persistence

The playback session (queue of song IDs, index, position) is
`Codable`-encoded into UserDefaults (`PlaybackSessionStore`), saved on
background/terminate/track-change/every ~2s, and restored at launch
**paused** — never auto-play.

## Where to look

- `Sources/Features/Music/MusicService.swift` — fetch & cache.
- `Sources/Features/Music/PlayerModel.swift` — transport, poll sync,
  volume, restore.
- `Sources/Features/Music/PlaybackSession.swift` — session persistence.

## Related

[swift-async-await.md](swift-async-await.md) — the request API is async;
[avfoundation-audio-session.md](avfoundation-audio-session.md) — why
background play needs an active session even with MusicKit.
