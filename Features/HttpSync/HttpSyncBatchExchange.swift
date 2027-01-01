//
//  HttpSyncBatchExchange.swift
//  Hoshi Reader
//
//  Fast KV metadata preflight plus durable, per-install bookmark-map shards.
//

import CryptoKit
import Foundation
import UIKit

nonisolated let httpSyncMapPrefix = "sync/maps/"
nonisolated let httpSyncBooksMapKey = "sync/maps/books.json"

/// Each pass reads current metadata off the main thread. Map reconciliation can change
/// bookmarks before history runs, and imports or deletions can finish between passes.
nonisolated struct HttpSyncLocalLibrary: Sendable {
    struct Book: Sendable {
        var metadata: BookMetadata
        let root: URL?
        let bookmark: Bookmark?
        let bookmarkModified: Date?
        let payloadSha: String?
        let payloadDirty: Bool
    }
    let books: [Book]
    var retired: Set<String> = []
    var metadata: [BookMetadata] { books.map(\.metadata) }

    /// Early tutorials could have queued a page under a normal sync ID. A reader's
    /// own copy with that ID takes precedence, including imports with the same title.
    var retiredSampleIDs: Set<String> {
        let ids = Set(books.compactMap { $0.metadata.isLocalSample ? $0.metadata.syncId : nil })
        guard !ids.isEmpty else { return [] }
        return ids.subtracting(books.compactMap { syncId(for: $0.metadata) })
    }

    enum Purpose { case maps, positions }

    @concurrent static func scan(booksDirectory: URL, positions: ReadingPositionRepository? = nil,
                                 purpose: Purpose = .maps) async -> HttpSyncLocalLibrary {
        let decoder = JSONDecoder(), codec = HttpSyncPayloadCodec()
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: booksDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        var books: [Book] = []
        for folder in folders where (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(FileNames.metadata)),
                  var metadata = try? decoder.decode(BookMetadata.self, from: data) else { continue }
            // A restored metadata file can still describe the previous edition.
            metadata.contentType = ContentType.detect(bookDir: folder)
            let root = metadata.folder.map { booksDirectory.appendingPathComponent($0) }
            let bookmarkFile = root?.appendingPathComponent(FileNames.bookmark)
            switch purpose {
            case .maps:
                let bookmark = bookmarkFile.flatMap { try? Data(contentsOf: $0) }.flatMap { try? decoder.decode(Bookmark.self, from: $0) }
                books.append(Book(metadata: metadata, root: root, bookmark: bookmark, bookmarkModified: nil,
                                  payloadSha: root.flatMap { codec.cachedPayloadSha(bookRoot: $0) },
                                  payloadDirty: root.map { codec.hasPayloadContentDirty(bookRoot: $0) } ?? false))
            case .positions:
                // Only changed stamps cause the history lane to open a book's bookmark.
                let modified = bookmarkFile.flatMap {
                    (try? FileManager.default.attributesOfItem(atPath: $0.path(percentEncoded: false)))?[.modificationDate] as? Date
                }
                books.append(Book(metadata: metadata, root: root, bookmark: nil, bookmarkModified: modified,
                                  payloadSha: nil, payloadDirty: false))
            }
        }
        // A poll can run before or during the first shelf load. Read the marker
        // on the main actor *after* the files so a half-written split is recoverable.
        let quarantined = await positions?.ambiguousIDs ?? []
        let (resolved, retired) = separatingLegacySyncIds(books.map(\.metadata), quarantined: quarantined)
        for i in books.indices { books[i].metadata = resolved[i] }
        return HttpSyncLocalLibrary(books: books, retired: retired)
    }
}

/// The parts of a large book mean nothing until its manifest is published under `books/`.
nonisolated func httpNeedsFullReconcile(_ key: String) -> Bool {
    !key.hasPrefix("app/reader_settings/") && !key.hasPrefix("book-parts/") && !key.hasPrefix("sync/maps/") && !(key.hasPrefix("books/") && ["/statistics", "/manga_statistics", "/bookmark"].contains { key.hasSuffix($0) })
}
nonisolated let httpSyncBookmarksMapKey = "sync/maps/bookmarks.json"
nonisolated let httpSyncBookmarksMapPrefix = "sync/maps/bookmarks/"

extension Notification.Name {
    static let httpSyncBookmarkApplied = Notification.Name("HttpSyncBookmarkApplied")
}

nonisolated private struct HttpSyncCachedMapState: Codable, Equatable, Sendable {
    var scope: String?
    var booksEtag: String?
    var books: [String: String]
    var bookmarkEtags: [String: String]
    var bookmarkShards: [String: [String: HttpSyncBookmarkMapEntry]]
    var ownedBookmarks: [String: HttpSyncBookmarkMapEntry]
    var legacyEtags: [String: String]
    var initialized: Bool
    /// Listed maps that could not be decoded, passed over until their ETag changes.
    var unreadableShards: Set<String>?

    init(
        scope: String? = nil,
        booksEtag: String? = nil,
        books: [String: String] = [:],
        bookmarkEtags: [String: String] = [:],
        bookmarkShards: [String: [String: HttpSyncBookmarkMapEntry]] = [:],
        ownedBookmarks: [String: HttpSyncBookmarkMapEntry] = [:],
        legacyEtags: [String: String] = [:],
        initialized: Bool = false,
        unreadableShards: Set<String>? = nil
    ) {
        self.scope = scope
        self.booksEtag = booksEtag
        self.books = books
        self.bookmarkEtags = bookmarkEtags
        self.bookmarkShards = bookmarkShards
        self.ownedBookmarks = ownedBookmarks
        self.legacyEtags = legacyEtags
        self.initialized = initialized
        self.unreadableShards = unreadableShards
    }
}

