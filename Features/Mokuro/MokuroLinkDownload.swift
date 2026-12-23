// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation

/// Downloads a manga archive from the link a reader pastes, whichever site it is on. A reader
/// link may pair an image-only archive with a catalog manifest. Derive every requested URL from
/// the validated book, never from arbitrary paths in the manifest.
nonisolated enum MokuroLinkDownload {
    enum Failure: LocalizedError {
        case invalidLink, badResponse, tooLarge, notArchive, invalidCompanion

        var errorDescription: String? {
            switch self {
            case .invalidCompanion: "The text layer doesn't match this manga or is damaged. Check the link and try again."
            case .invalidLink: "Paste an https link to a CBZ or ZIP file, or a reader link that contains one."
            case .badResponse: "The manga could not be downloaded. Check that the link opens a public archive."
            case .tooLarge: "This manga exceeds the 1 GB download limit. Import it from Files instead."
            case .notArchive: "The link did not return a manga archive. Check the URL or import the file from Files."
            }
        }
    }

    /// Each link download has its own folder here, in the temporary directory.
    static let folderName = "MokuroLinks"
    private static let root = FileManager.default.temporaryDirectory.appendingPathComponent(folderName, isDirectory: true)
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
        let wrapper = first.lowercased().hasPrefix("https://") ? first : "https://reader.invalid/?" + first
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
        guard let url = readerFile(value), ["cbz", "zip"].contains(url.pathExtension.lowercased()) else { return nil }
        return url
    }

    private static func readerFile(_ value: String) -> URL? {
        guard var components = URLComponents(string: value),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil else { return nil }
        // Some sites sign their downloads in the query, so it stays. A fragment is never sent.
        components.fragment = nil
        let parts = components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.first == "", parts.last?.isEmpty == false else { return nil }
        for part in parts.dropFirst() {
            guard let name = part.removingPercentEncoding, name != ".", name != "..",
                  !name.contains("/"), !name.contains("\\"),
                  name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        }
        return components.url
    }

    private static let manifestLimit: Int64 = 1_000_000
    private static let textLimit: Int64 = 16_000_000

    private struct Manifest: Decodable, Sendable {
        struct Resource: Decodable, Sendable {
            let url: String
            let size: Int64
            let sha256: String?

            func matches(_ expected: URL) -> Bool {
                guard !url.contains("?"), !url.contains("#") else { return false }
                let full = url.hasPrefix("/") ? "https://\(expected.host ?? "")" + url : url
                guard let file = readerFile(full) else { return false }
                return file.host?.lowercased() == expected.host?.lowercased() && file.path == expected.path
            }
        }
        let version: Int
        let archive: Resource
        let ocr: Resource?
    }

    /// The manifest a reader link names, if it is on the archive's own site. What it says is
    /// used only when it describes that archive.
    private static func catalogURL(in input: String, archive: URL) -> URL? {
        let parts = input.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "&manifest=")
        guard parts.count == 2, let parameter = parts[1].split(separator: "&", omittingEmptySubsequences: false).first,
              let link = parameter.removingPercentEncoding, let supplied = URLComponents(string: link),
              supplied.scheme?.lowercased() == "https", supplied.host?.lowercased() == archive.host?.lowercased(),
              supplied.user == nil, supplied.password == nil, supplied.port == nil || supplied.port == 443,
              supplied.fragment == nil
        else { return nil }
        return supplied.url
    }

    /// The archive and its verified companion stay in a private, per-download directory.
    /// A similarly named sibling in Files is never read implicitly.
    static func companion(for archive: URL) -> URL? {
        guard owns(archive) else { return nil }
        let text = archive.deletingPathExtension().appendingPathExtension("mokuro")
        guard let info = try? text.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              let length = info.fileSize, length > 0, length <= textLimit else { return nil }
        return text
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
            var manifest: Manifest?
            if let catalog = catalogURL(in: input, archive: url) {
                let file = folder.appendingPathComponent("manifest.json")
                // Another kind of file under that name says nothing about the archive.
                if try await download(catalog, to: file, session: session, limit: manifestLimit, optional: true),
                   let info = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: file)) {
                    guard info.version == 1, info.archive.matches(url), info.archive.size > 0,
                          info.archive.size <= maximumBytes else { throw Failure.invalidCompanion }
                    manifest = info
                    if let ocr = info.ocr {
                        let textURL = url.deletingPathExtension().appendingPathExtension("mokuro")
                        guard ocr.matches(textURL), ocr.size > 0, ocr.size <= textLimit,
                              let hash = ocr.sha256, hash.utf8.count == 64, hash.allSatisfy(\.isHexDigit) else {
                            throw Failure.invalidCompanion
                        }
                        let text = local.deletingPathExtension().appendingPathExtension("mokuro")
                        if try await download(textURL, to: text, session: session, limit: ocr.size, optional: true) {
                            let bytes = try Data(contentsOf: text)
                            guard bytes.count == ocr.size,
                                  SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == hash.lowercased()
                            else { throw Failure.invalidCompanion }
                        }
                    }
                }
            }
            _ = try await download(url, to: local, session: session, limit: manifest?.archive.size ?? maximumBytes,
                                   optional: false, progress: progress)
            if let size = manifest?.archive.size {
                let actual = try local.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard actual == size else { throw Failure.invalidCompanion }
            }
            try Task.checkCancellation()
            return local
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private struct Absent: Error {}

    private static func download(_ url: URL, to local: URL, session: URLSession, limit: Int64, optional: Bool,
                                 progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> Bool {
        try Task.checkCancellation()
        let task = session.downloadTask(with: url)
        let (events, completion) = AsyncThrowingStream<Never, Error>.makeStream()
        task.delegate = Transfer(requested: url, destination: local, limit: limit, optional: optional,
                                 progress: progress, completion: completion)
        do {
            try await withTaskCancellationHandler {
                task.resume()
                for try await _ in events {}
            } onCancel: { task.cancel() }
            try Task.checkCancellation()
            return true
        } catch is Absent {
            try Task.checkCancellation()
            return false
        }
    }

    private static func owns(_ url: URL) -> Bool {
        let folder = url.deletingLastPathComponent()
        return url.isFileURL && UUID(uuidString: folder.lastPathComponent) != nil &&
            folder.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL
    }

    /// Called by the serialized manga queue only after extraction and any OCR have finished.
    static func removeConsumedFile(_ url: URL) {
        guard owns(url) else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    // Each delegate belongs to one task on URLSession's serial delegate queue.
    private final class Transfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let destination: URL
        let limit: Int64
        let optional: Bool
        private var sizeError: Failure { limit == maximumBytes ? .tooLarge : .invalidCompanion }
        let progress: @Sendable (Int64, Int64) -> Void
        let completion: AsyncThrowingStream<Never, Error>.Continuation
        /// Where the file comes from: the requested address, or the one its site redirects to.
        private var source: URL
        private var failure: Error?
        private var lastUpdate: TimeInterval = 0

        init(requested: URL, destination: URL, limit: Int64, optional: Bool,
             progress: @escaping @Sendable (Int64, Int64) -> Void, completion: AsyncThrowingStream<Never, Error>.Continuation) {
            self.source = requested
            self.destination = destination
            self.limit = limit
            self.optional = optional
            self.progress = progress
            self.completion = completion
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            // Sites hand their large files to other servers. A manifest and its text come from the
            // archive's own site, so those are never redirected.
            guard !optional, let next = request.url, next.scheme?.lowercased() == "https",
                  next.user == nil, next.password == nil else { return completionHandler(nil) }
            source = next
            completionHandler(request)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            if max(totalBytesWritten, totalBytesExpectedToWrite) > limit {
                failure = sizeError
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
                guard let http = downloadTask.response as? HTTPURLResponse, http.url == source else { throw Failure.badResponse }
                if optional && (http.statusCode == 404 || http.statusCode == 410) { throw Absent() }
                guard http.statusCode == 200 else { throw Failure.badResponse }
                let length = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard max(Int64(length), http.expectedContentLength) <= limit else { throw sizeError }
                if !optional {
                    let file = try FileHandle(forReadingFrom: location)
                    defer { try? file.close() }
                    // Some servers return an HTML error page with a 200 status.
                    guard try file.read(upToCount: 4) == Data([0x50, 0x4b, 3, 4]) else { throw Failure.notArchive }
                }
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
