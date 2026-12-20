// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Reader links can contain the CBZ URL, a manifest URL and a cover name. Only the
/// explicit archive is needed by the local importer. Never fetch the wrapper or other fields.
nonisolated enum MokuroLinkDownload {
    enum Failure: LocalizedError {
        case invalidLink, badResponse, tooLarge, notArchive

        var errorDescription: String? {
            switch self {
            case .invalidLink: "Paste a mokuro.moe CBZ or ZIP link, or a reader link that contains one."
            case .badResponse: "The manga could not be downloaded. Check that the link opens a public archive."
            case .tooLarge: "This manga exceeds the 1 GB download limit. Import it from Files instead."
            case .notArchive: "The link did not return a manga archive. Check the URL or import the file from Files."
            }
        }
    }

    private static let root = FileManager.default.temporaryDirectory.appendingPathComponent("MokuroLinks", isDirectory: true)
    static let maximumBytes: Int64 = 1_000_000_000

    static func archiveURL(_ input: String) throws -> URL {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 16_384 else { throw Failure.invalidLink }
        // Decode only the outer URL encoding. Decoding %2520 all the way to a space or
        // %2526 to '&' here would change the filename or split it at a false query boundary.
        let first = trimmed.components(separatedBy: "&manifest=").first ?? trimmed
        if let url = archive(first) { return url }
        if first.lowercased().hasPrefix("https%3a"), let decoded = first.removingPercentEncoding,
           let url = archive(decoded) { return url }

        // Accept a full reader URL, or a copied query beginning with e.g. "volume=".
        let wrapper = first.lowercased().hasPrefix("https://") ? first : "https://mokuro.moe/?" + first
        let items = URLComponents(string: wrapper)?.queryItems ?? []
        let candidates = items.compactMap { item -> URL? in
            guard ["volume", "url", "file", "cbz", "source"].contains(item.name.lowercased()),
                  let value = item.value else { return nil }
            return archive(value)
        }
        guard candidates.count == 1, let url = candidates.first else { throw Failure.invalidLink }
        return url
    }

    private static func archive(_ value: String) -> URL? {
        guard var components = URLComponents(string: value),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(), ["mokuro.moe", "www.mokuro.moe"].contains(host),
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil else { return nil }
        // A direct URL needs only its path. Drop query strings and fragments before requesting it.
        components.query = nil
        components.fragment = nil
        let parts = components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts.first == "", parts[1] == "mokuro-reader" else { return nil }
        for part in parts.dropFirst(2) {
            guard let name = part.removingPercentEncoding, !name.isEmpty, name != ".", name != "..",
                  !name.contains("/"), !name.contains("\\"), !name.contains("%"),
                  name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        }
        guard let url = components.url, ["cbz", "zip"].contains(url.pathExtension.lowercased()) else { return nil }
        return url
    }

    /// Use a foreground download task so cancellation and the size limit apply to streamed
    /// responses as well as those carrying Content-Length. Never retain an entire CBZ in RAM.
    @concurrent static func fetch(_ input: String, configuration: URLSessionConfiguration = .ephemeral,
                                  progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> URL {
        let url = try archiveURL(input)
        try Task.checkCancellation()
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 900
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let name = url.lastPathComponent.utf8.count <= 240 ? url.lastPathComponent : "Volume.cbz"
        let local = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            let task = session.downloadTask(with: url)
            let (events, completion) = AsyncThrowingStream<Never, Error>.makeStream()
            task.delegate = Transfer(destination: local, progress: progress, completion: completion)
            try await withTaskCancellationHandler {
                task.resume()
                for try await _ in events {}
            } onCancel: { task.cancel() }
            try Task.checkCancellation()
            return local
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Called by the serialized manga queue only after extraction and any OCR have finished.
    static func removeConsumedFile(_ url: URL) {
        let folder = url.deletingLastPathComponent()
        guard url.isFileURL, UUID(uuidString: folder.lastPathComponent) != nil,
              folder.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    // Each delegate belongs to one task on URLSession's serial delegate queue.
    private final class Transfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let destination: URL
        let progress: @Sendable (Int64, Int64) -> Void
        let completion: AsyncThrowingStream<Never, Error>.Continuation
        private var failure: Error?
        private var lastUpdate: TimeInterval = 0

        init(destination: URL, progress: @escaping @Sendable (Int64, Int64) -> Void, completion: AsyncThrowingStream<Never, Error>.Continuation) {
            self.destination = destination
            self.progress = progress
            self.completion = completion
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard let target = request.url, let safe = archive(target.absoluteString) else {
                completionHandler(nil)
                return
            }
            completionHandler(URLRequest(url: safe))
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            if max(totalBytesWritten, totalBytesExpectedToWrite) > maximumBytes {
                failure = Failure.tooLarge
                downloadTask.cancel()
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastUpdate >= 0.15 {
                progress(totalBytesWritten, totalBytesExpectedToWrite)
                lastUpdate = now
            }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            guard failure == nil else { return }
            do {
                guard let http = downloadTask.response as? HTTPURLResponse, http.statusCode == 200,
                      let received = http.url, archive(received.absoluteString) != nil else { throw Failure.badResponse }
                let length = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard max(Int64(length), http.expectedContentLength) <= maximumBytes else { throw Failure.tooLarge }
                let file = try FileHandle(forReadingFrom: location)
                defer { try? file.close() }
                // Some servers return an HTML error page with a 200 status.
                guard try file.read(upToCount: 4) == Data([0x50, 0x4b, 3, 4]) else { throw Failure.notArchive }
                try FileManager.default.moveItem(at: location, to: destination)
            } catch { failure = error }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error = failure ?? error { completion.finish(throwing: error) }
            else if FileManager.default.fileExists(atPath: destination.path) { completion.finish() }
            else { completion.finish(throwing: Failure.badResponse) }
        }
    }
}