nonisolated private struct HttpSyncPendingBookmark: Codable, Equatable, Sendable {
    // Older entries have no provable owner. Retain them in place. For installed
    // books the library scan still recovers the saved bookmark on upgrade.
    let scope: String?
    let key: String
    let mutationId: String
    let bodyBase64: String
}

/// A JSON file only `HttpSyncBatchState` writes, kept decoded in memory. A read checks only the
/// file's modification time and size, and saving an unchanged value leaves the file alone, so a
/// five-second poll that finds nothing new decodes, encodes and writes nothing.
nonisolated private struct HttpSyncRememberedFile<Value: Codable & Equatable> {
    private var remembered: (stamp: Date, size: Int, value: Value)?

    private static func stamp(_ url: URL) -> (Date, Int)? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)),
              let modified = attributes[.modificationDate] as? Date,
              let size = (attributes[.size] as? NSNumber)?.intValue else { return nil }
        return (modified, size)
    }

    mutating func load(_ url: URL, decoder: JSONDecoder) -> Value? {
        guard let (modified, size) = Self.stamp(url) else { remembered = nil; return nil }
        if let remembered, remembered.stamp == modified, remembered.size == size { return remembered.value }
        let value = (try? Data(contentsOf: url)).flatMap { try? decoder.decode(Value.self, from: $0) }
        remembered = value.map { (modified, size, $0) }
        return value
    }

    mutating func save(_ value: Value, to url: URL, encoder: JSONEncoder) {
        if let remembered, remembered.value == value, let current = Self.stamp(url),
           current.0 == remembered.stamp, current.1 == remembered.size { return }
        guard let data = try? encoder.encode(value) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? data.write(to: url, options: .atomic)) != nil, let (modified, size) = Self.stamp(url) else {
            remembered = nil; return
        }
        remembered = (modified, size, value)
    }
}

/// The listing indexed off the main thread: a large library lists hundreds of keys every poll.
nonisolated struct HttpSyncListedKeys: Sendable {
    var all: [String: HttpSyncKvKeyMeta] = [:]
    var legacyEtags: [String: String] = [:]
    var bookmarkMaps: [HttpSyncKvKeyMeta] = []
    var positionIDs = Set<String>()

    @concurrent static func index(_ listing: HttpSyncKvList) async -> HttpSyncListedKeys {
        var keys = HttpSyncListedKeys()
        for meta in listing.keys {
            keys.all[meta.key] = meta
            if let id = ReadingPositionProtocol.parseKey(meta.key)?.book { keys.positionIDs.insert(id) }
            if httpNeedsFullReconcile(meta.key), let etag = meta.etag { keys.legacyEtags[meta.key] = etag }
            if meta.key == httpSyncBookmarksMapKey || meta.key.hasPrefix(httpSyncBookmarksMapPrefix) { keys.bookmarkMaps.append(meta) }
        }
        return keys
    }
}

/// Legacy statistics and position maps carry no format. Do not publish or apply
/// them while an installed replacement still has the previous edition's metadata.
/// Normal books already have a matching manifest and need no extra requests.
@MainActor
enum HttpSyncEditionCheck {
    // Some devices publish metadata without an archive, or old EPUB manifests
    // under manga keys. Reuse successfully decoded formats between foreground polls.
    private static var known: [String: (scope: String, etag: String, format: ContentType)] = [:]

    private static func format(
        _ meta: HttpSyncKvKeyMeta, scope: String, transport: any HttpSyncKvTransport,
        stillCurrent: @MainActor () -> Bool
    ) async throws -> ContentType? {
        if let entry = known[meta.key], entry.scope == scope, entry.etag == meta.etag { return entry.format }
        let remote = try? await transport.get(key: meta.key)
        guard !Task.isCancelled, stillCurrent() else { throw CancellationError() }
        guard let remote else { return nil }
        let type: ContentType?
        if meta.key.hasSuffix("/metadata") {
            type = try? JSONDecoder().decode(HttpSyncMetadataBlob.self, from: remote.body).contentType
        } else {
            type = try? JSONDecoder().decode(HttpSyncPayloadManifest.self, from: remote.body).format
        }
        if let type, !remote.etag.isEmpty, remote.etag == meta.etag {
            if known.count >= 1024 { known.removeAll(keepingCapacity: true) }
            known[meta.key] = (scope, remote.etag, type)
        }
        return type
    }

    static func deferred(
        books: [BookMetadata], listing: [String: HttpSyncKvKeyMeta], scope: String,
        transport: any HttpSyncKvTransport, stillCurrent: @MainActor () -> Bool
    ) async throws -> Set<String> {
        let config = HttpSyncSettingsStore.shared.currentConfig()
        let pending = config.isConfigured && HttpSyncBatchState.scope(config) == scope
            ? HttpSyncDeletedBookStore.all(account: config.account) : [:]
        var held = Set<String>()
        for book in books {
            guard let id = syncId(for: book) else { continue }
            let type = book.resolvedContentType
            if let deletion = pending[id], deletion.contentType != type {
                held.insert(id)
                continue
            }
            func hasManifest(_ format: ContentType) -> Bool {
                listing[HttpSyncPayloadKeys.forFormat(format, syncId: id).manifest] != nil ||
                listing[HttpSyncPayloadKeys.forFormat(format, syncId: id, split: true).manifest] != nil
            }
            if type == .mokuro && hasManifest(.epub) {
                held.insert(id)
                continue
            }
            if type == .epub && hasManifest(.mokuro) {
                // Android 0.11 also wrote novels under these keys.
                for split in [false, true] {
                    let key = HttpSyncPayloadKeys.forFormat(.mokuro, syncId: id, split: split).manifest
                    if let meta = listing[key], try await format(meta, scope: scope, transport: transport, stillCurrent: stillCurrent) != .epub {
                        held.insert(id)
                    }
                }
            }
            if held.contains(id) || hasManifest(type) { continue }
            if let meta = listing[SyncKeys.metadata(id)],
               try await format(meta, scope: scope, transport: transport, stillCurrent: stillCurrent) != type {
                held.insert(id)
            }
        }
        return held
    }
}

