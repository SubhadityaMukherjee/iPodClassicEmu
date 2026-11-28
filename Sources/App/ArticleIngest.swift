import Foundation
import os

/// Share-extension ingest: pulls URLs parked in the App Group container
/// (see PendingArticles) into the Reader's Articles list, and registers
/// parked PDF documents as books. Runs at launch and on every foreground.
/// A URL whose fetch fails (e.g. offline) stays parked and retries on the
/// next foreground; successes — and URLs already registered as articles —
/// are unparked immediately.
///
/// Concept: share-extensions → docs/concepts/share-extensions.md
enum ArticleIngest {
    private static let log = Logger(subsystem: "com.ipodclassic.app", category: "articles")

    /// Ingests every pending URL into the reader store, then registers
    /// any parked PDF documents (Safari's Send-As-PDF shares) as books.
    /// - Parameter reader: The store the articles are added to.
    @MainActor
    static func ingestPending(into reader: ReaderStore) async {
        let pending = PendingArticles.pending()
        for urlString in pending {
            let known = Set(reader.books.compactMap(\.sourceURL))
            if known.contains(urlString) {
                // Already filed as an article — just drop the duplicate.
                PendingArticles.remove(urlString)
                continue
            }
            do {
                let book = try await reader.addArticle(from: urlString)
                PendingArticles.remove(urlString)
                log.notice("ingested shared article \"\(book.title, privacy: .public)\"")
            } catch {
                log.error("share ingest failed for \(urlString, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }

        // Parked PDFs (share extension received a PDF document): register
        // each as a book; a failure stays parked and retries next time.
        for file in PendingArticles.pendingPDFs() {
            do {
                let book = try reader.addBook(from: file)
                PendingArticles.removePDF(file)
                log.notice("ingested shared PDF \"\(book.title, privacy: .public)\"")
            } catch {
                log.error("share PDF ingest failed for \(file.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
    }
}
