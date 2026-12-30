import Foundation
import UIKit

/// Append-only diagnostic log for Read Aloud, written to
/// `Documents/.audiobook_log.txt` (visible over Finder file sharing). os_log
/// needs `sudo log collect --device` to read off a phone, which isn't always
/// available — this file can simply be copied off, even while the phone is
/// locked. Capped: the file is trimmed to its last half once it passes
/// `limit`, so a night of reading can't grow it without bound.
///
/// Concept: FileManager and the sandbox → docs/concepts/filemanager-and-sandbox.md
enum ReadAloudLog {
    /// Where the log lives.
    static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(".audiobook_log.txt")
    }

    /// Soft size cap in bytes.
    static let limit = 256 * 1024

    private static let queue = DispatchQueue(label: "com.ipodclassic.readaloud.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    /// Appends one timestamped line (returns immediately; the write happens
    /// on a serial queue).
    static func log(_ line: String) {
        let stamp = formatter.string(from: Date())
        queue.async {
            let url = Self.url
            var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "")
                .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            lines.append("\(stamp) \(line)")
            if lines.joined(separator: "\n").utf8.count > limit {
                lines = Array(lines.suffix(lines.count / 2))
            }
            try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// Empties the log (QA runs start from a clean file).
    static func clear() {
        queue.async { try? Data().write(to: url, options: .atomic) }
    }
}