nonisolated struct HttpSyncMapChanges: Sendable {
    var needsBootstrap = false
    var booksChanged = false
    var otherChanged = false
    var uploadedBookmarks = 0
    var downloadedBookmarks = 0
    var observedLegacyEtags: [String: String] = [:]
    // Reuse the map preflight's metadata to recover a lost local sidecar even when the
    // library map is unchanged. Converged statistics still need no per-book requests.
    var statisticsMetadata: [String: HttpSyncKvKeyMeta] = [:]
    var localTranslationRoots: [String: URL] = [:]
    var remoteBookmarkIDs: Set<String> = []
    var deferredEditions: Set<String> = []
}

/// A logical bookmark map is physically sharded by installation. Each client only overwrites its
/// own key, so two devices can upload simultaneously without one erasing the other's positions.
@MainActor
final class HttpSyncBatchState {
    static let shared = HttpSyncBatchState()

    private let cacheFilename = ".http_sync_exchange_cache.json"
    private let pendingFilename = ".http_sync_pending_bookmarks.json"
    private let pendingScope: @MainActor () -> String?
    private var ownMapReadAgain = false
    private let encoder: JSONEncoder = {
        let value = JSONEncoder()
        value.outputFormatting = [.sortedKeys]
        return value
    }()
    private let decoder = JSONDecoder()
    private var stateFile = HttpSyncRememberedFile<HttpSyncCachedMapState>()
    private var pendingFile = HttpSyncRememberedFile<[HttpSyncPendingBookmark]>()
    /// Each book's map entry with the bookmark and revision it was computed from. Encoding and
    /// hashing every book's bookmark on every poll was a visible part of its main-thread time.
    private var bookmarkEntries: [String: (bookmark: Bookmark, rev: Int, entry: HttpSyncBookmarkMapEntry)] = [:]
    private var operationBusy = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []
    private lazy var installationId: String =
        UIDevice.current.identifierForVendor?.uuidString.lowercased()
        ?? UUID().uuidString.lowercased()

    private let booksDirectory: URL?
    private let positions: ReadingPositionRepository
    private let scanLibrary: @Sendable (URL) async -> HttpSyncLocalLibrary

    init(booksDirectory: URL? = nil, positions: ReadingPositionRepository = .shared,
         pendingScope: @escaping @MainActor () -> String? = {
             let settings = HttpSyncSettingsStore.shared
             return settings.isConfigured ? HttpSyncBatchState.scope(settings.currentConfig()) : nil
         },
         scanLibrary: (@Sendable (URL) async -> HttpSyncLocalLibrary)? = nil) {
        self.pendingScope = pendingScope
        self.booksDirectory = booksDirectory
        self.positions = positions
        self.scanLibrary = scanLibrary ?? { directory in
            await HttpSyncLocalLibrary.scan(booksDirectory: directory, positions: positions)
        }
        if let books = booksDirectory ?? (try? BookStorage.getBooksDirectory()) {
            HttpSyncPayloadCodec().recoverInterruptedReplacements(booksDirectory: books)
        }
    }

    func queueBookmark(book: BookMetadata) {
        guard let scope = pendingScope(), let id = syncId(for: book), let folder = book.folder,
              let books = libraryDirectory() else { return }
        let root = books.appendingPathComponent(folder)
        guard let bookmark = BookStorage.loadBookmark(root: root) else { return }
        let key = SyncKeys.bookmark(id)
        let rev = HttpSyncRevisionStore.bumpForLocalEdit(key)
        var blob = bookmark.toBlob()
        blob.rev = rev
        guard let body = try? encoder.encode(blob) else { return }
        guard var pending = allPending() else { return }
        pending.removeAll { $0.scope == scope && $0.key == key }
        pending.append(HttpSyncPendingBookmark(
            scope: scope, key: key, mutationId: UUID().uuidString, bodyBase64: body.base64EncodedString()
        ))
        savePending(pending.sorted { $0.key < $1.key })
    }

    var hasPending: Bool {
        guard let scope = pendingScope() else { return false }
        return !loadPending(scope: scope).isEmpty
    }

    /// Stable identity of the exact bookmark outbox snapshot. Close-flush uses this to detect a
    /// page turn that arrived while it was joining an already-running map exchange.
    var pendingGeneration: String? {
        guard let scope = pendingScope() else { return nil }
        let pending = loadPending(scope: scope).sorted { $0.key < $1.key }
        guard !pending.isEmpty else { return nil }
        return pending.map { "\($0.key):\($0.mutationId)" }.joined(separator: "|")
    }

    /// Migration-only pull for the book being opened when maps do not exist yet. This closes the
    /// upgrade window without waiting for a full all-books reconcile in the background.
    func syncLegacyBookmark(book: BookMetadata, config: HttpSyncConfig, stillCurrent: @MainActor () -> Bool = { true }) async throws -> Bool {
        try await syncLegacyBookmark(
            book: book,
            transport: HttpSyncKvClient(baseURL: config.baseURL, bearerToken: config.token), stillCurrent: stillCurrent
        )
    }

