import XCTest
@testable import Sui_Manga

nonisolated final class BookmarkExchangeRaceTests: XCTestCase {
    @MainActor private func fixture() throws -> (URL, BookMetadata) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let book = BookMetadata(title: "Bookmark race", cover: nil, folder: "book", lastAccess: .now, syncId: "race")
        let root = directory.appendingPathComponent("book")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try BookStorage.save(book, inside: root, as: FileNames.metadata)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (directory, book)
    }

    @MainActor private func save(_ page: Int, book: BookMetadata, directory: URL) throws {
        try BookStorage.save(Bookmark(chapterIndex: page, progress: 0, characterCount: page,
            lastModified: Date(timeIntervalSince1970: 1_800_000_000 + Double(page))),
            inside: directory.appendingPathComponent(book.folder!), as: FileNames.bookmark)
    }

    @MainActor private func legacyVolume(_ title: String, page: Int, in directory: URL) throws -> BookMetadata {
        let book = BookMetadata(title: title, cover: nil, folder: title, lastAccess: .now, syncId: "1")
        let root = directory.appendingPathComponent(title)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try BookStorage.save(book, inside: root, as: FileNames.metadata)
        try save(page, book: book, directory: directory)
        return book
    }

    @MainActor func testBundledMangaBookmarkStaysLocalEvenWhenAReaderImportsTheSameTitle() async throws {
        let (directory, _) = try fixture()
        let kv = BookmarkRaceKV()
        let exchange = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "account" })
        let title = "Seiun Welcome"
        var sample = BookMetadata(title: title, cover: nil, folder: "Seiun Welcome (Sample)",
                                  lastAccess: .now, contentType: .mokuro)
        sample.isBundledSample = true
        sample.syncId = deriveSyncId(title)
        let own = BookMetadata(title: title, cover: nil, folder: title, lastAccess: .now, contentType: .mokuro)
        for book in [sample, own] {
            let root = directory.appendingPathComponent(try XCTUnwrap(book.folder))
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try BookStorage.save(book, inside: root, as: FileNames.metadata)
            try save(book.id == sample.id ? 2 : 1, book: book, directory: directory)
        }
        exchange.queueBookmark(book: sample)
        XCTAssertFalse(exchange.hasPending)
        _ = try await exchange.publishMaps(transport: kv, scope: "account")
        let uploaded = try await kv.uploadedEntries()
        XCTAssertEqual(uploaded.count, 1)
        XCTAssertEqual(uploaded[try XCTUnwrap(deriveSyncId(title))]?.value?.chapterIndex, 1)
    }

    @MainActor func testUpgradeRetiresPendingTutorialPagesWithoutErasingPublishedHistory() async throws {
        let (directory, other) = try fixture(), kv = BookmarkRaceKV()
        let store = ReadingPositionRepository(directory: directory.appendingPathComponent(".journals"),
                                              device: ReadingDevice(id: "fixture", name: "Fixture"))
        let exchange = HttpSyncBatchState(booksDirectory: directory, positions: store, pendingScope: { "account" })
        var legacy = try legacyVolume("Seiun Welcome", page: 1, in: directory)
        let root = directory.appendingPathComponent(try XCTUnwrap(legacy.folder))
        _ = try await exchange.publishMaps(transport: kv, scope: "account")
        let session = store.open(bookId: "1", root: root)
        let event = try XCTUnwrap(session.navigate(bookmark: Bookmark(chapterIndex: 2, progress: 0.1,
            characterCount: 2, lastModified: Date(timeIntervalSince1970: 1_800_000_002))))
        XCTAssertNotNil(store.record(root: root, event: event))
        try save(2, book: legacy, directory: directory)
        exchange.queueBookmark(book: legacy)
        try save(5, book: other, directory: directory)
        exchange.queueBookmark(book: other)
        let old = legacy
        legacy.isBundledSample = true
        try BookStorage.save(legacy, inside: root, as: FileNames.metadata)
        _ = try await exchange.syncMaps(transport: kv, scope: "account")
        let incremental = try await kv.uploadedEntries()
        XCTAssertEqual(incremental["1"]?.value?.chapterIndex, 1)
        XCTAssertEqual(incremental["race"]?.value?.chapterIndex, 5)
        XCTAssertFalse(exchange.hasPending)
        exchange.queueBookmark(book: old)
        _ = try await exchange.publishMaps(transport: kv, scope: "account")
        let full = try await kv.uploadedEntries()
        XCTAssertEqual(full["1"]?.value?.chapterIndex, 1)
        XCTAssertFalse(exchange.hasPending)
        let lane = HttpReadingPositionLane(store: store, booksDirectory: directory)
        let result = await lane.run(transport: kv, listing: [:], scope: "account")
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertFalse(result.published.contains("1"))
        XCTAssertNotNil(store.export(bookId: "1"))
    }

    @MainActor func testLegacyCollisionFiltersPendingAndCachedShardsBeforeShelfLoadAndAfterRestart() async throws {
        let (directory, other) = try fixture(), kv = BookmarkRaceKV()
        let journals = directory.appendingPathComponent(".journals")
        let store = ReadingPositionRepository(directory: journals, device: ReadingDevice(id: "fixture", name: "Fixture"))
        let exchange = HttpSyncBatchState(booksDirectory: directory, positions: store, pendingScope: { "account" })
        let first = try legacyVolume("青い空 1", page: 11, in: directory)
        _ = try await exchange.publishMaps(transport: kv, scope: "account")
        let singleton = try await kv.uploadedEntries()
        XCTAssertEqual(singleton["1"]?.value?.chapterIndex, 11, "a lone persisted ID must stay authoritative")

        try save(12, book: first, directory: directory)
        exchange.queueBookmark(book: first)
        try save(7, book: other, directory: directory)
        exchange.queueBookmark(book: other)
        let second = try legacyVolume("赤い海 1", page: 23, in: directory)
        _ = try await exchange.syncMaps(transport: kv, scope: "account")
        let uploaded = try await kv.uploadedEntries()
        XCTAssertNil(uploaded["1"])
        XCTAssertEqual(uploaded["1_f3102cb9547218bf"]?.value?.chapterIndex, 12)
        XCTAssertEqual(uploaded["1_ca560d0e7d0b248b"]?.value?.chapterIndex, 23)
        XCTAssertEqual(uploaded["race"]?.value?.chapterIndex, 7)
        XCTAssertFalse(exchange.hasPending)

        // Simulate a crash between the shelf's two metadata writes, with a delayed
        // page turn still queued for "1". A fresh launch must finish the split.
        let migrated = separatingLegacySyncIds([first, second]).books[0]
        try BookStorage.save(migrated, inside: directory.appendingPathComponent(first.folder!), as: FileNames.metadata)
        exchange.queueBookmark(book: first)
        let reopened = ReadingPositionRepository(directory: journals, device: store.device)
        let fresh = HttpSyncBatchState(booksDirectory: directory, positions: reopened, pendingScope: { "account" })
        _ = try await fresh.publishMaps(transport: kv, scope: "account")
        let republished = try await kv.uploadedEntries()
        XCTAssertNil(republished["1"])
        XCTAssertEqual(Set(republished.keys), Set(uploaded.keys))
        XCTAssertEqual(republished["1_ca560d0e7d0b248b"]?.value?.chapterIndex, 23)
        XCTAssertEqual(separatingLegacySyncIds([second], quarantined: reopened.ambiguousIDs).books[0].syncId, "1")
        XCTAssertFalse(fresh.hasPending)
    }

    @MainActor func testHistoryBeforeShelfLoadPreservesAmbiguousJournalWithoutUploadingIt() async throws {
        let (directory, other) = try fixture(), kv = BookmarkRaceKV()
        let store = ReadingPositionRepository(directory: directory.appendingPathComponent(".journals"),
                                              device: ReadingDevice(id: "fixture", name: "Fixture"))
        let first = try legacyVolume("青い空 1", page: 11, in: directory)
        _ = try legacyVolume("赤い海 1", page: 23, in: directory)
        for book in [first, other] {
            let root = directory.appendingPathComponent(book.folder!)
            let session = store.open(bookId: book.syncId!, root: root)
            let event = try XCTUnwrap(session.navigate(bookmark: Bookmark(chapterIndex: 12, progress: 0.1,
                characterCount: 12, lastModified: Date(timeIntervalSince1970: 1_800_000_012))))
            XCTAssertNotNil(store.record(root: root, event: event))
        }
        XCTAssertEqual(Set(store.ownHistories().keys), ["1", "race"])
        let original = ReadingPositionRepository.journalURL("1", in: store.directory)
        let bytes = try Data(contentsOf: original)
        let lane = HttpReadingPositionLane(store: store, booksDirectory: directory)
        let result = await lane.run(transport: kv, listing: [:], scope: "account")
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertEqual(result.published, ["race"])
        XCTAssertNil(store.export(bookId: "1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(try Data(contentsOf: store.directory.appendingPathComponent("ambiguous/1.json")), bytes)
        let reopened = ReadingPositionRepository(directory: store.directory, device: store.device)
        XCTAssertEqual(Set(reopened.ownHistories().keys), ["race"])
        XCTAssertTrue(reopened.ambiguousKeys(excluding: ["1"]).isEmpty, "an active server ID must remain usable")
    }

    @MainActor func testPositionScanGetsFreshStampsAndBooksWithoutMapPayloads() async throws {
        let (directory, book) = try fixture()
        let root = directory.appendingPathComponent(try XCTUnwrap(book.folder))
        let file = root.appendingPathComponent(FileNames.bookmark)
        let codec = HttpSyncPayloadCodec(), digest = "sha256:" + String(repeating: "a", count: 64)
        try save(1, book: book, directory: directory)
        try codec.rememberPayloadSha(bookRoot: root, sha: digest)
        codec.markPayloadContentDirty(bookRoot: root)

        let maps = await HttpSyncLocalLibrary.scan(booksDirectory: directory)
        let mapped = try XCTUnwrap(maps.books.first)
        XCTAssertEqual(mapped.bookmark?.chapterIndex, 1)
        XCTAssertEqual(mapped.payloadSha, digest)
        XCTAssertTrue(mapped.payloadDirty)
        XCTAssertNil(mapped.bookmarkModified)

        // A bookmark replacement and a new book can arrive while the maps are exchanged.
        try save(2, book: book, directory: directory)
        let modified = Date(timeIntervalSince1970: 1_730_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        _ = try legacyVolume("New volume", page: 3, in: directory)
        let positions = await HttpSyncLocalLibrary.scan(booksDirectory: directory, purpose: .positions)
        XCTAssertEqual(positions.books.count, 2)
        let scanned = try XCTUnwrap(positions.books.first { $0.metadata.syncId == "race" })
        XCTAssertEqual(scanned.bookmarkModified, modified)
        XCTAssertNil(scanned.bookmark)
        XCTAssertNil(scanned.payloadSha)
        XCTAssertFalse(scanned.payloadDirty)

        try FileManager.default.removeItem(at: file)
        let removed = await HttpSyncLocalLibrary.scan(booksDirectory: directory, purpose: .positions)
        let remaining = try XCTUnwrap(removed.books.first { $0.metadata.syncId == "race" })
        XCTAssertNil(remaining.bookmarkModified)
    }

    @MainActor func testSaveDuringSuspendedScanStaysPendingUntilItsExactPageIsUploaded() async throws {
        let (directory, book) = try fixture(), gate = BookmarkRaceGate(), kv = BookmarkRaceKV()
        let exchange = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "account" }, scanLibrary: { directory in
            let snapshot = await HttpSyncLocalLibrary.scan(booksDirectory: directory)
            await gate.pauseOnce()
            return snapshot
        })
        try save(1, book: book, directory: directory)
        exchange.queueBookmark(book: book)
        let running = Task { try await exchange.syncMaps(transport: kv, scope: "account") }
        await gate.waitUntilPaused()
        try save(2, book: book, directory: directory)
        exchange.queueBookmark(book: book)
        await gate.release()
        _ = try await running.value
        XCTAssertTrue(exchange.hasPending, "the newer mutation was absent from this upload")
        let first = try await kv.uploadedPage()
        XCTAssertEqual(first, 1)
        _ = try await exchange.syncMaps(transport: kv, scope: "account")
        XCTAssertFalse(exchange.hasPending)
        let final = try await kv.uploadedPage()
        XCTAssertEqual(final, 2)
        let reopened = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "account" })
        XCTAssertFalse(reopened.hasPending)
    }

    @MainActor func testOneUnreadableMapStopsNeitherOtherDevicesNorIsReplaced() async throws {
        let (directory, book) = try fixture(), kv = BookmarkRaceKV(), broken = Data("not json".utf8)
        let exchange = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "account" })
        _ = try await exchange.publishMaps(transport: kv, scope: "account")
        let writes = await kv.writes
        let ownKey = try XCTUnwrap(writes.last), foreign = httpSyncBookmarksMapPrefix + "broken.json"
        await kv.seed(foreign, broken)
        try save(1, book: book, directory: directory)
        try await kv.setRemoteBookmark(HttpSyncBookmarkBlob(chapterIndex: 7, progress: 0, characterCount: 7, lastModified: "2030-01-01T00:00:00Z"))
        let changes = try await exchange.syncMaps(transport: kv, scope: "account")
        XCTAssertEqual(changes.downloadedBookmarks, 1)
        XCTAssertEqual(BookStorage.loadBookmark(root: directory.appendingPathComponent("book"))?.chapterIndex, 7)
        let before = await kv.requestCounts().gets
        _ = try await exchange.syncMaps(transport: kv, scope: "account")
        let after = await kv.requestCounts().gets
        XCTAssertEqual(after, before, "an unreadable map is not fetched again until it changes")

        // This device's own map may hold places it no longer has. A fresh install must not replace it.
        await kv.seed(ownKey, broken)
        let fresh = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "other install" })
        fresh.queueBookmark(book: book)
        for _ in 0..<2 { _ = try await fresh.syncMaps(transport: kv, scope: "other install") }
        _ = try await fresh.publishMaps(transport: kv, scope: "other install")
        let bodies = await kv.bodies
        XCTAssertEqual(bodies[ownKey], broken)
        XCTAssertEqual(bodies[foreign], broken)
        XCTAssertTrue(fresh.hasPending, "the page turn waits for a readable map")
        // Nobody else writes that map, so it would never change. The app reads it again when it starts.
        await kv.seed(ownKey, Data("{}".utf8))
        let restarted = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "other install" })
        _ = try await restarted.syncMaps(transport: kv, scope: "other install")
        XCTAssertFalse(restarted.hasPending)
        let recovered = try await kv.uploadedPage()
        XCTAssertEqual(recovered, 7)

        // Something in between answered with a page of its own. The map itself is not damaged.
        await kv.seed(foreign, Data("<html>Sign in</html>".utf8))
        await kv.list(foreign, etag: "sha256:" + String(repeating: "a", count: 64))
        do {
            _ = try await restarted.syncMaps(transport: kv, scope: "other install")
            XCTFail("took a sign-in page for a map")
        } catch {}
        await kv.list(foreign, etag: nil)
        await kv.seed(foreign, Data("{}".utf8))
        _ = try await restarted.syncMaps(transport: kv, scope: "other install")
    }

    @MainActor func testNoSyncStartsWhileABackupReplacesTheLibrary() async throws {
        let (directory, book) = try fixture(), kv = BookmarkRaceKV()
        let suite = "Restore.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let settings = HttpSyncSettingsStore(defaults: defaults), previousToken = settings.token
        defer { settings.token = previousToken; defaults.removePersistentDomain(forName: suite) }
        settings.baseURL = "http://localhost"
        settings.token = "restore-fixture"
        let exchange = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "account" })
        let manager = HttpSyncManager(settings: settings, batchState: exchange, mapTransportFactory: { _ in kv }, pollCompanionLanes: false)
        let abandoned = manager.beginLibraryRestore()
        let restore = manager.beginLibraryRestore()
        manager.endLibraryRestore(abandoned) // it ended after the next one had begun
        // Leaving the app and coming back, turning a page and asking by hand.
        manager.suspendPolling()
        manager.resumePolling()
        manager.onPageTurnPersisted(book: book)
        await manager.flushBookmarkSync()
        await manager.syncNow()
        try await Task.sleep(for: .milliseconds(300))
        let during = await kv.requestCounts()
        XCTAssertEqual(during.lists, 0)
        XCTAssertNil(manager.lastError)
        manager.endLibraryRestore(restore)
        defer { manager.suspendPolling() }
        for _ in 0..<500 {
            if await kv.requestCounts().lists > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let resumed = await kv.requestCounts()
        XCTAssertGreaterThan(resumed.lists, 0, "syncing goes on after the restore")
    }

    @MainActor func testMissingBookmarkETagIsNeverAnEmptyCachedShard() async throws {
        let (directory, book) = try fixture(), kv = BookmarkRaceKV()
        let exchange = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "account" })
        _ = try await exchange.publishMaps(transport: kv, scope: "account")
        let writes = await kv.writes
        let ownKey = try XCTUnwrap(writes.last)
        try await kv.delete(key: ownKey)
        _ = try await exchange.syncMaps(transport: kv, scope: "account")
        let position = HttpSyncBookmarkMapEntry(etag: "remote", lastModified: "2026-11-08T00:00:00Z", value: nil)
        _ = try await kv.put(key: ownKey, contentType: "application/json", body: JSONEncoder().encode(["other": position]))
        await kv.omitETag(for: ownKey)
        try save(2, book: book, directory: directory)
        exchange.queueBookmark(book: book)
        _ = try await exchange.syncMaps(transport: kv, scope: "account")
        let merged = try await kv.uploadedEntries()
        XCTAssertEqual(merged["other"]?.etag, "remote")
        XCTAssertEqual(merged["race"]?.value?.chapterIndex, 2)
    }

    @MainActor func testAccountSwitchDuringRemoteMapGetCannotApplyOrAcknowledgeOldAccount() async throws {
        let (directory, book) = try fixture(), gate = BookmarkRaceGate(), kv = BookmarkRaceKV()
        try save(1, book: book, directory: directory)
        let exchange = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "old" })
        exchange.queueBookmark(book: book)
        let pending = try XCTUnwrap(exchange.pendingGeneration)
        await kv.suspendGet(gate)
        var current = true
        let running = Task { try await exchange.syncMaps(transport: kv, scope: "old", stillCurrent: { current }) }
        await gate.waitUntilPaused()
        current = false
        await gate.release()
        do { _ = try await running.value; XCTFail("old-account exchange completed") }
        catch is CancellationError { }
        XCTAssertEqual(exchange.pendingGeneration, pending)
        XCTAssertEqual(BookStorage.loadBookmark(root: directory.appendingPathComponent("book"))?.chapterIndex, 1)
        let writes = await kv.writes
        XCTAssertTrue(writes.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".http_sync_exchange_cache.json").path))
        _ = try await exchange.syncMaps(transport: BookmarkRaceKV(), scope: "new")
        XCTAssertEqual(exchange.pendingGeneration, pending, "A different account cannot acknowledge this edit.")
    }

    @MainActor func testAccountSwitchDuringUploadLeavesOutboxUnacknowledged() async throws {
        let (directory, book) = try fixture(), gate = BookmarkRaceGate(), kv = BookmarkRaceKV()
        try save(1, book: book, directory: directory)
        let exchange = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "old" })
        exchange.queueBookmark(book: book)
        let pending = try XCTUnwrap(exchange.pendingGeneration)
        await kv.suspendPut(gate)
        var current = true
        let running = Task { try await exchange.syncMaps(transport: kv, scope: "old", stillCurrent: { current }) }
        await gate.waitUntilPaused()
        current = false
        await gate.release()
        do { _ = try await running.value; XCTFail("old-account upload acknowledged") }
        catch is CancellationError { }
        XCTAssertEqual(exchange.pendingGeneration, pending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".http_sync_exchange_cache.json").path))
    }

    @MainActor func testUninstalledBookCannotSeedASecondAccountsReadingHistory() async throws {
        let (directory, book) = try fixture()
        let root = directory.appendingPathComponent(try XCTUnwrap(book.folder))
        let store = ReadingPositionRepository(directory: directory.appendingPathComponent(".journals"),
                                              device: ReadingDevice(id: "fixture", name: "Fixture"))
        let session = store.open(bookId: "race", root: root)
        let event = try XCTUnwrap(session.navigate(bookmark: Bookmark(chapterIndex: 3, progress: 0.25,
            characterCount: 15, lastModified: .now)))
        XCTAssertNotNil(store.record(root: root, event: event))
        let lane = HttpReadingPositionLane(store: store, booksDirectory: directory)
        let original = await lane.run(transport: BookmarkRaceKV(), listing: [:], scope: "first")
        XCTAssertTrue(original.published.contains("race"))
        try FileManager.default.removeItem(at: root)
        let other = await lane.run(transport: BookmarkRaceKV(), listing: [:], scope: "second")
        XCTAssertTrue(other.errors.isEmpty)
        XCTAssertFalse(other.published.contains("race"))
        XCTAssertNotNil(store.export(bookId: "race"), "Local recovery must remain possible.")
    }

    @MainActor func testDeletedBookOutboxStaysWithItsAccountAcrossRelaunchAndBootstrap() async throws {
        let (directory, book) = try fixture()
        let original = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "first" })
        try save(7, book: book, directory: directory)
        original.queueBookmark(book: book)
        let pending = try XCTUnwrap(original.pendingGeneration)
        try FileManager.default.removeItem(at: directory.appendingPathComponent(try XCTUnwrap(book.folder)))

        let other = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "second" })
        XCTAssertFalse(other.hasPending)
        let existing = BookmarkRaceKV()
        _ = try await other.syncMaps(transport: existing, scope: "second")
        let incremental = try await existing.uploadedEntries()
        XCTAssertNil(incremental["race"])
        let fresh = BookmarkRaceKV()
        _ = try await other.publishMaps(transport: fresh, scope: "second")
        let full = try await fresh.uploadedEntries()
        XCTAssertNil(full["race"])

        let reconnected = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "first" })
        XCTAssertEqual(reconnected.pendingGeneration, pending)
        let own = BookmarkRaceKV()
        _ = try await reconnected.syncMaps(transport: own, scope: "first")
        let page = try await own.uploadedPage()
        XCTAssertEqual(page, 7)
        XCTAssertFalse(reconnected.hasPending)
    }

    @MainActor func testTwoAccountsCanQueueTheSameBookIndependently() async throws {
        let (directory, book) = try fixture()
        let first = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "first" })
        let second = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "second" })
        try save(3, book: book, directory: directory)
        first.queueBookmark(book: book)
        let original = try XCTUnwrap(first.pendingGeneration)
        try save(8, book: book, directory: directory)
        second.queueBookmark(book: book)
        try FileManager.default.removeItem(at: directory.appendingPathComponent(try XCTUnwrap(book.folder)))

        let other = BookmarkRaceKV()
        _ = try await second.publishMaps(transport: other, scope: "second")
        let secondPage = try await other.uploadedPage()
        XCTAssertEqual(secondPage, 8)
        XCTAssertFalse(second.hasPending)
        XCTAssertEqual(first.pendingGeneration, original)

        let own = BookmarkRaceKV()
        _ = try await first.syncMaps(transport: own, scope: "first")
        let firstPage = try await own.uploadedPage()
        XCTAssertEqual(firstPage, 3)
        XCTAssertFalse(first.hasPending)
    }

    @MainActor func testUpgradeRetainsUnownedQueueAndSyncsInstalledOfflineBookmarks() async throws {
        let (directory, book) = try fixture(), kv = BookmarkRaceKV()
        let file = directory.appendingPathComponent(".http_sync_pending_bookmarks.json")
        let legacy = Bookmark(chapterIndex: 9, progress: 0, characterCount: 9, lastModified: .now).toBlob()
        let rows = [["key": SyncKeys.bookmark("removed"), "mutationId": "older-build",
                     "bodyBase64": try JSONEncoder().encode(legacy).base64EncodedString()]]
        try JSONEncoder().encode(rows).write(to: file)
        try save(4, book: book, directory: directory)
        let disconnected = HttpSyncBatchState(booksDirectory: directory, pendingScope: { nil })
        disconnected.queueBookmark(book: book)
        XCTAssertFalse(disconnected.hasPending)

        let connected = HttpSyncBatchState(booksDirectory: directory, pendingScope: { "first" })
        XCTAssertFalse(connected.hasPending)
        _ = try await connected.syncMaps(transport: kv, scope: "first")
        let incremental = try await kv.uploadedEntries()
        XCTAssertEqual(incremental["race"]?.value?.chapterIndex, 4)
        XCTAssertNil(incremental["removed"])
        try save(5, book: book, directory: directory)
        connected.queueBookmark(book: book)
        XCTAssertTrue(connected.hasPending)
        _ = try await connected.publishMaps(transport: kv, scope: "first")
        let full = try await kv.uploadedEntries()
        XCTAssertEqual(full["race"]?.value?.chapterIndex, 5)
        XCTAssertNil(full["removed"])
        XCTAssertFalse(connected.hasPending)
        XCTAssertEqual(try JSONDecoder().decode([[String: String]].self, from: Data(contentsOf: file)), rows)
    }

    @MainActor func testQueuedSettingsCannotFollowAnAccountSwitch() async throws {
        let suite = "AccountEdit.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let settings = HttpSyncSettingsStore(defaults: defaults)
        settings.baseURL = "http://localhost:57111"
        defer { settings.token = ""; defaults.removePersistentDomain(forName: suite) }
        let kv = BookmarkRaceKV()
        var connections = 0
        let manager = HttpSyncManager(settings: settings, aiSettings: PromptEdit(), mapTransportFactory: { _ in
            connections += 1
            return kv
        })
        settings.token = "first-fixture"
        XCTAssertTrue(settings.isConfigured)
        manager.onReaderPreferencesChanged()
        manager.onAiSettingsChanged()
        try settings.disconnect()
        settings.token = "second-fixture"
        await manager.readerPreferencesTask?.value
        await manager.aiSettingsPushTask?.value
        XCTAssertEqual(connections, 0, "An edit must never start a transfer on the next connection.")
    }

    @MainActor func testDisconnectDuringPromptDownloadPreventsDelayedUpload() async throws {
        let suite = "AccountEdit.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let settings = HttpSyncSettingsStore(defaults: defaults)
        settings.baseURL = "http://localhost:57112"
        defer { settings.token = ""; defaults.removePersistentDomain(forName: suite) }
        let kv = BookmarkRaceKV(), gate = BookmarkRaceGate()
        await kv.suspendGet(gate)
        let manager = HttpSyncManager(settings: settings, aiSettings: PromptEdit(), mapTransportFactory: { _ in kv })
        settings.token = "first-fixture"
        manager.onAiSettingsChanged()
        for _ in 0..<500 {
            if await kv.requestCounts().gets > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let counts = await kv.requestCounts()
        XCTAssertEqual(counts.gets, 1)
        try settings.disconnect()
        await gate.release()
        await manager.aiSettingsPushTask?.value
        let writes = await kv.writes
        XCTAssertTrue(writes.isEmpty, "The old account is no longer connected.")
    }

    @MainActor func testReaderOpenFinishesAfterMapsWhileCloseStillWaitsForHistory() async throws {
        let (directory, book) = try fixture(), history = BookmarkRaceGate(), kv = BookmarkRaceKV()
        let suite = "ReaderOpenMaps.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let settings = HttpSyncSettingsStore(defaults: defaults), previousToken = settings.token
        defer { settings.token = previousToken; defaults.removePersistentDomain(forName: suite) }
        settings.baseURL = "http://localhost"
        settings.token = "reader-open-fixture"
        XCTAssertTrue(settings.isConfigured)
        let exchange = HttpSyncBatchState(booksDirectory: directory, pendingScope: {
            HttpSyncBatchState.scope(settings.currentConfig())
        })
        try save(1, book: book, directory: directory)
        exchange.queueBookmark(book: book)
        var historyRuns = 0
        let manager = HttpSyncManager(settings: settings, batchState: exchange, mapTransportFactory: { _ in kv },
            positionHistoryExchange: { _, _, _, _ in historyRuns += 1; await history.pauseOnce() }, pollCompanionLanes: false)
        manager.suspendPolling()
        let started = ProcessInfo.processInfo.systemUptime
        await manager.syncBookmarksBeforeReading(book: book)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 1,
            "completed maps must not spend the 1.5-second reader budget waiting for histories")
        await history.waitUntilPaused()
        XCTAssertFalse(exchange.hasPending, "the map upload already acknowledged the final turn")
        var flushed = false
        let flush = Task { await manager.flushBookmarkSync(); flushed = true }
        for _ in 0..<5 { await Task.yield() }
        XCTAssertFalse(flushed, "closing must keep its lease while that turn's history is in flight")
        await history.release()
        await flush.value
        XCTAssertTrue(flushed)
        XCTAssertEqual(historyRuns, 1, "opening and closing join the same coalesced flight")
    }

    @MainActor func testTurnAfterMapsFinishGetsAnotherCompleteCloseExchange() async throws {
        let (directory, book) = try fixture(), history = BookmarkRaceGate(), kv = BookmarkRaceKV()
        let suite = "ReaderCloseMaps.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let settings = HttpSyncSettingsStore(defaults: defaults), previousToken = settings.token
        defer { settings.token = previousToken; defaults.removePersistentDomain(forName: suite) }
        settings.baseURL = "http://localhost"
        settings.token = "reader-close-fixture"
        XCTAssertTrue(settings.isConfigured)
        let exchange = HttpSyncBatchState(booksDirectory: directory, pendingScope: {
            HttpSyncBatchState.scope(settings.currentConfig())
        })
        try save(1, book: book, directory: directory)
        exchange.queueBookmark(book: book)
        var historyRuns = 0
        let manager = HttpSyncManager(settings: settings, batchState: exchange, mapTransportFactory: { _ in kv },
            positionHistoryExchange: { _, _, _, _ in historyRuns += 1; await history.pauseOnce() }, pollCompanionLanes: false)
        manager.suspendPolling()
        await manager.syncBookmarksBeforeReading(book: book)
        await history.waitUntilPaused()
        try save(2, book: book, directory: directory)
        manager.onPageTurnPersisted(book: book)
        var flushed = false
        let flush = Task { await manager.flushBookmarkSync(); flushed = true }
        for _ in 0..<5 { await Task.yield() }
        XCTAssertFalse(flushed)
        await history.release()
        await flush.value
        XCTAssertFalse(exchange.hasPending)
        let page = try await kv.uploadedPage()
        XCTAssertEqual(page, 2, "a turn after the joined flight's map snapshot must reach the server before close")
        XCTAssertEqual(historyRuns, 2, "the follow-up map upload must also complete its position history lane")
    }

    @MainActor func testSlowMapReturnsWithinOpeningBudgetAndAppliesItsLateBookmark() async throws {
        let (directory, book) = try fixture(), maps = BookmarkRaceGate(), kv = BookmarkRaceKV()
        let suite = "ReaderSlowMaps.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let settings = HttpSyncSettingsStore(defaults: defaults), previousToken = settings.token
        defer { settings.token = previousToken; defaults.removePersistentDomain(forName: suite) }
        settings.baseURL = "http://localhost"
        settings.token = "reader-slow-map-fixture"
        XCTAssertTrue(settings.isConfigured)
        try save(1, book: book, directory: directory)
        let remote = Bookmark(chapterIndex: 5, progress: 0, characterCount: 5,
            lastModified: Date(timeIntervalSince1970: 1_800_000_005)).toBlob()
        try await kv.setRemoteBookmark(remote)
        await kv.suspendGet(maps)
        let exchange = HttpSyncBatchState(booksDirectory: directory, pendingScope: {
            HttpSyncBatchState.scope(settings.currentConfig())
        })
        let manager = HttpSyncManager(settings: settings, batchState: exchange, mapTransportFactory: { _ in kv },
            positionHistoryExchange: { _, _, _, _ in }, pollCompanionLanes: false)
        manager.suspendPolling()
        let started = ProcessInfo.processInfo.systemUptime
        let opening = Task { await manager.syncBookmarksBeforeReading(book: book) }
        await maps.waitUntilPaused()
        await opening.value
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertGreaterThanOrEqual(elapsed, 1.4, "the request is deliberately still suspended")
        XCTAssertLessThan(elapsed, 2.5, "an unavailable map must not hold opening beyond its 1.5-second budget")
        let root = directory.appendingPathComponent(book.folder!)
        XCTAssertEqual(BookStorage.loadBookmark(root: root)?.chapterIndex, 1)
        let applied = expectation(forNotification: .httpSyncBookmarkApplied, object: nil) { note in
            note.userInfo?["syncId"] as? String == "race"
        }
        await maps.release()
        await fulfillment(of: [applied], timeout: 3)
        await manager.flushBookmarkSync()
        XCTAssertEqual(BookStorage.loadBookmark(root: root)?.chapterIndex, 5,
            "the bounded open must leave its late refresh alive and announce the remote winner")
    }

    @MainActor func testSecondOpenJoinsReadyMapsWithoutStartingAnotherExchange() async throws {
        let (directory, book) = try fixture(), history = BookmarkRaceGate(), kv = BookmarkRaceKV()
        let suite = "ReaderJoinMaps.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let settings = HttpSyncSettingsStore(defaults: defaults), previousToken = settings.token
        defer { settings.token = previousToken; defaults.removePersistentDomain(forName: suite) }
        settings.baseURL = "http://localhost"
        settings.token = "reader-join-map-fixture"
        XCTAssertTrue(settings.isConfigured)
        try save(1, book: book, directory: directory)
        let exchange = HttpSyncBatchState(booksDirectory: directory, pendingScope: {
            HttpSyncBatchState.scope(settings.currentConfig())
        })
        exchange.queueBookmark(book: book)
        var historyRuns = 0
        let manager = HttpSyncManager(settings: settings, batchState: exchange, mapTransportFactory: { _ in kv },
            positionHistoryExchange: { _, _, _, _ in historyRuns += 1; await history.pauseOnce() }, pollCompanionLanes: false)
        manager.suspendPolling()
        await manager.syncBookmarksBeforeReading(book: book)
        await history.waitUntilPaused()
        let requestsBefore = await kv.requestCounts()
        let started = ProcessInfo.processInfo.systemUptime
        await manager.syncBookmarksBeforeReading(book: book)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 1,
            "a second open must consume the completed map signal without waiting on history")
        let requestsAfter = await kv.requestCounts()
        XCTAssertEqual(requestsAfter.lists, requestsBefore.lists)
        XCTAssertEqual(requestsAfter.gets, requestsBefore.gets)
        XCTAssertEqual(requestsAfter.writes, requestsBefore.writes)
        XCTAssertEqual(historyRuns, 1)
        await history.release()
        await manager.flushBookmarkSync()
    }
}

