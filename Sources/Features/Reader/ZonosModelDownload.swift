import Foundation

/// Downloads the ZONOS3 checkpoint into the store's cache directory, file by
/// file, resumably. Each file streams straight into `<name>.part` inside the
/// model directory (so the store's bytes-on-disk progress poll sees it grow)
/// and is renamed into place when complete; a restart continues a `.part`
/// from its current size with an HTTP `Range` request, and starts the file
/// over when the server answers with the whole file anyway.
enum ZonosModelDownload {
    /// Downloads every checkpoint file missing from `directory`.
    ///
    /// - Throws: the first file error (HTTP status, cancelled, or a write
    ///   failure); files already complete are skipped, so a retry resumes.
    static func download(into directory: URL) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for file in ZonosEngine.files {
            let destination = directory.appendingPathComponent(file)
            if FileManager.default.fileExists(atPath: destination.path) { continue }
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await downloadFile(url: ZonosEngine.downloadURL(for: file), to: destination)
        }
    }

    /// Streams `url` into `destination.part`, resuming when that partial
    /// file already exists, then renames it to `destination`. A failed or
    /// cancelled transfer leaves the `.part` in place for the next attempt.
    static func downloadFile(url: URL, to destination: URL) async throws {
        let partial = destination.appendingPathExtension("part")
        let fm = FileManager.default
        let resumeFrom = ((try? fm.attributesOfItem(atPath: partial.path))?[.size] as? NSNumber)?.intValue ?? 0
        var request = URLRequest(url: url)
        if resumeFrom > 0 {
            request.setValue("bytes=\(resumeFrom)-", forHTTPHeaderField: "Range")
        }
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 60 * 60 * 6
        let delegate = StreamDelegate(partial: partial, expectedResumeFrom: resumeFrom)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        session.dataTask(with: request).resume()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .utility).async {
                do {
                    try delegate.wait()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        try fm.removeItem(at: destination)
        try fm.moveItem(at: partial, to: destination)
    }

    /// Appends the response body to the partial file: a 206 continues it
    /// from `expectedResumeFrom`, anything else restarts it from zero; a
    /// 4xx/5xx fails without touching the disk. `wait` blocks the caller's
    /// queue until the task completes.
    private final class StreamDelegate: NSObject, URLSessionDataDelegate {
        private let partial: URL
        private let expectedResumeFrom: Int
        private var handle: FileHandle?
        private var failure: Error?
        private let done = DispatchSemaphore(value: 0)

        /// `partial` is the file being written; `expectedResumeFrom` is the
        /// byte count a 206 response is expected to continue from.
        init(partial: URL, expectedResumeFrom: Int) {
            self.partial = partial
            self.expectedResumeFrom = expectedResumeFrom
        }

        /// Blocks until the transfer completes, then rethrows its error.
        func wait() throws {
            done.wait()
            if let failure { throw failure }
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(status) else {
                failure = CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "HTTP \(status)"])
                completionHandler(.cancel)
                done.signal()
                return
            }
            let continues = status == 206 && expectedResumeFrom > 0
            let fm = FileManager.default
            if !continues, fm.fileExists(atPath: partial.path) {
                try? fm.removeItem(at: partial)
            }
            if !fm.fileExists(atPath: partial.path) {
                fm.createFile(atPath: partial.path, contents: nil)
            }
            handle = try? FileHandle(forWritingTo: partial)
            try? handle?.seek(toOffset: UInt64(continues ? expectedResumeFrom : 0))
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            try? handle?.write(contentsOf: data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            try? handle?.close()
            if let error, (error as NSError).code != NSURLErrorCancelled { failure = error }
            done.signal()
        }
    }
}