    func syncLegacyBookmark(book: BookMetadata, transport: HttpSyncKvTransport, stillCurrent: @MainActor () -> Bool = { true }) async throws -> Bool {
        await acquireOperation()
        defer { releaseOperation() }
        try ensureCurrent(stillCurrent)
        guard let id = syncId(for: book), let folder = book.folder,
              let books = libraryDirectory() else { return false }
        let key = SyncKeys.bookmark(id)
        let response = try await transport.get(key: key)
        try ensureCurrent(stillCurrent)
        guard let fetched = response else { return false }
        let blob: HttpSyncBookmarkBlob
        do { blob = try decoder.decode(HttpSyncBookmarkBlob.self, from: fetched.body) }
        catch { throw HttpSyncError("Bookmark at \(key): malformed JSON.") }
        guard blob.isValid, let date = parseRfc3339(blob.lastModified) else {
            throw HttpSyncError("Bookmark at \(key): invalid position or lastModified.")
        }
        let remote = HttpSyncBookmarkMapEntry(
            etag: fetched.etag.isEmpty ? sha256Etag(fetched.body) : fetched.etag,
            lastModified: blob.lastModified,
            value: blob
        )
        let root = books.appendingPathComponent(folder)
        if let bookmark = BookStorage.loadBookmark(root: root) {
            var localBlob = bookmark.toBlob()
            localBlob.rev = HttpSyncRevisionStore.current(key).localRev
            if let body = try? encoder.encode(localBlob) {
                let local = HttpSyncBookmarkMapEntry(
                    etag: sha256Etag(body), lastModified: localBlob.lastModified, value: localBlob
                )
                guard compareEntries(remote, local) > 0 else {
                    HttpSyncRevisionStore.noteRemote(key, rev: blob.rev, appliedLocally: false)
                    return false
                }
            }
        }
        try BookStorage.save(Bookmark(
            chapterIndex: blob.chapterIndex,
            progress: blob.progress,
            characterCount: blob.characterCount,
            lastModified: date
        ), inside: root, as: FileNames.bookmark)
        HttpSyncRevisionStore.noteRemote(key, rev: blob.rev, appliedLocally: true)
        NotificationCenter.default.post(
            name: .httpSyncBookmarkApplied,
            object: nil,
            userInfo: ["syncId": id]
        )
        return true
    }

    func syncMaps(config: HttpSyncConfig, stillCurrent: @MainActor () -> Bool = { true }) async throws -> HttpSyncMapChanges {
        try await syncMaps(transport: HttpSyncKvClient(baseURL: config.baseURL, bearerToken: config.token), scope: Self.scope(config), stillCurrent: stillCurrent)
    }

    /// No-change is one list request. Any number of local turns add one PUT of this device's shard.
    func syncMaps(transport: HttpSyncKvTransport, scope: String = "", stillCurrent: @MainActor () -> Bool = { true }) async throws -> HttpSyncMapChanges {
        await acquireOperation()
        defer { releaseOperation() }
        try ensureCurrent(stillCurrent)
        return try await syncMapsLocked(transport: transport, scope: scope, stillCurrent: stillCurrent)
    }