@MainActor private final class PromptEdit: AiSettingsSyncing {
    func currentBlob() -> HttpSyncAiChatSettingsBlob? {
        .init(model: "model", promptText: "edit", imagePromptText: "", lastModified: "2026-12-19T12:00:00Z")
    }
    func applyFromSync(model: String, promptText: String, imagePromptText: String, remoteLastEditedAt: String) -> Bool { false }
}

private actor BookmarkRaceGate {
    private var paused = false
    private var used = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func pauseOnce() async {
        guard !used else { return }; used = true; paused = true
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            for waiter in waiters { waiter.resume() }; waiters = []
        }
    }
    func waitUntilPaused() async {
        if paused { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private actor BookmarkRaceKV: HttpSyncKvTransport {
    var bodies: [String: Data] = [httpSyncBooksMapKey: Data("{}".utf8), httpSyncBookmarksMapPrefix + "remote.json": Data("{}".utf8)]
    var writes: [String] = []
    private var lists = 0
    private var missingETag: String?
    func omitETag(for key: String) { missingETag = key }
    private var listed: [String: String] = [:]
    func list(_ key: String, etag: String?) { listed[key] = etag }
    func seed(_ key: String, _ body: Data) { bodies[key] = body }
    private var gets = 0
    private var getGate: BookmarkRaceGate?
    private var putGate: BookmarkRaceGate?
    func suspendGet(_ gate: BookmarkRaceGate) { getGate = gate }
    func suspendPut(_ gate: BookmarkRaceGate) { putGate = gate }
    func requestCounts() -> (lists: Int, gets: Int, writes: Int) { (lists, gets, writes.count) }
    func setRemoteBookmark(_ bookmark: HttpSyncBookmarkBlob) throws {
        let entry = HttpSyncBookmarkMapEntry(etag: "remote-position", lastModified: bookmark.lastModified, value: bookmark)
        bodies[httpSyncBookmarksMapPrefix + "remote.json"] = try JSONEncoder().encode(["race": entry])
    }
    func uploadedEntries() throws -> [String: HttpSyncBookmarkMapEntry] {
        guard let key = writes.last(where: { $0.hasPrefix(httpSyncBookmarksMapPrefix) }), let data = bodies[key] else { return [:] }
        return try JSONDecoder().decode([String: HttpSyncBookmarkMapEntry].self, from: data)
    }
    func uploadedPage() throws -> Int? { try uploadedEntries()["race"]?.value?.chapterIndex }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse {
        if let gate = putGate { putGate = nil; await gate.pauseOnce() }
        bodies[key] = body; writes.append(key)
        return .init(key: key, lastModified: "2026-11-08T00:00:00Z", etag: "write-\(writes.count)", size: body.count)
    }
    func get(key: String) async throws -> HttpSyncKvFetched? {
        gets += 1
        if let gate = getGate { getGate = nil; await gate.pauseOnce() }
        return bodies[key].map { .init(body: $0, contentType: "application/json", lastModified: "", etag: "etag-\(key)") }
    }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse {
        try await put(key: key, contentType: contentType, body: Data(contentsOf: fileURL))
    }
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? { nil }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList {
        lists += 1
        return .init(keys: bodies.map { .init(key: $0.key, lastModified: "", etag: $0.key == missingETag ? nil : listed[$0.key] ?? "etag-\($0.key)", size: $0.value.count) })
    }
    func delete(key: String) async throws { bodies[key] = nil }
}
