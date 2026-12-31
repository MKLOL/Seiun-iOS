import CryptoKit
import XCTest
import ZipArchive
@testable import Sui_Manga

/// Suspended transport hooks make local edits and remote deletes occur at exact network waits.
nonisolated final class SyncReconcileRaceTests: XCTestCase {
    @MainActor private func prepare() throws -> (books: URL, scratch: URL, cloud: HttpSyncCloudBooks) {
        HttpSyncManager.shared.suspendPolling()
        let books = try BookStorage.getBooksDirectory()
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("reconcile-races-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let backup = scratch.appendingPathComponent("saved-books")
        if FileManager.default.fileExists(atPath: books.path) { try FileManager.default.moveItem(at: books, to: backup) }
        try FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
        addTeardownBlock {
            await MainActor.run {
                try? FileManager.default.removeItem(at: books)
                if FileManager.default.fileExists(atPath: backup.path) { try? FileManager.default.moveItem(at: backup, to: books) }
                try? FileManager.default.removeItem(at: scratch)
            }
        }
        return (books, scratch, HttpSyncCloudBooks(directory: scratch.appendingPathComponent("catalogue")))
    }

    @MainActor private func makeBook(_ id: String, root: URL, version: String = "old") throws -> BookMetadata {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("{\"version\":\"\(version)\"}".utf8).write(to: root.appendingPathComponent(FileNames.mokuro))
        let book = BookMetadata(id: UUID(), title: id, cover: nil, folder: root.lastPathComponent,
                                lastAccess: .distantPast, contentType: .mokuro,
                                importedAt: "2026-01-01T00:00:00Z", syncId: id)
        try BookStorage.save(book, inside: root, as: FileNames.metadata)
        return book
    }

    @MainActor private func publish(_ id: String, root: URL, transport: ReconcileRaceKV) async throws -> HttpSyncPayloadManifest {
        _ = try await HttpSyncPayloadCodec().uploadIfChanged(transport: transport, syncId: id, bookRoot: root,
                                                            originalName: id, format: .mokuro)
        let manifest = try await HttpSyncPayloadCodec().fetchManifest(transport: transport,
                                                                       keys: .forFormat(.mokuro, syncId: id))
        return try XCTUnwrap(manifest)
    }

    @MainActor private func metadata(_ id: String, shelf: String? = nil, stamp: String = "2026-02-01T00:00:00Z",
                                    deleted: String? = nil) throws -> Data {
        try JSONEncoder().encode(HttpSyncMetadataBlob(title: id, contentType: .mokuro, shelfName: shelf,
                                                      shelfUpdatedAt: stamp, importedAt: "2026-01-01T00:00:00Z",
                                                      deletedAt: deleted, rev: 1))
    }

    @MainActor private static func move(_ book: BookMetadata, to shelf: String, at stamp: String, books: URL) throws {
        try BookStorage.save([BookShelf(name: shelf, bookIds: [book.id])], inside: books, as: FileNames.shelves)
        var state = HttpSyncShelfStateStore.load()
        state[try XCTUnwrap(book.syncId)] = HttpSyncShelfPlacementRecord(shelfName: shelf, updatedAt: stamp)
        HttpSyncShelfStateStore.save(state)
        _ = HttpSyncRevisionStore.bumpForLocalEdit(SyncKeys.metadata(try XCTUnwrap(book.syncId)))
    }

    @MainActor func testImpossibleArchiveSizesSkipDownloadsAndAllowTheRestOfSync() async throws {
        let env = try prepare(), transport = ReconcileRaceKV()
        let sizes = [Int64.max, Int64.max / 3 + 1, -1]
        for (index, size) in sizes.enumerated() {
            let id = "bad-size-\(index)"
            let manifest = HttpSyncPayloadManifest(sha256: "sha256:" + String(repeating: "0", count: 64),
                                                    sizeBytes: size, originalName: id, format: .epub)
            await transport.seed(SyncKeys.epubManifest(id), body: try JSONEncoder().encode(manifest))
        }
        let id = "valid-manga"
        let source = env.scratch.appendingPathComponent(id)
        _ = try makeBook(id, root: source)
        _ = try await publish(id, root: source, transport: transport)
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        for index in sizes.indices {
            XCTAssertTrue(result.errors.contains { $0.contains("bad-size-\(index)") && $0.contains("invalid archive size") },
                          "\(result.errors)")
        }
        let downloads = await transport.downloadedKeys()
        XCTAssertTrue(downloads.isEmpty)
        XCTAssertTrue(try BookStorage.loadAllBooks().isEmpty)
        XCTAssertNotNil(env.cloud.record(syncId: id))
    }

    @MainActor func testTransientMetadataFailuresRetainCloudShelfAndStagedDownloadAcrossRestart() async throws {
        let env = try prepare(), transport = ReconcileRaceKV()
        let requested = "requested", idle = "idle", removed = "removed"
        for id in [requested, idle, removed] {
            let source = env.scratch.appendingPathComponent(id)
            _ = try makeBook(id, root: source)
            _ = try await publish(id, root: source, transport: transport)
            await transport.seed(SyncKeys.metadata(id), body: try metadata(id))
        }
        let reconciler = HttpSyncReconciler(transport: transport, cloudBooks: env.cloud)
        let first = await reconciler.syncOnce(sinceCursor: nil)
        XCTAssertEqual(first.errors, [])
        XCTAssertTrue(env.cloud.requestDownload(syncId: requested))
        let stage = env.cloud.stagingRoot(syncId: requested)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        let partial = stage.appendingPathComponent("partial")
        try Data("bytes".utf8).write(to: partial)
        try await transport.delete(key: SyncKeys.payloadManifest(removed))
        for id in [requested, idle] {
            let key = SyncKeys.metadata(id)
            let reads = await transport.gets(key)
            await transport.beforeGet(key, number: reads + 1) { throw HttpSyncError("Transient metadata failure") }
        }
        let failed = await reconciler.syncOnce(sinceCursor: nil)
        XCTAssertTrue(failed.errors.contains { $0.contains(requested) })
        XCTAssertEqual(failed.downloadedPayloads, 0)
        let cold = HttpSyncCloudBooks(directory: env.scratch.appendingPathComponent("catalogue"))
        XCTAssertEqual(Set(cold.records.map(\.syncId)), Set([requested, idle]))
        XCTAssertNotNil(cold.record(syncId: requested)?.downloadError)
        XCTAssertEqual(try Data(contentsOf: partial), Data("bytes".utf8))
        XCTAssertTrue(cold.requestDownload(syncId: requested))
        let retry = await HttpSyncReconciler(transport: transport, cloudBooks: cold).syncOnce(sinceCursor: nil)
        XCTAssertEqual(retry.errors, [])
        XCTAssertEqual(retry.downloadedPayloads, 1)
        XCTAssertEqual(try BookStorage.loadAllBooks().compactMap(\.syncId), [requested])
    }

    @MainActor func testLargeMangaUsesSeparateManifestAndDownloadsOnlyOnRequest() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "oversized-manga"
        let parts = HttpSyncBookParts(threshold: 64, partBytes: 32)
        let codec = HttpSyncPayloadCodec(parts: parts)
        let source = env.scratch.appendingPathComponent(id)
        _ = try makeBook(id, root: source)
        _ = try await codec.uploadIfChanged(transport: transport, syncId: id, bookRoot: source,
                                            originalName: id, format: .mokuro)
        await transport.seed(SyncKeys.metadata(id), body: try metadata(id))
        let keys = try await transport.list(prefix: nil, since: nil, cursor: nil, limit: nil).keys.map(\.key)
        XCTAssertTrue(keys.contains("books/\(id)/payload.parts.v1"))
        XCTAssertFalse(keys.contains(SyncKeys.payloadManifest(id)))
        XCTAssertFalse(keys.contains(SyncKeys.payloadZip(id)))
        let partKeys = keys.filter { $0.hasPrefix("book-parts/v1/\(id)/") }
        XCTAssertGreaterThan(partKeys.count, 1)
        let reconciler = HttpSyncReconciler(transport: transport, cloudBooks: env.cloud, parts: parts)
        let listing = await reconciler.syncOnce(sinceCursor: nil)
        XCTAssertTrue(listing.errors.isEmpty, "\(listing.errors)")
        let initialDownloads = await transport.downloadedKeys()
        XCTAssertTrue(initialDownloads.isEmpty)
        XCTAssertTrue(env.cloud.requestDownload(syncId: id))
        let result = await reconciler.syncOnce(sinceCursor: nil)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertEqual(result.downloadedPayloads, 1)
        XCTAssertEqual(result.uploadedPayloads, 0)
        XCTAssertEqual(try BookStorage.loadAllBooks().compactMap(\.syncId), [id])
        let finalDownloads = await transport.downloadedKeys()
        XCTAssertEqual(finalDownloads.sorted(), partKeys.sorted())
        let steady = await reconciler.syncOnce(sinceCursor: nil)
        XCTAssertEqual(steady.uploadedPayloads + steady.downloadedPayloads, 0)
    }

    @MainActor func testLargeEPUBRejectsMissingAndCorruptPartsAndReassemblesInOrder() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "oversized-epub"
        let codec = HttpSyncPayloadCodec(parts: HttpSyncBookParts(threshold: 32, partBytes: 16))
        let source = env.scratch.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let contents = Data((0...255).map { UInt8($0) })
        try contents.write(to: source.appendingPathComponent("chapter.xhtml"))
        _ = try await codec.uploadIfChanged(transport: transport, syncId: id, bookRoot: source,
                                            originalName: id, format: .epub)
        let keys = HttpSyncPayloadKeys.forFormat(.epub, syncId: id, split: true)
        XCTAssertEqual(keys.manifest, "books/\(id)/epub.parts.v1")
        let manifest = try await codec.fetchManifest(transport: transport, keys: keys)
        let checksum = try XCTUnwrap(manifest).sha256
        let key = HttpSyncBookParts.prefix(id, digest: checksum) + "1.part"
        let fetched = try await transport.get(key: key)
        let good = try XCTUnwrap(fetched).body
        let destination = env.scratch.appendingPathComponent("restored")
        for replacement: Data? in [nil, Data(good.dropLast()), Data(repeating: 0, count: good.count)] {
            if let replacement { await transport.seed(key, body: replacement) }
            else { try await transport.delete(key: key) }
            do {
                _ = try await codec.downloadAndUnpack(transport: transport, syncId: id, keys: keys,
                                                       expectedFormat: .epub, targetDir: destination)
                XCTFail("An incomplete or corrupt archive was installed.")
            } catch is HttpSyncError {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
        await transport.seed(key, body: good)
        _ = try await codec.downloadAndUnpack(transport: transport, syncId: id, keys: keys,
                                               expectedFormat: .epub, targetDir: destination)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("chapter.xhtml")), contents)

        // A split archive has no standalone ZIP to probe when the same book is imported again.
        codec.markPayloadContentDirty(bookRoot: source)
        await transport.failListing()
        let uploaded = try await codec.uploadIfChanged(transport: transport, syncId: id, bookRoot: source,
                                                       originalName: id, format: .epub, listedSplit: true)
        XCTAssertFalse(uploaded)
        XCTAssertFalse(codec.hasPayloadContentDirty(bookRoot: source))
    }

    @MainActor func testOrdinaryBooksUseOnlyLegacyKeysAndConflictingManifestsAreNotApplied() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "usual-key"
        let source = env.scratch.appendingPathComponent("source")
        _ = try makeBook(id, root: source)
        let manifest = try await publish(id, root: source, transport: transport)
        let leaves = try await transport.list(prefix: nil, since: nil, cursor: nil, limit: nil).keys.map(\.key)
        XCTAssertEqual(Set(leaves), [SyncKeys.payloadZip(id), SyncKeys.payloadManifest(id)])
        let mixed = HttpSyncPayloadKeys.forFormat(.mokuro, syncId: id, split: true)
        await transport.seed(mixed.manifest, body: try JSONEncoder().encode(manifest))
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertTrue(result.errors.contains { $0.contains("Conflicting archive versions") }, "\(result.errors)")
        let downloads = await transport.downloadedKeys()
        XCTAssertTrue(downloads.isEmpty)
        XCTAssertTrue(try BookStorage.loadAllBooks().isEmpty)
    }

    @MainActor func testDirtyMatchingContentRequiresTheExactSingleZipBeforeAcknowledgement() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "dirty-matching"
        let source = env.scratch.appendingPathComponent(id), codec = HttpSyncPayloadCodec()
        _ = try makeBook(id, root: source)
        let manifest = try await publish(id, root: source, transport: transport)
        let keys = HttpSyncPayloadKeys.forFormat(.mokuro, syncId: id)
        let originalZip = try await transport.get(key: keys.zip)
        let originalManifest = try await transport.get(key: keys.manifest)
        let bytes = try XCTUnwrap(originalZip?.body), note = try XCTUnwrap(originalManifest?.body)
        let wrongSize = HttpSyncPayloadManifest(sha256: manifest.sha256, sizeBytes: manifest.sizeBytes + 1,
                                                originalName: id, format: .mokuro, contentSha256: manifest.contentSha256)
        // A replacement can stop after writing the ZIP. Reimporting the original book then
        // matches the old manifest, even though that book can no longer be downloaded.
        codec.markPayloadContentDirty(bookRoot: source)
        await transport.seed(keys.zip + ".other", body: bytes)
        let broken: [(Data?, Data)] = [
            (Data(repeating: 0, count: bytes.count), note),
            (bytes, try JSONEncoder().encode(wrongSize)),
            (nil, note)
        ]
        for (zip, body) in broken {
            if let zip { await transport.seed(keys.zip, body: zip) }
            else { try await transport.delete(key: keys.zip) }
            await transport.seed(keys.manifest, body: body)
            do {
                _ = try await codec.uploadIfChanged(transport: transport, syncId: id, bookRoot: source,
                                                    originalName: id, format: .mokuro)
                XCTFail("Acknowledged an archive that cannot be restored.")
            } catch is HttpSyncError {}
            XCTAssertTrue(codec.hasPayloadContentDirty(bookRoot: source))
            let currentZip = try await transport.get(key: keys.zip)
            let currentManifest = try await transport.get(key: keys.manifest)
            XCTAssertEqual(currentZip?.body, zip)
            XCTAssertEqual(currentManifest?.body, body)
        }
        await transport.seed(keys.zip, body: bytes)
        let uploaded = try await codec.uploadIfChanged(transport: transport, syncId: id, bookRoot: source,
                                                       originalName: id, format: .mokuro)
        XCTAssertFalse(uploaded)
        XCTAssertFalse(codec.hasPayloadContentDirty(bookRoot: source))
        await transport.failListing() // A clean book does not need the extra probe.
        let unchanged = try await codec.uploadIfChanged(transport: transport, syncId: id, bookRoot: source,
                                                        originalName: id, format: .mokuro)
        XCTAssertFalse(unchanged)
        let downloads = await transport.downloadedKeys()
        XCTAssertTrue(downloads.isEmpty)
    }

    @MainActor func testInterruptedSingleZipReplacementRetriesAndRestoresTheNewBook() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "interrupted-replacement"
        let original = env.scratch.appendingPathComponent("original")
        let source = env.scratch.appendingPathComponent("replacement")
        let target = env.scratch.appendingPathComponent("restored")
        let keys = HttpSyncPayloadKeys.forFormat(.mokuro, syncId: id)
        _ = try makeBook(id, root: original)
        let previous = try await publish(id, root: original, transport: transport)
        _ = try makeBook(id, root: source, version: "new")
        let expected = try Data(contentsOf: source.appendingPathComponent(FileNames.mokuro))
        let codec = HttpSyncPayloadCodec()
        codec.markPayloadContentDirty(bookRoot: source)
        await transport.beforePut(keys.manifest) { throw CancellationError() }
        do {
            _ = try await codec.uploadIfChanged(transport: transport, syncId: id, bookRoot: source,
                                                originalName: id, format: .mokuro)
            XCTFail("The manifest write should have been interrupted.")
        } catch is CancellationError {}
        let current = try await codec.fetchManifest(transport: transport, keys: keys)
        let zip = try await transport.get(key: keys.zip)
        XCTAssertEqual(current, previous)
        XCTAssertNotEqual(try XCTUnwrap(zip).etag, previous.sha256)
        do {
            _ = try await codec.downloadAndUnpack(transport: transport, syncId: id, keys: keys,
                                                   expectedFormat: .mokuro, targetDir: target)
            XCTFail("Restored an archive that did not match its manifest.")
        } catch is HttpSyncError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        let retry = HttpSyncPayloadCodec()
        XCTAssertTrue(retry.hasPayloadContentDirty(bookRoot: source))
        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent(FileNames.mokuro)), expected)
        let uploaded = try await retry.uploadIfChanged(transport: transport, syncId: id, bookRoot: source,
                                                       originalName: id, format: .mokuro)
        XCTAssertTrue(uploaded)
        XCTAssertFalse(retry.hasPayloadContentDirty(bookRoot: source))
        let restored = try await retry.downloadAndUnpack(transport: transport, syncId: id, keys: keys,
                                                         expectedFormat: .mokuro, targetDir: target)
        XCTAssertNotEqual(restored.contentSha256, previous.contentSha256)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(FileNames.mokuro)), expected)
        let inventory = try await transport.list(prefix: nil, since: nil, cursor: nil, limit: nil)
        XCTAssertEqual(Set(inventory.keys.map(\.key)), [keys.zip, keys.manifest])
    }

    @MainActor func testChangingAccountBetweenPartsDoesNotPublishABook() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "change-account"
        _ = try makeBook(id, root: env.books.appendingPathComponent(id))
        let account = ReconcileRaceFlight()
        await transport.onPart { account.current = false }
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud,
            parts: HttpSyncBookParts(threshold: 64, partBytes: 32),
            stillCurrent: { account.current }).syncOnce(sinceCursor: nil)
        let uploaded = try await transport.list(prefix: nil, since: nil, cursor: nil, limit: nil).keys.map(\.key)
        XCTAssertEqual(uploaded.filter { $0.hasPrefix("book-parts/") }.count, 1)
        XCTAssertFalse(uploaded.contains { $0.hasSuffix(".parts.v1") || $0.hasSuffix(".manifest") || $0.hasSuffix(".zip") })
        XCTAssertEqual(result.uploadedPayloads, 0)
        XCTAssertNil(result.newLastSyncedAt)
    }

    @MainActor func testQueuedMangaDeletedWhileEarlierMangaDownloadsCannotResurrect() async throws {
        let env = try prepare(), transport = ReconcileRaceKV()
        for id in ["queue-a", "queue-b"] {
            let source = env.scratch.appendingPathComponent(id)
            _ = try makeBook(id, root: source)
            let manifest = try await publish(id, root: source, transport: transport)
            await transport.seed(SyncKeys.metadata(id), body: try metadata(id))
            env.cloud.recordListed(syncId: id, manifest: manifest, shelfName: nil)
            XCTAssertTrue(env.cloud.requestDownload(syncId: id))
        }
        let tombstone = try metadata("queue-b", deleted: rfc3339(from: Date().addingTimeInterval(-1)))
        await transport.beforeDownload(SyncKeys.payloadZip("queue-a")) {
            await transport.seed(SyncKeys.metadata("queue-b"), body: tombstone)
        }
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertTrue(result.localLibraryChanged, "the first manga was installed")
        XCTAssertEqual(Set(try BookStorage.loadAllBooks().compactMap(\.syncId)), ["queue-a"])
        let downloads = await transport.downloadedKeys()
        XCTAssertFalse(downloads.contains(SyncKeys.payloadZip("queue-b")), "a queued tombstone is checked before downloading")
        let fetched = try await transport.get(key: SyncKeys.metadata("queue-b"))
        let remote = try XCTUnwrap(fetched)
        XCTAssertNotNil(try JSONDecoder().decode(HttpSyncMetadataBlob.self, from: remote.body).deletedAt)
        XCTAssertNil(env.cloud.record(syncId: "queue-b"))
    }

    @MainActor func testQueuedAndDownloadingNovelsRespectNewDeletions() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), codec = HttpSyncPayloadCodec()
        let original = "2026-01-01T00:00:00Z", deleted = rfc3339(from: Date().addingTimeInterval(-1))
        for id in ["novel-a", "novel-b", "novel-c"] {
            let source = env.scratch.appendingPathComponent(id)
            try Self.makeNovelFiles(at: source)
            _ = try await codec.uploadIfChanged(transport: transport, syncId: id, bookRoot: source, originalName: id, format: .epub)
            let live = HttpSyncMetadataBlob(title: id, contentType: .epub, importedAt: original, rev: 1)
            await transport.seed(SyncKeys.metadata(id), body: try JSONEncoder().encode(live))
        }
        // B is deleted after the initial listing while waiting behind A. C is
        // deleted by another device whose clock is a second behind this one.
        for (id, during) in [("novel-b", "novel-a"), ("novel-c", "novel-c")] {
            let marker = HttpSyncMetadataBlob(title: id, contentType: .epub, deletedAt: deleted, rev: 2)
            let body = try JSONEncoder().encode(marker)
            await transport.beforeDownload(SyncKeys.epubZip(during)) {
                await transport.seed(SyncKeys.metadata(id), body: body)
            }
        }
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertEqual(result.errors, [])
        XCTAssertEqual(try BookStorage.loadAllBooks().compactMap(\.syncId), ["novel-a"])
        let downloads = await transport.downloadedKeys()
        XCTAssertFalse(downloads.contains(SyncKeys.epubZip("novel-b")))
        XCTAssertTrue(downloads.contains(SyncKeys.epubZip("novel-c")))
        for id in ["novel-b", "novel-c"] {
            let remote = try await remoteMetadata(id, transport)
            XCTAssertEqual(remote.deletedAt, deleted, id)
        }
    }

    @MainActor func testDeletingALocalImportWhileTheNovelDownloadsSurvivesAnOfflineRetry() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), account = "a", id = "novel-deleted-here"
        let key = SyncKeys.metadata(id), deleted = "2026-02-01T00:00:00Z"
        let source = env.scratch.appendingPathComponent(id)
        try Self.makeNovelFiles(at: source)
        _ = try await HttpSyncPayloadCodec().uploadIfChanged(transport: transport, syncId: id, bookRoot: source,
                                                             originalName: id, format: .epub)
        let live = HttpSyncMetadataBlob(title: id, contentType: .epub, importedAt: "2026-01-01T00:00:00Z")
        await transport.seed(key, body: try JSONEncoder().encode(live))
        await transport.beforeDownload(SyncKeys.epubZip(id)) {
            // The local import and its removal both finish during the network wait.
            let local = env.books.appendingPathComponent(id)
            try Self.makeNovel(id, at: local)
            try BookStorage.delete(at: local)
            HttpSyncDeletedBookStore.record(account: account, syncId: id, title: id, contentType: .epub, deletedAt: deleted)
            HttpSyncRevisionStore.bumpForLocalEdit(key)
        }
        await transport.beforePut(key) { throw HttpSyncError("offline") }
        let sync = HttpSyncReconciler(transport: transport, account: account, cloudBooks: env.cloud)
        let first = await sync.syncOnce(sinceCursor: nil)
        XCTAssertTrue(first.errors.contains { $0.contains("offline") }, "\(first.errors)")
        XCTAssertTrue(try BookStorage.loadAllBooks().isEmpty)
        XCTAssertEqual(HttpSyncDeletedBookStore.all(account: account)[id]?.deletedAt, deleted)

        let retry = await sync.syncOnce(sinceCursor: nil)
        XCTAssertEqual(retry.errors, [])
        XCTAssertTrue(try BookStorage.loadAllBooks().isEmpty)
        let remote = try await remoteMetadata(id, transport)
        XCTAssertEqual(remote.deletedAt, deleted)
        XCTAssertTrue(HttpSyncDeletedBookStore.all(account: account).isEmpty)
    }

    @MainActor func testLocalDeletionStopsFreshAndResumedMangaFromLeavingStaging() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), account = "a", deleted = "2026-02-01T00:00:00Z"
        let ids = ["fresh-manga", "resumed-manga"]
        for id in ids {
            let source = env.scratch.appendingPathComponent(id), key = SyncKeys.metadata(id)
            _ = try makeBook(id, root: source, version: "new")
            let manifest = try await publish(id, root: source, transport: transport)
            await transport.seed(key, body: try metadata(id))
            env.cloud.recordListed(syncId: id, manifest: manifest, shelfName: nil)
            if id == "resumed-manga" {
                let staged = env.cloud.stagingRoot(syncId: id)
                _ = try makeBook(id, root: staged)
                _ = try await HttpSyncPayloadCodec().ensurePayloadContentSha(bookRoot: staged)
            }
            XCTAssertTrue(env.cloud.requestDownload(syncId: id))
            await transport.beforeDownload(SyncKeys.payloadZip(id)) {
                HttpSyncDeletedBookStore.record(account: account, syncId: id, title: id, contentType: .mokuro, deletedAt: deleted)
                HttpSyncRevisionStore.bumpForLocalEdit(key)
            }
        }
        let result = await HttpSyncReconciler(transport: transport, account: account, cloudBooks: env.cloud)
            .syncOnce(sinceCursor: nil)
        XCTAssertEqual(result.errors, [])
        XCTAssertTrue(try BookStorage.loadAllBooks().isEmpty)
        let downloads = await transport.downloadedKeys()
        for id in ids {
            XCTAssertTrue(downloads.contains(SyncKeys.payloadZip(id)), id)
            XCTAssertNil(env.cloud.record(syncId: id), id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: env.cloud.stagingRoot(syncId: id).path), id)
            let remote = try await remoteMetadata(id, transport)
            XCTAssertEqual(remote.deletedAt, deleted, id)
        }
        XCTAssertTrue(HttpSyncDeletedBookStore.all(account: account).isEmpty)
    }

    @MainActor func testDownloadsDoNotOverrideADeletionWaitingOnAnotherDevice() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), original = "2026-01-01T00:00:00Z"
        let novel = env.scratch.appendingPathComponent("novel")
        try Self.makeNovelFiles(at: novel)
        _ = try await HttpSyncPayloadCodec().uploadIfChanged(transport: transport, syncId: "novel", bookRoot: novel,
                                                             originalName: "novel", format: .epub)
        let manga = env.scratch.appendingPathComponent("manga")
        _ = try makeBook("manga", root: manga)
        let manifest = try await publish("manga", root: manga, transport: transport)
        env.cloud.recordListed(syncId: "manga", manifest: manifest, shelfName: nil)
        XCTAssertTrue(env.cloud.requestDownload(syncId: "manga"))
        for id in ["manga", "novel"] {
            let blob = HttpSyncMetadataBlob(title: id, contentType: id == "manga" ? .mokuro : .epub, importedAt: original)
            await transport.seed(SyncKeys.metadata(id), body: try JSONEncoder().encode(blob))
        }
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertEqual(result.errors, [])
        let installed = try BookStorage.loadAllBooks()
        XCTAssertEqual(Set(installed.compactMap(\.syncId)), ["manga", "novel"])
        for book in installed {
            let id = try XCTUnwrap(book.syncId)
            let remote = try await remoteMetadata(id, transport)
            XCTAssertEqual(book.importedAt, original, id)
            XCTAssertEqual(remote.importedAt, original, id)
            XCTAssertFalse(remote.acknowledgeIfNewer(thanDeletion: "2026-02-01T00:00:00Z",
                                                    key: SyncKeys.metadata(id), serverDate: nil), id)
        }
    }

    @MainActor func testTombstonePublishedDuringTransferPreventsInstallation() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "delete-during-transfer"
        let source = env.scratch.appendingPathComponent("source")
        _ = try makeBook(id, root: source)
        let manifest = try await publish(id, root: source, transport: transport)
        await transport.seed(SyncKeys.metadata(id), body: try metadata(id))
        env.cloud.recordListed(syncId: id, manifest: manifest, shelfName: "Manga")
        XCTAssertTrue(env.cloud.requestDownload(syncId: id))
        let tombstone = try metadata(id, shelf: "Manga", deleted: rfc3339Now())
        await transport.beforeDownload(SyncKeys.payloadZip(id)) {
            await transport.seed(SyncKeys.metadata(id), body: tombstone)
        }
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertFalse(result.localLibraryChanged, "a discarded staged copy never changed the library")
        XCTAssertTrue(try BookStorage.loadAllBooks().isEmpty)
        XCTAssertNil(env.cloud.record(syncId: id))
        XCTAssertTrue((BookStorage.loadShelves() ?? []).allSatisfy { $0.bookIds.isEmpty })
    }

    @MainActor private func checkShelfMoveDuringMetadataGet(number: Int) async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "shelf-race"
        let root = env.books.appendingPathComponent(id)
        let book = try makeBook(id, root: root)
        _ = try await publish(id, root: root, transport: transport)
        try Self.move(book, to: "Old", at: "2026-01-01T00:00:00Z", books: env.books)
        await transport.seed(SyncKeys.metadata(id), body: try metadata(id, shelf: "Remote"))
        await transport.beforeGet(SyncKeys.metadata(id), number: number) {
            try Self.move(book, to: "Local", at: "2030-01-01T00:00:00Z", books: env.books)
            // A different book's hook-created stamp must also survive the whole-map save.
            HttpSyncShelfStateStore.save(["another-book": .init(shelfName: "Other", updatedAt: "2030-01-01T00:00:00Z")])
        }
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertEqual(BookStorage.loadShelves()?.first(where: { $0.bookIds.contains(book.id) })?.name, "Local")
        XCTAssertEqual(HttpSyncShelfStateStore.load()[id], .init(shelfName: "Local", updatedAt: "2030-01-01T00:00:00Z"))
        XCTAssertNotNil(HttpSyncShelfStateStore.load()["another-book"])
        let fetched = try await transport.get(key: SyncKeys.metadata(id))
        let remote = try XCTUnwrap(fetched)
        XCTAssertEqual(try JSONDecoder().decode(HttpSyncMetadataBlob.self, from: remote.body).shelfName, "Local")
    }

    @MainActor func testNewLocalShelfMoveWinsDuringInboundMetadataGet() async throws {
        try await checkShelfMoveDuringMetadataGet(number: 2)
    }

    @MainActor func testNewLocalShelfMoveWinsDuringOutboundMetadataGet() async throws {
        try await checkShelfMoveDuringMetadataGet(number: 3)
    }

    @MainActor func testInvalidatedAccountCannotApplySuspendedMetadataGet() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "old-account"
        let root = env.books.appendingPathComponent(id)
        let book = try makeBook(id, root: root)
        _ = try await publish(id, root: root, transport: transport)
        try Self.move(book, to: "Local", at: "2026-01-01T00:00:00Z", books: env.books)
        await transport.seed(SyncKeys.metadata(id), body: try metadata(id, shelf: "Old account"))
        let account = ReconcileRaceFlight()
        await transport.beforeGet(SyncKeys.metadata(id), number: 2) { account.current = false }
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud,
                                             stillCurrent: { account.current }).syncOnce(sinceCursor: nil)
        XCTAssertTrue(result.errors.isEmpty, "account invalidation is an intentional stop")
        XCTAssertFalse(result.localLibraryChanged)
        XCTAssertNil(result.newLastSyncedAt)
        XCTAssertEqual(BookStorage.loadShelves()?.first(where: { $0.bookIds.contains(book.id) })?.name, "Local")
        XCTAssertEqual(HttpSyncShelfStateStore.load()[id]?.shelfName, "Local")
    }

    @MainActor func testLocalShelfMoveDuringMetadataPutIsImmediatelyRepairedOnServer() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "shelf-put-race"
        let root = env.books.appendingPathComponent(id)
        var book = try makeBook(id, root: root)
        book.importedAt = "2026-01-02T00:00:00Z"
        try BookStorage.save(book, inside: root, as: FileNames.metadata)
        _ = try await publish(id, root: root, transport: transport)
        await transport.seed(SyncKeys.metadata(id), body: try metadata(id, shelf: "Remote"))
        let movedBook = book
        await transport.beforePut(SyncKeys.metadata(id)) {
            try Self.move(movedBook, to: "Local", at: "2030-01-01T00:00:00Z", books: env.books)
        }
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        let fetched = try await transport.get(key: SyncKeys.metadata(id))
        let remote = try XCTUnwrap(fetched)
        XCTAssertEqual(try JSONDecoder().decode(HttpSyncMetadataBlob.self, from: remote.body).shelfName, "Local")
        XCTAssertEqual(BookStorage.loadShelves()?.first(where: { $0.bookIds.contains(book.id) })?.name, "Local")
        XCTAssertEqual(HttpSyncShelfStateStore.load()[id]?.updatedAt, "2030-01-01T00:00:00Z")
    }

    @MainActor func testStagedReplacementExposesTransferAndStopsWhenCancelled() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "staged-retry"
        let source = env.scratch.appendingPathComponent("new-source")
        _ = try makeBook(id, root: source, version: "new")
        let manifest = try await publish(id, root: source, transport: transport)
        await transport.seed(SyncKeys.metadata(id), body: try metadata(id))
        env.cloud.recordListed(syncId: id, manifest: manifest, shelfName: nil)
        let staged = env.cloud.stagingRoot(syncId: id)
        _ = try makeBook(id, root: staged)
        _ = try await HttpSyncPayloadCodec().ensurePayloadContentSha(bookRoot: staged)
        XCTAssertTrue(env.cloud.requestDownload(syncId: id))
        let flight = ReconcileRaceFlight()
        await transport.beforeDownload(SyncKeys.payloadZip(id)) {
            XCTAssertEqual(env.cloud.transferringSyncId, id, "the per-item Cancel action identifies this transfer")
            XCTAssertEqual(env.cloud.downloadState(syncId: id), .downloading(0))
            env.cloud.cancelRequest(syncId: id)
            flight.task?.cancel()
        }
        flight.task = Task { await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil) }
        let result = await flight.task!.value
        XCTAssertFalse(result.localLibraryChanged)
        XCTAssertTrue(try BookStorage.loadAllBooks().isEmpty)
        XCTAssertNil(env.cloud.transferringSyncId)
        XCTAssertEqual(env.cloud.downloadState(syncId: id), .available)
        let cancelled = await transport.cancelledDownloads()
        XCTAssertEqual(cancelled, [SyncKeys.payloadZip(id)])
    }

    /// Connects the app's own settings to an address nothing listens on, for edits that publish.
    /// Returns the account those edits belong to.
    @MainActor @discardableResult private func connect(_ token: String) -> String {
        let settings = HttpSyncSettingsStore.shared, previous = settings.baseURL
        settings.baseURL = "http://localhost:9/\(UUID().uuidString)"
        settings.token = token
        addTeardownBlock {
            await MainActor.run {
                HttpSyncManager.shared.suspendPolling()
                settings.token = ""
                settings.baseURL = previous
            }
        }
        return settings.currentConfig().account
    }

    @MainActor private func remoteMetadata(_ id: String, _ transport: ReconcileRaceKV) async throws -> HttpSyncMetadataBlob {
        let fetched = try await transport.get(key: SyncKeys.metadata(id))
        return try JSONDecoder().decode(HttpSyncMetadataBlob.self, from: try XCTUnwrap(fetched).body)
    }

    /// Sync installs a novel under its sync ID, so an import of the same file could add a second
    /// copy with that ID. Deleting one copy published a deletion that removed the other everywhere.
    @MainActor func testDeletingOneOfTwoCopiesDoesNotDeleteTheSyncedBook() throws {
        let env = try prepare(), account = connect("duplicate-copies")
        for folder in ["dup", "dup_"] {
            let root = env.books.appendingPathComponent(folder)
            _ = try makeBook("dup", root: root)
            try BookStorage.save(BookMetadata(title: "dup", cover: nil, folder: folder, lastAccess: .now, contentType: .mokuro, syncId: "dup"),
                                 inside: root, as: FileNames.metadata)
        }
        let shelf = BookshelfViewModel()
        shelf.loadBooks()
        XCTAssertEqual(shelf.books.compactMap(\.syncId), ["dup", "dup"])
        shelf.deleteBook(try XCTUnwrap(shelf.books.first { $0.folder == "dup_" }))
        XCTAssertEqual(try BookStorage.loadAllBooks().map(\.folder), ["dup"])
        XCTAssertTrue(HttpSyncDeletedBookStore.all(account: account).isEmpty, "the remaining copy is still the synced book")
        shelf.deleteBook(try XCTUnwrap(shelf.books.first))
        XCTAssertEqual(HttpSyncDeletedBookStore.all(account: account).keys.sorted(), ["dup"], "deleting the last copy is a deletion")
    }

    /// Choosing kept the book as it was then. After a sync had moved it, nothing was deleted.
    @MainActor func testChosenBooksAreDeletedAfterASyncChangedThem() throws {
        let env = try prepare()
        connect("chosen-books")
        for id in ["one", "two", "three"] { _ = try makeBook(id, root: env.books.appendingPathComponent(id)) }
        let shelf = BookshelfViewModel()
        shelf.loadBooks()
        let chosen = Set(shelf.books.filter { $0.syncId != "three" }.map(\.id))
        var changed = try XCTUnwrap(shelf.books.first { $0.syncId == "one" })
        changed.lastAccess = .now
        changed.importedAt = rfc3339Now()
        try BookStorage.save(changed, inside: env.books.appendingPathComponent("one"), as: FileNames.metadata)
        shelf.loadBooks()
        shelf.deleteBooks(chosen)
        XCTAssertEqual(try BookStorage.loadAllBooks().map(\.folder), ["three"])
        XCTAssertEqual(shelf.books.map(\.folder), ["three"])
    }

    @MainActor func testStaleShelfDeletionKeepsReplacementAndQueuesNoTombstone() throws {
        let env = try prepare(), account = connect("stale-shelf")
        let root = env.books.appendingPathComponent("shared")
        let old = try makeBook("shared", root: root)
        let shelf = BookshelfViewModel()
        shelf.loadBooks()
        // Keep the same date and size, as a restored folder may do.
        let metadata = root.appendingPathComponent(FileNames.metadata)
        let files = FileManager.default
        let attributes = try files.attributesOfItem(atPath: metadata.path)
        let modified = try XCTUnwrap(attributes[.modificationDate] as? Date)
        let replacement = try makeBook("shared", root: root)
        try files.setAttributes([.modificationDate: modified], ofItemAtPath: metadata.path)
        XCTAssertNotEqual(replacement.id, old.id)
        shelf.deleteBook(old)
        XCTAssertTrue(shelf.shouldShowError)
        XCTAssertEqual(BookStorage.loadMetadata(root: root)?.id, replacement.id)
        XCTAssertEqual(shelf.books.map(\.id), [replacement.id])
        XCTAssertTrue(HttpSyncDeletedBookStore.all(account: account).isEmpty)
    }

    @MainActor func testStaleMarkReadPreservesReplacementBookmarkAndBothJournals() throws {
        let env = try prepare(), root = env.books.appendingPathComponent("reused")
        let oldID = UUID().uuidString.lowercased(), newID = UUID().uuidString.lowercased()
        let old = try makeBook(oldID, root: root)
        let shelf = BookshelfViewModel()
        shelf.loadBooks()
        let metadata = root.appendingPathComponent(FileNames.metadata)
        let files = FileManager.default
        let attributes = try files.attributesOfItem(atPath: metadata.path)
        let modified = try XCTUnwrap(attributes[.modificationDate] as? Date)
        let replacement = try makeBook(newID, root: root)
        try files.setAttributes([.modificationDate: modified], ofItemAtPath: metadata.path)
        let pageThree = Bookmark(chapterIndex: 2, progress: 0.015, characterCount: 3, lastModified: nil)
        try BookStorage.save(BookInfo(characterCount: 200, chapterInfo: [:]), inside: root, as: FileNames.bookinfo)
        try BookStorage.save(pageThree, inside: root, as: FileNames.bookmark)
        let positions = ReadingPositionRepository.shared
        let beforeOld = positions.snapshot(bookId: oldID), beforeNew = positions.snapshot(bookId: newID)

        shelf.markRead(book: old)

        XCTAssertEqual(BookStorage.loadBookmark(root: root), pageThree)
        XCTAssertEqual(positions.snapshot(bookId: oldID), beforeOld)
        XCTAssertEqual(positions.snapshot(bookId: newID), beforeNew)
        XCTAssertTrue(shelf.shouldShowError)
        XCTAssertEqual(shelf.books.map(\.id), [replacement.id])
    }

    @MainActor func testStaleShelfMoveDoesNotReinsertRemovedBookOrPublishItsPlacement() throws {
        let env = try prepare(), root = env.books.appendingPathComponent("reused")
        let old = try makeBook("old", root: root)
        let shelf = BookshelfViewModel()
        shelf.createShelf(name: "Reading list")
        shelf.loadBooks()
        let replacement = try makeBook("new", root: root)

        shelf.moveBook(old.id, to: "Reading list")

        XCTAssertEqual(BookStorage.loadShelves()?.first?.bookIds, [])
        XCTAssertNil(HttpSyncShelfStateStore.load()["old"])
        XCTAssertTrue(shelf.shouldShowError)
        XCTAssertEqual(shelf.books.map(\.id), [replacement.id])
    }

    @MainActor func testOpeningShelfBookChecksIdentityAndRefreshesLegacyMetadata() throws {
        let env = try prepare(), root = env.books.appendingPathComponent("reused")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let legacy = BookMetadata(title: "Novel", cover: nil, folder: root.lastPathComponent, lastAccess: .now)
        let shelf = BookshelfViewModel()
        try BookStorage.save(legacy, inside: root, as: FileNames.metadata)
        XCTAssertEqual(shelf.bookForReading(legacy), legacy)
        var updated = legacy
        updated.syncId = "updated"
        updated.cover = "Books/reused/cover.jpg"
        try BookStorage.save(updated, inside: root, as: FileNames.metadata)
        XCTAssertEqual(shelf.bookForReading(legacy), updated)
        XCTAssertFalse(shelf.shouldShowError)

        let replacement = BookMetadata(title: "Other", cover: nil, folder: root.lastPathComponent, lastAccess: .now)
        try BookStorage.save(replacement, inside: root, as: FileNames.metadata)
        XCTAssertNil(shelf.bookForReading(legacy))
        XCTAssertTrue(shelf.shouldShowError)
        XCTAssertEqual(BookStorage.loadMetadata(root: root)?.id, replacement.id)
        XCTAssertEqual(shelf.bookForReading(replacement)?.id, replacement.id)
    }

    @MainActor func testBulkShelfMoveSkipsReplacementAndKeepsOtherSelections() throws {
        let env = try prepare(), root = env.books.appendingPathComponent("reused")
        let old = try makeBook("old", root: root)
        let retained = try makeBook("kept", root: env.books.appendingPathComponent("kept"))
        let shelf = BookshelfViewModel()
        shelf.createShelf(name: "Reading list")
        shelf.loadBooks()
        _ = try makeBook("new", root: root)
        shelf.moveBooks([old.id, retained.id], to: "Reading list")
        XCTAssertTrue(shelf.shouldShowError)
        XCTAssertEqual(BookStorage.loadShelves()?.first?.bookIds, [retained.id])
        let changes = HttpSyncShelfStateStore.load()
        XCTAssertNil(changes["old"])
        XCTAssertNil(changes["new"])
        XCTAssertEqual(changes["kept"]?.shelfName, "Reading list")
    }

    @MainActor func testStaleEPUBMatchDoesNotReadOrReplaceAnotherBooksMatch() async throws {
        let env = try prepare(), root = env.books.appendingPathComponent("reused")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let old = BookMetadata(title: "Old", cover: nil, folder: root.lastPathComponent, lastAccess: .now)
        let replacement = BookMetadata(title: "New", cover: nil, folder: root.lastPathComponent, lastAccess: .now)
        let shelf = BookshelfViewModel()
        try BookStorage.save(old, inside: root, as: FileNames.metadata)
        try BookStorage.save(SasayakiMatchData(matches: [], unmatched: 3), inside: root, as: FileNames.sasayakiMatch)
        XCTAssertEqual(shelf.loadSasayakiMatch(book: old)?.unmatched, 3)
        try BookStorage.save(replacement, inside: root, as: FileNames.metadata)
        try BookStorage.save(SasayakiMatchData(matches: [], unmatched: 7), inside: root, as: FileNames.sasayakiMatch)
        XCTAssertNil(shelf.loadSasayakiMatch(book: old))
        do {
            _ = try await shelf.runSasayakiMatch(book: old, srtURL: env.scratch.appendingPathComponent("missing.srt"),
                                                searchWindow: 100)
            XCTFail("The old match sheet should have expired")
        } catch BookshelfActionError.bookChanged { }
        XCTAssertEqual(shelf.loadSasayakiMatch(book: replacement)?.unmatched, 7)
    }

    func testAnImportDateFromAWrongClockUndoesNoDeletion() {
        let now = Date(), stamp = { rfc3339(from: now.addingTimeInterval($0)) }
        let dates = ImportDates(now: now, serverDates: [nil, stamp(-60)])
        XCTAssertTrue(dates.importedSince(stamp(-10), deletedAt: stamp(-20)))
        XCTAssertFalse(dates.importedSince(stamp(-20), deletedAt: stamp(-10)))
        XCTAssertFalse(dates.importedSince(stamp(86_400), deletedAt: stamp(-10)))
        XCTAssertFalse(dates.importedSince(nil, deletedAt: stamp(-10)))
        // The server was written in this device's future, so it is this device that is behind.
        let behind = ImportDates(now: now, serverDates: [stamp(86_400)])
        XCTAssertTrue(behind.importedSince(stamp(86_400), deletedAt: stamp(-10)))
    }

    @MainActor func testABookImportedWithAFastClockCanBeDeletedElsewhere() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "fast-clock"
        var book = try makeBook(id, root: env.books.appendingPathComponent(id))
        book.importedAt = rfc3339(from: Date().addingTimeInterval(30 * 86_400))
        try BookStorage.save(book, inside: env.books.appendingPathComponent(id), as: FileNames.metadata)
        await transport.seed(SyncKeys.metadata(id), body: try metadata(id, deleted: rfc3339(from: Date().addingTimeInterval(-60))))
        _ = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertTrue(try BookStorage.loadAllBooks().isEmpty)
        let remote = try await remoteMetadata(id, transport)
        XCTAssertNotNil(remote.deletedAt)
    }

    @MainActor func testDeletionsStayWithTheAccountTheyWereMadeIn() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "mine"
        // Builds before accounts were recorded kept one list for whichever account came next.
        let earlier = [id: HttpSyncDeletedBookRecord(title: id, contentType: .mokuro, deletedAt: rfc3339Now())]
        try BookStorage.save(earlier, inside: env.books, as: ".http_sync_deleted_books.json")
        let account = connect("first-account")
        XCTAssertTrue(HttpSyncDeletedBookStore.all(account: account).isEmpty)

        let source = env.scratch.appendingPathComponent("source")
        _ = try makeBook(id, root: source)
        _ = try await publish(id, root: source, transport: transport)
        await transport.seed(SyncKeys.metadata(id), body: try metadata(id))
        _ = try makeBook(id, root: env.books.appendingPathComponent(id))
        let shelf = BookshelfViewModel()
        shelf.loadBooks()
        shelf.deleteBook(try XCTUnwrap(shelf.books.first))
        XCTAssertEqual(HttpSyncDeletedBookStore.all(account: account).keys.sorted(), [id])

        let other = await HttpSyncReconciler(transport: transport, account: "another-account", cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertTrue(other.errors.isEmpty, "\(other.errors)")
        var remote = try await remoteMetadata(id, transport)
        XCTAssertNil(remote.deletedAt, "another account keeps its copy")
        XCTAssertNotNil(env.cloud.record(syncId: id))
        XCTAssertEqual(HttpSyncDeletedBookStore.all(account: account).keys.sorted(), [id], "it still waits for its own account")

        let own = await HttpSyncReconciler(transport: transport, account: account, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertTrue(own.errors.isEmpty, "\(own.errors)")
        remote = try await remoteMetadata(id, transport)
        XCTAssertNotNil(remote.deletedAt)
        XCTAssertTrue(HttpSyncDeletedBookStore.all(account: account).isEmpty)

        // Freeing space while signed out must not delete books from the next account.
        HttpSyncSettingsStore.shared.token = ""
        _ = try makeBook("offline", root: env.books.appendingPathComponent("offline"))
        shelf.loadBooks()
        shelf.deleteBook(try XCTUnwrap(shelf.books.first))
        XCTAssertTrue(try BookStorage.loadAllBooks().isEmpty)
        let staged = try Data(contentsOf: env.books.appendingPathComponent(".http_sync_deleted_books.json"))
        XCTAssertFalse(String(decoding: staged, as: UTF8.self).contains("offline"))
    }

    @MainActor func testABookImportedElsewhereAfterItsDeletionHereComesBack() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "imported-again"
        let source = env.scratch.appendingPathComponent("source")
        _ = try makeBook(id, root: source)
        _ = try await publish(id, root: source, transport: transport)
        await transport.seed(SyncKeys.metadata(id), body: try metadata(id)) // imported 2026-01-01
        HttpSyncDeletedBookStore.record(account: "a", syncId: id, title: id, contentType: .mokuro, deletedAt: "2025-12-31T00:00:00Z")
        let result = await HttpSyncReconciler(transport: transport, account: "a", cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        let remote = try await remoteMetadata(id, transport)
        XCTAssertNil(remote.deletedAt)
        XCTAssertNotNil(env.cloud.record(syncId: id), "the same pass lists it again")
        XCTAssertTrue(HttpSyncDeletedBookStore.all(account: "a").isEmpty)
    }

    @MainActor func testPendingDeletionLosesToNewerRemoteImportAfterListing() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "late-remote"
        let key = SyncKeys.metadata(id), fresh = try metadata(id)
        HttpSyncDeletedBookStore.record(account: "a", syncId: id, title: id, contentType: .mokuro,
                                        deletedAt: "2025-12-31T00:00:00Z")
        // The other device imports after LIST. Our first GET sees the newer live book.
        await transport.beforeGet(key, number: 1) { await transport.seed(key, body: fresh) }
        let result = await HttpSyncReconciler(transport: transport, account: "a", cloudBooks: env.cloud)
            .syncOnce(sinceCursor: nil)
        XCTAssertEqual(result.errors, [])
        XCTAssertEqual(result.uploadedMetadata, 0)
        let remote = try await transport.get(key: key)
        XCTAssertEqual(remote?.body, fresh)
        XCTAssertTrue(HttpSyncDeletedBookStore.all(account: "a").isEmpty)
        XCTAssertEqual(HttpSyncRevisionStore.current(key).baseRev, 1)
    }

    @MainActor func testPublishedAndPendingDeletesAllowNewerOppositeFormatImports() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), account = "a"
        let published = "was-epub", pending = "was-manga", deleted = "2025-12-31T00:00:00Z"
        HttpSyncDeletedBookStore.record(account: account, syncId: published, title: published, contentType: .epub, deletedAt: deleted)
        let upload = HttpSyncManager.MetadataUpload(
            syncId: published, title: published, contentType: .epub, shelfName: nil, shelfUpdatedAt: nil,
            importedAt: nil, deletedAt: deleted, localRev: HttpSyncRevisionStore.bumpForLocalEdit(SyncKeys.metadata(published))
        )
        let ok = await HttpSyncManager.pushMetadata(transport: transport, upload: upload, account: account)
        XCTAssertTrue(ok)
        XCTAssertNil(HttpSyncDeletedBookStore.all(account: account)[published])
        let tombstone = try await remoteMetadata(published, transport)
        XCTAssertEqual(tombstone.deletedAt, deleted)
        _ = try makeBook(published, root: env.books.appendingPathComponent(published))
        HttpSyncDeletedBookStore.record(account: account, syncId: pending, title: pending, contentType: .mokuro, deletedAt: deleted)
        try Self.makeNovel(pending, at: env.books.appendingPathComponent(pending))
        let result = await HttpSyncReconciler(transport: transport, account: account, cloudBooks: env.cloud)
            .syncOnce(sinceCursor: nil)
        XCTAssertEqual(result.errors, [])
        XCTAssertTrue(HttpSyncDeletedBookStore.all(account: account).isEmpty)
        let manga = try await remoteMetadata(published, transport), novel = try await remoteMetadata(pending, transport)
        XCTAssertEqual(manga.contentType, .mokuro)
        XCTAssertEqual(novel.contentType, .epub)
        XCTAssertNil(manga.deletedAt)
        XCTAssertNil(novel.deletedAt)
    }

    @MainActor func testReplacementPreflightWaitsForMetadataBeforeSendingStatisticsAndBookmarkMap() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "replacement"
        let maps = HttpSyncBatchState(booksDirectory: env.books, pendingScope: { "" })
        _ = try await maps.publishMaps(transport: transport, acknowledgedLegacyEtags: [:])
        let root = env.books.appendingPathComponent(id)
        let book = try makeBook(id, root: root)
        let deletion = HttpSyncMetadataBlob(title: id, contentType: .epub, deletedAt: "2025-12-31T00:00:00Z", rev: 2)
        await transport.seed(SyncKeys.metadata(id), body: try JSONEncoder().encode(deletion))
        let page = Bookmark(chapterIndex: 2, progress: 0.25, characterCount: 3, lastModified: Date())
        try BookStorage.save(page, inside: root, as: FileNames.bookmark)
        maps.queueBookmark(book: book)
        let device = ReadingDevice(id: "ios", name: "iOS")
        var row = Statistics.empty(title: id, day: "2026-02-01", device: device)
        row.readingTime = 60
        row.charactersRead = 50
        row.lastStatisticModified = 60
        try ReadingStatisticsStore.save([row], root: root, scheduleSync: false)
        let suite = "replacement-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let lane = HttpStatisticsLane(directory: env.books, device: device, defaults: defaults)
        let key = "books/\(id)/statistics"
        for interrupt in [true, false] {
            let tracked = HttpSyncWriteTrackingTransport(base: transport)
            // Match the manager's order, including a retry after the conditional PUT fails.
            let preflight = try await maps.syncMaps(transport: tracked)
            XCTAssertTrue(preflight.otherChanged)
            XCTAssertEqual(preflight.uploadedBookmarks, 0)
            XCTAssertTrue(maps.hasPending)
            XCTAssertFalse(preflight.remoteBookmarkIDs.contains(id))
            let errors = await lane.run(transport: tracked, listing: preflight.statisticsMetadata, flush: true, retryFailed: true)
            XCTAssertEqual(errors, [])
            let early = try await transport.get(key: key)
            XCTAssertNil(early)
            let month = BookSyncStatistics.shardKey(device: device.id, month: "2026-02")
            let earlyMonth = try await transport.get(key: month)
            XCTAssertNil(earlyMonth)
            if interrupt {
                await transport.beforePut(SyncKeys.metadata(id)) { throw HttpSyncError("Interrupted replacement") }
            }
            let result = await HttpSyncReconciler(transport: tracked, exchangeLegacyBookmarks: preflight.needsBootstrap,
                                                  cloudBooks: env.cloud, remoteBookmarkIDs: preflight.remoteBookmarkIDs)
                .syncOnce(sinceCursor: nil)
            let latest = try await remoteMetadata(id, transport)
            let published = try await transport.get(key: key)
            if interrupt {
                XCTAssertFalse(result.errors.isEmpty)
                XCTAssertEqual(latest, deletion)
                XCTAssertNil(published)
            } else {
                XCTAssertEqual(result.errors, [])
                XCTAssertEqual(latest.contentType, .mokuro)
                XCTAssertNil(latest.deletedAt)
                XCTAssertNotNil(published)
                let etags = try await maps.observeLegacyEtags(transport: tracked)
                let expected = try XCTUnwrap(tracked.expectedLegacyEtags(after: preflight.observedLegacyEtags))
                XCTAssertEqual(etags, expected)
                _ = try await maps.publishMaps(transport: tracked, acknowledgedLegacyEtags: expected)
                XCTAssertFalse(maps.hasPending)
                let readsBefore = await transport.gets(SyncKeys.metadata(id))
                let converged = try await maps.syncMaps(transport: tracked)
                let readsAfter = await transport.gets(SyncKeys.metadata(id))
                XCTAssertEqual(readsAfter, readsBefore, "Matching archives should need no per-book metadata reads.")
                XCTAssertTrue(converged.remoteBookmarkIDs.contains(id))
                XCTAssertFalse(converged.otherChanged)
            }
        }
    }

    @MainActor func testOppositeEditionBookmarkMapCannotApplyToReplacement() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "incompatible-map"
        let maps = HttpSyncBatchState(booksDirectory: env.books)
        _ = try await maps.publishMaps(transport: transport, acknowledgedLegacyEtags: [:])
        let root = env.books.appendingPathComponent(id)
        _ = try makeBook(id, root: root)
        var stale = try XCTUnwrap(BookStorage.loadMetadata(root: root))
        stale.contentType = .epub // The actual directory is still a manga.
        try BookStorage.save(stale, inside: root, as: FileNames.metadata)
        let old = "2025-12-31T00:00:00Z"
        let deletion = HttpSyncMetadataBlob(title: id, contentType: .epub, deletedAt: old, rev: 2)
        let page = HttpSyncBookmarkBlob(chapterIndex: 4, progress: 0.45, characterCount: 98, lastModified: old, rev: 1)
        let entry = HttpSyncBookmarkMapEntry(etag: "old", lastModified: old, value: page)
        await transport.seed(SyncKeys.metadata(id), body: try JSONEncoder().encode(deletion))
        await transport.seed(httpSyncBookmarksMapPrefix + "peer.json", body: try JSONEncoder().encode([id: entry]))
        try await transport.delete(key: httpSyncBooksMapKey)
        let preflight = try await maps.syncMaps(transport: transport)
        XCTAssertTrue(preflight.needsBootstrap)
        XCTAssertTrue(preflight.remoteBookmarkIDs.contains(id))
        XCTAssertEqual(preflight.downloadedBookmarks, 0)
        XCTAssertNil(BookStorage.loadBookmark(root: root))
        let result = await HttpSyncReconciler(transport: transport, exchangeLegacyBookmarks: preflight.needsBootstrap, cloudBooks: env.cloud,
                                              remoteBookmarkIDs: preflight.remoteBookmarkIDs).syncOnce(sinceCursor: nil)
        XCTAssertTrue(result.errors.contains { $0.contains(id) && $0.contains("EPUB") })
        XCTAssertNil(BookStorage.loadBookmark(root: root))
        let latest = try await remoteMetadata(id, transport)
        XCTAssertEqual(latest, deletion)
    }

    @MainActor func testOldPositionJournalBlocksReplacementEvenWithoutBookmarkMaps() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "old-journal"
        let root = env.books.appendingPathComponent(id)
        _ = try makeBook(id, root: root)
        let deletion = HttpSyncMetadataBlob(title: id, contentType: .epub, deletedAt: "2025-12-31T00:00:00Z", rev: 2)
        await transport.seed(SyncKeys.metadata(id), body: try JSONEncoder().encode(deletion))
        let key = ReadingPositionProtocol.prefix + id + "/peer.json"
        await transport.seed(key, body: Data("{}".utf8))
        let device = ReadingDevice(id: "ios", name: "iOS")
        let store = ReadingPositionRepository(directory: env.scratch.appendingPathComponent("positions"), device: device)
        let maps = HttpSyncBatchState(booksDirectory: env.books, positions: store)
        let preflight = try await maps.syncMaps(transport: transport)
        XCTAssertTrue(preflight.needsBootstrap)
        XCTAssertTrue(preflight.remoteBookmarkIDs.contains(id))
        XCTAssertTrue(preflight.deferredEditions.contains(id))
        let lane = HttpReadingPositionLane(store: store, booksDirectory: env.books)
        _ = await lane.run(transport: transport, listing: preflight.statisticsMetadata, scope: "",
                           deferredEditions: preflight.deferredEditions)
        let reads = await transport.gets(key)
        XCTAssertEqual(reads, 0)
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud,
                                              remoteBookmarkIDs: preflight.remoteBookmarkIDs).syncOnce(sinceCursor: nil)
        XCTAssertTrue(result.errors.contains { $0.contains(id) && $0.contains("EPUB") })
        let latest = try await remoteMetadata(id, transport)
        XCTAssertEqual(latest, deletion)
    }

    @MainActor func testIncompatibleStatisticsInSharedMonthDoNotBlockOtherBooks() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), conflict = "a-old-edition", valid = "z-current"
        let oldRoot = env.books.appendingPathComponent(conflict), newRoot = env.books.appendingPathComponent(valid)
        _ = try makeBook(conflict, root: oldRoot)
        _ = try makeBook(valid, root: newRoot)
        let deletion = HttpSyncMetadataBlob(title: conflict, contentType: .epub, deletedAt: "2025-12-31T00:00:00Z", rev: 2)
        await transport.seed(SyncKeys.metadata(conflict), body: try JSONEncoder().encode(deletion))
        var row = Statistics.empty(title: valid, day: "2026-02-02", device: ReadingDevice(id: "peer", name: "peer"))
        row.readingTime = 120
        row.lastStatisticModified = 120
        let month = HttpStatisticsShard(deviceId: "peer", month: "2026-02", books: [
            conflict: HttpStatisticsShardBook(title: conflict, contentType: "Epub", reading: [row]),
            valid: HttpStatisticsShardBook(title: valid, contentType: "Mokuro", reading: [row])
        ])
        let key = HttpStatisticsLane.prefix + "peer/2026-02.json"
        let original = try JSONEncoder().encode(month)
        await transport.seed(key, body: original)
        let preflight = try await HttpSyncBatchState(booksDirectory: env.books).syncMaps(transport: transport)
        let suite = "incompatible-month-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let lane = HttpStatisticsLane(directory: env.books, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults)
        let errors = await lane.run(transport: transport, listing: preflight.statisticsMetadata, flush: true, retryFailed: true)
        XCTAssertTrue(errors.contains { $0.contains(conflict) })
        XCTAssertTrue(try ReadingStatisticsStore.strictReading(root: oldRoot).isEmpty)
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: newRoot), [row])
        let preserved = try await transport.get(key: key)
        XCTAssertEqual(preserved?.body, original)
        let legacy = try await transport.get(key: "books/\(conflict)/statistics")
        XCTAssertNil(legacy)
    }

    @MainActor func testFullReconciliationCannotUndoAMonthlyEditionConflict() async throws {
        let env = try prepare(), kv = ReconcileRaceKV(), id = "reused-book"
        let root = env.books.appendingPathComponent(id)
        _ = try makeBook(id, root: root)
        let device = ReadingDevice(id: "ios", name: "iOS")
        var old = Statistics.empty(title: id, day: "2026-02-02", device: ReadingDevice(id: "peer", name: "peer"))
        old.readingTime = 600
        old.lastStatisticModified = 600
        let month = HttpStatisticsLane.prefix + "peer/2026-02.json"
        let key = BookSyncStatistics.legacyKey(id, manga: false)
        let legacy = try JSONEncoder().encode(ReadingStatisticsBlob(syncId: id, entries: [old]))
        await kv.seed(key, body: legacy)
        let peer = HttpStatisticsShard(deviceId: "peer", month: "2026-02", books: [
            id: HttpStatisticsShardBook(contentType: "Epub", reading: [old])
        ])
        await kv.seed(month, body: try JSONEncoder().encode(peer))
        let suite = "full-edition-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let maps = HttpSyncBatchState(booksDirectory: env.books)
        // First GET fails, then the peer's wrong edition is seen, then the
        // month disappears. No pass may reopen the unchanged legacy record.
        await kv.beforeGet(month, number: 1) { throw HttpSyncError("Interrupted") }
        for pass in 0...2 {
            if pass == 2 { try await kv.delete(key: month) }
            let preflight = try await maps.syncMaps(transport: kv)
            let lane = HttpStatisticsLane(directory: env.books, device: device, defaults: defaults)
            var access: LegacyStatisticsAccess?
            _ = await lane.run(transport: kv, listing: preflight.statisticsMetadata, flush: true, retryFailed: true,
                               onLegacyAccess: { access = $0 })
            XCTAssertFalse(try XCTUnwrap(access).allows(id))
            _ = await HttpSyncReconciler(transport: kv, exchangeLegacyBookmarks: preflight.needsBootstrap,
                cloudBooks: env.cloud, remoteBookmarkIDs: preflight.remoteBookmarkIDs, legacyAccess: access)
                .syncOnce(sinceCursor: nil)
            XCTAssertTrue(try ReadingStatisticsStore.strictReading(root: root).isEmpty)
            let saved = try await kv.get(key: key)
            XCTAssertEqual(saved?.body, legacy)
        }
    }

    @MainActor func testFirstDownloadChecksMonthAgainstRemoteEditionBeforeLegacyMerge() async throws {
        let env = try prepare(), kv = ReconcileRaceKV(), id = "first-download"
        let device = ReadingDevice(id: "ios", name: "iOS")
        var old = Statistics.empty(title: id, day: "2026-02-01", device: ReadingDevice(id: "peer", name: "peer"))
        old.readingTime = 600
        old.lastStatisticModified = 600
        var other = Statistics.empty(title: id, day: "2026-02-02", device: ReadingDevice(id: "peer", name: "peer"))
        other.readingTime = 400
        other.lastStatisticModified = 400
        let month = HttpStatisticsLane.prefix + "peer/2026-02.json"
        let key = BookSyncStatistics.legacyKey(id, manga: false)
        let peer = HttpStatisticsShard(deviceId: "peer", month: "2026-02", books: [
            id: HttpStatisticsShardBook(contentType: "Epub", reading: [old])
        ])
        await kv.seed(month, body: try JSONEncoder().encode(peer))
        await kv.seed(SyncKeys.metadata(id), body: try metadata(id))
        await kv.seed(key, body: try JSONEncoder().encode(ReadingStatisticsBlob(syncId: id, entries: [other])))
        let metadata = try await kv.list(prefix: nil, since: nil, cursor: nil, limit: nil)
        let lane = HttpStatisticsLane(directory: env.books, device: device)
        var access: LegacyStatisticsAccess?
        _ = await lane.run(transport: kv, listing: Dictionary(uniqueKeysWithValues: metadata.keys.map { ($0.key, $0) }),
                           flush: true, onLegacyAccess: { access = $0 })
        let gate = try XCTUnwrap(access)
        XCTAssertFalse(gate.allows(id, format: .epub))
        XCTAssertFalse(gate.allows(id, format: .mokuro, afterMetadata: true))
        let kept = try XCTUnwrap(StatisticsHistory.roots(directory: env.books).first)
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: kept.root).map(\.dateKey), [old.dateKey])
    }

    @MainActor func testPromotingAnotherEditionDuringLegacyGetDoesNotMixRows() async throws {
        let env = try prepare(), kv = ReconcileRaceKV(), id = "promoted"
        let primary = try StatisticsHistory.historyRoot(id, type: .epub, directory: env.books)
        let sibling = try StatisticsHistory.historyRoot(id, type: .mokuro, directory: env.books)
        let device = ReadingDevice(id: "ios", name: "iOS")
        var comic = Statistics.empty(title: id, day: "2026-02-01", device: device)
        comic.readingTime = 60
        comic.lastStatisticModified = 60
        try BookStorage.save([comic], inside: sibling, as: FileNames.statistics)
        var novel = Statistics.empty(title: id, day: "2026-02-02", device: ReadingDevice(id: "peer", name: "peer"))
        novel.readingTime = 600
        novel.lastStatisticModified = 600
        let key = BookSyncStatistics.legacyKey(id, manga: false)
        let original = try JSONEncoder().encode(ReadingStatisticsBlob(syncId: id, entries: [novel]))
        await kv.seed(key, body: original)
        let metadata = try await kv.list(prefix: nil, since: nil, cursor: nil, limit: nil)
        let root = env.books.appendingPathComponent(id)
        await kv.beforeGet(key, number: 1) {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let book = BookMetadata(title: id, cover: nil, folder: id, lastAccess: .now, contentType: .epub, syncId: id)
            try BookStorage.save(book, inside: root, as: FileNames.metadata)
            try StatisticsHistory.absorb(history: primary, into: root)
        }
        let lane = HttpStatisticsLane(directory: env.books, device: device)
        _ = await lane.run(transport: kv, listing: Dictionary(uniqueKeysWithValues: metadata.keys.map { ($0.key, $0) }), flush: true)
        XCTAssertEqual(StatisticsHistory.info(primary)?.contentType, .mokuro)
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: primary), [comic])
        let saved = try await kv.get(key: key)
        XCTAssertEqual(saved?.body, original)
    }

    @MainActor func testDifferentFormatCannotInheritOldBookmarksOrStatistics() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), account = "a"
        let old = "2025-12-31T00:00:00Z", marker = "old-bookmark", pending = "old-statistics"
        let root = env.books.appendingPathComponent(marker)
        _ = try makeBook(marker, root: root)
        _ = try makeBook(pending, root: env.books.appendingPathComponent(pending))
        let deletion = HttpSyncMetadataBlob(title: marker, contentType: .epub, deletedAt: old, rev: 2)
        await transport.seed(SyncKeys.metadata(marker), body: try JSONEncoder().encode(deletion))
        let bookmark = HttpSyncBookmarkBlob(chapterIndex: 4, progress: 0.45, characterCount: 98, lastModified: old, rev: 1)
        await transport.seed(SyncKeys.bookmark(marker), body: try JSONEncoder().encode(bookmark))
        HttpSyncDeletedBookStore.record(account: account, syncId: pending, title: pending, contentType: .epub, deletedAt: old)
        await transport.seed("books/\(pending)/statistics", body: Data("{}".utf8))
        await transport.beforeGet(SyncKeys.metadata(marker), number: 1) { throw HttpSyncError("Interrupted metadata request") }
        let interrupted = await HttpSyncReconciler(transport: transport, account: account, cloudBooks: env.cloud)
            .syncOnce(sinceCursor: nil)
        XCTAssertTrue(interrupted.errors.contains { $0.contains(marker) })
        XCTAssertNil(BookStorage.loadBookmark(root: root))
        let reads = await transport.gets(SyncKeys.bookmark(marker))
        XCTAssertEqual(reads, 0)
        for _ in 0..<2 {
            let result = await HttpSyncReconciler(transport: transport, account: account, cloudBooks: env.cloud)
                .syncOnce(sinceCursor: nil)
            for id in [marker, pending] {
                XCTAssertTrue(result.errors.contains { $0.contains("EPUB") && $0.contains(id) }, "\(result.errors)")
            }
            XCTAssertNil(BookStorage.loadBookmark(root: root))
            let remote = try await remoteMetadata(marker, transport)
            XCTAssertEqual(remote.deletedAt, old)
            XCTAssertEqual(HttpSyncDeletedBookStore.all(account: account)[pending]?.deletedAt, old)
        }
    }

    @MainActor func testInlineDeletionCannotAcknowledgeAnotherSessionOrANewerDeletion() async throws {
        _ = try prepare()
        let account = "a", deleted = "2026-01-01T00:00:00Z", newer = "2026-02-01T00:00:00Z"
        for id in ["switch-get", "switch-put", "newer-delete"] {
            let transport = ReconcileRaceKV(), session = ReconcileRaceFlight(), key = SyncKeys.metadata(id)
            let guarded = HttpSyncCurrentTransport(base: transport, stillCurrent: { session.current })
            HttpSyncDeletedBookStore.record(account: account, syncId: id, title: id, contentType: .mokuro, deletedAt: deleted)
            let upload = HttpSyncManager.MetadataUpload(
                syncId: id, title: id, contentType: .mokuro, shelfName: nil, shelfUpdatedAt: nil,
                importedAt: nil, deletedAt: deleted, localRev: HttpSyncRevisionStore.bumpForLocalEdit(key)
            )
            if id == "switch-get" {
                await transport.beforeGet(key, number: 1) { session.current = false }
            } else if id == "switch-put" {
                await transport.beforePut(key) { session.current = false }
            } else {
                await transport.beforePut(key) {
                    HttpSyncDeletedBookStore.record(account: account, syncId: id, title: id, contentType: .mokuro, deletedAt: newer)
                    HttpSyncRevisionStore.bumpForLocalEdit(key)
                }
            }
            let ok = await HttpSyncManager.pushMetadata(transport: guarded, upload: upload, account: account)
            XCTAssertEqual(ok, id == "newer-delete")
            XCTAssertEqual(HttpSyncDeletedBookStore.all(account: account)[id]?.deletedAt, id == "newer-delete" ? newer : deleted)
            if id != "newer-delete" { XCTAssertEqual(HttpSyncRevisionStore.current(key).baseRev, 0) }
            if id == "switch-get" {
                let unchanged = try await transport.get(key: key)
                XCTAssertNil(unchanged)
            }
        }
    }

    @MainActor func testImmediateDeletionRespectsRemoteImportEvenWithoutShelfChange() async throws {
        _ = try prepare()
        let transport = ReconcileRaceKV()
        for remoteRev in [1, 7] {
            let id = "hot-delete-\(remoteRev)", key = SyncKeys.metadata(id)
            let fresh = try JSONEncoder().encode(HttpSyncMetadataBlob(title: id, contentType: .mokuro,
                                                                      importedAt: "2026-03-01T00:00:00Z", rev: remoteRev))
            await transport.seed(key, body: fresh)
            HttpSyncRevisionStore.bumpForLocalEdit(key)
            let upload = HttpSyncManager.MetadataUpload(
                syncId: id, title: id, contentType: .mokuro, shelfName: nil, shelfUpdatedAt: nil, importedAt: nil,
                deletedAt: "2026-02-01T00:00:00Z", localRev: HttpSyncRevisionStore.bumpForLocalEdit(key)
            )
            let ok = await HttpSyncManager.pushMetadata(transport: transport, upload: upload)
            XCTAssertTrue(ok)
            let remote = try await transport.get(key: key)
            XCTAssertEqual(remote?.body, fresh)
            XCTAssertEqual(HttpSyncRevisionStore.current(key), HttpSyncRevisionRecord(localRev: 2, baseRev: remoteRev))
        }
    }

    @MainActor func testImmediateReimportClearsOnlyAnOlderDeletionAndPreservesShelf() async throws {
        _ = try prepare()
        let transport = ReconcileRaceKV(), deleted = "2026-02-01T00:00:00Z"
        let placed = "2026-01-15T00:00:00Z"
        let oldEditionDate = "2099-01-01T00:00:00Z"
        for (index, date) in ["2026-01-01T00:00:00Z", deleted, "2026-03-01T00:00:00Z"].enumerated() {
            let id = "immediate-reimport-\(index)", key = SyncKeys.metadata(id)
            await transport.seed(key, body: try JSONEncoder().encode(HttpSyncMetadataBlob(
                title: id, contentType: .epub, shelfName: "Reading", shelfUpdatedAt: placed,
                importedAt: oldEditionDate, deletedAt: deleted, rev: 7
            )))
            let upload = HttpSyncManager.MetadataUpload(
                syncId: id, title: id, contentType: .epub, shelfName: nil, shelfUpdatedAt: nil, importedAt: date,
                deletedAt: nil, localRev: HttpSyncRevisionStore.bumpForLocalEdit(key)
            )
            let ok = await HttpSyncManager.pushMetadata(transport: transport, upload: upload)
            XCTAssertTrue(ok)
            let remote = try await remoteMetadata(id, transport)
            XCTAssertEqual(remote.deletedAt, index == 2 ? nil : deleted)
            XCTAssertEqual(remote.importedAt, index == 2 ? date : oldEditionDate)
            XCTAssertEqual(remote.shelfName, "Reading")
            XCTAssertEqual(remote.shelfUpdatedAt, placed)
            XCTAssertEqual(remote.rev, 7)
        }
    }

    @MainActor func testImmediateReimportAdvancesDateWithoutMovingRemoteBook() async throws {
        _ = try prepare()
        let transport = ReconcileRaceKV(), id = "immediate-reimport-shelf"
        let key = SyncKeys.metadata(id), imported = "2026-03-01T00:00:00Z"
        let placed = "2026-03-02T00:00:00Z"
        await transport.seed(key, body: try JSONEncoder().encode(HttpSyncMetadataBlob(
            title: id, contentType: .epub, shelfName: "Reading", shelfUpdatedAt: placed,
            importedAt: "2026-01-01T00:00:00Z", rev: 7
        )))
        let upload = HttpSyncManager.MetadataUpload(
            syncId: id, title: id, contentType: .epub, shelfName: nil, shelfUpdatedAt: nil, importedAt: imported,
            deletedAt: nil, localRev: HttpSyncRevisionStore.bumpForLocalEdit(key)
        )
        let ok = await HttpSyncManager.pushMetadata(transport: transport, upload: upload)
        XCTAssertTrue(ok)
        let remote = try await remoteMetadata(id, transport)
        XCTAssertEqual(remote.importedAt, imported)
        XCTAssertEqual(remote.shelfName, "Reading")
        XCTAssertEqual(remote.shelfUpdatedAt, placed)
        XCTAssertEqual(remote.rev, 7)
    }

    @MainActor func testImmediateDeletionPreservesHigherRemoteRevision() async throws {
        _ = try prepare()
        let transport = ReconcileRaceKV(), deleted = "2026-02-01T00:00:00Z"
        for concurrentEdit in [false, true] {
            let id = "older-copy-\(concurrentEdit)", key = SyncKeys.metadata(id)
            await transport.seed(key, body: try JSONEncoder().encode(HttpSyncMetadataBlob(
                title: id, contentType: .mokuro, importedAt: "2026-01-01T00:00:00Z", rev: 7
            )))
            let upload = HttpSyncManager.MetadataUpload(
                syncId: id, title: id, contentType: .mokuro, shelfName: nil, shelfUpdatedAt: nil, importedAt: nil,
                deletedAt: deleted, localRev: HttpSyncRevisionStore.bumpForLocalEdit(key)
            )
            if concurrentEdit {
                await transport.beforePut(key) { HttpSyncRevisionStore.bumpForLocalEdit(key) }
            }
            let ok = await HttpSyncManager.pushMetadata(transport: transport, upload: upload)
            XCTAssertTrue(ok)
            let remote = try await remoteMetadata(id, transport)
            XCTAssertEqual(remote.deletedAt, deleted)
            XCTAssertEqual(remote.rev, 7)
            XCTAssertEqual(HttpSyncRevisionStore.current(key), HttpSyncRevisionRecord(localRev: concurrentEdit ? 8 : 7, baseRev: 7))
        }
    }

    @MainActor func testDeletionCannotOverwriteRemoteImportBetweenFetchAndWrite() async throws {
        let env = try prepare(), account = "a", deleted = "2026-02-01T00:00:00Z"
        for immediate in [false, true] {
            for existing in [false, true] {
                let transport = ReconcileRaceKV(), id = "import-during-write-\(immediate)-\(existing)"
                let key = SyncKeys.metadata(id)
                if existing { await transport.seed(key, body: try metadata(id, stamp: "2026-01-01T00:00:00Z")) }
                let fresh = try JSONEncoder().encode(HttpSyncMetadataBlob(
                    title: id, contentType: .mokuro, importedAt: "2026-03-01T00:00:00Z", rev: 8
                ))
                await transport.beforePut(key) { await transport.seed(key, body: fresh) }
                let localRev = HttpSyncRevisionStore.bumpForLocalEdit(key)
                if immediate {
                    let upload = HttpSyncManager.MetadataUpload(
                        syncId: id, title: id, contentType: .mokuro, shelfName: nil, shelfUpdatedAt: nil,
                        importedAt: nil, deletedAt: deleted, localRev: localRev
                    )
                    let ok = await HttpSyncManager.pushMetadata(transport: transport, upload: upload)
                    XCTAssertTrue(ok)
                } else {
                    HttpSyncDeletedBookStore.record(account: account, syncId: id, title: id, contentType: .mokuro,
                                                    deletedAt: deleted)
                    let sync = HttpSyncReconciler(transport: transport, account: account, cloudBooks: env.cloud)
                    let result = await sync.syncOnce(sinceCursor: nil)
                    XCTAssertEqual(result.errors, [])
                    XCTAssertEqual(result.uploadedMetadata, 0)
                    XCTAssertTrue(HttpSyncDeletedBookStore.all(account: account).isEmpty)
                }
                let remote = try await transport.get(key: key)
                XCTAssertEqual(remote?.body, fresh)
                XCTAssertEqual(HttpSyncRevisionStore.current(key), HttpSyncRevisionRecord(localRev: localRev, baseRev: 8))
            }
        }
    }

    @MainActor private func checkMoveLosesToConcurrentDeletion(immediate: Bool) async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "delete-during-move"
        let key = SyncKeys.metadata(id), root = env.books.appendingPathComponent(id)
        let book = try makeBook(id, root: root)
        _ = try await publish(id, root: root, transport: transport)
        let movedAt = "2026-02-10T00:00:00Z"
        try Self.move(book, to: "Reading", at: movedAt, books: env.books)
        await transport.seed(key, body: try metadata(id, shelf: "Old"))
        let deleted = try JSONEncoder().encode(HttpSyncMetadataBlob(
            title: id, contentType: .mokuro, importedAt: nil, deletedAt: "2026-02-20T00:00:00Z", rev: 2
        ))
        await transport.beforePut(key) { await transport.seed(key, body: deleted) }
        let sync = HttpSyncReconciler(transport: transport, cloudBooks: env.cloud)
        if immediate {
            let upload = HttpSyncManager.MetadataUpload(
                syncId: id, title: id, contentType: .mokuro, shelfName: "Reading", shelfUpdatedAt: movedAt,
                importedAt: book.importedAt, deletedAt: nil, localRev: HttpSyncRevisionStore.current(key).localRev
            )
            let ok = await HttpSyncManager.pushMetadata(transport: transport, upload: upload)
            XCTAssertTrue(ok)
            let remote = try await transport.get(key: key)
            XCTAssertEqual(remote?.body, deleted)
        }
        let result = await sync.syncOnce(sinceCursor: nil)
        XCTAssertEqual(result.errors, [])
        XCTAssertEqual(result.uploadedMetadata, 0)
        let remote = try await transport.get(key: key)
        XCTAssertEqual(remote?.body, deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor func testImmediateShelfMoveCannotUndoConcurrentDeletion() async throws {
        try await checkMoveLosesToConcurrentDeletion(immediate: true)
    }

    @MainActor func testShelfReconcileCannotUndoConcurrentDeletion() async throws {
        try await checkMoveLosesToConcurrentDeletion(immediate: false)
    }

    @MainActor private func checkMoveMergesWithConcurrentFirstImport(immediate: Bool) async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "import-during-move"
        let key = SyncKeys.metadata(id), root = env.books.appendingPathComponent(id)
        let book = try makeBook(id, root: root)
        try Self.move(book, to: "Reading", at: "2026-02-10T00:00:00Z", books: env.books)
        let fresh = try JSONEncoder().encode(HttpSyncMetadataBlob(
            title: id, contentType: .mokuro, importedAt: "2026-02-05T00:00:00Z", rev: 2
        ))
        await transport.beforePut(key) { await transport.seed(key, body: fresh) }
        if immediate {
            let upload = HttpSyncManager.MetadataUpload(
                syncId: id, title: id, contentType: .mokuro, shelfName: "Reading", shelfUpdatedAt: "2026-02-10T00:00:00Z",
                importedAt: book.importedAt, deletedAt: nil, localRev: HttpSyncRevisionStore.current(key).localRev
            )
            let ok = await HttpSyncManager.pushMetadata(transport: transport, upload: upload)
            XCTAssertTrue(ok)
        } else {
            let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
            XCTAssertEqual(result.errors, [])
        }
        let remote = try await remoteMetadata(id, transport)
        XCTAssertEqual(remote.importedAt, "2026-02-05T00:00:00Z")
        XCTAssertEqual(remote.shelfName, "Reading")
        XCTAssertEqual(remote.rev, 2)
    }

    @MainActor func testImmediateShelfMoveMergesWithConcurrentFirstImport() async throws {
        try await checkMoveMergesWithConcurrentFirstImport(immediate: true)
    }

    @MainActor func testReconcileMergesShelfMoveWithConcurrentFirstImport() async throws {
        try await checkMoveMergesWithConcurrentFirstImport(immediate: false)
    }

    @MainActor func testUnchangedPreflightKeepsInstalledTranslationRootsForGrammarRecovery() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "grammar-upgrade"
        let root = env.books.appendingPathComponent(id)
        _ = try makeBook(id, root: root)
        let sync = HttpSyncReconciler(transport: transport, cloudBooks: env.cloud)
        let first = await sync.syncOnce(sinceCursor: nil)
        XCTAssertEqual(first.errors, [])
        let maps = HttpSyncBatchState(booksDirectory: env.books)
        await transport.seed(SyncKeys.pretranslations(id), body: Data("{}".utf8))
        await transport.seed(SyncKeys.pretranslations("remote"), body: Data("{}".utf8))
        let etags = try await maps.observeLegacyEtags(transport: transport)
        _ = try await maps.publishMaps(transport: transport, acknowledgedLegacyEtags: etags)
        let unchanged = try await maps.syncMaps(transport: transport)
        XCTAssertFalse(unchanged.needsBootstrap || unchanged.booksChanged || unchanged.otherChanged)
        XCTAssertEqual(unchanged.localTranslationRoots.mapValues { $0.path }, [id: root.path])
    }

    @MainActor func testPreflightRetriesOfflineShelfEditAndStopsAfterAcknowledgement() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "offline-shelf"
        let root = env.books.appendingPathComponent(id)
        let book = try makeBook(id, root: root)
        let sync = HttpSyncReconciler(transport: transport, cloudBooks: env.cloud)
        let maps = HttpSyncBatchState(booksDirectory: env.books)
        let first = await sync.syncOnce(sinceCursor: nil)
        XCTAssertEqual(first.errors, [])
        let initialEtags = try await maps.observeLegacyEtags(transport: transport)
        _ = try await maps.publishMaps(transport: transport, acknowledgedLegacyEtags: initialEtags)
        let baseline = try await maps.syncMaps(transport: transport)
        XCTAssertFalse(baseline.needsBootstrap || baseline.booksChanged || baseline.otherChanged)

        // An interrupted immediate upload leaves the shelf, stamp and revision on disk,
        // with no change in either payload hash or server ETag. Restart before polling.
        try Self.move(book, to: "Reading", at: "2026-02-10T00:00:00Z", books: env.books)
        let restarted = HttpSyncBatchState(booksDirectory: env.books)
        let changes = try await restarted.syncMaps(transport: transport)
        XCTAssertFalse(changes.needsBootstrap)
        XCTAssertTrue(changes.booksChanged || changes.otherChanged)
        let retry = await sync.syncOnce(sinceCursor: nil)
        XCTAssertEqual(retry.errors, [])
        XCTAssertEqual(retry.uploadedMetadata, 1)
        let remote = try await remoteMetadata(id, transport)
        XCTAssertEqual(remote.shelfName, "Reading")
        let etags = try await restarted.observeLegacyEtags(transport: transport)
        _ = try await restarted.publishMaps(transport: transport, acknowledgedLegacyEtags: etags)
        let settled = try await restarted.syncMaps(transport: transport)
        XCTAssertFalse(settled.needsBootstrap || settled.booksChanged || settled.otherChanged)

        // Repeating the exact same edit must converge without touching the server.
        try Self.move(book, to: "Reading", at: "2026-02-10T00:00:00Z", books: env.books)
        let unchanged = await sync.syncOnce(sinceCursor: nil)
        XCTAssertEqual(unchanged.errors, [])
        XCTAssertEqual(unchanged.uploadedMetadata, 0)
        let final = try await restarted.syncMaps(transport: transport)
        XCTAssertFalse(final.needsBootstrap || final.booksChanged || final.otherChanged)
    }

    @MainActor func testPendingDeletionCannotPublishOverLocalReimportDuringFetch() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "late-local"
        let key = SyncKeys.metadata(id), root = env.books.appendingPathComponent(id)
        let replacement = BookMetadata(title: id, cover: nil, folder: id, lastAccess: .now, contentType: .mokuro,
                                       importedAt: "2026-03-01T00:00:00Z", syncId: id)
        HttpSyncDeletedBookStore.record(account: "a", syncId: id, title: id, contentType: .mokuro,
                                        deletedAt: "2026-02-01T00:00:00Z")
        await transport.beforeGet(key, number: 1) {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: root.appendingPathComponent(FileNames.mokuro))
            try BookStorage.save(replacement, inside: root, as: FileNames.metadata)
            HttpSyncRevisionStore.bumpForLocalEdit(key)
        }
        let result = await HttpSyncReconciler(transport: transport, account: "a", cloudBooks: env.cloud)
            .syncOnce(sinceCursor: nil)
        XCTAssertEqual(result.errors, [])
        XCTAssertEqual(result.uploadedMetadata, 0)
        let remote = try await transport.get(key: key)
        XCTAssertNil(remote)
        XCTAssertTrue(HttpSyncDeletedBookStore.all(account: "a").isEmpty)
        XCTAssertEqual(BookStorage.loadMetadata(root: root)?.id, replacement.id)
        XCTAssertEqual(HttpSyncRevisionStore.current(key).baseRev, 0)
    }

    @MainActor func testPendingDeletionKeepsNewerDeleteAcrossNetworkWaits() async throws {
        let env = try prepare(), account = "a", newest = "2026-03-01T00:00:00Z"
        for duringPut in [false, true] {
            let transport = ReconcileRaceKV(), id = duringPut ? "late-put" : "late-get"
            let key = SyncKeys.metadata(id)
            HttpSyncDeletedBookStore.record(account: account, syncId: id, title: id, contentType: .mokuro,
                                            deletedAt: "2026-02-01T00:00:00Z")
            let firstRevision = HttpSyncRevisionStore.bumpForLocalEdit(key)
            let deleteAgain: ReconcileRaceKV.Hook = {
                HttpSyncDeletedBookStore.record(account: account, syncId: id, title: id, contentType: .mokuro,
                                                deletedAt: newest)
                HttpSyncRevisionStore.bumpForLocalEdit(key)
            }
            if duringPut { await transport.beforePut(key, hook: deleteAgain) }
            else { await transport.beforeGet(key, number: 1, hook: deleteAgain) }
            let sync = HttpSyncReconciler(transport: transport, account: account, cloudBooks: env.cloud)
            let result = await sync.syncOnce(sinceCursor: nil)
            XCTAssertEqual(result.errors, [])
            XCTAssertEqual(result.uploadedMetadata, duringPut ? 1 : 0)
            XCTAssertEqual(HttpSyncDeletedBookStore.all(account: account)[id]?.deletedAt, newest)
            XCTAssertEqual(HttpSyncRevisionStore.current(key).localRev, firstRevision + 1)
            XCTAssertEqual(HttpSyncRevisionStore.current(key).baseRev, duringPut ? firstRevision : 0)
            _ = await sync.syncOnce(sinceCursor: nil)
            let remote = try await remoteMetadata(id, transport)
            XCTAssertEqual(remote.deletedAt, newest)
            XCTAssertTrue(HttpSyncDeletedBookStore.all(account: account).isEmpty)
        }
    }

    @MainActor func testNewerLocalDeletionSurvivesInboundReimportDuringFetch() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "inbound-delete", account = "a"
        let key = SyncKeys.metadata(id), newest = "2026-03-01T00:00:00Z"
        HttpSyncDeletedBookStore.record(account: account, syncId: id, title: id, contentType: .mokuro,
                                        deletedAt: "2025-12-31T00:00:00Z")
        await transport.seed(key, body: try metadata(id)) // imported between these two deletions
        await transport.beforeGet(key, number: 1) {
            HttpSyncDeletedBookStore.record(account: account, syncId: id, title: id, contentType: .mokuro,
                                            deletedAt: newest)
            HttpSyncRevisionStore.bumpForLocalEdit(key)
        }
        let result = await HttpSyncReconciler(transport: transport, account: account, cloudBooks: env.cloud)
            .syncOnce(sinceCursor: nil)
        XCTAssertEqual(result.errors, [])
        let remote = try await remoteMetadata(id, transport)
        XCTAssertEqual(remote.deletedAt, newest)
        XCTAssertTrue(HttpSyncDeletedBookStore.all(account: account).isEmpty)
    }

    /// Covers for books that came without one are made while the shelf is already on screen.
    @MainActor func testMissingCoversAreMadeWhileTheShelfIsShown() async throws {
        let env = try prepare()
        let page = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 1300)).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 900, height: 1300))
        }
        func root(_ name: String) -> URL { env.books.appendingPathComponent(name) }
        func cover(_ name: String) -> URL { root(name).appendingPathComponent(FileNames.generatedCover) }
        for name in ["manga", "lost", "pageless", "deleted"] {
            var book = try makeBook(name, root: root(name))
            let images = root(name).appendingPathComponent(FileNames.mokuroImages)
            try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
            if name != "pageless" { try page.write(to: images.appendingPathComponent("001.jpg")) }
            if name == "lost" {
                book.cover = "Books/lost/cover.jpg" // a file that is not there
                try BookStorage.save(book, inside: root(name), as: FileNames.metadata)
            }
        }
        // A novel names its cover in its manifest.
        let novel = root("novel")
        for (path, content) in [
            "META-INF/container.xml": Data("<container><rootfiles><rootfile full-path=\"content.opf\"/></rootfiles></container>".utf8),
            "content.opf": Data("""
                <package xmlns:dc="http://purl.org/dc/elements/1.1/"><metadata><dc:title>novel</dc:title></metadata><manifest>\
                <item id="picture" href="images/front.jpg" media-type="image/jpeg" properties="cover-image"/>\
                <item id="one" href="one.xhtml" media-type="application/xhtml+xml"/>\
                <item id="nav" href="toc.ncx" media-type="application/x-dtbncx+xml"/></manifest><spine toc="nav"><itemref idref="one"/></spine></package>
                """.utf8),
            "toc.ncx": Data("<ncx><docTitle><text>novel</text></docTitle><navMap><navPoint id=\"first\"><navLabel><text>One</text></navLabel><content src=\"one.xhtml\"/></navPoint></navMap></ncx>".utf8),
            "one.xhtml": Data("<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><p>本</p></body></html>".utf8),
            "images/front.jpg": page,
        ] {
            let file = novel.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: file)
        }
        try BookStorage.save(BookMetadata(title: "novel", cover: nil, folder: "novel", lastAccess: .distantPast, contentType: .epub),
                             inside: novel, as: FileNames.metadata)

        let shelf = BookshelfViewModel()
        shelf.loadBooks()
        XCTAssertEqual(shelf.books.count, 5)
        XCTAssertEqual(shelf.books.compactMap(\.cover), ["Books/lost/cover.jpg"], "the shelf waited for its covers")
        // Meanwhile one book is opened, one is deleted, and the shelf is read again.
        var opened = try XCTUnwrap(BookStorage.loadMetadata(root: root("manga")))
        opened.lastAccess = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try BookStorage.save(opened, inside: root("manga"), as: FileNames.metadata)
        try FileManager.default.removeItem(at: root("deleted"))
        shelf.loadBooks()

        func shown(_ name: String) -> String? { shelf.books.first { $0.folder == name }?.cover }
        let deadline = Date().addingTimeInterval(20)
        while ["manga", "lost", "novel"].contains(where: { shown($0) != "Books/\($0)/\(FileNames.generatedCover)" }), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        for name in ["manga", "lost", "novel"] {
            XCTAssertEqual(shown(name), "Books/\(name)/\(FileNames.generatedCover)")
            XCTAssertEqual(BookStorage.loadMetadata(root: root(name))?.cover, shown(name), "\(name): made again at every launch")
            XCTAssertNotNil(UIImage(contentsOfFile: cover(name).path), name)
        }
        XCTAssertEqual(BookStorage.loadMetadata(root: root("manga"))?.lastAccess, opened.lastAccess, "an older copy was saved over it")
        XCTAssertEqual(try Data(contentsOf: cover("novel")), page)
        XCTAssertNil(shown("pageless"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root("deleted").path), "a deleted book came back")
    }

    /// Sync writes shelves.json while the shelf is on screen with an older list.
    @MainActor func testShelfEditsKeepPlacementsSyncMadeMeanwhile() throws {
        let env = try prepare()
        let mine = try makeBook("mine", root: env.books.appendingPathComponent("mine"))
        let synced = try makeBook("synced", root: env.books.appendingPathComponent("synced"))
        let shelf = BookshelfViewModel()
        shelf.loadBooks()
        func syncPlaces(on name: String) throws {
            var shelves = BookStorage.loadShelves() ?? []
            for index in shelves.indices { shelves[index].bookIds.removeAll { $0 == synced.id } }
            if let index = shelves.firstIndex(where: { $0.name == name }) { shelves[index].bookIds.append(synced.id) }
            else { shelves.append(BookShelf(name: name, bookIds: [synced.id])) }
            try BookStorage.save(shelves, inside: env.books, as: FileNames.shelves)
        }
        func placement() -> String? { BookStorage.loadShelves()?.first { $0.bookIds.contains(synced.id) }?.name }

        try syncPlaces(on: "One")
        shelf.createShelf(name: "Mine")
        XCTAssertEqual(placement(), "One", "creating a shelf")
        XCTAssertEqual(shelf.shelves.map(\.name), ["One", "Mine"])
        try syncPlaces(on: "Two")
        shelf.moveBook(mine.id, to: "Mine")
        XCTAssertEqual(placement(), "Two", "moving a book")
        XCTAssertEqual(BookStorage.loadShelves()?.first { $0.name == "Mine" }?.bookIds, [mine.id])
        try syncPlaces(on: "Three")
        shelf.moveShelves(from: [2], to: 0) // Two, One, Mine
        XCTAssertEqual(placement(), "Three", "reordering shelves")
        XCTAssertEqual(BookStorage.loadShelves()?.map(\.name), ["Two", "One", "Mine", "Three"])
        try syncPlaces(on: "Four")
        shelf.deleteBook(mine)
        XCTAssertEqual(placement(), "Four", "deleting a book")
        XCTAssertEqual(BookStorage.loadShelves()?.first { $0.name == "Mine" }?.bookIds, [])
        try syncPlaces(on: "Five")
        shelf.deleteShelf(name: "Mine")
        XCTAssertEqual(placement(), "Five", "deleting a shelf")
        XCTAssertEqual(BookStorage.loadShelves()?.map(\.name), ["Two", "One", "Three", "Four", "Five"])
    }

    @MainActor func testAnInterruptedLargeDownloadContinuesAfterItsLastWholePart() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "resumed-epub"
        let codec = HttpSyncPayloadCodec(parts: HttpSyncBookParts(threshold: 32, partBytes: 16))
        let source = env.scratch.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let contents = Data((0...255).map { UInt8($0) })
        try contents.write(to: source.appendingPathComponent("chapter.xhtml"))
        _ = try await codec.uploadIfChanged(transport: transport, syncId: id, bookRoot: source, originalName: id, format: .epub)
        let keys = HttpSyncPayloadKeys.forFormat(.epub, syncId: id, split: true)
        let published = try await codec.fetchManifest(transport: transport, keys: keys)
        let manifest = try XCTUnwrap(published)
        let prefix = HttpSyncBookParts.prefix(id, digest: manifest.sha256)
        let missing = prefix + "3.part"
        let fetched = try await transport.get(key: missing)
        let part = try XCTUnwrap(fetched).body
        let destination = env.scratch.appendingPathComponent("restored")
        func download() async throws {
            _ = try await codec.downloadAndUnpack(transport: transport, syncId: id, keys: keys, expectedFormat: .epub, targetDir: destination)
        }
        try await transport.delete(key: missing)
        do { try await download(); XCTFail("A missing part cannot finish the book.") } catch is HttpSyncError {}
        let before = await transport.downloadedKeys()
        XCTAssertEqual(before, (0...3).map { prefix + "\($0).part" })
        // Closed while appending the next part: only whole parts count.
        let partial = HttpSyncDownloadCache.shared.directory(books: env.scratch, key: keys.zip, archiveSHA: manifest.sha256)
            .appendingPathComponent("payload.zip.assembling")
        XCTAssertEqual(try Data(contentsOf: partial).count, 48)
        let handle = try FileHandle(forWritingTo: partial)
        try handle.seekToEnd(); try handle.write(contentsOf: Data([1, 2, 3])); try handle.close()
        await transport.seed(missing, body: part)
        try await download()
        let after = await transport.downloadedKeys().dropFirst(before.count)
        XCTAssertEqual(after.first, missing, "parts already on this device are not downloaded again")
        XCTAssertEqual(Set(after).count, Int((manifest.sizeBytes + 15) / 16) - 3)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("chapter.xhtml")), contents)
    }

    @MainActor func testReplacingABookChecksFreeSpaceBeforeDownloading() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "no-room"
        let root = env.books.appendingPathComponent(id)
        _ = try makeBook(id, root: root)
        let manifest = HttpSyncPayloadManifest(sha256: "sha256:" + String(repeating: "1", count: 64), sizeBytes: 1 << 60,
                                               originalName: id, format: .mokuro, contentSha256: "sha256:" + String(repeating: "2", count: 64))
        await transport.seed(SyncKeys.payloadManifest(id), body: try JSONEncoder().encode(manifest))
        await transport.seed(SyncKeys.payloadZip(id), body: Data("archive".utf8))
        await transport.seed(SyncKeys.metadata(id), body: try metadata(id))
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertTrue(result.errors.contains { $0.contains(id) && $0.contains("GB free") }, "\(result.errors)")
        let downloads = await transport.downloadedKeys()
        XCTAssertEqual(downloads, [])
        XCTAssertEqual(try BookStorage.loadAllBooks().count, 1)
    }

    /// Learning that a replacement crosses the size limit takes zipping the whole book, and the
    /// refused book was zipped again on every sync.
    @MainActor func testARefusedReplacementIsNotZippedAgainUntilItChanges() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "refused"
        let codec = HttpSyncPayloadCodec(parts: HttpSyncBookParts(threshold: 4096, partBytes: 1024))
        let root = env.scratch.appendingPathComponent(id), page = root.appendingPathComponent("page.bin")
        _ = try makeBook(id, root: root)
        _ = try await codec.uploadIfChanged(transport: transport, syncId: id, bookRoot: root, originalName: id, format: .mokuro)
        try Data((0..<20_000).map { _ in UInt8.random(in: 0...255) }).write(to: page)
        _ = try await codec.refreshPayloadContentSha(bookRoot: root)
        codec.markPayloadContentDirty(bookRoot: root)
        func refusal() async -> String {
            do { _ = try await codec.uploadIfChanged(transport: transport, syncId: id, bookRoot: root, originalName: id, format: .mokuro); return "" }
            catch { return error.localizedDescription }
        }
        let first = await refusal()
        XCTAssertTrue(first.contains("storage format"), first)
        // Zipping would now fail with a different message.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: page.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: page.path) }
        let second = await refusal()
        XCTAssertEqual(second, first)
        codec.markPayloadContentDirty(bookRoot: root) // Imported again.
        let third = await refusal()
        XCTAssertNotEqual(third, first, "a new import is tried")
    }

    @MainActor private static func makeNovelFiles(at source: URL) throws {
        for (path, content) in [
            "META-INF/container.xml": "<container><rootfiles><rootfile full-path=\"content.opf\"/></rootfiles></container>",
            "content.opf": """
            <package xmlns:dc="http://purl.org/dc/elements/1.1/"><metadata><dc:title>Novel</dc:title></metadata><manifest>
            <item id="one" href="one.xhtml" media-type="application/xhtml+xml"/>
            <item id="nav" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="cover" href="images/front.png" media-type="image/png"/>
            </manifest><spine toc="nav"><itemref idref="one"/></spine></package>
            """,
            "toc.ncx": "<ncx><docTitle><text>Novel</text></docTitle><navMap><navPoint id=\"one\"><navLabel><text>One</text></navLabel><content src=\"one.xhtml\"/></navPoint></navMap></ncx>",
            "one.xhtml": "<html><body><p>日本語を読みます。</p></body></html>",
            "images/front.png": "cover",
        ] {
            let file = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: file)
        }
    }

    @MainActor private static func makeNovel(_ id: String, at root: URL) throws {
        try makeNovelFiles(at: root)
        let novel = BookMetadata(title: id, cover: nil, folder: root.lastPathComponent, lastAccess: .distantPast,
                                 contentType: .epub, importedAt: "2026-01-01T00:00:00Z", syncId: id)
        try BookStorage.save(novel, inside: root, as: FileNames.metadata)
    }

    @MainActor func testCrossFormatIDCollisionPreservesBothArchivesAndSyncsOtherBooks() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), codec = HttpSyncPayloadCodec()
        let localNovel = env.books.appendingPathComponent("novel")
        try Self.makeNovel("novel", at: localNovel)
        let chapter = localNovel.appendingPathComponent("one.xhtml")
        let chapterBytes = try Data(contentsOf: chapter)
        let remoteManga = env.scratch.appendingPathComponent("remote-manga")
        _ = try makeBook("novel", root: remoteManga)
        _ = try await publish("novel", root: remoteManga, transport: transport)
        await transport.seed(SyncKeys.metadata("novel"), body: try metadata("novel", shelf: "Manga"))
        // An older client already published both manifests under this ID.
        _ = try await codec.uploadIfChanged(transport: transport, syncId: "novel", bookRoot: localNovel,
                                             originalName: "novel", format: .epub)

        let localManga = env.books.appendingPathComponent("manga")
        _ = try makeBook("manga", root: localManga)
        codec.markPayloadContentDirty(bookRoot: localManga)
        let remoteNovel = env.scratch.appendingPathComponent("remote-novel")
        try Self.makeNovelFiles(at: remoteNovel)
        _ = try await codec.uploadIfChanged(transport: transport, syncId: "manga", bookRoot: remoteNovel,
                                             originalName: "manga", format: .epub)
        // No remote metadata yet. The EPUB manifest alone must protect this copy.
        _ = try makeBook("unrelated", root: env.books.appendingPathComponent("unrelated"))
        let before = try await transport.list(prefix: "books/", since: nil, cursor: nil, limit: nil)
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        for id in ["novel", "manga"] {
            XCTAssertTrue(result.errors.contains { $0.contains("EPUB") && $0.contains("“\(id)”") }, "\(result.errors)")
        }
        XCTAssertEqual(try Data(contentsOf: chapter), chapterBytes)
        XCTAssertEqual(ContentType.detect(bookDir: localNovel), .epub)
        XCTAssertEqual(ContentType.detect(bookDir: localManga), .mokuro)
        XCTAssertTrue(codec.hasPayloadContentDirty(bookRoot: localManga))
        XCTAssertEqual(result.downloadedPayloads, 0)
        XCTAssertEqual(result.uploadedPayloads, 1, "the unrelated book still uploads")
        let after = try await transport.list(prefix: "books/", since: nil, cursor: nil, limit: nil)
        let protected = after.keys.filter { !$0.key.hasPrefix("books/unrelated/") }
        XCTAssertEqual(protected.map(\.key), before.keys.map(\.key))
        XCTAssertEqual(protected.map(\.etag), before.keys.map(\.etag))
    }

    /// Android 0.11 stored novels under the manga keys and nothing removes them.
    @MainActor func testANovelUnderTheOldMangaKeysIsNoConflict() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), codec = HttpSyncPayloadCodec()
        let root = env.books.appendingPathComponent("novel"), key = SyncKeys.payloadManifest("novel")
        try Self.makeNovel("novel", at: root)
        _ = try await codec.uploadIfChanged(transport: transport, syncId: "novel", bookRoot: root, originalName: "novel", format: .epub)
        await transport.seed(SyncKeys.metadata("novel"), body: try JSONEncoder().encode(
            HttpSyncMetadataBlob(title: "novel", contentType: .epub, importedAt: "2026-01-01T00:00:00Z")))
        let legacy = Data(#"{"sha256":"sha256:00","sizeBytes":1,"originalName":"novel","format":"epub"}"#.utf8)
        await transport.seed(key, body: legacy)
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertEqual(result.errors, [])
        XCTAssertEqual(result.downloadedPayloads, 0)
        XCTAssertEqual(ContentType.detect(bookDir: root), .epub)
        let kept = try await transport.get(key: key)
        XCTAssertEqual(kept?.body, legacy, "an old Android may still read it")

        // One that cannot be read may be a manga: both stay as they are.
        await transport.seed(key, body: Data("not json".utf8))
        let unclear = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertTrue(unclear.errors.contains { $0.contains("malformed") }, "\(unclear.errors)")
        XCTAssertEqual(ContentType.detect(bookDir: root), .epub)
        XCTAssertEqual(unclear.downloadedPayloads + unclear.uploadedPayloads, 0)
    }

    /// Such a novel reported an error in every sync, which also kept the shared maps from being published.
    @MainActor func testANovelThatOnlyHasTheOldMangaKeysIsDownloaded() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), codec = HttpSyncPayloadCodec()
        let source = env.scratch.appendingPathComponent("novel")
        try Self.makeNovel("novel", at: source)
        _ = try await codec.uploadIfChanged(transport: transport, syncId: "novel", bookRoot: source, originalName: "novel", format: .epub)
        let modern = HttpSyncPayloadKeys.forFormat(.epub, syncId: "novel"), old = HttpSyncPayloadKeys.forFormat(.mokuro, syncId: "novel")
        for (from, to) in [(modern.manifest, old.manifest), (modern.zip, old.zip)] {
            let stored = try await transport.get(key: from)
            await transport.seed(to, body: try XCTUnwrap(stored).body)
            try await transport.delete(key: from)
        }
        await transport.seed(SyncKeys.metadata("novel"), body: try JSONEncoder().encode(
            HttpSyncMetadataBlob(title: "novel", contentType: .epub, importedAt: "2026-01-01T00:00:00Z")))
        for pass in 1...2 {
            let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
            XCTAssertEqual(result.errors, [], "pass \(pass)")
            XCTAssertEqual(result.downloadedPayloads, pass == 1 ? 1 : 0)
        }
        XCTAssertEqual(try BookStorage.loadAllBooks().map(\.contentType), [.epub])
        let published = try await transport.get(key: modern.manifest)
        XCTAssertNotNil(published, "it now has keys of its own")
    }

    @MainActor func testCrossFormatTombstonesCannotDeleteEitherBook() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), deleted = "2026-05-01T00:00:00Z"
        let root = env.books.appendingPathComponent("local")
        try Self.makeNovel("local", at: root)
        await transport.seed(SyncKeys.metadata("local"), body: try metadata("local", deleted: deleted))
        HttpSyncDeletedBookStore.record(account: "a", syncId: "remote", title: "remote",
                                        contentType: .epub, deletedAt: deleted)
        await transport.seed(SyncKeys.metadata("remote"), body: try metadata("remote"))
        let result = await HttpSyncReconciler(transport: transport, account: "a", cloudBooks: env.cloud)
            .syncOnce(sinceCursor: nil)
        XCTAssertEqual(result.errors.filter { $0.contains("EPUB") }.count, 2, "\(result.errors)")
        XCTAssertEqual(BookStorage.loadMetadata(root: root)?.contentType, .epub)
        let remote = try await remoteMetadata("remote", transport)
        XCTAssertEqual(remote.contentType, .mokuro)
        XCTAssertNil(remote.deletedAt)
        XCTAssertEqual(HttpSyncDeletedBookStore.all(account: "a")["remote"]?.deletedAt, deleted)
        XCTAssertEqual(result.uploadedMetadata, 0)
    }

    /// A new local import may reuse both the path and sync ID while a network request is in flight.
    @MainActor private static func reimport(_ book: BookMetadata, at root: URL) throws {
        try BookStorage.delete(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(#"{"version":"reimported"}"#.utf8).write(to: root.appendingPathComponent(FileNames.mokuro))
        try BookStorage.save(book, inside: root, as: FileNames.metadata)
        try BookStorage.save([BookShelf(name: "New", bookIds: [book.id])],
                             inside: root.deletingLastPathComponent(), as: FileNames.shelves)
        HttpSyncPayloadCodec().markPayloadContentDirty(bookRoot: root)
    }

    @MainActor private func checkTombstoneDuringReimport(inbound: Bool) async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = inbound ? "inbound-reused" : "outbound-reused"
        let root = env.books.appendingPathComponent(id), key = SyncKeys.metadata(id)
        _ = try makeBook(id, root: root)
        let replacement = BookMetadata(title: id, cover: nil, folder: id, lastAccess: .now, contentType: .mokuro,
                                       importedAt: "2026-03-01T00:00:00Z", syncId: id)
        let deletion = try metadata(id, deleted: "2026-02-01T00:00:00Z")
        // An unlisted key is first read by the outbound phase.
        if inbound { await transport.seed(key, body: deletion) }
        await transport.beforeGet(key, number: 1) {
            try Self.reimport(replacement, at: root)
            await transport.seed(key, body: deletion)
        }
        _ = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertEqual(BookStorage.loadMetadata(root: root)?.id, replacement.id)
        XCTAssertEqual(BookStorage.loadShelves()?.first?.bookIds, [replacement.id])
        XCTAssertEqual(try? Data(contentsOf: root.appendingPathComponent(FileNames.mokuro)), Data(#"{"version":"reimported"}"#.utf8))
    }

    @MainActor func testInboundTombstoneCannotDeleteReimportDuringFetch() async throws {
        try await checkTombstoneDuringReimport(inbound: true)
    }

    @MainActor func testOutboundTombstoneCannotDeleteReimportDuringFetch() async throws {
        try await checkTombstoneDuringReimport(inbound: false)
    }

    @MainActor func testSameFormatReimportSurvivesSuspendedDownload() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "reused-download"
        let root = env.books.appendingPathComponent(id), remote = env.scratch.appendingPathComponent("server")
        _ = try makeBook(id, root: root)
        _ = try makeBook(id, root: remote, version: "server")
        _ = try await publish(id, root: remote, transport: transport)
        let replacement = BookMetadata(title: id, cover: nil, folder: id, lastAccess: .now, contentType: .mokuro,
                                       importedAt: "2026-03-01T00:00:00Z", syncId: id)
        await transport.beforeDownload(SyncKeys.payloadZip(id)) { try Self.reimport(replacement, at: root) }
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertEqual(BookStorage.loadMetadata(root: root)?.id, replacement.id)
        XCTAssertEqual(try? Data(contentsOf: root.appendingPathComponent(FileNames.mokuro)), Data(#"{"version":"reimported"}"#.utf8))
        XCTAssertEqual(result.downloadedPayloads, 0)
    }

    @MainActor func testSameFormatReimportCannotUploadThroughOldMetadata() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "reused-upload"
        let root = env.books.appendingPathComponent(id)
        _ = try makeBook(id, root: root)
        let replacement = BookMetadata(title: "Other", cover: nil, folder: id, lastAccess: .now, contentType: .mokuro,
                                       importedAt: "2026-03-01T00:00:00Z", syncId: "other")
        await transport.beforePut(SyncKeys.metadata(id)) { try Self.reimport(replacement, at: root) }
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertEqual(BookStorage.loadMetadata(root: root)?.id, replacement.id)
        XCTAssertEqual(result.uploadedPayloads, 0)
        let manifest = try await transport.get(key: SyncKeys.payloadManifest(id))
        XCTAssertNil(manifest)
    }

    @MainActor func testFormatChangeDuringDownloadPreservesTheNewBookAtTheSamePath() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "reused"
        let root = env.books.appendingPathComponent(id)
        _ = try makeBook(id, root: root)
        let remote = env.scratch.appendingPathComponent("server")
        _ = try makeBook(id, root: remote, version: "new")
        _ = try await publish(id, root: remote, transport: transport)
        await transport.beforeDownload(SyncKeys.payloadZip(id)) {
            try FileManager.default.moveItem(at: root, to: env.scratch.appendingPathComponent("former"))
            try Self.makeNovel(id, at: root)
        }
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertTrue(result.errors.contains { $0.contains("EPUB") }, "\(result.errors)")
        XCTAssertEqual(BookStorage.loadMetadata(root: root)?.contentType, .epub)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("one.xhtml").path))
        XCTAssertEqual(result.downloadedPayloads + result.uploadedPayloads + result.uploadedMetadata, 0)
    }

    @MainActor func testFormatChangeDuringMetadataUploadDoesNotPublishTheWrongArchive() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "upload-reused"
        let root = env.books.appendingPathComponent(id)
        _ = try makeBook(id, root: root)
        await transport.beforePut(SyncKeys.metadata(id)) {
            try FileManager.default.moveItem(at: root, to: env.scratch.appendingPathComponent("former"))
            try Self.makeNovel(id, at: root)
        }
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertEqual(BookStorage.loadMetadata(root: root)?.contentType, .epub)
        XCTAssertTrue(result.errors.contains { $0.contains("EPUB") }, "\(result.errors)")
        XCTAssertEqual(result.uploadedPayloads, 0)
        let manifest = try await transport.get(key: SyncKeys.payloadManifest(id))
        let archive = try await transport.get(key: SyncKeys.payloadZip(id))
        XCTAssertNil(manifest)
        XCTAssertNil(archive)
    }

    /// The app can be closed while it unpacks. Half a book in Books was never shown, never
    /// removed, and made every later backup impossible to restore.
    @MainActor func testASyncedNovelIsUnpackedOutOfSight() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "synced-novel"
        let source = env.scratch.appendingPathComponent("source")
        try Self.makeNovelFiles(at: source)
        let keys = HttpSyncPayloadKeys.forFormat(.epub, syncId: id)
        _ = try await HttpSyncPayloadCodec().uploadIfChanged(transport: transport, syncId: id, bookRoot: source, originalName: "Novel", format: .epub)
        let published = try await HttpSyncPayloadCodec().fetchManifest(transport: transport, keys: keys)
        let manifest = try XCTUnwrap(published)
        // A wrong content hash makes the codec read the manifest again right after unpacking.
        await transport.seed(keys.manifest, body: try JSONEncoder().encode(HttpSyncPayloadManifest(
            sha256: manifest.sha256, sizeBytes: manifest.sizeBytes, originalName: "Novel", format: .epub,
            contentSha256: "sha256:" + String(repeating: "0", count: 64))))
        let checked = expectation(description: "looked at Books while the novel was unpacked but not installed")
        let counts = await transport.gets(keys.manifest)
        await transport.beforeGet(keys.manifest, number: counts + 3) {
            let folders = try FileManager.default.contentsOfDirectory(atPath: env.books.path)
            XCTAssertEqual(folders.filter { !$0.hasPrefix(".") }, [])
            XCTAssertTrue(folders.contains { $0.hasPrefix(BookStorage.syncImportPrefix) }, "\(folders)")
            checked.fulfill()
        }
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        await fulfillment(of: [checked], timeout: 1)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        let book = try XCTUnwrap(BookStorage.loadAllBooks().first)
        XCTAssertEqual(book.folder, id)
        XCTAssertEqual(book.title, "Novel")
        XCTAssertEqual(book.importedAt, "2026-03-01T00:00:00Z", "a manifest-only upload keeps the server stamp")
        let cover = try XCTUnwrap(book.cover)
        XCTAssertTrue(cover.hasPrefix("Books/\(id)/"), cover)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try BookStorage.getAppDirectory().appendingPathComponent(cover).path))
        XCTAssertNotNil(BookStorage.loadBookInfo(root: env.books.appendingPathComponent(id)))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: env.books.path).contains { $0.hasPrefix(BookStorage.syncImportPrefix) })
        let again = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertEqual(again.downloadedPayloads + again.uploadedPayloads, 0, "the installed copy matches the server's")
    }

    /// The pass listed the local books before the import, and did not look again before installing.
    @MainActor func testImportingANovelWhileSyncDownloadsItLeavesOneBook() async throws {
        let env = try prepare(), transport = ReconcileRaceKV()
        let source = env.scratch.appendingPathComponent("source")
        for (path, content) in [
            "META-INF/container.xml": "<container><rootfiles><rootfile full-path=\"content.opf\"/></rootfiles></container>",
            "content.opf": """
            <package xmlns:dc="http://purl.org/dc/elements/1.1/"><metadata><dc:title>青い空 One</dc:title></metadata><manifest>
            <item id="one" href="one.xhtml" media-type="application/xhtml+xml"/>
            <item id="nav" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="cover" href="images/front.png" media-type="image/png"/>
            </manifest><spine toc="nav"><itemref idref="one"/></spine></package>
            """,
            "toc.ncx": "<ncx><docTitle><text>Novel</text></docTitle><navMap><navPoint id=\"one\"><navLabel><text>One</text></navLabel><content src=\"one.xhtml\"/></navPoint></navMap></ncx>",
            "one.xhtml": "<html><body><p>日本語を読みます。</p></body></html>",
            "images/front.png": "cover",
        ] {
            let file = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: file)
        }
        // Its folder name and its sync ID differ in more than case, which the simulator's files ignore.
        let archive = env.scratch.appendingPathComponent("Novel.epub")
        XCTAssertTrue(SSZipArchive.createZipFile(atPath: archive.path, withContentsOfDirectory: source.path))

        // Import it once outside the library to learn the sync ID an import of this file gets, and
        // publish the server's copy under that ID.
        let probe = env.scratch.appendingPathComponent("probe")
        try FileManager.default.createDirectory(at: probe, withIntermediateDirectories: true)
        let model = BookshelfViewModel()
        let probeImport = try await model.importEPUB(from: archive, into: probe)
        let imported = try XCTUnwrap(probeImport)
        let id = try XCTUnwrap(syncId(for: imported))
        let keys = HttpSyncPayloadKeys.forFormat(.epub, syncId: id)
        _ = try await HttpSyncPayloadCodec().uploadIfChanged(transport: transport, syncId: id, bookRoot: source, originalName: "Novel", format: .epub)

        // The user imports the file while sync downloads the archive.
        await transport.beforeDownload(keys.zip) {
            let local = try await model.importEPUB(from: archive, into: env.books)
            XCTAssertEqual(local.flatMap { syncId(for: $0) }, id, "both copies are the same book to sync")
        }
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        let downloads = await transport.downloadedKeys()
        XCTAssertTrue(downloads.contains(keys.zip), "the download ran")
        XCTAssertEqual(try BookStorage.loadAllBooks().count, 1)

        // A second copy is not cleaned up by a later pass either.
        _ = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertEqual(try BookStorage.loadAllBooks().count, 1)
    }

    /// A book is many files. One that cannot be removed stands in for the app closing halfway.
    @MainActor func testAHalfDeletedBookLeavesTheShelf() throws {
        let env = try prepare(), root = env.books.appendingPathComponent("deleted")
        _ = try makeBook("deleted", root: root)
        let page = root.appendingPathComponent("images/1.jpg")
        try FileManager.default.createDirectory(at: page.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: page)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: page.path)
        defer {
            let files = FileManager.default.enumerator(at: env.books, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
            for file in files { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path) }
        }
        try BookStorage.delete(at: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        let left = try FileManager.default.contentsOfDirectory(atPath: env.books.path).filter { !$0.hasPrefix(".reading") }
        XCTAssertTrue(left.allSatisfy { name in BookStorage.unfinishedPrefixes.contains(where: name.hasPrefix) }, "\(left)")
        XCTAssertFalse(left.isEmpty, "the page could not be removed, so its folder waits for the next launch")
    }

    @MainActor func testBooksRestoreDropsCachedLessonsEvenWhenFoldersAndSpinesMatch() throws {
        let env = try prepare(), manga = UUID().uuidString, novel = UUID().uuidString
        let bubbles = PretranslationStore.shared, sentences = EpubTranslationStore.shared
        defer {
            BookStorage.invalidateBookTranslations(at: env.books.appendingPathComponent(manga))
            BookStorage.invalidateBookTranslations(at: env.books.appendingPathComponent(novel))
        }
        let source = SentenceTranslationSource(folder: novel, syncId: novel, spineCount: 1)
        let sentence = ReaderSentence(spine: 0, start: 0, length: 1, text: "猫", paragraph: 0)
        func writeLessons(in books: URL, translation: String) throws {
            let comic = books.appendingPathComponent(manga), book = books.appendingPathComponent(novel)
            for root in [comic, book] { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
            let entry = ["text": "猫", "hash": PretranslationStore.textHash("猫"), "translation": translation, "explanation": ""]
            try JSONSerialization.data(withJSONObject: ["version": 1, "syncId": manga, "entries": ["p0b0": entry]])
                .write(to: comic.appendingPathComponent(FileNames.pretranslations))
            let line: [String: Any] = ["text": "猫", "hash": EpubTranslationStore.textHash("猫"), "translation": translation,
                                       "explanation": "", "spine": 0, "start": 0, "len": 1]
            try JSONSerialization.data(withJSONObject: ["version": 1, "kind": "epub", "syncId": novel, "spineCount": 1,
                                                        "entries": ["c0s0": line]])
                .write(to: book.appendingPathComponent(FileNames.sentenceTranslations))
        }
        try writeLessons(in: env.books, translation: "Cat")
        XCTAssertTrue(source.preload())
        XCTAssertEqual(source.translation(for: sentence)?.translation, "Cat")
        XCTAssertEqual(bubbles.lookup(blockId: "p0b0", bubbleText: "猫", folder: manga)?.translation, "Cat")
        let revision = bubbles.revision(folder: manga)
        let staging = env.scratch.appendingPathComponent("staging")
        try writeLessons(in: staging, translation: "Kitty")
        try replaceRestoredFolder(staging: staging, destination: env.books, fileManager: .default)
        XCTAssertNotEqual(bubbles.revision(folder: manga), revision, "Drop HTML cached with the old translation state")
        XCTAssertEqual(bubbles.lookup(blockId: "p0b0", bubbleText: "猫", folder: manga)?.translation, "Kitty")
        XCTAssertFalse(sentences.hasTranslations(folder: novel))
        XCTAssertTrue(source.preload())
        XCTAssertEqual(source.translation(for: sentence)?.translation, "Kitty")
    }

    @MainActor func testDeletedBooksDoNotLendOfflineLessonsToReusedFolders() throws {
        let env = try prepare(), id = UUID().uuidString
        let root = env.books.appendingPathComponent(id), store = PretranslationStore.shared
        defer { BookStorage.invalidateBookTranslations(at: root) }
        _ = try makeBook(id, root: root)
        try Data(#"{"entries":{"p0b0":{"text":"猫","hash":"","translation":"Cat","explanation":""}}}"#.utf8)
            .write(to: root.appendingPathComponent(FileNames.pretranslations))
        XCTAssertEqual(store.lookup(blockId: "p0b0", bubbleText: "猫", folder: id)?.translation, "Cat")
        try BookStorage.delete(at: root)
        _ = try makeBook(id, root: root, version: "new")
        XCTAssertFalse(store.hasPretranslations(folder: id))
        XCTAssertNil(store.lookup(blockId: "p0b0", bubbleText: "猫", folder: id))
    }

    /// The deletion is newer than the backup's import date, and won over the restored book.
    @MainActor func testSyncDoesNotDeleteARestoredBook() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "restored"
        let staging = env.scratch.appendingPathComponent("staging"), root = staging.appendingPathComponent(id)
        let page = root.appendingPathComponent("images/1.jpg")
        _ = try makeBook(id, root: root)
        try Data(#"{"pages":[{"img_path":"images/1.jpg"}]}"#.utf8).write(to: root.appendingPathComponent(FileNames.mokuro))
        try FileManager.default.createDirectory(at: page.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: page)
        _ = try await publish(id, root: root, transport: transport)
        await transport.seed(SyncKeys.metadata(id), body: try metadata(id, deleted: rfc3339(from: Date().addingTimeInterval(-60))))
        XCTAssertTrue(backupMatches("Books", staging: staging, fileManager: .default))
        XCTAssertEqual(try prepareRestoredFolder("Books", staging: staging, live: env.books, fileManager: .default).lost, [])
        try replaceRestoredFolder(staging: staging, destination: env.books, fileManager: .default)
        BookStorage.clearDecodedFiles()
        let result = await HttpSyncReconciler(transport: transport, cloudBooks: env.cloud).syncOnce(sinceCursor: nil)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertEqual(try BookStorage.loadAllBooks().compactMap(\.syncId), [id])
        let remote = try await remoteMetadata(id, transport)
        XCTAssertNil(remote.deletedAt, "other devices get it back too")
    }

    @MainActor func testRestoredDuplicateCloudBooksPreserveNewestRequestsAndInstalledState() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let older = "2026-01-01T00:00:00Z", newer = "2026-01-01T00:00:00.500Z"
        var queued = HttpSyncCloudBookRecord(syncId: "queued", title: "Old title", sizeBytes: 2,
            archiveSha256: "old", discoveredAt: older, downloadRequestedAt: newer)
        var installed = queued
        installed.syncId = "installed"
        installed.awaitingBookmarkMap = true
        var revised = queued
        revised.title = "New title"
        revised.discoveredAt = newer
        revised.archiveSha256 = "new"
        revised.downloadRequestedAt = nil
        revised.downloadError = "Offline"
        let latestRequest = queued
        queued.downloadRequestedAt = older
        var stale = queued
        stale.syncId = installed.syncId
        let saved = [latestRequest, installed, revised, queued, stale]
        try JSONEncoder().encode(saved).write(to: directory.appendingPathComponent("catalogue.json"))
        let catalogue = HttpSyncCloudBooks(directory: directory)
        XCTAssertEqual(catalogue.records.map(\.syncId), ["queued", "installed"])
        XCTAssertEqual(catalogue.record(syncId: "queued")?.title, revised.title)
        XCTAssertEqual(catalogue.record(syncId: "queued")?.archiveSha256, revised.archiveSha256)
        XCTAssertNil(catalogue.record(syncId: "queued")?.downloadError)
        XCTAssertEqual(catalogue.downloadState(syncId: "queued"), .queued)
        XCTAssertEqual(catalogue.downloadState(syncId: "installed"), .finishing)
        XCTAssertEqual(HttpSyncManager.pendingDownloadRequests(in: catalogue.records), ["queued": newer])
        XCTAssertEqual(HttpSyncManager.pendingDownloadRequests(in: [latestRequest, queued]), ["queued": newer])
        catalogue.cancelRequest(syncId: "queued")
        catalogue.reload()
        XCTAssertEqual(catalogue.records.count, 2)
        XCTAssertEqual(catalogue.downloadState(syncId: "queued"), .available)
        XCTAssertEqual(catalogue.readySyncIds, ["installed"])
    }

    @MainActor func testAnImportedMangaIsNotHiddenBehindItsFailedDownload() throws {
        _ = try prepare()
        let cloud = HttpSyncCloudBooks.shared, id = "failed-" + UUID().uuidString.lowercased()
        let manifest = HttpSyncPayloadManifest(sha256: "sha256:" + String(repeating: "3", count: 64), sizeBytes: 1, originalName: id, format: .mokuro)
        defer { cloud.remove(syncId: id) }
        let book = BookMetadata(title: id, cover: nil, folder: nil, lastAccess: .now, contentType: .mokuro, syncId: id)
        cloud.recordListed(syncId: id, manifest: manifest, shelfName: nil)
        cloud.failDownload(syncId: id, message: "Offline")
        XCTAssertTrue(cloud.hiddenInstalledSyncIds.contains(id))
        HttpSyncManager.shared.onBookImported(book: book)
        XCTAssertFalse(cloud.hiddenInstalledSyncIds.contains(id))
        // A manga whose bookmarks are still being applied stays hidden until they are.
        cloud.recordListed(syncId: id, manifest: manifest, shelfName: nil)
        cloud.markAwaitingBookmarkMap(syncId: id)
        HttpSyncManager.shared.onBookImported(book: book)
        XCTAssertTrue(cloud.hiddenInstalledSyncIds.contains(id))
        // One being transferred is only cancelled: the running pass still writes its files.
        cloud.remove(syncId: id)
        cloud.recordListed(syncId: id, manifest: manifest, shelfName: nil)
        cloud.requestDownload(syncId: id)
        cloud.beginDownload(syncId: id)
        HttpSyncManager.shared.onBookImported(book: book)
        XCTAssertFalse(cloud.hiddenInstalledSyncIds.contains(id))
        XCTAssertNotNil(cloud.record(syncId: id))
    }

    @MainActor func testTheLargestServerRevisionDoesNotCrashTheNextEdit() throws {
        _ = try prepare()
        let key = SyncKeys.metadata("largest")
        HttpSyncRevisionStore.noteRemote(key, rev: .max, appliedLocally: true)
        XCTAssertEqual(HttpSyncRevisionStore.bumpForLocalEdit(key), .max)
        HttpSyncRevisionStore.noteRemote("other", rev: 4, appliedLocally: false)
        XCTAssertEqual(HttpSyncRevisionStore.bumpForLocalEdit("other"), 5)
    }

    @MainActor func testInvalidMangaTranslationsPreserveGoodFileAndRemainRetryable() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "manga-translation-guard"
        let root = env.books.appendingPathComponent(id)
        _ = try makeBook(id, root: root)
        _ = try await publish(id, root: root, transport: transport)
        await transport.seed(SyncKeys.metadata(id), body: try metadata(id))
        let reconciler = HttpSyncReconciler(transport: transport, cloudBooks: env.cloud)
        let key = SyncKeys.pretranslations(id), target = root.appendingPathComponent(FileNames.pretranslations)
        let store = PretranslationStore.shared
        defer { store.invalidate(root: root) }

        func blob(version: Int? = 1, syncId: String?, text: String = "猫", translation: String = "Cat") throws -> Data {
            var body: [String: Any] = ["entries": [
                "p0b0": ["text": text, "hash": "", "translation": translation, "explanation": ""],
                "p0b1": ["text": "犬", "hash": "", "translation": "", "explanation": ""]
            ]]
            if let version { body["version"] = version }
            if let syncId { body["syncId"] = syncId }
            return try JSONSerialization.data(withJSONObject: body)
        }

        // A partially translated book still has usable offline bubbles.
        let original = try blob(syncId: id)
        await transport.seed(key, body: original)
        let first = await reconciler.syncOnce(sinceCursor: nil)
        XCTAssertEqual(first.downloadedPretranslations, 1, "\(first.errors)")
        XCTAssertEqual(store.lookup(blockId: "p0b0", bubbleText: "猫", folder: id)?.translation, "Cat")

        for invalid in try [
            blob(version: -1, syncId: id), blob(version: 0, syncId: id), blob(version: 2, syncId: id),
            blob(syncId: "another-book"), blob(syncId: id, text: " \n"), blob(syncId: id, translation: " \n")
        ] {
            await transport.seed(key, body: invalid)
            let rejected = await reconciler.syncOnce(sinceCursor: nil)
            XCTAssertEqual(rejected.downloadedPretranslations, 0)
            XCTAssertTrue(rejected.errors.contains { $0.contains(key) }, "\(rejected.errors)")
            XCTAssertEqual(try Data(contentsOf: target), original)
        }
        // The same rejected ETag must still be pending on the next pass.
        let before = await transport.gets(key)
        _ = await reconciler.syncOnce(sinceCursor: nil)
        let after = await transport.gets(key)
        XCTAssertGreaterThan(after, before)
        XCTAssertEqual(try Data(contentsOf: target), original)

        let legacy = try blob(version: nil, syncId: nil, translation: "A cat")
        await transport.seed(key, body: legacy)
        let accepted = await reconciler.syncOnce(sinceCursor: nil)
        XCTAssertEqual(accepted.downloadedPretranslations, 1, "\(accepted.errors)")
        XCTAssertEqual(try Data(contentsOf: target), legacy)
        XCTAssertEqual(store.lookup(blockId: "p0b0", bubbleText: "猫", folder: id)?.translation, "A cat")
    }

    @MainActor func testUnchangedFullReconcileDoesNotReportLibraryChange() async throws {
        let env = try prepare(), transport = ReconcileRaceKV(), id = "unchanged"
        let root = env.books.appendingPathComponent(id)
        _ = try makeBook(id, root: root)
        _ = try await publish(id, root: root, transport: transport)
        await transport.seed(SyncKeys.metadata(id), body: try metadata(id))
        let reconciler = HttpSyncReconciler(transport: transport, cloudBooks: env.cloud)
        _ = await reconciler.syncOnce(sinceCursor: nil)
        let result = await reconciler.syncOnce(sinceCursor: nil)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertFalse(result.localLibraryChanged)
        await transport.failListing()
        let failed = await reconciler.syncOnce(sinceCursor: nil)
        XCTAssertFalse(failed.errors.isEmpty)
        XCTAssertFalse(failed.localLibraryChanged)
    }
}