    private func syncMapsLocked(transport: HttpSyncKvTransport, scope: String, stillCurrent: @MainActor () -> Bool) async throws -> HttpSyncMapChanges {
        let before = loadState(scope: scope)
        let listing = await HttpSyncListedKeys.index(try await listAllMetadata(transport: transport, stillCurrent: stillCurrent))
        try ensureCurrent(stillCurrent)
        let legacyKeyEtags = listing.legacyEtags, statisticsMetadata = listing.all
        let booksMeta = listing.all[httpSyncBooksMapKey]
        let bookmarkMetas = listing.bookmarkMaps
        // A lost books map does not invalidate the surviving bookmark shards.
        let remoteBooks: [String: String]
        if booksMeta == nil || bookmarkMetas.isEmpty {
            remoteBooks = [:]
        } else if !before.initialized || booksMeta?.etag?.isEmpty != false || before.booksEtag != booksMeta?.etag {
            guard let fetched = try await transport.get(key: httpSyncBooksMapKey) else {
                throw HttpSyncError("The server's book map disappeared during sync.")
            }
            try ensureCurrent(stillCurrent)
            do { remoteBooks = try decoder.decode([String: String].self, from: fetched.body) }
            catch { throw HttpSyncError("The server's book map is malformed.") }
        } else {
            remoteBooks = before.books
        }

        var shards: [String: [String: HttpSyncBookmarkMapEntry]] = [:]
        var unreadable = Set<String>()
        let ownKey = bookmarkMapKey(deviceId())
        for meta in bookmarkMetas {
            // Nobody else writes this device's map, so one that could not be read would never change
            // again. It is read once more each time the app runs: an update may understand it.
            let readsAgain = meta.key == ownKey && !ownMapReadAgain && before.unreadableShards?.contains(ownKey) == true
            if before.initialized, !readsAgain, let etag = meta.etag, !etag.isEmpty,
               before.bookmarkEtags[meta.key] == etag, let cached = before.bookmarkShards[meta.key] {
                shards[meta.key] = cached
                if before.unreadableShards?.contains(meta.key) == true { unreadable.insert(meta.key) }
            } else {
                guard let fetched = try await transport.get(key: meta.key) else {
                    throw HttpSyncError("A bookmark-map shard disappeared during sync.")
                }
                try ensureCurrent(stillCurrent)
                if meta.key == ownKey { ownMapReadAgain = true }
                do {
                    let decoded = try decoder.decode([String: HttpSyncBookmarkMapEntry].self, from: fetched.body)
                    shards[meta.key] = decoded.filter { _, entry in
                        parseRfc3339(entry.lastModified) != nil && (entry.value?.isValid ?? true)
                    }
                } catch {
                    // The page of a proxy or a sign-in network is not the map. The next pass asks again.
                    if let etag = meta.etag, etag.hasPrefix("sha256:"),
                       etag != "sha256:" + (await ReadingPositionRepository.remoteDigest(fetched.body)) {
                        throw HttpSyncError("The server sent something else in place of a bookmark map.")
                    }
                    // One device's damaged map must not keep every other device from syncing.
                    shards[meta.key] = [:]
                    unreadable.insert(meta.key)
                }
            }
        }

        let remote = mergeShards(Array(shards.values))
        let listedLegacyFingerprint = legacyKeyEtags
        let legacyChangedBeforeWrites = before.initialized &&
            before.legacyEtags.filter { httpNeedsFullReconcile($0.key) } != listedLegacyFingerprint
        guard let booksDirectory = libraryDirectory() else { throw HttpSyncError("The library folder is unavailable.") }
        // A scan suspends while readers can save again. Acknowledge only this earlier snapshot.
        let captured = loadPending(scope: scope)
        let library = await scanLibrary(booksDirectory)
        try ensureCurrent(stillCurrent)
        let localBooks = library.metadata
        let samples = library.retiredSampleIDs
        try positions.quarantineCollisions(library.retired)
        let ambiguous = positions.ambiguousKeys(excluding: localBooks.lazy.compactMap { syncId(for: $0) })
        let held = try await HttpSyncEditionCheck.deferred(
            books: localBooks, listing: listing.all, scope: scope, transport: transport, stillCurrent: stillCurrent
        )
        if bookmarkMetas.isEmpty {
            return HttpSyncMapChanges(
                needsBootstrap: true, observedLegacyEtags: legacyKeyEtags, statisticsMetadata: statisticsMetadata,
                remoteBookmarkIDs: listing.positionIDs, deferredEditions: held
            )
        }
        let heldKeys = Set(held.map { SyncKeys.bookmark($0) })
        let eligible = captured.filter { !heldKeys.contains($0.key) }
        let pending = pendingEntries(eligible).filter { !samples.contains($0.key) }
        let local = merge(remote: localBookmarkEntries(library.books.map { ($0.metadata, $0.bookmark) }), local: pending)
            .filter { !held.contains($0.key) }
        let downloaded = try applyRemoteWinners(remote: remote.filter { !held.contains($0.key) }, local: local, books: localBooks)
        let deviceKey = ownKey
        let serverOwned = shards[deviceKey] ?? [:]
        var owned = merge(remote: serverOwned, local: before.ownedBookmarks.filter { !samples.contains($0.key) })
        for id in held { owned[id] = serverOwned[id] }
        for (id, entry) in local {
            let newerThanRemote = remote[id].map { compareEntries(entry, $0) > 0 } ?? true
            let newerThanOwned = owned[id].map { compareEntries(entry, $0) > 0 } ?? true
            if newerThanRemote && newerThanOwned { owned[id] = entry }
        }

        // The old key can survive in any of the outbox, cached shard or device's server shard.
        for key in ambiguous { owned[key] = nil }
        var ownEtag = bookmarkMetas.first(where: { $0.key == deviceKey })?.etag
        var uploaded = 0
        // A map of this device that cannot be read may hold places it no longer has. Leave it as it
        // is and keep the turns queued. The position histories still carry them to other devices.
        let ownUnreadable = unreadable.contains(deviceKey)
        if owned != serverOwned, !ownUnreadable {
            let response = try await transport.put(
                key: deviceKey,
                contentType: "application/json; charset=utf-8",
                body: try encoder.encode(owned)
            )
            try ensureCurrent(stillCurrent)
            ownEtag = response.etag
            shards[deviceKey] = owned
            uploaded = pending.count
        }
        if !ownUnreadable { acknowledge(eligible, scope: scope) }
        var latest = loadState(scope: scope)
        for key in ambiguous.union(samples) { latest.ownedBookmarks[key] = nil }
        let acknowledgedLegacy = legacyChangedBeforeWrites
            ? before.legacyEtags
            : legacyKeyEtags
        var etags = Dictionary(uniqueKeysWithValues: bookmarkMetas.compactMap { meta in
            meta.etag.map { (meta.key, $0) }
        })
        if let ownEtag { etags[deviceKey] = ownEtag }
        saveState(HttpSyncCachedMapState(
            scope: scope,
            booksEtag: booksMeta?.etag,
            books: remoteBooks,
            bookmarkEtags: etags,
            bookmarkShards: shards,
            ownedBookmarks: merge(remote: owned, local: latest.ownedBookmarks),
            legacyEtags: acknowledgedLegacy,
            initialized: before.initialized,
            unreadableShards: unreadable
        ))

        let ids = Set(localBooks.compactMap { syncId(for: $0) })
        var hashes: [String: String] = [:]
        var translationRoots: [String: URL] = [:]
        for book in library.books {
            guard let id = syncId(for: book.metadata) else { continue }
            if let sha = book.payloadSha { hashes[id] = sha }
            if listing.all[SyncKeys.pretranslations(id)] != nil { translationRoots[id] = book.root }
        }
        let missingHash = ids.subtracting(hashes.keys).contains { !HttpSyncActiveBooks.contains($0) }
        let knownIds = ids.union(HttpSyncCloudBooks.shared.records.map(\.syncId).filter { remoteBooks[$0] != nil })
        let mismatch = knownIds != Set(remoteBooks.keys) || missingHash || hashes.contains { id, sha in
            !HttpSyncActiveBooks.contains(id) && remoteBooks[id] != sha
        } || library.books.contains { book in
            book.payloadDirty && syncId(for: book.metadata).map { !HttpSyncActiveBooks.contains($0) } == true
        }
        // Shelf moves leave the archive untouched. If their immediate PUT was offline,
        // both the server ETags and the book map still match. Retry installed books
        // until the upload or an identical merge acknowledges the edit's revision.
        let revisions = HttpSyncRevisionStore.load()
        let pendingMetadata = ids.contains { id in
            guard let revision = revisions[SyncKeys.metadata(id)] else { return false }
            return revision.localRev > revision.baseRev
        }
        return HttpSyncMapChanges(
            needsBootstrap: !before.initialized || booksMeta == nil,
            booksChanged: mismatch,
            otherChanged: legacyChangedBeforeWrites || pendingMetadata || !held.isEmpty,
            uploadedBookmarks: uploaded,
            downloadedBookmarks: downloaded,
            observedLegacyEtags: legacyKeyEtags,
            statisticsMetadata: statisticsMetadata,
            localTranslationRoots: translationRoots,
            remoteBookmarkIDs: listing.positionIDs.union(remote.keys).union(unreadable.isEmpty ? [] : held),
            deferredEditions: held
        )
    }

