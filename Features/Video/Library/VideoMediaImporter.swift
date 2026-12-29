//
//  VideoMediaImporter.swift
//  Hoshi Reader
//
//  Brought over from Hoshi Video.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import ViewerCore

nonisolated enum VideoStorage: Sendable { case copy, external }

/// Coordinate provider reads for copied imports and explicit external references. Only copied
/// imports create a Media file; external playback retains its own grant and presenter.
nonisolated enum MediaImporter {
    struct Video: Sendable { let id: String; let filename: String; let created: Bool }
    struct LinkedVideo: Sendable { let id: String; let bookmark: Data }
    static func bookmark(for url: URL) throws -> Data {
        let options: URL.BookmarkCreationOptions = [.minimalBookmark]
        return try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    }
    static func resolveBookmark(_ data: Data) throws -> (url: URL, renewedBookmark: Data?) {
        var stale = false
        let options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting, .withoutImplicitStartAccessing]
        let url = try URL(resolvingBookmarkData: data, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return (url, stale ? try bookmark(for: url) : nil)
    }
    /// The caller holds the picker/folder grant. Read only the bounded fingerprint samples;
    /// a failed bookmark must never silently turn into a multi-gigabyte import.
    static func linkVideo(_ url: URL) throws -> LinkedVideo {
        var result: Result<LinkedVideo, Error>?, coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readableURL in
            result = Result { try LinkedVideo(id: ContentHash.movie(at: readableURL), bookmark: bookmark(for: url)) }
        }
        if let coordinationError { throw coordinationError }
        return try result?.get() ?? { throw CocoaError(.fileReadUnknown) }()
    }
    static func video(_ url: URL, root: URL, movies: [LocalMovie]) throws -> Video {
        let directory = root.appendingPathComponent("Media", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var excludedDirectory = directory; try excludedDirectory.setResourceValues(values)
        var result: Result<Video, Error>?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readableURL in
            result = Result {
                let id = try ContentHash.movie(at: readableURL)
                let filename = id + "." + url.pathExtension.lowercased()
                // A provider can change the extension without changing any bytes.
                // Reuse the indexed copy before allocating another movie's worth of space.
                if let saved = movies.first(where: { $0.id == id })?.localVideoFile,
                   saved != filename, (try? ContentHash.movie(at: directory.appendingPathComponent(saved))) == id {
                    return Video(id: id, filename: saved, created: false)
                }
                let destination = directory.appendingPathComponent(filename)
                if FileManager.default.fileExists(atPath: destination.path) {
                    guard try ContentHash.movie(at: destination) == id else { throw CocoaError(.fileReadCorruptFile) }
                    return Video(id: id, filename: filename, created: false)
                }
                let staging = directory.appendingPathComponent(UUID().uuidString + ".importing")
                defer { try? FileManager.default.removeItem(at: staging) }
                try FileManager.default.copyItem(at: readableURL, to: staging)
                try FileManager.default.moveItem(at: staging, to: destination)
                return Video(id: id, filename: filename, created: true)
            }
        }
        if let coordinationError { throw coordinationError }
        return try result?.get() ?? { throw CocoaError(.fileReadUnknown) }()
    }
    static func subtitle(_ url: URL) throws -> Data {
        var result: Result<Data, Error>?, coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readableURL in
            result = Result {
                let limit = 50_000_000
                let oversized = NSError(domain: "HoshiVideo", code: 2, userInfo: [NSLocalizedDescriptionKey: "This subtitle file is too large. Choose a text subtitle file smaller than 50 MB."])
                let size = try readableURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= limit else { throw oversized }
                // Provider metadata can be stale or absent. Bound the actual read too.
                let handle = try FileHandle(forReadingFrom: readableURL)
                defer { try? handle.close() }
                var data = Data()
                while let block = try handle.read(upToCount: min(256 * 1024, limit + 1 - data.count)), !block.isEmpty {
                    guard data.count + block.count <= limit else { throw oversized }
                    data.append(block)
                }
                return data
            }
        }
        if let coordinationError { throw coordinationError }
        return try result?.get() ?? { throw CocoaError(.fileReadUnknown) }()
    }
}

