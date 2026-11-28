import Foundation

/// The hand-off between the share extension and the app: URLs parked by
/// the "Add to Reader" share sheet action wait in the shared App Group
/// container until the app's next launch/foreground ingests them into
/// the Reader's Articles list (ArticleIngest).
///
/// Storage is one URL per line in pending-articles.txt — URLs can't
/// contain newlines, so line parsing is unambiguous, and a partially
/// written file still yields every complete line.
///
/// Concept: share-extensions → docs/concepts/share-extensions.md
enum PendingArticles {
    /// The App Group both targets are entitled to (project.yml). On the
    /// simulator the group container resolves without provisioning.
    static let appGroupID = "group.com.ipodclassic.app"

    /// Test seam: when set, overrides the App Group container (unit tests
    /// run without host-app entitlements and can't create real groups).
    static var containerOverride: URL?

    /// Shared directory both processes can read and write; nil when the
    /// group isn't entitled (e.g. a build without the entitlements).
    static var container: URL? {
        if let override = containerOverride { return override }
        return FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// The pending-URL file inside the group container.
    static var fileURL: URL? {
        container?.appendingPathComponent("pending-articles.txt")
    }

    /// Parks one URL for the app to ingest later. Rewrites the file
    /// atomically so a concurrent reader never sees a torn line.
    /// - Parameter urlString: An http(s) URL as text.
    static func append(_ urlString: String) {
        guard let file = fileURL else { return }
        var lines = readLines()
        lines.append(urlString)
        let text = lines.joined(separator: "\n") + "\n"
        try? text.write(to: file, atomically: true, encoding: .utf8)
    }

    /// Every parked URL, oldest first, duplicates collapsed.
    static func pending() -> [String] {
        var seen = Set<String>()
        return readLines().filter { seen.insert($0).inserted }
    }

    /// Drops every occurrence of `urlString` — the app calls this after
    /// a successful ingest (or when the URL is already registered).
    /// - Parameter urlString: The URL text to unpark.
    static func remove(_ urlString: String) {
        guard let file = fileURL else { return }
        let rest = readLines().filter { $0 != urlString }
        let text = rest.isEmpty ? "" : rest.joined(separator: "\n") + "\n"
        try? text.write(to: file, atomically: true, encoding: .utf8)
    }

    /// Raw non-empty, trimmed lines of the pending file.
    private static func readLines() -> [String] {
        guard let file = fileURL,
              let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    // MARK: PDF payloads

    /// Safari's share "Send As: Automatic/PDF" delivers the page as a PDF
    /// document, not a URL. Those park here as whole files; the app ingests
    /// them as PDF books (they contain no link to extract).
    static var pendingPDFDir: URL? {
        container?.appendingPathComponent("pending-pdfs", isDirectory: true)
    }

    /// Parks one PDF (whole document bytes) for the app to register as a
    /// book. Each file is UUID-named so concurrent shares never collide.
    /// - Returns: false when the App Group container isn't available.
    @discardableResult
    static func appendPDF(_ data: Data) -> Bool {
        guard let dir = pendingPDFDir else { return false }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let name = UUID().uuidString + ".pdf"
            try data.write(to: dir.appendingPathComponent(name), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Parked PDF files, name-ordered (UUID names; ingestion order is
    /// not meaningful).
    static func pendingPDFs() -> [URL] {
        guard let dir = pendingPDFDir,
              let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return items.filter { $0.pathExtension == "pdf" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Deletes a parked PDF — after a successful (or final-failure) ingest.
    static func removePDF(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: Payload parsing (pure, unit-tested)

    /// First http(s) URL inside free text — some hosts share URLs as
    /// text (and shared page text sometimes carries the canonical link).
    /// Trailing punctuation that regex `\S+` would swallow (`.`, `)`, `"`)
    /// is trimmed.
    static func url(inText text: String) -> String? {
        guard let match = text.range(of: #"https?://[^\s\"'<>)\]]+"#, options: .regularExpression) else { return nil }
        var found = String(text[match])
        while let last = found.last, ".:,;!?".contains(last) { found.removeLast() }
        return URL(string: found) == nil ? nil : found
    }

    /// The source URL inside a WebKit web archive (what Safari delivers
    /// for "Send As: Web Archive"): the archive is a property list whose
    /// `WebMainResource.WebResourceURL` names the origin page.
    static func url(inWebArchive data: Data) -> String? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let main = (plist as? [String: Any])?["WebMainResource"] as? [String: Any],
              let raw = main["WebResourceURL"] as? String,
              let url = URL(string: raw) else { return nil }
        return url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https" ? url.absoluteString : nil
    }
}