    /// Called only after a full reconcile succeeds. It acknowledges the non-map metadata snapshot.
    func publishMaps(
        transport: HttpSyncKvTransport,
        acknowledgedLegacyEtags: [String: String] = [:],
        scope: String = "",
        stillCurrent: @MainActor () -> Bool = { true }
    ) async throws -> HttpSyncMapChanges {
        await acquireOperation()
        defer { releaseOperation() }
        return try await publishMapsLocked(
            transport: transport,
            acknowledgedLegacyEtags: acknowledgedLegacyEtags, scope: scope, stillCurrent: stillCurrent
        )
    }

    private func publishMapsLocked(
        transport: HttpSyncKvTransport,
        acknowledgedLegacyEtags: [String: String], scope: String, stillCurrent: @MainActor () -> Bool
    ) async throws -> HttpSyncMapChanges {
        try ensureCurrent(stillCurrent)
        let before = loadState(scope: scope)
        let captured = loadPending(scope: scope)
        guard let directory = libraryDirectory() else { throw HttpSyncError("The library folder is unavailable.") }
        let library = await scanLibrary(directory)
        try ensureCurrent(stillCurrent)
        let localBooks = library.metadata
        let samples = library.retiredSampleIDs
        try positions.quarantineCollisions(library.retired)
        let ambiguous = positions.ambiguousKeys(excluding: localBooks.lazy.compactMap { syncId(for: $0) })
        // The preflight fetched every shard before the reconcile imported remote-only books, so
        // it could not place their positions yet. Apply the newest known position to the books
        // that exist now; otherwise a fresh install's first "Sync now" leaves each imported book
        // at the older legacy-key position until the next map pass.
        let applied = try applyRemoteWinners(
            remote: mergeShards(Array(before.bookmarkShards.values)),
            local: readLocalBookmarks(books: localBooks),
            books: localBooks
        )
        let local = readLocalBookmarks(books: localBooks)
        var owned = merge(remote: merge(remote: before.ownedBookmarks, local: local), local: pendingEntries(captured))
        // Retire only local writes. Preserve any previously published position.
        let deviceKey = bookmarkMapKey(deviceId())
        for key in samples { owned[key] = before.bookmarkShards[deviceKey]?[key] }
        for key in ambiguous { owned[key] = nil }
        var books: [String: String] = [:]
        for book in library.books {
            if let id = syncId(for: book.metadata), let hash = book.payloadSha { books[id] = hash }
        }
        for record in HttpSyncCloudBooks.shared.records where books[record.syncId] == nil {
            if let remoteHash = before.books[record.syncId] { books[record.syncId] = remoteHash }
        }
        for (id, remoteHash) in before.books where HttpSyncActiveBooks.contains(id) && books[id] != nil {
            books[id] = remoteHash
        }
        let booksResponse = try await transport.put(
            key: httpSyncBooksMapKey,
            contentType: "application/json; charset=utf-8",
            body: try encoder.encode(books)
        )
        try ensureCurrent(stillCurrent)
        let ownUnreadable = before.unreadableShards?.contains(deviceKey) == true
        var bookmarkEtags = before.bookmarkEtags
        if !ownUnreadable {
            let response = try await transport.put(
                key: deviceKey,
                contentType: "application/json; charset=utf-8",
                body: try encoder.encode(owned)
            )
            try ensureCurrent(stillCurrent)
            if let responseEtag = response.etag { bookmarkEtags[deviceKey] = responseEtag }
        }
        saveState(HttpSyncCachedMapState(
            scope: scope,
            booksEtag: booksResponse.etag,
            books: books,
            bookmarkEtags: bookmarkEtags,
            bookmarkShards: ownUnreadable ? before.bookmarkShards : before.bookmarkShards.merging([deviceKey: owned]) { _, new in new },
            ownedBookmarks: owned,
            // Never acknowledge a write that arrived after preflight and was not reconciled.
            legacyEtags: acknowledgedLegacyEtags,
            initialized: true,
            unreadableShards: before.unreadableShards
        ))
        if !ownUnreadable { acknowledge(captured, scope: scope) }
        return HttpSyncMapChanges(uploadedBookmarks: local.count, downloadedBookmarks: applied)
    }