/// Retains the read grant and presents the external document for the entire VLC session.
/// The owner stops playback before closing this access; callbacks never mutate player state here.
nonisolated final class ExternalVideoAccess: NSObject, NSFilePresenter, @unchecked Sendable {
    let url: URL
    var presentedItemURL: URL? { url }
    let presentedItemOperationQueue: OperationQueue = {
        let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1; return queue
    }()
    private let unavailable: @Sendable (@escaping @Sendable () -> Void) -> Void
    private var hasScope = false
    private var registered = false
    // Set before registration, then only touched by the serial file-presenter queue.
    private var lastReadable: Signature?

    struct Signature: Sendable {
        let size: Int
        let modified: Date
        let allocated: Int?

        static func read(_ url: URL) -> Self? {
            var fresh = url
            fresh.removeAllCachedResourceValues()
            guard let values = try? fresh.resourceValues(forKeys: [
                .fileSizeKey, .contentModificationDateKey, .fileAllocatedSizeKey, .isReadableKey,
            ]), values.isReadable == true, let size = values.fileSize,
                let modified = values.contentModificationDate else { return nil }
            return Self(size: size, modified: modified, allocated: values.fileAllocatedSize)
        }

        func allowsPlayback(after old: Self) -> Bool {
            guard size == old.size, modified == old.modified else { return false }
            // Streaming providers can allocate more storage as bytes arrive. An eviction
            // can leave the size and modification date unchanged while releasing blocks.
            // Some providers never report an allocation. Once reported, losing it
            // is treated conservatively like an eviction.
            guard let previous = old.allocated else { return true }
            guard let allocated else { return false }
            return allocated >= previous
        }
    }
    static let reconnectMessage = "The video is unavailable. Reconnect its drive and press Play. If the file moved or access changed, use Play from drive… to select it again. Your progress and study data are saved."

    init(url: URL, movieID: String, unavailable: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) throws {
        self.url = url; self.unavailable = unavailable
        super.init()
        hasScope = url.startAccessingSecurityScopedResource()
        do {
            var failure: Error?, coordinationError: NSError?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readableURL in
                do {
                    guard try ContentHash.movie(at: readableURL) == movieID else {
                        throw NSError(domain: "HoshiVideo", code: 3, userInfo: [NSLocalizedDescriptionKey:
                            "This file has changed since it was added. Use Play from drive… to add the current video. Your original video's progress and study data are saved."])
                    }
                } catch { failure = error }
            }
            if let coordinationError { throw coordinationError }
            if let failure { throw failure }
            lastReadable = Signature.read(url)
            NSFileCoordinator.addFilePresenter(self); registered = true
        } catch { close(); throw error }
    }
    func presentedItemDidChange() {
        // Sync status notifications alone must not disconnect a readable external video.
        guard let previous = lastReadable, let current = Signature.read(url),
              current.allowsPlayback(after: previous) else { unavailable({}); return }
        lastReadable = current
    }
    func presentedItemDidMove(to newURL: URL) { unavailable({}) }
    func accommodatePresentedItemDeletion(completionHandler: @escaping (Error?) -> Void) {
        // Foundation does not mark this handler Sendable; it is called once, after VLC has stopped.
        nonisolated(unsafe) let finished = completionHandler
        unavailable { finished(nil) }
    }
    func relinquishPresentedItem(toWriter writer: @escaping @Sendable ((@Sendable () -> Void)?) -> Void) {
        // A cooperating writer waits for VLC to stop before modifying/deleting its input.
        unavailable { writer({}) }
    }
    func close() {
        if registered { NSFileCoordinator.removeFilePresenter(self); registered = false }
        if hasScope { url.stopAccessingSecurityScopedResource(); hasScope = false }
    }
}