@MainActor private final class ReconcileRaceFlight {
    var task: Task<HttpSyncResult, Never>?
    var current = true
}

private actor ReconcileRaceKV: HttpSyncKvTransport {
    typealias Hook = @MainActor @Sendable () async throws -> Void
    private var bodies: [String: Data] = [:]
    private var getCounts: [String: Int] = [:]
    private var getHooks: [String: (Int, Hook)] = [:]
    private var putHooks: [String: Hook] = [:]
    private var partHook: Hook?
    func onPart(_ hook: @escaping Hook) { partHook = hook }
    private var downloadHooks: [String: Hook] = [:]
    private var downloads: [String] = [], cancelled: [String] = []
    private var listingFails = false
    func seed(_ key: String, body: Data) { bodies[key] = body }
    func beforeGet(_ key: String, number: Int, hook: @escaping Hook) { getHooks[key] = (number, hook) }
    func beforeDownload(_ key: String, hook: @escaping Hook) { downloadHooks[key] = hook }
    func beforePut(_ key: String, hook: @escaping Hook) { putHooks[key] = hook }
    func downloadedKeys() -> [String] { downloads }
    func gets(_ key: String) -> Int { getCounts[key, default: 0] }
    func cancelledDownloads() -> [String] { cancelled }
    func failListing() { listingFails = true }
    private func meta(_ key: String) -> HttpSyncKvKeyMeta? {
        bodies[key].map { .init(key: key, lastModified: "2026-03-01T00:00:00Z",
                               etag: "sha256:" + SHA256.hash(data: $0).lowercaseHex, size: $0.count) }
    }
    func get(key: String) async throws -> HttpSyncKvFetched? {
        getCounts[key, default: 0] += 1
        if let (number, hook) = getHooks[key], getCounts[key] == number {
            getHooks[key] = nil
            try await hook()
        }
        return bodies[key].map { .init(body: $0, contentType: "application/json", lastModified: meta(key)!.lastModified, etag: meta(key)!.etag!) }
    }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse {
        if let hook = putHooks.removeValue(forKey: key) { try await hook() }
        if key.hasPrefix("book-parts/") { try await partHook?() }
        bodies[key] = body
        return meta(key)!
    }
    func put(key: String, contentType: String, body: Data, condition: HttpSyncKvWriteCondition) async throws -> HttpSyncKvWriteResponse {
        if let hook = putHooks.removeValue(forKey: key) { try await hook() }
        guard condition.etag == meta(key)?.etag else { throw HttpSyncError("Changed during write", statusCode: 412) }
        bodies[key] = body
        return meta(key)!
    }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse {
        try await put(key: key, contentType: contentType, body: Data(contentsOf: fileURL))
    }
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? {
        downloads.append(key)
        if let hook = downloadHooks.removeValue(forKey: key) { try await hook() }
        do { try Task.checkCancellation() } catch { cancelled.append(key); throw error }
        guard let body = bodies[key], let meta = meta(key) else { return nil }
        try body.write(to: targetURL)
        return .init(contentType: "application/zip", lastModified: meta.lastModified, etag: meta.etag!)
    }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList {
        if listingFails { throw HttpSyncError("Test listing failure") }
        return HttpSyncKvList(keys: bodies.keys.sorted().filter { prefix == nil || $0.hasPrefix(prefix!) }.compactMap(meta))
    }
    func delete(key: String) async throws { bodies[key] = nil }
}