    /// A full reconcile may write legacy keys itself. Publish maps only after the observed
    /// fingerprint is stable; an unrelated concurrent write must remain visible next pass.
    func observeLegacyEtags(transport: HttpSyncKvTransport) async throws -> [String: String] {
        await acquireOperation()
        defer { releaseOperation() }
        return await HttpSyncListedKeys.index(try await listAllMetadata(transport: transport)).legacyEtags
    }

    private func acquireOperation() async {
        if !operationBusy {
            operationBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            operationWaiters.append(continuation)
        }
    }

    private func releaseOperation() {
        if operationWaiters.isEmpty {
            operationBusy = false
        } else {
            operationWaiters.removeFirst().resume()
        }
    }

    private func readLocalBookmarks(books localBooks: [BookMetadata]) -> [String: HttpSyncBookmarkMapEntry] {
        guard let booksDir = libraryDirectory() else { return [:] }
        return localBookmarkEntries(localBooks.map { book in
            (book, book.folder.flatMap { BookStorage.loadBookmark(root: booksDir.appendingPathComponent($0)) })
        })
    }

    private func localBookmarkEntries(_ books: [(BookMetadata, Bookmark?)]) -> [String: HttpSyncBookmarkMapEntry] {
        let revisions = HttpSyncRevisionStore.load()
        var result: [String: HttpSyncBookmarkMapEntry] = [:]
        for (book, bookmark) in books {
            guard let id = syncId(for: book), book.folder != nil, let bookmark else { continue }
            result[id] = bookmarkEntry(id: id, bookmark: bookmark, rev: revisions[SyncKeys.bookmark(id)]?.localRev ?? 0)
        }
        return result
    }

    private func bookmarkEntry(id: String, bookmark: Bookmark, rev: Int) -> HttpSyncBookmarkMapEntry? {
        if let known = bookmarkEntries[id], known.bookmark == bookmark, known.rev == rev { return known.entry }
        var blob = bookmark.toBlob()
        blob.rev = rev
        guard let body = try? encoder.encode(blob) else { return nil }
        let entry = HttpSyncBookmarkMapEntry(etag: sha256Etag(body), lastModified: blob.lastModified, value: blob)
        bookmarkEntries[id] = (bookmark, rev, entry)
        return entry
    }

    private func applyRemoteWinners(
        remote: [String: HttpSyncBookmarkMapEntry],
        local: [String: HttpSyncBookmarkMapEntry],
        books localBooks: [BookMetadata]
    ) throws -> Int {
        guard let booksDir = libraryDirectory() else { return 0 }
        // A root is built only for the rare position that may win; every poll checks them all.
        let booksByID = Dictionary(localBooks.compactMap { book -> (String, BookMetadata)? in
            guard let id = syncId(for: book) else { return nil }
            return (id, book)
        }, uniquingKeysWith: { first, _ in first })
        var applied = 0
        for (id, entry) in remote {
            if let localEntry = local[id], compareEntries(entry, localEntry) <= 0 { continue }
            guard let blob = entry.value, blob.isValid, let book = booksByID[id],
                  let folder = book.folder, let date = parseRfc3339(blob.lastModified) else { continue }
            let root = booksDir.appendingPathComponent(folder)
            // The edition check may have awaited the network after scanning.
            guard BookStorage.load(BookMetadata.self, from: root.appendingPathComponent(FileNames.metadata))?.id == book.id,
                  ContentType.detect(bookDir: root) == book.resolvedContentType else { continue }
            if let current = BookStorage.loadBookmark(root: root),
               let currentEntry = bookmarkEntry(id: id, bookmark: current, rev: HttpSyncRevisionStore.current(SyncKeys.bookmark(id)).localRev) {
                guard compareEntries(entry, currentEntry) > 0 else { continue }
                // Another client's encoder gives the same position a different ETag, which can win
                // the tie-break. Rewriting the bookmark then repeated on every poll, rewriting files
                // and announcing a move that never happened; only its revision is new.
                if let local = currentEntry.value, local.chapterIndex == blob.chapterIndex, local.progress == blob.progress,
                   local.characterCount == blob.characterCount, compareRfc3339(local.lastModified, blob.lastModified) == 0 {
                    HttpSyncRevisionStore.noteRemote(SyncKeys.bookmark(id), rev: blob.rev, appliedLocally: true)
                    continue
                }
            }
            let previous = BookStorage.loadBookmark(root: root)
            let moved = previous?.chapterIndex != blob.chapterIndex || previous?.progress != blob.progress || previous?.characterCount != blob.characterCount
            try BookStorage.save(Bookmark(
                chapterIndex: blob.chapterIndex,
                progress: blob.progress,
                characterCount: blob.characterCount,
                lastModified: date
            ), inside: root, as: FileNames.bookmark)
            HttpSyncRevisionStore.noteRemote(SyncKeys.bookmark(id), rev: blob.rev, appliedLocally: true)
            NotificationCenter.default.post(name: .httpSyncBookmarkApplied, object: nil, userInfo: ["syncId": id])
            if moved { applied += 1 }
        }
        return applied
    }

    private func merge(
        remote: [String: HttpSyncBookmarkMapEntry],
        local: [String: HttpSyncBookmarkMapEntry]
    ) -> [String: HttpSyncBookmarkMapEntry] {
        // Validate cached shards too: they may have been read by a version that accepted
        // malformed positions, and must not suppress a valid entry from another device.
        func valid(_ entry: HttpSyncBookmarkMapEntry) -> Bool {
            parseRfc3339(entry.lastModified) != nil && (entry.value?.isValid ?? true)
        }
        var result = remote.filter { valid($0.value) }
        for (id, entry) in local where valid(entry) && (result[id].map({ compareEntries(entry, $0) > 0 }) ?? true) {
            result[id] = entry
        }
        return result
    }

