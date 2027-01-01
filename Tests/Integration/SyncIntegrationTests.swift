import SwiftUI
import ViewerCore
import XCTest
@testable import Sui_Manga

/// The production iOS sync stack — `HttpSyncManager`, `HttpSyncReconciler`, the payload codec
/// and `HttpSyncKvClient` — against the real test server over real HTTP, seeded with the corpus
/// the Android client published (`Tests/Fixtures/sync-corpus.json`).
///
/// Run through `Tests/Regression/test_sync_integration.py`, which boots the server and passes
/// `HOSHI_KV_BASE_URL`, `HOSHI_KV_TOKEN` and `HOSHI_SYNC_CORPUS` to the test runner. Every test
/// starts from a wiped local library and a server reset to the corpus, i.e. a brand-new install.
// `nonisolated`: XCTestCase's inherited initializers are nonisolated, so the class cannot be
// main-actor isolated under the project's MainActor default. Every scenario and helper is
// explicitly @MainActor instead, matching HttpSyncManager and BookStorage.
nonisolated final class SyncIntegrationTests: XCTestCase {
    // Mirrors SyncCorpus.kt in the Android repo.
    private static let mangaSyncId = "integration_manga"
    private static let novelSyncId = "integration_novel"
    private static let mangaTitle = "Integration Manga"
    private static let bubbleText = "こんにちは"
    private static let activityStart = Date(timeIntervalSince1970: 1_790_000_000)

    private var baseURL = ""
    private var token = ""
    private var corpus = Data()

    /// Brand-new install against a server reset to the Android-published corpus.
    @MainActor
    private func prepare() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["HOSHI_KV_BASE_URL"], let tok = env["HOSHI_KV_TOKEN"], let corpusPath = env["HOSHI_SYNC_CORPUS"] else {
            throw XCTSkip("HOSHI_KV_BASE_URL / HOSHI_KV_TOKEN / HOSHI_SYNC_CORPUS not set — run Tests/Regression/test_sync_integration.py")
        }
        baseURL = url
        token = tok
        corpus = try Data(contentsOf: URL(fileURLWithPath: corpusPath))
        // The host app's five-second foreground poll would add its own listings to the requests
        // these scenarios count; each scenario drives every sync itself.
        await MainActor.run { HttpSyncManager.shared.suspendPolling() }
        try await resetServerToCorpus()
        try wipeLocalInstall()
    }

    // MARK: - Scenarios

    /// Exercise the production bounded GET, conditional PUT and byte-for-byte
    /// receipts. A full shelf pass must leave both private maps alone.
    @MainActor
    func testVideoAndPodcastTotalsSurviveLibraryReconciliationOverHTTP() async throws {
        try await prepare()
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        let first = UUID().uuidString, second = UUID().uuidString
        for kind in [MediaStudyKind.video, .podcast] {
            var a = MediaStatisticsSnapshot(), b = MediaStatisticsSnapshot()
            var activity = MediaStudy.Totals()
            activity.lifetime.watched = kind == .video ? 125 : 235
            a.include(activity, source: first)
            activity.lifetime.watched = 10
            b.include(activity, source: second)
            let initial = try await MediaTotalsExchange.exchange(a, kind: kind, via: client)
            XCTAssertEqual(initial, a)
            let both = try await MediaTotalsExchange.exchange(b, kind: kind, via: client)
            XCTAssertEqual(both.combined(with: .init()).lifetime.watched, kind == .video ? 135 : 245)
        }
        let before = try await etags()
        try await clearServerRequests()
        await syncNow()
        let requests = try await serverRequests()
        XCTAssertFalse(requests.contains { $0.path.contains("sync/maps/media/") })
        let after = try await etags()
        for kind in [MediaStudyKind.video, .podcast] {
            let key = MediaTotalsExchange.key(kind)
            XCTAssertNotNil(before[key])
            XCTAssertEqual(before[key], after[key])
            let fresh = try await MediaTotalsExchange.exchange(.init(), kind: kind, via: client)
            XCTAssertEqual(fresh.combined(with: .init()).lifetime.watched, kind == .video ? 135 : 245)
        }
    }

    @MainActor
    func testConditionalBookDeletionPreservesAConcurrentImportOverHTTP() async throws {
        try await prepare()
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        let id = "updated-after-read", key = SyncKeys.metadata(id)
        let tombstone = HttpSyncMetadataBlob(title: id, contentType: .mokuro,
                                             deletedAt: "2026-02-01T00:00:00Z", rev: 2)
        let old = try JSONEncoder().encode(HttpSyncMetadataBlob(
            title: id, contentType: .mokuro, importedAt: "2026-01-01T00:00:00Z", rev: 1
        ))
        let fresh = try JSONEncoder().encode(HttpSyncMetadataBlob(
            title: id, contentType: .mokuro, importedAt: "2026-03-01T00:00:00Z", rev: 3
        ))
        _ = try await client.put(key: key, contentType: "application/json", body: old, condition: .absent)
        let read = try await client.get(key: key)
        let previous = try XCTUnwrap(read)
        _ = try await client.put(key: key, contentType: "application/json", body: fresh,
                                 condition: .matching(previous.etag))

        // A delete that saw either no record or the original book must leave the new import alone.
        for etag in [nil, previous.etag] {
            let sent = try await tombstone.publishDeletion(key: key, replacing: etag, remoteRev: etag == nil ? nil : 1,
                                                           transport: client)
            XCTAssertFalse(sent)
            let result = try await client.get(key: key)
            XCTAssertEqual(result?.body, fresh)
        }
    }

    @MainActor
    func testConditionalTranscriptDeleteRejectsStaleRevisionAndDeletesReviewedVersion() async throws {
        try await prepare()
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        let key = "recordings/" + String(repeating: "a", count: 64) + "/transcript.json"
        let first = Data(#"{"text":"before"}"#.utf8)
        let replacement = Data(#"{"text":"after"}"#.utf8)
        _ = try await client.put(key: key, contentType: "application/json", body: first)
        let read = try await client.get(key: key)
        let reviewed = try XCTUnwrap(read)
        XCTAssertEqual(reviewed.body, first)

        // Another device changed the transcript after the reader reviewed it.
        _ = try await client.put(key: key, contentType: "application/json", body: replacement)
        do {
            try await client.delete(key: key, ifMatch: reviewed.etag)
            XCTFail("Stale deletion must leave the newer transcript intact")
        } catch let error as HttpSyncError {
            XCTAssertEqual(error.statusCode, 412)
        }
        let refreshed = try await client.get(key: key)
        let current = try XCTUnwrap(refreshed)
        XCTAssertEqual(current.body, replacement)
        XCTAssertNotEqual(current.etag, reviewed.etag)
        try await client.delete(key: key, ifMatch: current.etag)
        do {
            try await client.delete(key: key, ifMatch: current.etag)
            XCTFail("The missing transcript is a conflict, even with the last reviewed ETag")
        } catch let error as HttpSyncError {
            XCTAssertEqual(error.statusCode, 412)
        }
        let removed = try await client.get(key: key)
        XCTAssertNil(removed)
        let requests = try await serverRequests().filter { $0.path == "/v1/kv/" + key }
        XCTAssertEqual(requests.filter { $0.method == "HEAD" }.map(\.status), [200, 200, 404])
        XCTAssertEqual(requests.filter { $0.method == "DELETE" }.map(\.status), [412, 204])
    }

    @MainActor
    func testBookSyncVideoRequiresThreeFilesAndRestoresAcrossDevices() async throws {
        try await prepare()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("video-roundtrip-" + UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let video = root.appendingPathComponent("Episode.mkv")
        let japanese = root.appendingPathComponent("Episode.ja.srt")
        let english = root.appendingPathComponent("Episode.translated.srt")
        // Exercise a segment boundary with synthetic bytes, never a personal video.
        // The larger case is opt-in because the loopback server keeps each key in RAM.
        let large = ProcessInfo.processInfo.environment["HOSHI_LARGE_VIDEO_TEST"] == "1"
        let byteCount = large ? 1024 * 1024 * 1024 + 37 : BookSyncVideo.partBytes + 37
        try Data(repeating: 42, count: 1024).write(to: video)
        let handle = try FileHandle(forWritingTo: video)
        try handle.truncate(atOffset: UInt64(byteCount))
        try handle.close()
        try "1\n00:00:01,000 --> 00:00:05,000\n本です。".write(to: japanese, atomically: true, encoding: .utf8)
        let source = VideoLibraryStore(directory: root.appendingPathComponent("source"))
        await source.importURLs([video, japanese])
        let first = try XCTUnwrap(source.movies.first)
        do {
            _ = try await source.transferSource(for: first)
            XCTFail("A missing translated SRT must prevent an upload.")
        } catch VideoTransferError.missingText {}
        try "1\n00:00:01,000 --> 00:00:05,000\nIt’s a book.".write(to: english, atomically: true, encoding: .utf8)
        try await source.importTranslations(english, for: first)
        let files = try await source.transferSource(for: first)
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        let cloud = BookSyncVideoStore(transport: client)
        let entry = try await cloud.upload(files) { _ in }
        XCTAssertEqual(entry.partCount, large ? 33 : 2)
        XCTAssertEqual(entry.bytes, byteCount)
        let veryLarge = BookSyncVideo(id: entry.id, title: entry.title, container: entry.container, bytes: 5_000_000_000_000,
                                      digest: entry.digest, japanese: entry.japanese, translated: entry.translated)
        XCTAssertTrue(veryLarge.isValid)
        XCTAssertGreaterThan(veryLarge.partCount, 4096)
        XCTAssertLessThan(try JSONEncoder().encode(veryLarge).count, BookSyncVideo.indexLimit)
        let listing = try await cloud.list()
        XCTAssertEqual(listing, [entry])
        // Edit the last part after the first pass and before the second read.
        // A failed retry must leave every byte of the existing entry restorable.
        let local = try source.resolve(first)
        let modified = expectation(description: "changed final part")
        do {
            _ = try await cloud.upload(files) { fraction in
                guard fraction <= 0.95 * Double(BookSyncVideo.partBytes) / Double(byteCount) else { return }
                do {
                    let edit = try FileHandle(forWritingTo: local)
                    defer { try? edit.close() }
                    try edit.seek(toOffset: UInt64(byteCount - 1))
                    try edit.write(contentsOf: Data([1]))
                    modified.fulfill()
                } catch { XCTFail("Could not edit test source: \(error)") }
            }
            XCTFail("An upload must reject a file modified between passes.")
        } catch VideoTransferError.changed {}
        await fulfillment(of: [modified], timeout: 2)
        let repair = try FileHandle(forWritingTo: local)
        try repair.seek(toOffset: UInt64(byteCount - 1))
        try repair.write(contentsOf: Data([0]))
        try repair.close()
        let restored = VideoLibraryStore(directory: root.appendingPathComponent("second"))
        let download = try await cloud.download(entry, to: root.appendingPathComponent("staging")) { _ in }
        do {
            try await restored.install(download) { false }
            XCTFail("Do not deliver a download after the account changed.")
        } catch is CancellationError {}
        XCTAssertTrue(restored.movies.isEmpty)
        try await restored.install(download) { true }
        let reopened = VideoLibraryStore(directory: restored.root)
        let movie = try XCTUnwrap(reopened.movies.first)
        XCTAssertEqual(movie.title, "Episode")
        XCTAssertTrue(fm.contentsEqual(atPath: video.path, andPath: try reopened.resolve(movie).path))
        let restoredFiles = try await reopened.transferSource(for: movie)
        XCTAssertEqual(restoredFiles.track.cues.first?.text, "本です。")
        XCTAssertEqual(restoredFiles.lines, files.lines)
        print("Book Sync QA: restored \(entry.bytes) bytes in \(entry.partCount) parts with both tracks.")

        _ = try await client.put(key: entry.translationKey, contentType: "text/plain", body: Data("bad".utf8))
        do {
            _ = try await cloud.download(entry, to: root.appendingPathComponent("corrupt")) { _ in }
            XCTFail("A damaged translation must reject the whole transfer.")
        } catch VideoTransferError.invalid {}
        _ = try await cloud.upload(files) { _ in }
        try await client.delete(key: entry.partKey(1))
        do {
            _ = try await cloud.download(entry, to: root.appendingPathComponent("missing")) { _ in }
            XCTFail("A missing video segment must prevent publication.")
        } catch VideoTransferError.invalid {}
    }


    @MainActor func testBookSyncSplitArchiveOverHTTPRestoresOriginalBytes() async throws {
        try await prepare()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("book-parts-qa-" + UUID().uuidString)
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("restored")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let data = source.appendingPathComponent("content.bin")
        // A block larger than the ZIP compression window exercises the real service
        // boundary without requiring a reader's book. Most runs use two tiny parts.
        let large = ProcessInfo.processInfo.environment["HOSHI_LARGE_BOOK_TEST"] == "1"
        var bytes = Data(count: large ? 1024 * 1024 : 4096)
        bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            if let start = raw.baseAddress { arc4random_buf(start, raw.count) }
        }
        try bytes.write(to: data)
        if large {
            let writer = try FileHandle(forWritingTo: data)
            defer { try? writer.close() }
            try writer.seekToEnd()
            for _ in 1..<901 { try writer.write(contentsOf: bytes) }
        }
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        let codec = HttpSyncPayloadCodec(parts: large ? HttpSyncBookParts() : HttpSyncBookParts(threshold: 2048, partBytes: 3072))
        let id = "test_large_book"
        let uploaded = try await codec.uploadIfChanged(transport: client, syncId: id, bookRoot: source,
                                                        originalName: "Large book", format: .epub)
        XCTAssertTrue(uploaded)
        let keys = HttpSyncPayloadKeys.forFormat(.epub, syncId: id, split: true)
        let verified = try await codec.downloadAndUnpack(transport: client, syncId: id, keys: keys,
                                                         expectedFormat: .epub, targetDir: target)
        XCTAssertTrue(fm.contentsEqual(atPath: data.path, andPath: target.appendingPathComponent("content.bin").path))
        if large { XCTAssertGreaterThan(verified.sizeBytes, 900 * 1024 * 1024) }
        print("Book Sync QA: restored \(verified.sizeBytes)-byte ZIP over HTTP.")
    }

    @MainActor
    func testFreshInstallSyncsEverythingAndroidPublished() async throws {
        try await prepare()
        // Android's hashes, read from the fixture BEFORE syncing: the import path corrects a
        // manifest it disagrees with, so a manifest fetched afterwards would only echo this
        // client's own derivation.
        let androidManga = try fixtureManifest(SyncKeys.payloadManifest(Self.mangaSyncId))
        let androidNovel = try fixtureManifest(SyncKeys.epubManifest(Self.novelSyncId))
        try await clearServerRequests()
        await syncNow(downloadManga: false)
        XCTAssertEqual(Set(try BookStorage.loadAllBooks().compactMap(\.syncId)), [Self.novelSyncId])
        XCTAssertNotNil(HttpSyncCloudBooks.shared.record(syncId: Self.mangaSyncId), "remote manga is listed before downloading")
        let initialRequests = try await serverRequests()
        XCTAssertFalse(initialRequests.contains { $0.method == "GET" && $0.path.hasSuffix("/payload.zip") }, "listing never fetches the manga archive")
        XCTAssertTrue(HttpSyncCloudBooks.shared.requestDownload(syncId: Self.mangaSyncId))
        await syncNow()

        let manifestWrites = try await serverRequests().filter { $0.method == "PUT" && $0.path.hasSuffix(".manifest") }
        XCTAssertEqual(manifestWrites.count, 0, "the first sync must accept Android's manifests as-is: \(manifestWrites)")

        let books = try BookStorage.loadAllBooks()
        XCTAssertEqual(Set(books.compactMap(\.syncId)), [Self.mangaSyncId, Self.novelSyncId])

        let manga = try book(Self.mangaSyncId)
        XCTAssertEqual(manga.metadata.resolvedContentType, .mokuro)
        XCTAssertEqual(ContentType.detect(bookDir: manga.root), .mokuro)
        for page in ["images/0001.jpg", "images/0002.jpg", "images/0003.jpg", FileNames.mokuro] {
            XCTAssertTrue(exists(manga.root, page), "\(page) missing after import")
        }
        XCTAssertEqual(BookStorage.loadBookmark(root: manga.root)?.chapterIndex, 2, "Android's bookmark applied")
        XCTAssertEqual(AiChatHistoryStore.shared.load(folder: manga.root.lastPathComponent).entries.map(\.response), ["Hello"])
        XCTAssertTrue(exists(manga.root, FileNames.pretranslations), "offline bubble translations landed")
        XCTAssertNotNil(manga.metadata.cover, "shelf cover resolved")
        try await assertContentHashMatchesAndroid(root: manga.root, android: androidManga, manifestKey: SyncKeys.payloadManifest(Self.mangaSyncId))

        let novel = try book(Self.novelSyncId)
        XCTAssertEqual(ContentType.detect(bookDir: novel.root), .epub)
        XCTAssertNoThrow(try BookStorage.loadEpub(novel.root), "downloaded EPUB parses")
        XCTAssertEqual(BookStorage.loadBookmark(root: novel.root)?.chapterIndex, 1)
        XCTAssertTrue(exists(novel.root, FileNames.sentenceTranslations), "sentence translations landed")
        XCTAssertGreaterThan(BookStorage.loadBookInfo(root: novel.root)?.characterCount ?? 0, 0, "progress derivable before first open")
        XCTAssertNotNil(novel.metadata.cover)
        try await assertContentHashMatchesAndroid(root: novel.root, android: androidNovel, manifestKey: SyncKeys.epubManifest(Self.novelSyncId))
    }

    @MainActor
    func testResyncTransfersNothingAndLeavesTheServerAlone() async throws {
        try await prepare()
        await syncNow()
        let before = try await etags()
        try await clearServerRequests()

        await syncNow()
        await syncNow()

        let requests = try await serverRequests()
        XCTAssertEqual(requests.filter { $0.method == "GET" && ($0.path.hasSuffix(".zip")) }.count, 0, "no payload re-downloads: \(requests)")
        XCTAssertEqual(requests.filter { $0.method == "PUT" && ($0.path.hasSuffix(".zip") || $0.path.hasSuffix(".manifest")) }.count, 0, "no payload/manifest writes: \(requests)")
        XCTAssertEqual(requests.filter { $0.path == "/v1/kv-multipart/start" }.count, 0)
        let after = try await etags()
        for key in before.keys where key.hasSuffix(".zip") || key.hasSuffix(".manifest") || key.hasSuffix("/metadata") {
            XCTAssertEqual(before[key], after[key], "\(key) rewritten by an unchanged resync")
        }
    }

    /// Android encodes a bookmark differently, so the same position has another ETag on the
    /// server, and that ETag can win the tie-break against this device's copy. The position must
    /// still count as applied: re-applying it rewrote the bookmark and announced a move on every
    /// five-second poll.
    @MainActor
    func testUnrelatedRemoteMetadataForcesAFullPassWithoutReloadingTheShelf() async throws {
        try await prepare()
        await syncNow()
        let transport = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        _ = try await transport.put(key: "tests/unrelated-metadata", contentType: "application/json", body: Data("{}".utf8))
        var reloads = 0
        let observer = NotificationCenter.default.addObserver(forName: .hoshiLibraryChanged, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { reloads += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        await syncNow()
        XCTAssertEqual(reloads, 0, "unchanged full reconciliation does not rebuild the shelf")
    }

    @MainActor
    func testAndroidEncodedBookmarkIsAppliedOnceNotOnEveryPoll() async throws {
        try await prepare()
        await syncNow()
        let transport = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        _ = try await HttpSyncBatchState.shared.syncMaps(transport: transport)
        let roots = try [Self.mangaSyncId, Self.novelSyncId].map { try book($0).root.appendingPathComponent(FileNames.bookmark) }
        func written() throws -> [Date?] { try roots.map { try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate } }
        let before = try written()
        var announced: [String] = []
        let observer = NotificationCenter.default.addObserver(forName: .httpSyncBookmarkApplied, object: nil, queue: nil) { note in
            let id = note.userInfo?["syncId"] as? String ?? "?"
            MainActor.assumeIsolated { announced.append(id) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try await clearServerRequests()
        for _ in 0..<3 { _ = try await HttpSyncBatchState.shared.syncMaps(transport: transport) }

        XCTAssertEqual(announced, [], "an unchanged position was announced as moved")
        XCTAssertEqual(try written(), before, "an unchanged position was rewritten")
        let requests = try await serverRequests()
        XCTAssertEqual(requests.filter { $0.method != "GET" }.map(\.path), [], "an unchanged position was uploaded")
        XCTAssertEqual(BookStorage.loadBookmark(root: try book(Self.mangaSyncId).root)?.chapterIndex, 2, "still at Android's page")
    }

    @MainActor
    func testBookmarkTurnedOnThisDeviceSurvivesAFreshInstall() async throws {
        try await prepare()
        await syncNow()
        let manga = try book(Self.mangaSyncId)
        let before = try await etags()

        // The reader's page-turn path: persist, queue, flush (the reader-close fast path).
        try BookStorage.save(
            Bookmark(chapterIndex: 7, progress: 0, characterCount: 70, lastModified: Date()),
            inside: manga.root, as: FileNames.bookmark
        )
        HttpSyncManager.shared.onPageTurnPersisted(book: manga.metadata)
        await HttpSyncManager.shared.flushBookmarkSync()
        let afterTurn = try await etags()
        XCTAssertNotEqual(before, afterTurn, "the page turn reached the server")

        // A brand-new install (wiped library, wiped sync state) gets the position back.
        try wipeLocalInstall()
        await syncNow()
        XCTAssertEqual(BookStorage.loadBookmark(root: try book(Self.mangaSyncId).root)?.chapterIndex, 7)
    }

    @MainActor
    func testCorruptManifestContentHashIsRepairedAndNeverBlocksTheImport() async throws {
        try await prepare()
        // The 0.11.3 incident, from the receiving side.
        let key = SyncKeys.payloadManifest(Self.mangaSyncId)
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        let good = try await manifest(key)
        let poisoned = HttpSyncPayloadManifest(
            sha256: good.sha256, sizeBytes: good.sizeBytes, originalName: good.originalName,
            format: good.format, contentSha256: "sha256:" + String(repeating: "0", count: 64)
        )
        _ = try await client.put(key: key, contentType: "application/json; charset=utf-8", body: try JSONEncoder().encode(poisoned))

        await syncNow()

        XCTAssertEqual(Set(try BookStorage.loadAllBooks().compactMap(\.syncId)), [Self.mangaSyncId, Self.novelSyncId], "the import still succeeds")
        let repaired = try await manifest(key)
        XCTAssertEqual(repaired.contentSha256, good.contentSha256, "the manifest is corrected on the server")
        XCTAssertEqual(repaired.sha256, good.sha256, "the archive itself is untouched")
        XCTAssertEqual(HttpSyncPayloadCodec().cachedPayloadSha(bookRoot: try book(Self.mangaSyncId).root), good.contentSha256)
    }

    @MainActor
    func testDeletedOnAnotherDeviceDisappearsHere() async throws {
        try await prepare()
        await syncNow()
        XCTAssertNotNil(try? book(Self.mangaSyncId))

        // Another device's tombstone, in the exact shape the Android client publishes.
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        let metadataKey = SyncKeys.metadata(Self.mangaSyncId)
        guard let fetched = try await client.get(key: metadataKey) else { return XCTFail("metadata missing") }
        var blob = try JSONDecoder().decode(HttpSyncMetadataBlob.self, from: fetched.body)
        blob.deletedAt = rfc3339Now()
        blob.rev = (blob.rev ?? 0) + 1
        _ = try await client.put(key: metadataKey, contentType: "application/json; charset=utf-8", body: try JSONEncoder().encode(blob))

        await syncNow()
        XCTAssertNil(try BookStorage.loadAllBooks().first { $0.syncId == Self.mangaSyncId }, "tombstone applied")
        XCTAssertNotNil(try? book(Self.novelSyncId), "the other book is untouched")
    }

    // MARK: - Local install

    @MainActor
    func testCorruptStatisticsDoNotBlockBookmarkOrSettingsSync() async throws {
        try await prepare()
        await syncNow()
        let manga = try book(Self.mangaSyncId), novel = try book(Self.novelSyncId)
        var row = Statistics.empty(title: "Fixture", day: "2026-09-25", device: .current)
        row.add(seconds: 60, count: 10, stamp: 1)
        try ReadingStatisticsStore.save([row], root: manga.root, scheduleSync: false)
        try ReadingStatisticsStore.save([row], root: novel.root, scheduleSync: false)
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        _ = try await client.put(key: "books/\(Self.mangaSyncId)/statistics", contentType: "application/json", body: Data("{".utf8))
        try BookStorage.save(Bookmark(chapterIndex: 1, progress: 0.9, characterCount: 1234, lastModified: Date()), inside: novel.root, as: FileNames.bookmark)
        let settings = StatisticsSettingsSyncProbe()
        // Use the app's coordinator so automatic bookmark work joins this same reconcile.
        let manager = HttpSyncManager.shared
        let previousSettings = manager.aiSettings
        manager.aiSettings = settings
        defer { manager.aiSettings = previousSettings }
        try await clearServerRequests()
        await syncIncludingActivity()
        XCTAssertTrue(manager.lastErrors.contains { $0.contains(Self.mangaSyncId) })
        XCTAssertGreaterThan(settings.reads, 0, "translation settings still reach their independent sync phase")
        let requests = try await serverRequests()
        XCTAssertTrue(requests.contains { $0.method == "PUT" && $0.path.contains(httpSyncBookmarksMapPrefix) }, "the changed bookmark still uploads")
        XCTAssertTrue(requests.contains { $0.method == "PUT" && $0.path.hasSuffix("books/\(Self.novelSyncId)/statistics") }, "the other book's statistics still upload")
        XCTAssertFalse(requests.contains { $0.method == "PUT" && $0.path.hasSuffix(httpSyncBooksMapKey) }, "a failed statistics exchange must not acknowledge convergence")
    }

    @MainActor
    func testOversizedLegacyMergeKeepsServerHistoryAndStillRepairsMapsAndMangaText() async throws {
        try await prepare()
        await syncNow()
        let id = Self.mangaSyncId, manga = try book(id)
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        let readingKey = BookSyncStatistics.legacyKey(id, manga: false)
        let textKey = BookSyncStatistics.legacyKey(id, manga: true)
        // Both inputs fit. The combined history alone exceeds the wire limit.
        let padding = String(repeating: "x", count: BookSyncStatistics.rowsLimit / 2)
        let local = Statistics.empty(title: padding, day: "2026-09-01", device: .init(id: "one", name: "One"))
        let remote = Statistics.empty(title: padding, day: "2026-09-02", device: .init(id: "two", name: "Two"))
        try ReadingStatisticsStore.save([local], root: manga.root, scheduleSync: false)
        let original = try JSONEncoder().encode(ReadingStatisticsBlob(syncId: id, entries: [remote]))
        _ = try await client.put(key: readingKey, contentType: "application/json", body: original)
        let text = MangaTextStatistic(dateKey: "2026-09-02", charactersRead: 30, lastModified: 1, deviceId: "two")
        _ = try await client.put(key: textKey, contentType: "application/json", body: JSONEncoder().encode(MangaStatisticsBlob(syncId: id, entries: [text])))
        try await client.delete(key: httpSyncBooksMapKey)
        // An interrupted download from two weeks ago, which a working sync removes.
        let expired = try BookStorage.getBooksDirectory().appendingPathComponent(".http-sync-downloads/" + String(repeating: "a", count: 64))
        try FileManager.default.createDirectory(at: expired, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * HttpSyncDownloadCache.retention)], ofItemAtPath: expired.path)
        await syncIncludingActivity()
        XCTAssertTrue(HttpSyncManager.shared.lastErrors.contains { $0.contains("size limit") })
        XCTAssertTrue(HttpSyncManager.shared.lastError?.contains("size limit") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path), "one oversized history must not stop the cleanup after every sync")
        let serverReading = try await client.get(key: readingKey)
        XCTAssertEqual(serverReading?.body, original)
        XCTAssertEqual(Set(try ReadingStatisticsStore.strictReading(root: manga.root).compactMap(\.deviceId)), ["one", "two"])
        XCTAssertTrue(try ReadingStatisticsStore.strictText(root: manga.root).contains(text))
        let restored = try await client.get(key: httpSyncBooksMapKey)
        let books = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(restored).body)
        XCTAssertNotNil(books[Self.novelSyncId])
    }

    @MainActor
    func testUnchangedBookMapRecoversMissingReadingAndMangaHistoryWithoutPayloadDownloads() async throws {
        try await prepare()
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        let readingKey = "books/\(Self.mangaSyncId)/statistics"
        let textKey = "books/\(Self.mangaSyncId)/manga_statistics"
        var reading = Statistics.empty(title: Self.mangaTitle, day: "2026-10-01", device: ReadingDevice(id: "phone", name: "Phone"))
        reading.add(seconds: 900, count: 3, stamp: 1)
        reading.readingTimeByHour = ["2026-10-01T01:00": 900]
        let text = MangaTextStatistic(dateKey: "2026-10-01", charactersRead: 120, lastModified: 1, deviceId: "phone", deviceName: "Phone")
        _ = try await client.put(key: readingKey, contentType: "application/json", body: JSONEncoder().encode(ReadingStatisticsBlob(syncId: Self.mangaSyncId, entries: [reading])))
        _ = try await client.put(key: textKey, contentType: "application/json", body: JSONEncoder().encode(MangaStatisticsBlob(syncId: Self.mangaSyncId, entries: [text])))
        await syncNow()
        await syncNow()
        let manga = try book(Self.mangaSyncId)
        XCTAssertEqual(ReadingStatisticsStore.reading(root: manga.root), [reading])
        XCTAssertEqual(ReadingStatisticsStore.text(root: manga.root), [text])

        // Keep the installed book, migration marker and acknowledged map cache. Test both a
        // lost history file and the broken-tablet case where its per-book sync state is gone too.
        for loseSyncState in [false, true] {
            for name in [FileNames.statistics, FileNames.mangaStatistics] {
                try FileManager.default.removeItem(at: manga.root.appendingPathComponent(name))
            }
            if loseSyncState {
                try FileManager.default.removeItem(at: manga.root.appendingPathComponent(HttpReadingStatisticsSync.stateFile))
            }
            try await clearServerRequests()
            await syncNow()
            XCTAssertEqual(ReadingStatisticsStore.reading(root: manga.root), [reading])
            XCTAssertEqual(ReadingStatisticsStore.text(root: manga.root), [text])
            let history = ReadingDay.days(reading: [reading], resetHour: 3)
            let now = ReadingDay.parse("2026-10-01")!.addingTimeInterval(3600)
            XCTAssertEqual(StatisticsMath.streak(history, goalMinutes: 10, now: now, resetHour: 3).current, 1)
            // Podcast account checks can run alongside book sync.
            let requests = try await serverRequests().filter { $0.path.hasPrefix("/v1/kv") }
            XCTAssertEqual(requests.count, 3, "one metadata check and the two missing histories: \(requests)")
            XCTAssertEqual(requests.filter { $0.method == "GET" && ($0.path.hasSuffix(readingKey) || $0.path.hasSuffix(textKey)) }.count, 2)
            XCTAssertFalse(requests.contains { $0.path.hasSuffix(".zip") || $0.path.hasSuffix(".manifest") })

            try await clearServerRequests()
            await syncNow()
            let unchanged = try await serverRequests().filter { $0.path.hasPrefix("/v1/kv") }
            XCTAssertEqual(unchanged.count, 1, "converged histories add no per-book requests: \(unchanged)")
            XCTAssertEqual(unchanged.first?.method, "GET")
            XCTAssertFalse(unchanged.contains { $0.path.hasPrefix("/v1/kv/") })
        }
    }


    @MainActor func testValidMapsIgnoreCorruptObsoleteLegacyBookmarksDuringMetadataSync() async throws {
        try await prepare(); await syncNow()
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        let key = SyncKeys.bookmark(Self.novelSyncId)
        _ = try await client.put(key: key, contentType: "application/json", body: Data("broken obsolete bookmark".utf8))
        let metadataKey = SyncKeys.metadata(Self.novelSyncId)
        let fetched = try await client.get(key: metadataKey)!
        var metadata = try JSONDecoder().decode(HttpSyncMetadataBlob.self, from: fetched.body)
        metadata.shelfName = "Metadata change"; metadata.shelfUpdatedAt = "2099-01-01T00:00:00Z"
        _ = try await client.put(key: metadataKey, contentType: "application/json", body: JSONEncoder().encode(metadata))
        try await clearServerRequests(); await syncNow()
        XCTAssertTrue(HttpSyncManager.shared.lastErrors.isEmpty, "\(HttpSyncManager.shared.lastErrors)")
        let requests = try await serverRequests()
        XCTAssertFalse(requests.contains { $0.path.hasSuffix(key) && $0.method == "GET" }, "maps replace per-book bookmark exchange after bootstrap")
    }


    @MainActor func testAndroidUsageKeysSyncWithoutPayloadReconcile() async throws {
        try await prepare(); await syncNow()
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/usage/android-day.ndjson.gz")
        let key = HttpUsageLane.prefix + "android/2026-10-04" + HttpUsageLane.suffix
        _ = try await client.put(key: key, contentType: "application/gzip", body: Data(contentsOf: fixture))
        try await clearServerRequests(); await syncNow()
        XCTAssertTrue(HttpSyncManager.shared.lastErrors.isEmpty, "\(HttpSyncManager.shared.lastErrors)")
        let snapshot = await UsageLog.shared.read(now: Date(timeIntervalSince1970: 1791043200),
            peerScope: HttpSyncBatchState.scope(HttpSyncSettingsStore.shared.currentConfig()))
        XCTAssertEqual(snapshot.events.filter { $0.at == 1791043200000 && $0.term == "猫" }.count, 1)
        let requests = try await serverRequests()
        XCTAssertTrue(requests.contains { $0.method == "GET" && $0.path.hasSuffix(key) })
        XCTAssertFalse(requests.contains { $0.path.hasSuffix(".zip") || $0.path.hasSuffix("/metadata") })
        try await clearServerRequests(); await syncNow()
        let unchanged = try await serverRequests()
        XCTAssertFalse(unchanged.contains { $0.path.hasSuffix(key) })
    }

    /// On a new phone another device's activity is one request per day, so the shelf comes first.
    @MainActor func testANewPhoneGetsItsBooksBeforeOtherDevicesActivityLogs() async throws {
        try await prepare()
        let (device, keys) = try await publishActivity(days: 8)
        var logsWhenShown: Int?
        let observer = NotificationCenter.default.addObserver(forName: .hoshiLibraryChanged, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { logsWhenShown = UsageLog.shared.storedDays(of: device) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try await clearServerRequests()
        await syncNow(downloadManga: false)
        XCTAssertNoThrow(try book(Self.novelSyncId))
        XCTAssertEqual(logsWhenShown, 0, "the last shelf reload of this sync does not wait for a log")
        let gets = try await serverRequests().filter { $0.method == "GET" }.map(\.path)
        let usage = gets.indices.filter { index in keys.contains { gets[index].hasSuffix($0) } }
        XCTAssertEqual(usage.count, keys.count, "the same sync still reads every log")
        let lastBook = try XCTUnwrap(gets.lastIndex { $0.contains("/v1/kv/books/") })
        XCTAssertGreaterThan(try XCTUnwrap(usage.first), lastBook)
        let snapshot = await UsageLog.shared.read(now: Self.activityStart.addingTimeInterval(9 * 86400),
            peerScope: HttpSyncBatchState.scope(HttpSyncSettingsStore.shared.currentConfig()))
        XCTAssertEqual(snapshot.events.filter { $0.term == device }.count, keys.count)
        XCTAssertFalse(HttpSyncManager.shared.isSyncing)
        XCTAssertNil(HttpSyncManager.shared.progress)
    }

    @MainActor func testCancellingTheActivityExchangeKeepsAFinishedSync() async throws {
        try await prepare()
        let (device, keys) = try await publishActivity(days: 20)
        let manager = HttpSyncManager.shared
        await manager.syncNow()
        XCTAssertFalse(manager.isSyncing, "Sync now is available again")
        let exchange = try XCTUnwrap(manager.usageTask)
        XCTAssertLessThan(UsageLog.shared.storedDays(of: device), keys.count)
        while manager.progress == nil, manager.usageTask != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(manager.progress, "Settings shows the exchange")
        let status = try XCTUnwrap(manager.lastStatus)
        manager.cancelSync()
        XCTAssertNil(manager.progress)
        await exchange.value
        XCTAssertNil(manager.usageTask)
        XCTAssertEqual(manager.lastStatus, status, "the library was finished")
        XCTAssertEqual(manager.lastErrors, [])
        XCTAssertNil(manager.fullRetryAfter, "automatic syncs go on")
        XCTAssertLessThan(UsageLog.shared.storedDays(of: device), keys.count)

        // Stopping the library itself still says so.
        let library = Task { await manager.syncNow() }
        while !manager.isSyncing { try await Task.sleep(for: .milliseconds(1)) }
        manager.cancelSync()
        await library.value
        XCTAssertTrue(manager.lastStatus?.hasPrefix("Sync cancelled") == true)
        XCTAssertNotNil(manager.fullRetryAfter)

        await syncNow(downloadManga: false)
        XCTAssertEqual(UsageLog.shared.storedDays(of: device), keys.count, "the next sync reads the rest")
    }

    @MainActor func testASyncThatLostItsConnectionReadsNoActivityButOneBrokenBookDoesNotStopIt() async throws {
        for lost in [true, false] {
            try await prepare()
            let (_, keys) = try await publishActivity(days: 3)
            let fault: [String: Any] = lost
                ? ["pathPrefix": "/v1/kv/books/", "count": 1000, "disconnectAfter": 0]
                : ["pathPrefix": "/v1/kv/books/\(Self.novelSyncId)/metadata", "method": "GET", "status": 500]
            _ = try await hitTestRoute("POST", lost ? "/_test/download_next" : "/_test/fail_next", body: JSONSerialization.data(withJSONObject: fault))
            try await clearServerRequests()
            await syncIncludingActivity()
            XCTAssertFalse(HttpSyncManager.shared.lastErrors.isEmpty)
            let read = try await serverRequests().filter { request in request.method == "GET" && keys.contains { request.path.hasSuffix($0) } }
            XCTAssertEqual(read.count, lost ? 0 : keys.count, "connection lost: \(lost)")
        }
        try await resetServerToCorpus() // drops the armed faults
    }

    @MainActor func testATappedMangaIsMarkedFailedWithoutWaitingForActivity() async throws {
        try await prepare()
        let (device, keys) = try await publishActivity(days: 40)
        let manager = HttpSyncManager.shared, catalogue = HttpSyncCloudBooks.shared
        await manager.syncNow()
        XCTAssertEqual(catalogue.downloadState(syncId: Self.mangaSyncId), .available)
        // While the logs are read, the sync for the tapped manga cannot read the changed book map.
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        let map = try await client.get(key: httpSyncBooksMapKey)
        _ = try await client.put(key: httpSyncBooksMapKey, contentType: "application/json", body: XCTUnwrap(map).body + Data(" ".utf8))
        let fault: [String: Any] = ["pathPrefix": "/v1/kv/" + httpSyncBooksMapKey, "method": "GET", "status": 500]
        _ = try await hitTestRoute("POST", "/_test/fail_next", body: JSONSerialization.data(withJSONObject: fault))
        manager.requestCloudBookDownload(syncId: Self.mangaSyncId)
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        while catalogue.downloadState(syncId: Self.mangaSyncId) == .queued, ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard case .failed = catalogue.downloadState(syncId: Self.mangaSyncId) else { return XCTFail("\(catalogue.downloadState(syncId: Self.mangaSyncId))") }
        XCTAssertLessThan(UsageLog.shared.storedDays(of: device), keys.count, "the exchange still runs")
        await manager.usageTask?.value
        XCTAssertEqual(UsageLog.shared.storedDays(of: device), keys.count)
    }

    @MainActor func testStatisticsShowsALogThatTheExchangeAfterASyncCouldNotRead() async throws {
        try await prepare()
        let (_, keys) = try await publishActivity(days: 1)
        let key = try XCTUnwrap(keys.first), client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        let fetched = try await client.get(key: key)
        _ = try await client.put(key: key, contentType: "application/gzip", body: Data("bad gzip".utf8))
        await syncIncludingActivity()
        XCTAssertTrue(HttpStatisticsLane.shared.problem?.contains(key) == true, HttpStatisticsLane.shared.problem ?? "no notice")
        _ = try await client.put(key: key, contentType: "application/gzip", body: XCTUnwrap(fetched).body)
        await syncNow(downloadManga: false)
        XCTAssertNil(HttpStatisticsLane.shared.problem)
    }

    @MainActor func testUnreadableReadingDataCannotBlockATappedCloudManga() async throws {
        try await prepare()
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        let chats = try await client.list(prefix: "books/\(Self.mangaSyncId)/chat/", since: nil, cursor: nil, limit: nil)
        let chatKey = try XCTUnwrap(chats.keys.first?.key)
        let fetched = try await client.get(key: chatKey)
        let original = try XCTUnwrap(fetched).body
        _ = try await client.put(key: chatKey, contentType: "application/json", body: Data("broken chat".utf8))
        await syncNow(downloadManga: false)
        let catalogue = HttpSyncCloudBooks.shared
        XCTAssertTrue(catalogue.requestDownload(syncId: Self.mangaSyncId))
        await syncIncludingActivity()

        // As on Android, only the archive itself can fail a download; its chat is reported.
        XCTAssertTrue(HttpSyncManager.shared.lastErrors.contains { $0.contains(chatKey) }, "\(HttpSyncManager.shared.lastErrors)")
        XCTAssertNil(catalogue.record(syncId: Self.mangaSyncId), "the installed manga leaves the catalogue")
        XCTAssertFalse(catalogue.hiddenInstalledSyncIds.contains(Self.mangaSyncId))
        let manga = try book(Self.mangaSyncId)
        XCTAssertTrue(exists(manga.root, FileNames.mokuro))

        // The repaired chat then reaches the installed copy.
        _ = try await client.put(key: chatKey, contentType: "application/json", body: original)
        await syncNow()
        XCTAssertEqual(AiChatHistoryStore.shared.load(folder: manga.root.lastPathComponent).entries.map(\.response), ["Hello"])
    }

    @MainActor func testAnInstalledMangaLeftWaitingIsShownByTheNextOrdinarySync() async throws {
        try await prepare()
        await syncNow()
        let catalogue = HttpSyncCloudBooks.shared
        XCTAssertNil(catalogue.record(syncId: Self.mangaSyncId))
        // A pass stopped during "Finishing sync…" leaves the installed manga waiting without a request.
        catalogue.recordListed(syncId: Self.mangaSyncId, manifest: try fixtureManifest(SyncKeys.payloadManifest(Self.mangaSyncId)), shelfName: nil)
        catalogue.markAwaitingBookmarkMap(syncId: Self.mangaSyncId)
        XCTAssertTrue(catalogue.hiddenInstalledSyncIds.contains(Self.mangaSyncId))
        XCTAssertFalse(catalogue.hasRequestedDownloads)

        try await clearServerRequests()
        await syncIncludingActivity()
        XCTAssertEqual(HttpSyncManager.shared.lastErrors, [])
        XCTAssertNil(catalogue.record(syncId: Self.mangaSyncId))
        XCTAssertFalse(catalogue.hiddenInstalledSyncIds.contains(Self.mangaSyncId))
        let requests = try await serverRequests()
        XCTAssertFalse(requests.contains { $0.path.hasSuffix(".zip") }, "showing it transfers no archive")
    }

    /// Two tapped manga, as on a device: one sync works through the queue in tap order, each
    /// manga moving onto the shelf as soon as its own download finishes while the next still
    /// waits, without listing the library again per manga. Neither is ever missing from both Not
    /// downloaded and the shelf; the shelf model reloads only when the app announces a library
    /// change, exactly as `BookshelfView` does.
    @MainActor func testOneSyncDownloadsTappedMangaInTapOrderShowingEachAsItFinishes() async throws {
        try await prepare()
        let second = "integration_manga_two"
        try await publishCopyOfFixtureManga(as: second, title: "Integration Manga Two")
        try await publishCopyOfFixtureManga(as: "integration_manga_three", title: "Integration Manga Three")
        await syncNow(downloadManga: false)
        let catalogue = HttpSyncCloudBooks.shared
        // Tapped in reverse sync-ID order: the queue must follow the taps, not the listing.
        let ids = [second, Self.mangaSyncId]
        for id in ids { XCTAssertEqual(catalogue.downloadState(syncId: id), .available, id) }
        // What one sync costs the rest of the library: a single tapped manga.
        let novelMetadata = "/v1/kv/books/\(Self.novelSyncId)/metadata"
        XCTAssertTrue(catalogue.requestDownload(syncId: "integration_manga_three"))
        try await clearServerRequests()
        await syncIncludingActivity()
        XCTAssertNil(catalogue.record(syncId: "integration_manga_three"), "a single tap downloads and shows its manga")
        let oneSyncReads = try await serverRequests().filter { $0.method == "GET" && $0.path == novelMetadata }.count
        XCTAssertGreaterThan(oneSyncReads, 0)

        let shelf = BookshelfViewModel()
        shelf.loadBooks()
        func shelved(_ id: String) -> Bool { shelf.books.contains { $0.syncId == id } }
        var timeline: [[String: String]] = []
        let snapshot: @MainActor @Sendable () -> [String: String] = {
            Dictionary(uniqueKeysWithValues: ids.map { id in (id, shelved(id) ? "shelf" : "\(catalogue.downloadState(syncId: id))") })
        }
        let observer = NotificationCenter.default.addObserver(forName: .hoshiLibraryChanged, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { shelf.loadBooks(); timeline.append(snapshot()) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        var missing: [String] = [], samples = 0
        let sampler = Task { @MainActor in
            while !Task.isCancelled {
                samples += 1
                for id in ids where catalogue.record(syncId: id) == nil && !shelved(id) { missing.append(id) }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }

        for id in ids {
            XCTAssertTrue(catalogue.requestDownload(syncId: id))
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(ids.allSatisfy { catalogue.downloadState(syncId: $0) == .queued }, "both show progress at once")
        try await clearServerRequests()
        await syncIncludingActivity()
        sampler.cancel()

        XCTAssertTrue(ids.allSatisfy(shelved), "one sync downloads the whole queue: \(timeline)")
        XCTAssertTrue(ids.allSatisfy { catalogue.record(syncId: $0) == nil })
        XCTAssertEqual(missing, [], "a manga vanished between Not downloaded and the shelf")
        XCTAssertGreaterThan(samples, 3)
        let firstShown = try XCTUnwrap(timeline.first { $0.values.contains("shelf") }, "\(timeline)")
        XCTAssertEqual(firstShown, [second: "shelf", Self.mangaSyncId: "queued"], "the first tap appears while the next waits: \(timeline)")
        let queueReads = try await serverRequests().filter { $0.method == "GET" && $0.path == novelMetadata }.count
        XCTAssertEqual(queueReads, oneSyncReads, "a queue of two costs the library one sync, not one per manga")
        XCTAssertEqual(HttpSyncManager.shared.lastErrors, [])
        XCTAssertEqual(BookStorage.loadBookmark(root: try book(Self.mangaSyncId).root)?.chapterIndex, 2, "opens at Android's page")
        XCTAssertEqual(try book(second).metadata.title, "Integration Manga Two")
    }

    /// The five-second foreground poll runs while someone scrolls the shelf. With a large, already
    /// synchronized library it must never hold the main thread long enough to drop a frame; a
    /// main-actor heartbeat measures the longest uninterrupted main-thread work across several
    /// real polls, including the first. A poll that finds nothing new must not rewrite any file.
    @MainActor func testForegroundPollNeverStallsTheMainThreadWithALargeLibrary() async throws {
        try await prepare()
        await syncNow()
        let manga = try book(Self.mangaSyncId)
        let books = try BookStorage.getBooksDirectory()
        // Weeks of reading on this device and another per book, as a real library has.
        let device = ReadingDevice.current, days = DateFormatter()
        days.locale = Locale(identifier: "en_US_POSIX"); days.dateFormat = "yyyy-MM-dd"
        for index in 0..<80 {
            let id = "large_library_\(index)", title = "Large Library \(index)"
            let folder = books.appendingPathComponent(id, isDirectory: true)
            try FileManager.default.copyItem(at: manga.root, to: folder)
            let metadata = BookMetadata(id: UUID(), title: title, cover: nil, folder: id, lastAccess: Date(),
                                        contentType: .mokuro, importedAt: manga.metadata.importedAt, syncId: id)
            try BookStorage.save(metadata, inside: folder, as: FileNames.metadata)
            let history = (0..<30).map { day in
                Statistics(title: title, dateKey: days.string(from: Date().addingTimeInterval(Double(-day - index % 7) * 86_400)),
                           charactersRead: 900 + day, readingTime: 600, minReadingSpeed: 0, altMinReadingSpeed: 0, lastReadingSpeed: 0,
                           maxReadingSpeed: 0, lastStatisticModified: 1_700_000_000_000 + day,
                           deviceId: day % 3 == 0 ? "other-device" : device.id, deviceName: day % 3 == 0 ? "Other" : device.name,
                           mangaPageSeconds: [12: 3, 20: 2])
            }
            try BookStorage.save(history, inside: folder, as: FileNames.statistics)
        }
        // Publish the library, then confirm a pass finds nothing left to do: the steady state.
        await syncNow(downloadManga: false)
        await syncNow(downloadManga: false)
        // Three devices with three years of monthly shards exercise the listing work done on
        // EVERY poll, even when none of the shard bodies changed. Accept them before measuring
        // idle polls so this also distinguishes listing cost from first-time HTTP downloads.
        let remote = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        for deviceIndex in 0..<3 {
            for index in 0..<36 {
                let month = String(format: "%04d-%02d", 2023 + index / 12, 1 + index % 12)
                let shard = HttpStatisticsShard(deviceId: "scroll-device-\(deviceIndex)", month: month, books: [:])
                _ = try await remote.put(key: "\(HttpStatisticsLane.prefix)\(shard.deviceId)/\(month).json",
                    contentType: "application/json", body: JSONEncoder().encode(shard))
            }
        }
        // Every statistics pass also walks the usage logs. Three other devices each publish a
        // month of day files and a year of compacted months, and this device has a month of
        // its own days: late in a month, that is what a reader with a few devices really has.
        let usageLog = UsageLog.shared
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(secondsFromGMT: 0)!
        func usageLines(_ instants: [Date]) -> Data {
            Data(instants.map { #"{"at":\#(Int64($0.timeIntervalSince1970 * 1000)),"utcOffset":"Z","type":"page-turned"}"# + "\n" }.joined().utf8)
        }
        let usageInstants = (1...30).map { Date().addingTimeInterval(Double(-$0) * 86_400) }
        let usageDays = usageInstants.map { ReadingDay.key($0, calendar: utc) }
        let usagePeers = (0..<3).map { "usage-device-\($0)" }
        try FileManager.default.createDirectory(at: usageLog.directory, withIntermediateDirectories: true)
        // The host's own log is left as it was: a day it already has is neither replaced nor removed.
        var seededDays: [URL] = []
        defer {
            for file in seededDays { try? FileManager.default.removeItem(at: file) }
            for peer in usagePeers { try? FileManager.default.removeItem(at: usageLog.directory.appendingPathComponent("devices").appendingPathComponent(peer)) }
        }
        for (day, instant) in zip(usageDays, usageInstants) {
            let file = usageLog.directory.appendingPathComponent(day + ".ndjson")
            guard !FileManager.default.fileExists(atPath: file.path) else { continue }
            try usageLines([instant]).write(to: file)
            seededDays.append(file)
        }
        var usageMonthDays: [String] = []
        for peer in usagePeers {
            for (day, instant) in zip(usageDays, usageInstants) {
                _ = try await remote.put(key: HttpUsageLane.prefix + peer + "/" + day + HttpUsageLane.suffix,
                    contentType: "application/gzip", body: UsageGzip.compress(usageLines([instant])))
            }
            for month in 1...12 {
                let instants = try (1...28).map { try XCTUnwrap(utc.date(from: DateComponents(year: 2024, month: month, day: $0, hour: 12))) }
                usageMonthDays = instants.map { ReadingDay.key($0, calendar: utc) }
                _ = try await remote.put(key: HttpUsageLane.prefix + peer + "/" + String(format: "2024-%02d", month) + HttpUsageLane.suffix,
                    contentType: "application/gzip", body: UsageGzip.compress(usageLines(instants)))
            }
        }
        await HttpStatisticsLane.shared.refresh(flush: false)
        XCTAssertNil(HttpStatisticsLane.shared.problem)
        for peer in usagePeers {
            XCTAssertTrue(usageLog.hasDeviceDays(usageDays + usageMonthDays, device: peer), "the usage lane must have received \(peer)'s days and months")
        }
        // The shelf draws and makes covers for the 80 books the first pass imported; that one-time
        // work after an import is not what this test measures.
        let settling = await mainThreadStalls { try? await Task.sleep(for: .seconds(3)) }

        let support = try BookStorage.getAppDirectory()
        func modificationTimes() -> [String: Date] {
            var times: [String: Date] = [:]
            let files = FileManager.default.enumerator(at: support, includingPropertiesForKeys: [.contentModificationDateKey])
            while let file = files?.nextObject() as? URL {
                times[file.path] = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
            return times
        }
        func ms(_ nanoseconds: UInt64) -> String { String(format: "%.2f ms", Double(nanoseconds) / 1e6) }

        try await clearServerRequests()
        let first = await mainThreadStalls { HttpSyncManager.shared.resumePolling(); try? await Task.sleep(for: .seconds(3)) }
        try await clearServerRequests()
        let filesBefore = modificationTimes()
        let steady = await mainThreadStalls { try? await Task.sleep(for: .seconds(11)) }
        HttpSyncManager.shared.suspendPolling()
        let filesAfter = modificationTimes()
        let requests = try await serverRequests()
        // The statistics pass runs every 30 s while reading and once a minute from the poll.
        let statistics = await mainThreadStalls { await HttpStatisticsLane.shared.refresh(flush: false) }
        // While reading, the reader's saves change one book's history; only that book is read again.
        let reading = books.appendingPathComponent("large_library_7").appendingPathComponent(FileNames.statistics)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: reading.path)
        let readingPass = await mainThreadStalls { await HttpStatisticsLane.shared.refresh(flush: false) }
        // Making the covers after a big sync writes every book's metadata, so every book is checked.
        for index in 0..<80 {
            let metadata = books.appendingPathComponent("large_library_\(index)").appendingPathComponent(FileNames.metadata)
            try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: metadata.path)
        }
        let wholeLibrary = await mainThreadStalls { await HttpStatisticsLane.shared.refresh(flush: false) }

        let listings = requests.filter { $0.method == "GET" && $0.path.hasPrefix("/v1/kv?") }.count
        print("after importing 80 books: longest main-thread work \(ms(settling.cpu))")
        print("foreground poll: longest main-thread work \(ms(first.cpu)) on the first poll, \(ms(steady.cpu)) over \(listings) more polls, \(ms(statistics.cpu)) in a statistics pass, \(ms(readingPass.cpu)) in one after a book's reading was saved, \(ms(wholeLibrary.cpu)) in one after every book's metadata was; longest heartbeat gaps \(Int(first.wall * 1000)), \(Int(steady.wall * 1000)), \(Int(statistics.wall * 1000)), \(Int(readingPass.wall * 1000)) ms")
        XCTAssertGreaterThanOrEqual(listings, 2, "the poll ran repeatedly")
        XCTAssertEqual(requests.filter { $0.method != "GET" }.map { "\($0.method) \($0.path)" }, [], "a poll that found nothing new uploaded")
        let rewritten = filesAfter.filter { path, date in filesBefore[path] != date }.keys.map { $0.replacingOccurrences(of: support.path, with: "") }.sorted()
        XCTAssertEqual(rewritten, [], "a poll that found nothing new rewrote files")
        // A frame is 8.3 ms at 120 Hz; a poll must leave nearly all of it to scrolling.
        for (name, stall) in [("the first poll", first), ("a later poll", steady), ("a statistics pass", statistics), ("a statistics pass while reading", readingPass), ("a statistics pass over every book", wholeLibrary)] {
            XCTAssertLessThan(stall.cpu, 4_000_000, "\(name) ran \(ms(stall.cpu)) on the main thread without a break")
            // Blocking waits (synchronous IPC or IO) use no CPU but still hold the main thread.
            XCTAssertLessThan(stall.wall, 0.1, "\(name) held the main thread for \(Int(stall.wall * 1000)) ms")
        }

        // Render the production shelf and actually animate its UIKit scroll view while the real
        // five-second timer runs. An idle heartbeat alone cannot catch redraw or layout stalls.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let config = UserConfig()
        let host = UIHostingController(rootView: AnyView(BookshelfView(pendingImportURLs: .constant([]),
            pendingLookup: .constant(nil),
            pendingTab: .constant(nil), pendingTutorialBook: .constant(nil)).environment(config)))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            HttpSyncManager.shared.suspendPolling()
            host.rootView = AnyView(EmptyView())
            window.isHidden = true
            previousWindow?.makeKeyAndVisible()
        }
        try await Task.sleep(for: .seconds(3))
        try await clearServerRequests()
        HttpSyncManager.shared.resumePolling()
        let shelfFrames = try await animateActualScroll(in: host.view, seconds: 16)
        HttpSyncManager.shared.suspendPolling()
        let scrollingRequests = try await serverRequests()
        let scrollingPolls = scrollingRequests.filter { $0.method == "GET" && $0.path.hasPrefix("/v1/kv?") }.count
        XCTAssertGreaterThanOrEqual(scrollingPolls, 3, "real polls must overlap rendered shelf scrolling")
        let idleWrites = scrollingRequests.filter { $0.method != "GET" }
        XCTAssertTrue(idleWrites.isEmpty, "idle scrolling polls must not upload: \(idleWrites)")
        print("rendered shelf scrolling: \(scrollingPolls) real polls, \(shelfFrames.frames) display callbacks, \(Int(shelfFrames.distance)) points travelled, longest display gap \(Int(shelfFrames.gap * 1000)) ms")

        // A peer may publish a substantial causal journal between polls. Exercise the changed
        // position lane through that same real timer while the production shelf keeps moving.
        let positionTime = Date().timeIntervalSinceReferenceDate + 60
        let seen = Dictionary(uniqueKeysWithValues: (0..<128).map { ("peer-\($0)", Int64(1)) })
        let events = (1...512).map { sequence in
            ReadingPositionEvent(id: "scroll-event-\(sequence)", deviceId: "scroll-position", deviceName: "Scroll peer",
                originId: "scroll-origin", sequence: Int64(sequence), sessionId: "scroll-session", action: "pageTurn",
                from: nil, position: ReadingPosition(chapterIndex: 1, progress: 0.5, characterCount: sequence),
                occurredAt: positionTime + Double(sequence) / 1000, compatibilityAt: positionTime + Double(sequence) / 1000,
                basedOn: sequence == 1 ? nil : "scroll-event-\(sequence - 1)", seen: seen, missingTimestamp: false, bookId: "large_library_7")
        }
        let journal = ReadingPositionJournal(bookId: "large_library_7", deviceId: "scroll-position", events: events, heads: [try XCTUnwrap(events.last)])
        let positionBody = try JSONEncoder().encode(journal)
        XCTAssertLessThan(positionBody.count, 2 * 1024 * 1024)
        let positionKey = ReadingPositionProtocol.prefix + "large_library_7/scroll-position.json"
        _ = try await remote.put(key: positionKey, contentType: "application/json", body: positionBody)
        try await clearServerRequests()
        HttpSyncManager.shared.resumePolling()
        let positionFrames = try await animateActualScroll(in: host.view, seconds: 12)
        HttpSyncManager.shared.suspendPolling()
        let positionRequests = try await serverRequests()
        XCTAssertTrue(positionRequests.contains { $0.method == "GET" && $0.path.hasSuffix(positionKey) }, "the foreground poll must fetch the changed position")
        XCTAssertEqual(BookStorage.loadBookmark(root: books.appendingPathComponent("large_library_7"))?.chapterIndex, 1)
        XCTAssertEqual(ReadingPositionRepository.shared.snapshot(bookId: "large_library_7").heads["scroll-origin"]?.id, "scroll-event-512")
        print("rendered shelf scrolling during \(positionBody.count)-byte position import: \(positionFrames.frames) display callbacks, longest display gap \(Int(positionFrames.gap * 1000)) ms")

        // A changed month is a different workload: decode/merge 2,400 remote rows across all
        // 80 books while the visible Statistics screen is scrolling and receives save notices.
        host.rootView = AnyView(NavigationStack { StatisticsOverviewView().environment(config) })
        try await Task.sleep(for: .seconds(4))
        let statisticsReadyDeadline = ProcessInfo.processInfo.systemUptime + 20
        while (actualScrollView(in: host.view)?.contentSize.height ?? 0) < 2500,
              ProcessInfo.processInfo.systemUptime < statisticsReadyDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThan(try XCTUnwrap(actualScrollView(in: host.view)).contentSize.height, 2500,
            "the Statistics screen must finish loading the large library before measuring")
        try await Task.sleep(for: .seconds(1))
        var changedBooks: [String: HttpStatisticsShardBook] = [:]
        for index in 0..<80 {
            let id = "large_library_\(index)", title = "Large Library \(index)"
            let rows = (1...30).map { day in
                var row = Statistics.empty(title: title, day: String(format: "2026-10-%02d", day),
                    device: ReadingDevice(id: "scroll-remote", name: "Scrolling remote"))
                row.readingTime = 123; row.charactersRead = 900; row.lastStatisticModified = 1_799_000_000_000 + day
                return row
            }
            changedBooks[id] = HttpStatisticsShardBook(title: title, contentType: "mokuro", reading: rows)
        }
        let changed = HttpStatisticsShard(deviceId: "scroll-remote", month: "2026-10", books: changedBooks)
        var incomingCompleted = false
        let incoming = Task { @MainActor in
            // The peer encodes its own rows. Keep this work inside the measurement,
            // off the receiving device's UI thread, just as in a real import.
            let body = try await Task.detached { try JSONEncoder().encode(changed) }.value
            _ = try await remote.put(key: "\(HttpStatisticsLane.prefix)scroll-remote/2026-10.json",
                contentType: "application/json", body: body)
            await HttpStatisticsLane.shared.refresh(flush: false)
            incomingCompleted = true
        }
        let statisticsFrames = try await animateActualScroll(in: host.view, seconds: 12, until: { incomingCompleted })
        XCTAssertTrue(incomingCompleted, "the changed month must finish during the scrolling measurement")
        try await incoming.value
        for index in 0..<80 {
            let root = books.appendingPathComponent("large_library_\(index)")
            XCTAssertEqual(ReadingStatisticsStore.reading(root: root).filter { $0.deviceId == "scroll-remote" }.count, 30,
                "the changed month must really be applied while scrolling")
        }
        XCTAssertNil(HttpStatisticsLane.shared.problem)
        print("rendered Statistics scrolling during complete 2,400-row import: \(Int(statisticsFrames.seconds)) seconds, \(statisticsFrames.frames) display callbacks, \(Int(statisticsFrames.distance)) points travelled, longest display gap \(Int(statisticsFrames.gap * 1000)) ms")
        host.rootView = AnyView(EmptyView())

        // Exercise the reader's real synchronous turn path against the same 80-book map and
        // 30-day history, including statistics, the position journal and the durable outbox.
        let readingBook = try book("large_library_7")
        let reader = MangaReaderViewModel(metadata: readingBook.metadata)
        let controller = MangaWebViewController()
        HttpSyncActiveBooks.open("large_library_7")
        defer {
            reader.suspendStatistics()
            reader.usage?.close()
            reader.cancelPreload()
            HttpSyncActiveBooks.close("large_library_7")
        }
        await reader.load(controller: controller, userConfig: config)
        XCTAssertTrue(reader.isReady, reader.errorMessage ?? "manga did not load")
        XCTAssertGreaterThan(reader.pageCount, 1)
        reader.goToPage(0)
        if reader.statistics?.isTracking != true { reader.toggleStatisticsTracking() }
        let statisticsOrigin = reader.statisticsOrigin
        let ownStatistics = expectation(forNotification: .readingStatisticsChanged, object: nil) { note in
            note.object as? URL == readingBook.root && note.userInfo?["origin"] as? UUID == statisticsOrigin
        }
        ownStatistics.expectedFulfillmentCount = 2 // OCR counts and reading-time rows.
        let startCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let startWall = ProcessInfo.processInfo.systemUptime
        reader.navigate(.forward)
        let turnCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - startCPU
        let turnWall = ProcessInfo.processInfo.systemUptime - startWall
        let turnWallMilliseconds = String(format: "%.2f", turnWall * 1000)
        print("manga page turn with 80 books: \(ms(turnCPU)) main-thread CPU, \(turnWallMilliseconds) ms wall")
        XCTAssertLessThan(turnCPU, 8_000_000, "a page turn ran \(ms(turnCPU)) on the main thread")
        XCTAssertLessThan(turnWall, 0.1, "a page turn blocked the main thread for \(turnWall) seconds")
        XCTAssertEqual(reader.pageIndex, 1)
        XCTAssertEqual(BookStorage.loadBookmark(root: readingBook.root)?.chapterIndex, 1, "the turn is durable before rendering or awaiting sync")
        await fulfillment(of: [ownStatistics], timeout: 1)
        reader.flushPendingBookmark()
        reader.suspendStatistics()
        reader.usage?.close()
        await HttpSyncManager.shared.flushBookmarkSync()
        // A fresh repository has no decoded cache: restore from the committed journal bytes.
        let durable = ReadingPositionRepository(directory: ReadingPositionRepository.shared.directory,
            device: ReadingPositionRepository.shared.device)
        XCTAssertEqual(durable.open(bookId: "large_library_7", root: readingBook.root).initialBookmark?.chapterIndex, 1)
        XCTAssertEqual(BookStorage.loadBookmark(root: readingBook.root)?.chapterIndex, 1, "close and sync cannot roll back the last page")
    }

    @MainActor private func actualScrollView(in parent: UIView) -> UIScrollView? {
        if let scroll = parent as? UIScrollView, scroll.bounds.height > 0,
           scroll.contentSize.height > scroll.bounds.height + 100 { return scroll }
        for child in parent.subviews { if let found = actualScrollView(in: child) { return found } }
        return nil
    }

    @MainActor private func animateActualScroll(in view: UIView, seconds: TimeInterval, until completed: (@MainActor () -> Bool)? = nil) async throws -> (frames: Int, distance: CGFloat, gap: TimeInterval, seconds: TimeInterval) {
        view.layoutIfNeeded()
        let scroll = try XCTUnwrap(actualScrollView(in: view), "the real screen must have scrollable content")
        let probe = RenderedScrollProbe(scroll: scroll)
        let display = CADisplayLink(target: probe, selector: #selector(RenderedScrollProbe.frame(_:)))
        display.add(to: .main, forMode: .common)
        defer { display.invalidate(); scroll.setContentOffset(scroll.contentOffset, animated: false) }
        let started = ProcessInfo.processInfo.systemUptime
        let deadline = started + seconds, maximum = started + max(seconds, 60)
        var down = true
        while (ProcessInfo.processInfo.systemUptime < deadline || completed?() == false),
              ProcessInfo.processInfo.systemUptime < maximum {
            let top = -scroll.adjustedContentInset.top
            let bottom = max(top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            // Repeated native animations produce real content movement and layout, with the
            // common-mode display link sampling the screen throughout each five-second poll.
            scroll.setContentOffset(CGPoint(x: 0, y: down ? min(bottom, top + 1600) : top), animated: true)
            down.toggle()
            try await Task.sleep(for: .milliseconds(650))
        }
        XCTAssertGreaterThan(probe.frames, Int(seconds * 20), "display callbacks must run throughout the measurement")
        XCTAssertGreaterThan(probe.distance, 3000, "the production scroll view must actually move")
        XCTAssertLessThan(probe.longestGap, 0.1, "rendering froze for \(Int(probe.longestGap * 1000)) ms while scrolling")
        return (probe.frames, probe.distance, probe.longestGap, ProcessInfo.processInfo.systemUptime - started)
    }

    /// The longest main-thread CPU time between two heartbeats while `work` runs: work that ran
    /// without giving the main thread a chance to draw a frame. Unlike the wall-clock gap, which
    /// is also returned, it does not grow when the host is busy.
    @MainActor private func mainThreadStalls(during work: () async -> Void) async -> (cpu: UInt64, wall: TimeInterval) {
        var cpu: UInt64 = 0, wall: TimeInterval = 0
        var lastCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), lastWall = ProcessInfo.processInfo.systemUptime
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                let nowCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), nowWall = ProcessInfo.processInfo.systemUptime
                cpu = max(cpu, nowCPU - lastCPU); wall = max(wall, nowWall - lastWall)
                lastCPU = nowCPU; lastWall = nowWall
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        await work()
        heartbeat.cancel()
        _ = await heartbeat.value
        return (cpu, wall)
    }

    /// Publishes the fixture's manga again under another sync ID, as a second device would.
    @MainActor private func publishCopyOfFixtureManga(as syncId: String, title: String) async throws {
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        for name in ["payload.zip", "payload.manifest", "bookmark", "metadata"] {
            let response = try await client.get(key: "books/\(Self.mangaSyncId)/\(name)")
            let fetched = try XCTUnwrap(response)
            var body = fetched.body
            if name == "metadata" {
                var metadata = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                metadata["title"] = title
                body = try JSONSerialization.data(withJSONObject: metadata)
            }
            let type = name.hasSuffix(".zip") ? "application/zip" : "application/json; charset=utf-8"
            _ = try await client.put(key: "books/\(syncId)/\(name)", contentType: type, body: body)
        }
        let mapKey = httpSyncBooksMapKey
        let mapResponse = try await client.get(key: mapKey)
        let fetchedMap = try XCTUnwrap(mapResponse)
        var map = try JSONDecoder().decode([String: String].self, from: fetchedMap.body)
        map[syncId] = map[Self.mangaSyncId]
        _ = try await client.put(key: mapKey, contentType: "application/json; charset=utf-8", body: JSONEncoder().encode(map))
    }

    private struct LocalBook {
        let metadata: BookMetadata
        let root: URL
    }

    @MainActor
    private func book(_ syncId: String) throws -> LocalBook {
        let books = try BookStorage.loadAllBooks()
        guard let metadata = books.first(where: { $0.syncId == syncId }), let folder = metadata.folder else {
            throw NSError(domain: "SyncIntegrationTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "no local book with syncId \(syncId); have \(books.compactMap(\.syncId))"])
        }
        return LocalBook(metadata: metadata, root: try BookStorage.getBooksDirectory().appendingPathComponent(folder, isDirectory: true))
    }

    @MainActor
    private func exists(_ root: URL, _ relative: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path(percentEncoded: false))
    }

    /// A brand-new install: no books, no sync sidecars, no cursor, server address configured.
    @MainActor
    private func wipeLocalInstall() throws {
        let books = try BookStorage.getBooksDirectory()
        if FileManager.default.fileExists(atPath: books.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: books)
        }
        try FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
        // Position journals live outside the library; a fresh install has none of them either.
        ReadingPositionRepository.shared.removeAllHistory()
        let settings = HttpSyncSettingsStore.shared
        settings.baseURL = baseURL
        settings.token = token
        settings.lastSyncedAt = nil
        HttpSyncCloudBooks.shared.activateScope(config: settings.currentConfig())
        HttpSyncCloudBooks.shared.retain(syncIds: [])
        XCTAssertTrue(settings.isConfigured, "settings must accept the loopback test server")
    }

    /// `syncNow` returns once the library is done. Its activity exchange must not reach into the next step.
    @MainActor
    private func syncIncludingActivity() async {
        await HttpSyncManager.shared.syncNow()
        await HttpSyncManager.shared.usageTask?.value
    }

    /// One activity log per day of another device, as a new phone finds them.
    @MainActor
    private func publishActivity(days: Int) async throws -> (device: String, keys: Set<String>) {
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token), device = "peer-" + UUID().uuidString
        var keys: Set<String> = []
        for index in 0..<days {
            let date = Self.activityStart.addingTimeInterval(Double(index) * 86400)
            var line = try JSONEncoder().encode(UsageEvent(at: Int64(date.timeIntervalSince1970 * 1000), utcOffset: "+00:00", type: .lookup, term: device))
            line.append(10)
            let day = ReaderDateFormatting.shared.dayKey(for: date, timeZone: TimeZone(secondsFromGMT: 0)!)
            let key = BookSyncStatistics.usageKey(device: device, period: day)
            _ = try await client.put(key: key, contentType: "application/gzip", body: UsageGzip.compress(line))
            keys.insert(key)
        }
        return (device, keys)
    }

    @MainActor
    private func syncNow(downloadManga: Bool = true, file: StaticString = #filePath, line: UInt = #line) async {
        let manager = HttpSyncManager.shared
        await syncIncludingActivity()
        if downloadManga, HttpSyncCloudBooks.shared.record(syncId: Self.mangaSyncId) != nil {
            _ = HttpSyncCloudBooks.shared.requestDownload(syncId: Self.mangaSyncId)
            await syncIncludingActivity()
        }
        XCTAssertEqual(manager.lastErrors, [], "sync errors", file: file, line: line)
    }

    /// `android` is the manifest the fixture holds, i.e. what the Android client published; the
    /// server's copy after a sync would already carry whatever this client wrote back.
    @MainActor
    private func assertContentHashMatchesAndroid(root: URL, android: HttpSyncPayloadManifest, manifestKey: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertNotNil(android.contentSha256, "the fixture manifest carries Android's content hash", file: file, line: line)
        let recomputed = try HttpSyncPayloadCodec.contentSha(bookRoot: root)
        XCTAssertEqual(recomputed, android.contentSha256, "iOS hash of the unpacked book must equal Android's manifest hash", file: file, line: line)
        XCTAssertEqual(HttpSyncPayloadCodec().cachedPayloadSha(bookRoot: root), android.contentSha256, "cached baseline", file: file, line: line)
        XCTAssertEqual(HttpSyncPayloadCodec().cachedZipSha(bookRoot: root), android.sha256, "archive baseline", file: file, line: line)
        let remote = try await manifest(manifestKey)
        XCTAssertEqual(remote, android, "the server still holds exactly what Android published", file: file, line: line)
    }

    /// A manifest exactly as the fixture (the Android-published server snapshot) stores it.
    private func fixtureManifest(_ key: String) throws -> HttpSyncPayloadManifest {
        let snapshot = try JSONDecoder().decode(FixtureSnapshot.self, from: corpus)
        guard let entry = snapshot.entries.first(where: { $0.key == key }), let body = Data(base64Encoded: entry.body) else {
            throw NSError(domain: "SyncIntegrationTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "\(key) missing from the fixture"])
        }
        return try JSONDecoder().decode(HttpSyncPayloadManifest.self, from: body)
    }

    private struct FixtureEntry: Decodable { let key: String; let body: String }
    private struct FixtureSnapshot: Decodable { let entries: [FixtureEntry] }

    // MARK: - Server access (production client for the API, plain URLSession for test hooks)

    private struct RecordedRequest: Decodable {
        let method: String
        let path: String
        let status: Int
    }

    private struct RequestLog: Decodable { let requests: [RecordedRequest] }
    private struct DumpEntry: Decodable { let key: String; let etag: String }
    private struct Dump: Decodable { let entries: [DumpEntry] }

    @MainActor
    private func manifest(_ key: String) async throws -> HttpSyncPayloadManifest {
        let client = HttpSyncKvClient(baseURL: baseURL, bearerToken: token)
        guard let fetched = try await client.get(key: key) else { throw NSError(domain: "SyncIntegrationTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "\(key) missing"]) }
        return try JSONDecoder().decode(HttpSyncPayloadManifest.self, from: fetched.body)
    }

    @MainActor
    private func resetServerToCorpus() async throws {
        _ = try await hitTestRoute("POST", "/_test/reset")
        _ = try await hitTestRoute("POST", "/_test/load", body: corpus)
    }

    @MainActor
    private func clearServerRequests() async throws {
        _ = try await hitTestRoute("POST", "/_test/requests/clear")
    }

    @MainActor
    private func serverRequests() async throws -> [RecordedRequest] {
        try JSONDecoder().decode(RequestLog.self, from: try await hitTestRoute("GET", "/_test/requests")).requests
    }

    @MainActor
    private func etags() async throws -> [String: String] {
        let dump = try JSONDecoder().decode(Dump.self, from: try await hitTestRoute("GET", "/_test/dump"))
        return Dictionary(uniqueKeysWithValues: dump.entries.map { ($0.key, $0.etag) })
    }

    @MainActor
    private func hitTestRoute(_ method: String, _ path: String, body: Data? = nil) async throws -> Data {
        var request = URLRequest(url: URL(string: baseURL + path)!)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else {
            throw NSError(domain: "SyncIntegrationTests", code: status, userInfo: [NSLocalizedDescriptionKey: "\(method) \(path) -> \(status): \(String(data: data, encoding: .utf8) ?? "")"])
        }
        return data
    }
}

private extension UsageLog {
    func storedDays(of device: String) -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("devices/" + device).path))?.count ?? 0
    }
}

@MainActor private final class StatisticsSettingsSyncProbe: AiSettingsSyncing {
    var reads = 0
    func currentBlob() -> HttpSyncAiChatSettingsBlob? { reads += 1; return nil }
    func applyFromSync(model: String, promptText: String, imagePromptText: String, remoteLastEditedAt: String) -> Bool { false }
}

@MainActor private final class RenderedScrollProbe: NSObject {
    let scroll: UIScrollView
    var frames = 0
    var distance: CGFloat = 0
    var longestGap: TimeInterval = 0
    private var previousTime: TimeInterval?
    private var previousOffset: CGFloat
    init(scroll: UIScrollView) { self.scroll = scroll; previousOffset = scroll.contentOffset.y }
    @objc func frame(_ display: CADisplayLink) {
        let now = ProcessInfo.processInfo.systemUptime
        if let previousTime { longestGap = max(longestGap, now - previousTime) }
        distance += abs(scroll.contentOffset.y - previousOffset)
        previousTime = now; previousOffset = scroll.contentOffset.y; frames += 1
    }
}
