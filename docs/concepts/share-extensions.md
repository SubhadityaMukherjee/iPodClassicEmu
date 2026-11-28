# Share extensions & App Groups

A **share extension** is a tiny embedded app that appears in the iOS share
sheet ("Add to Reader" when sharing a web page from Safari or any app). An
**App Group** is a container that the app and its extensions can both read
and write — the only sandbox-shared storage they have.

## Why this project uses it

Read Later articles start life in other apps: you find a page in Safari and
want it on the iPod for distraction-free reading later. The app already had
an App Intents path (`AddArticleIntent`, driven through a manually-built
Shortcut), but that requires Shortcuts setup per device. A share extension
appears natively in every share sheet with zero setup.

The extension deliberately does **not** extract the article. It validates
the URL and parks it in the App Group container; the app ingests it at the
next launch/foreground through the ordinary `ReaderStore.addArticle`
pipeline (single extraction implementation, settings in one place, and the
save works even though the extension process lives for a few seconds).

## What hosts actually deliver (the Safari trap)

Safari's share sheet has a "Send As: Automatic / PDF / Web Archive" picker
(share sheet → Options). Automatic often delivers a **web archive or a
PDF document instead of a bare URL** — with a URL-only activation rule the
action simply doesn't appear from Safari, which is exactly what happened
at first ship (2026-11-28). The rule therefore declares URL, web page,
text, and file (max 1 each), and `ShareViewController` probes attachments
in priority order, first parseable payload wins:

| Payload | Extraction |
|---|---|
| `public.url` | NSURL / String → the article |
| `com.apple.webarchive` | plist `WebMainResource.WebResourceURL` → the article |
| `com.adobe.pdf` | no link inside — the whole PDF parks and becomes a **book** |
| `public.plain-text` / `public.data` | regex the first http(s) URL (picks up og:url in page snapshots) |

`ArticleIngest` registers parked PDFs through `ReaderStore.addBook` like
any imported PDF book.

## Where it lives

| Piece | Path |
|---|---|
| Extension target | `ShareExtension/ShareViewController.swift` |
| Shared hand-off API | `Shared/PendingArticles.swift` (`PendingArticles`) |
| App-side ingest | `Sources/App/ArticleIngest.swift` (`ArticleIngest`) |
| Target + entitlements | `project.yml` (`iPodClassicShare`, `group.com.ipodclassic.app`) |

Flow: share sheet → `ShareViewController` (loads the URL from
`NSExtensionContext.inputItems`, requires http/https) →
`PendingArticles.append` (one URL per line in `pending-articles.txt`,
atomic rewrite) → app launch/foreground → `ArticleIngest.ingestPending`
→ `ReaderStore.addArticle` → unpark the URL. A URL whose fetch fails stays
parked and retries on the next foreground; a URL already registered as an
article is just unparked (share-sheet double-taps can't duplicate).

## Gotchas we hit

- **Both targets need the entitlement.** The App Group must be declared on
  the app AND the extension (xcodegen `entitlements:` on each target);
  missing it on either side makes `containerURL(forSecurityApplicationGroupIdentifier:)`
  return nil and every append/read silently no-ops (`try?` hides it).
- **Provisioning needs `-allowProvisioningUpdates`.** Automatic signing
  registers the new App Group ID with the developer portal on the first
  device build — `scripts/ship.sh` already passes the flag. The simulator
  resolves group containers without any provisioning.
- **The activation rule shapes the share sheet.** `NSExtensionActivationSupportsWebURLWithMaxCount: 1`
  makes the action appear only when exactly one URL is shared.
- **Extensions are short-lived and stateless.** No defaults, no keychain
  sharing, no direct write into the app's sandbox — hence the file-based
  hand-off in the group container, parsed line-by-line so a partially
  written file still yields every complete line.
- **`NSExtensionPrincipalClass` needs the module prefix**: `$(PRODUCT_MODULE_NAME).ShareViewController`.
- **Hosts deliver URLs inconsistently** — usually `NSURL`, sometimes a
  `String`; the loader accepts both and rejects non-http(s) schemes.