    private func mergeShards(_ shards: [[String: HttpSyncBookmarkMapEntry]]) -> [String: HttpSyncBookmarkMapEntry] {
        shards.reduce(into: [:]) { result, shard in result = merge(remote: result, local: shard) }
    }

    private func compareEntries(_ left: HttpSyncBookmarkMapEntry, _ right: HttpSyncBookmarkMapEntry) -> Int {
        let stamp = compareRfc3339(left.lastModified, right.lastModified)
        if stamp != 0 { return stamp }
        let leftRevision = left.value?.rev ?? 0, rightRevision = right.value?.rev ?? 0
        if leftRevision != rightRevision { return leftRevision < rightRevision ? -1 : 1 }
        return left.etag == right.etag ? 0 : (left.etag < right.etag ? -1 : 1)
    }

    private func cachedLocalBookHashes(books localBooks: [BookMetadata]) -> [String: String] {
        guard let booksDir = libraryDirectory() else { return [:] }
        var result: [String: String] = [:]
        for book in localBooks {
            guard let id = syncId(for: book), let folder = book.folder,
                  let hash = HttpSyncPayloadCodec().cachedPayloadSha(
                    bookRoot: booksDir.appendingPathComponent(folder)
                  ) else { continue }
            result[id] = hash
        }
        return result
    }

    private func loadState(scope: String) -> HttpSyncCachedMapState {
        let stored = fileURL(cacheFilename).flatMap { stateFile.load($0, decoder: decoder) }
        // Old unscoped acknowledgements are not safe for a newly selected account.
        return stored?.scope == scope ? stored! : HttpSyncCachedMapState(scope: scope)
    }

    private func saveState(_ state: HttpSyncCachedMapState) {
        guard let url = fileURL(cacheFilename) else { return }
        stateFile.save(state, to: url, encoder: encoder)
    }

    private func allPending() -> [HttpSyncPendingBookmark]? {
        guard let url = fileURL(pendingFilename) else { return nil }
        if let rows = pendingFile.load(url, decoder: decoder) { return rows }
        // A temporarily unreadable outbox must not be overwritten on the next turn.
        return FileManager.default.fileExists(atPath: url.path) ? nil : []
    }

    private func loadPending(scope: String) -> [HttpSyncPendingBookmark] {
        allPending()?.filter { $0.scope == scope } ?? []
    }

    private func acknowledge(_ captured: [HttpSyncPendingBookmark], scope: String) {
        guard !captured.isEmpty, let rows = allPending() else { return }
        let completed = Set(captured.map(\.mutationId))
        savePending(rows.filter { $0.scope != scope || !completed.contains($0.mutationId) })
    }

    private func savePending(_ pending: [HttpSyncPendingBookmark]) {
        guard let url = fileURL(pendingFilename) else { return }
        pendingFile.save(pending, to: url, encoder: encoder)
    }

    private func pendingEntries(_ pending: [HttpSyncPendingBookmark]) -> [String: HttpSyncBookmarkMapEntry] {
        var entries: [String: HttpSyncBookmarkMapEntry] = [:]
        for mutation in pending {
            guard mutation.key.hasPrefix("books/"), mutation.key.hasSuffix("/bookmark"),
                  let data = Data(base64Encoded: mutation.bodyBase64),
                  let blob = try? decoder.decode(HttpSyncBookmarkBlob.self, from: data), blob.isValid,
                  parseRfc3339(blob.lastModified) != nil else { continue }
            let id = String(mutation.key.dropFirst(6).dropLast(9))
            entries[id] = HttpSyncBookmarkMapEntry(etag: sha256Etag(data), lastModified: blob.lastModified, value: blob)
        }
        return entries
    }

    private func ensureCurrent(_ stillCurrent: @MainActor () -> Bool) throws {
        try Task.checkCancellation()
        guard stillCurrent() else { throw CancellationError() }
    }

    static func scope(_ config: HttpSyncConfig) -> String {
        config.storageBaseURL + ":" + SHA256.hash(data: Data(config.token.utf8)).lowercaseHex
    }

    private func deviceId() -> String {
        // identifierForVendor is device-local and is not copied with a Books backup. A copied
        // shard identifier would let two devices overwrite the same key and lose page turns.
        installationId
    }

    private func listAllMetadata(transport: HttpSyncKvTransport, stillCurrent: @MainActor () -> Bool = { true }) async throws -> HttpSyncKvList {
        var keys: [HttpSyncKvKeyMeta] = []
        var cursor: String?
        var seen = Set<String>()
        repeat {
            let page = try await transport.list(prefix: nil, since: nil, cursor: cursor, limit: 2_000)
            try ensureCurrent(stillCurrent)
            cursor = try page.nextCursor(checking: &seen)
            keys.append(contentsOf: page.keys)
        } while cursor != nil
        return HttpSyncKvList(keys: keys)
    }

    private func libraryDirectory() -> URL? { booksDirectory ?? (try? BookStorage.getBooksDirectory()) }

    private func fileURL(_ name: String) -> URL? {
        libraryDirectory()?.appendingPathComponent(name)
    }

    private func sha256Etag(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).lowercaseHex
    }

    private func bookmarkMapKey(_ deviceId: String) -> String {
        "\(httpSyncBookmarksMapPrefix)\(deviceId).json"
    }
}
