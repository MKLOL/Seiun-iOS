import XCTest
@testable import Sui_Manga

nonisolated final class HttpSyncTransferTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    func testTransferSpeedUsesNewBytesAndResetsOnRetryOrNewFile() {
        var meter = HttpSyncTransferMeter()
        XCTAssertNil(meter.update(.init(key: "a", uploading: false, completed: 2_000_000, total: 8_000_000), now: 10).bytesPerSecond)
        let progress = meter.update(.init(key: "a", uploading: false, completed: 3_000_000, total: 8_000_000), now: 12)
        XCTAssertEqual(progress.bytesPerSecond, 500_000)
        XCTAssertEqual(progress.remainingSeconds, 10)
        XCTAssertEqual(progress.fraction, 0.375)
        XCTAssertTrue(progress.label.contains("0.50 MB/s"))
        XCTAssertNil(meter.update(.init(key: "a", uploading: false, completed: 0, total: 8_000_000), now: 13).bytesPerSecond)
        XCTAssertNil(meter.update(.init(key: "b", uploading: true, completed: 1, total: -1), now: 14).fraction)
    }
    func testCheckpointRestoresOnlyForSameAccountAndDestination() throws {
        let destination = try temporaryDirectory().appendingPathComponent("payload.zip")
        var request = URLRequest(url: URL(string: "https://example.com/v1/kv/book.zip")!)
        request.setValue("Bearer first", forHTTPHeaderField: "Authorization")
        let record = HttpSyncDownloadRecord(request: request, destination: destination)
        try record.prepare()
        try record.saveResumeData(Data("opaque native checkpoint".utf8))
        let restored = try XCTUnwrap(HttpSyncDownloadRecord(description: record.description))
        XCTAssertEqual(restored, record)
        XCTAssertTrue(record.belongs(to: HttpSyncConfig(baseURL: "https://example.com", token: "first")))
        XCTAssertFalse(record.belongs(to: HttpSyncConfig(baseURL: "https://example.com", token: "rotated")))
        XCTAssertFalse(record.belongs(to: HttpSyncConfig(baseURL: "https://other.example", token: "first")))
        XCTAssertFalse(record.belongs(to: HttpSyncConfig(baseURL: "https://example.com", token: "")))
        let reordered = try JSONSerialization.data(withJSONObject: ["destination": destination.absoluteString,
            "identity": record.identity, "url": record.url], options: [.sortedKeys])
        XCTAssertTrue(record.matches(description: String(decoding: reordered, as: UTF8.self)),
            "task restoration compares semantic identity across different JSON encoder key orders")
        XCTAssertEqual(restored.resumeData, Data("opaque native checkpoint".utf8))
        XCTAssertFalse(record.description.contains("Bearer first"))
        request.setValue("Bearer second", forHTTPHeaderField: "Authorization")
        let switched = HttpSyncDownloadRecord(request: request, destination: destination)
        XCTAssertNil(switched.resumeData)
        try switched.prepare()
        XCTAssertNil(record.resumeData)
        XCTAssertNil(switched.resumeData)
        try record.saveResumeData(Data("late old-account checkpoint".utf8))
        XCTAssertNil(switched.resumeData)
        try switched.saveResumeData(Data("new checkpoint".utf8))
        record.discard()
        XCTAssertEqual(switched.resumeData, Data("new checkpoint".utf8))
        let staged = destination.appendingPathExtension("staged")
        try Data("old-account archive".utf8).write(to: staged)
        XCTAssertThrowsError(try record.install(staged: staged,
            fetched: .init(contentType: "application/zip", lastModified: "", etag: "old")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(switched.resumeData, Data("new checkpoint".utf8))
    }
    func testCleanupOnlyRemovesExpiredInactiveOwnedDirectories() throws {
        let books = try temporaryDirectory(), cache = HttpSyncDownloadCache()
        let old = cache.directory(books: books, key: "book", archiveSHA: "old")
        let current = cache.directory(books: books, key: "book", archiveSHA: "new")
        let active = cache.directory(books: books, key: "active", archiveSHA: "hash")
        let restored = cache.directory(books: books, key: "restored", archiveSHA: "hash")
        let now = Date(), stale = now.addingTimeInterval(-2 * HttpSyncDownloadCache.retention)
        for entry in [old, active, restored] { try cache.acquire(entry, now: stale); cache.release(entry) }
        try Data(repeating: 7, count: 128).write(to: old.appendingPathComponent("payload.zip"))
        try FileManager.default.setAttributes([.modificationDate: stale], ofItemAtPath: old.path)
        try cache.acquire(current, now: now); cache.release(current)
        try cache.acquire(active, now: stale)
        let unknown = old.deletingLastPathComponent().appendingPathComponent("unrelated")
        try FileManager.default.createDirectory(at: unknown, withIntermediateDirectories: true)
        XCTAssertEqual(cache.summary(books: books, excluding: [restored]).count, 2)
        XCTAssertEqual(cache.summary(books: books, excluding: [restored]).bytes, 128)
        XCTAssertEqual(cache.clean(books: books, olderThan: now.addingTimeInterval(-HttpSyncDownloadCache.retention), excluding: [restored]), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        for entry in [current, active, restored, unknown] { XCTAssertTrue(FileManager.default.fileExists(atPath: entry.path)) }
        cache.release(active)
    }
    func testOnlyKnownHostedLegacyTokensCanMigrate() {
        let hosted = HttpSyncSettingsStore.defaultBaseURL
        XCTAssertEqual(hosted, "https://seiun.moe/api/book_sync")
        XCTAssertTrue(HttpSyncSettingsStore.canMigrateLegacyToken(savedURL: " HTTPS://SEIUN.MOE:443/api/book_sync/ ", hostedAccountEvidence: false))
        XCTAssertTrue(HttpSyncSettingsStore.canMigrateLegacyToken(savedURL: hosted + "/", hostedAccountEvidence: false))
        XCTAssertTrue(HttpSyncSettingsStore.canMigrateLegacyToken(savedURL: " HTTPS://DRAGOS.GAMES:443/api/book_sync/ ", hostedAccountEvidence: false))
        for invalid in ["http://seiun.moe/api/book_sync", "https://seiun.moe:444/api/book_sync",
                        "https://other@seiun.moe/api/book_sync", "https://seiun.moe.example/api/book_sync",
                        hosted + "#other", "http://dragos.games/api/book_sync", hosted + "&other", hosted + "?proxy=1", "https://dragos.games:123/api/book_sync", "https://other@dragos.games/api/book_sync"] {
            XCTAssertFalse(HttpSyncSettingsStore.canMigrateLegacyToken(savedURL: invalid, hostedAccountEvidence: true))
        }
        XCTAssertTrue(HttpSyncSettingsStore.canMigrateLegacyToken(savedURL: nil, hostedAccountEvidence: true))
        XCTAssertFalse(HttpSyncSettingsStore.canMigrateLegacyToken(savedURL: nil, hostedAccountEvidence: false))
        XCTAssertFalse(HttpSyncSettingsStore.canMigrateLegacyToken(savedURL: "", hostedAccountEvidence: false))
        XCTAssertFalse(HttpSyncSettingsStore.canMigrateLegacyToken(savedURL: "https://another.example", hostedAccountEvidence: true))
    }

    func testBookSyncLoginMatchesWebAndKeepsCredentialsOutOfURLs() throws {
        let base = HttpSyncConfig.hostedBaseURL
        let request = try BookSyncSignIn.loginRequest(baseURL: base, username: "SeiunReader", password: " あ🍊 ")
        XCTAssertEqual(request.url?.absoluteString, base + "/v1/login")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let json = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
        XCTAssertEqual(json, ["username": "SeiunReader", "password": "iTicdhHkqKPXpO3QH6zjnXD9/kfCYXB7TBB+8EkJEu4=",
                              "tokenProof": "ofIb32Ku7Y7PrKmRfSPtXFRDQnKTQ5h6/qRNQLRUqMA="])
        let identity = try BookSyncSignIn.identityRequest(.init(baseURL: base, token: "fixture"))
        XCTAssertEqual(identity.url?.absoluteString, base + "/v1/me")
        XCTAssertEqual(identity.httpMethod, "GET")
        XCTAssertEqual(identity.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertNil(identity.httpBody)
        for other in ["http://seiun.moe/api/book_sync", "https://seiun.moe.attacker.invalid/api/book_sync",
                      "https://other@seiun.moe/api/book_sync", base + "?other=1", "http://localhost"] {
            XCTAssertThrowsError(try BookSyncSignIn.loginRequest(baseURL: other, username: "test", password: "test"))
            XCTAssertThrowsError(try BookSyncSignIn.identityRequest(.init(baseURL: other, token: "fixture")))
        }
    }

    func testBookSyncOldTokenProofRequiresMatchingAuthenticatedUsername() async throws {
        let base = HttpSyncConfig.hostedBaseURL
        let reply = BookSyncSignIn.LoginReply(username: "reader", token: nil, useToken: true)
        let session = try await BookSyncSignIn.resolve(reply, baseURL: base, username: "reader", input: "old-token") { config in
            XCTAssertEqual(config.token, "old-token")
            return "reader"
        }
        XCTAssertEqual(session.token, "old-token")
        for (user, input) in [("reader", "old-token"), ("other", "old-token"), ("Reader", "old-token"), ("reader", "bad value")] {
            do {
                _ = try await BookSyncSignIn.resolve(reply, baseURL: base, username: user, input: input) { _ in
                    XCTAssertEqual(user, "reader")
                    XCTAssertEqual(input, "old-token")
                    return "Other"
                }
                XCTFail("Must refuse a mismatched library")
            } catch is HttpSyncError {}
        }
        let login = BookSyncSignIn.LoginReply(username: "reader", token: "reader.issued", useToken: nil)
        let issued = try await BookSyncSignIn.resolve(login, baseURL: base, username: "reader", input: "password") { _ in
            XCTFail("A normal password must never be sent as a bearer")
            return "reader"
        }
        XCTAssertEqual(issued.token, "reader.issued")
        XCTAssertTrue(BookSyncSignIn.validToken(issued.token))
        XCTAssertFalse(BookSyncSignIn.validToken("reader.two.dots"))
    }

    @MainActor func testBookSyncTokenUpgradeIsOncePerAccountAndPreservesOfflineAccess() async throws {
        let suite = "PrivateAccess.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        func launch() -> HttpSyncSettingsStore {
            let store = HttpSyncSettingsStore(defaults: defaults)
            store.baseURL = "http://localhost/\(suite)"
            return store
        }
        let store = launch()
        defer { try? store.disconnect(); defaults.removePersistentDomain(forName: suite) }
        try await store.connect("fixture-original") { _ in }
        store.lastSyncedAt = "2026-12-01"
        store.syncMode = .automatic
        let before = store.currentConfig()
        await store.restoreUsername { _ in throw URLError(.notConnectedToInternet) }
        XCTAssertNil(store.username)
        XCTAssertEqual(store.currentConfig(), before)
        await store.restoreUsername { config in
            XCTAssertEqual(config, before)
            await store.restoreUsername { _ in XCTFail("Concurrent duplicate"); return "other" }
            return "guest:37"
        }
        XCTAssertEqual(store.username, "guest:37")
        XCTAssertEqual(store.currentConfig(), before)
        XCTAssertEqual(store.lastSyncedAt, "2026-12-01")
        XCTAssertEqual(store.syncMode, .automatic)
        let reopened = launch()
        await reopened.restoreUsername { _ in XCTFail("Lookup repeated after relaunch"); return "other" }
        XCTAssertEqual(reopened.username, "guest:37")
        XCTAssertEqual(reopened.currentConfig().account, before.account)
        try reopened.disconnect()
        XCTAssertNil(reopened.username)
        try await reopened.connect("fixture-original") { _ in }
        await reopened.restoreUsername { _ in "renamed" }
        XCTAssertEqual(reopened.username, "renamed")
    }

    @MainActor func testBookSyncLoginStoresOnlyTheVerifiedLibraryAndRejectsLateResponses() async throws {
        let suite = "PrivateAccess.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let store = HttpSyncSettingsStore(defaults: defaults)
        store.baseURL = "http://localhost/\(suite)"
        defer { try? store.disconnect(); defaults.removePersistentDomain(forName: suite) }
        try await store.signIn(username: " reader ", password: " secret fixture ") { base, user, password in
            XCTAssertEqual(base, store.baseURL)
            XCTAssertEqual(user, "reader")
            XCTAssertEqual(password, " secret fixture ")
            return .init(username: "reader", token: "verified-fixture-token")
        }
        let before = store.currentConfig()
        XCTAssertEqual(store.username, "reader")
        XCTAssertEqual(before.token, "verified-fixture-token")
        store.lastSyncedAt = "cursor"
        try await store.signIn(username: "reader", password: "verified-fixture-token") { _, _, token in
            .init(username: "reader", token: token)
        }
        XCTAssertEqual(store.currentConfig(), before)
        XCTAssertEqual(store.lastSyncedAt, "cursor")
        let stored = String(describing: defaults.persistentDomain(forName: suite))
        for value in ["secret fixture", "verified-fixture-token", "reader"] { XCTAssertFalse(stored.contains(value)) }
        do {
            try await store.signIn(username: "new", password: "bad") { _, _, _ in throw HttpSyncError("Denied") }
            XCTFail("A rejected login cannot replace the active library")
        } catch { XCTAssertEqual(store.currentConfig(), before) }
        do {
            try await store.signIn(username: "new", password: "bad") { _, _, _ in
                .init(username: "new", token: "invalid\r\nheader")
            }
            XCTFail("A malformed response cannot replace the active library")
        } catch { XCTAssertEqual(store.currentConfig(), before) }
        do {
            try await store.signIn(username: "new", password: "fixture") { _, _, _ in
                try store.disconnect()
                return .init(username: "new", token: "late")
            }
            XCTFail("A stale login cannot reconnect after disconnect")
        } catch is CancellationError { XCTAssertFalse(store.isConfigured) }
        try await store.connect("a") { _ in }
        await store.restoreUsername { _ in
            try await store.connect("b") { _ in }
            try await store.connect("a") { _ in }
            return "stale"
        }
        XCTAssertNil(store.username)
        await store.restoreUsername { _ in "current" }
        XCTAssertEqual(store.username, "current")
    }

    @MainActor func testPrivateTokenSurvivesUpdatesButDoesNotSignInAfterReinstall() async throws {
        let suite = "PrivateAccess.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        func launch() -> HttpSyncSettingsStore {
            let store = HttpSyncSettingsStore(defaults: defaults)
            store.baseURL = "http://localhost/\(suite)"
            return store
        }
        let original = launch()
        defer { try? original.disconnect(); defaults.removePersistentDomain(forName: suite) }
        try await original.connect("old") { _ in }
        XCTAssertEqual(launch().token, "old")
        // Simulate an update from a version that wrote only the legacy migration marker.
        defaults.removePersistentDomain(forName: suite)
        defaults.set(true, forKey: "httpSync.privateLibrary.legacyRetired")
        XCTAssertEqual(launch().token, "old")

        defaults.removePersistentDomain(forName: suite)
        let reinstalled = launch()
        XCTAssertFalse(reinstalled.isConfigured)
        XCTAssertFalse(reinstalled.currentConfig().isConfigured)
        XCTAssertTrue(reinstalled.token.isEmpty)
        try await reinstalled.connect("new") { _ in XCTAssertFalse(reinstalled.isConfigured) }
        XCTAssertEqual(launch().token, "new")
        try reinstalled.disconnect()
        XCTAssertFalse(launch().isConfigured)
    }

    @MainActor func testPrivateTokenIsActivatedOnlyAfterVerificationAndCanBeRemoved() async throws {
        let suite = "PrivateAccess.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HttpSyncSettingsStore(defaults: defaults)
        store.baseURL = "http://localhost/\(suite)"
        defer { try? store.disconnect() }

        do {
            try await store.connect("rejected") { _ in throw PodcastHTTPError(status: 401, message: "Rejected") }
            XCTFail("Invalid tokens must not activate a library")
        } catch {
            XCTAssertFalse(store.isConfigured)
        }
        do {
            try await store.connect("interrupted") { _ in try store.disconnect() }
            XCTFail("A late verification must not reactivate a disconnected account")
        } catch is CancellationError {
            XCTAssertFalse(store.isConfigured)
        }
        try await store.connect(" accepted ") { candidate in
            XCTAssertEqual(candidate.token, "accepted")
            XCTAssertFalse(store.isConfigured)
        }
        XCTAssertTrue(store.isConfigured)
        XCTAssertEqual(store.token, "accepted")
        let previous = store.currentConfig()
        try await store.connect("replacement") { _ in }
        store.rejectIfUnauthorized(401, for: previous)
        store.rejectIfUnauthorized(503, for: store.currentConfig())
        XCTAssertEqual(store.token, "replacement")
        store.rejectIfUnauthorized(401, for: store.currentConfig())
        XCTAssertFalse(store.isConfigured)
        try await store.connect("again") { _ in }
        try store.disconnect()
        XCTAssertFalse(store.isConfigured)
    }

    @MainActor func testURLDraftRemainsEditableAndCursorBelongsToConfiguration() throws {
        let suite = "HttpSyncTransferTests-\(UUID())", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = HttpSyncSettingsStore(defaults: defaults)
        settings.baseURL = "https://"
        XCTAssertEqual(settings.baseURL, "https://")
        settings.baseURL = "https://one.example/"
        let original = settings.currentConfig()
        settings.lastSyncedAt = "2026-09-30T00:00:00Z"
        settings.baseURL = "https://two.example/"
        XCTAssertNil(settings.lastSyncedAt)
        settings.recordCursor("2026-10-01T00:00:00Z", for: original)
        XCTAssertNil(settings.lastSyncedAt)
        settings.recordCursor("2026-10-01T00:00:00Z", for: settings.currentConfig())
        XCTAssertNotNil(settings.lastSyncedAt)
    }
    func testLANEndpointsDoNotRequirePublicInternetOrPlaintextPublicServers() {
        for value in ["http://192.168.1.2:9000", "http://10.2.3.4", "http://172.31.2.3", "http://reader.local", "http://[fd00::1]", "http://127.0.0.1"] {
            XCTAssertTrue(HttpSyncSettingsStore.isSecureBaseURL(value), value)
        }
        for value in ["http://example.com", "http://172.32.2.3", "http://10.fake.1.2.3", "file:///tmp/x"] {
            XCTAssertFalse(HttpSyncSettingsStore.isSecureBaseURL(value), value)
        }
    }

    func testReadingLaneWritesAndDeletesLeaveFullReconcileFingerprintUnchanged() async throws {
        let base = FingerprintMemoryKV(), payload = "books/fixture/payload.manifest"
        _ = try await base.put(key: payload, contentType: "application/json", body: Data("payload".utf8))
        let ignored = ["app/reader_settings/device", "books/fixture/statistics",
                       "books/fixture/manga_statistics", "books/fixture/bookmark",
                       "sync/maps/books.json", "sync/maps/bookmarks/device.json",
                       "book-parts/fixture/digest/0.part"]
        for key in ignored {
            _ = try await base.put(key: key, contentType: "application/json", body: Data("before".utf8))
        }
        let baseline = try await fingerprint(base)
        XCTAssertEqual(Set(baseline.keys), [payload])
        let tracking = HttpSyncWriteTrackingTransport(base: base)
        for key in ignored {
            _ = try await tracking.put(key: key, contentType: "application/json", body: Data("after".utf8))
            let afterWrite = try await fingerprint(base)
            XCTAssertEqual(tracking.expectedLegacyEtags(after: baseline), afterWrite,
                           "an independent reading lane must not prevent map publication: \(key)")
            try await tracking.delete(key: key)
            let afterDelete = try await fingerprint(base)
            XCTAssertEqual(tracking.expectedLegacyEtags(after: baseline), afterDelete,
                           "deleting an independent reading key must not change the fingerprint: \(key)")
        }
        XCTAssertEqual(tracking.expectedLegacyEtags(after: baseline), baseline)
    }

    func testReconcileFingerprintTracksPayloadChangesAndPreservesUnchangedKeys() async throws {
        let base = FingerprintMemoryKV(), manifest = "books/fixture/payload.manifest"
        let archive = "books/fixture/payload.zip", metadata = "books/fixture/metadata"
        for key in [manifest, archive, metadata] {
            _ = try await base.put(key: key, contentType: "application/octet-stream", body: Data("original".utf8))
        }
        let baseline = try await fingerprint(base), tracking = HttpSyncWriteTrackingTransport(base: base)
        _ = try await tracking.get(key: manifest)
        _ = try await tracking.list(prefix: nil, since: nil, cursor: nil, limit: nil)
        XCTAssertEqual(tracking.expectedLegacyEtags(after: baseline), baseline,
                       "reading an unchanged payload must preserve its acknowledged identity")
        let manifestWrite = try await tracking.put(key: manifest, contentType: "application/json", body: Data("replacement".utf8))
        let file = try temporaryDirectory().appendingPathComponent("payload.zip")
        try Data("replacement archive".utf8).write(to: file)
        let archiveWrite = try await tracking.putFile(key: archive, contentType: "application/zip", fileURL: file)
        let expected = try XCTUnwrap(tracking.expectedLegacyEtags(after: baseline))
        XCTAssertEqual(expected[manifest], manifestWrite.etag)
        XCTAssertEqual(expected[archive], archiveWrite.etag)
        XCTAssertEqual(expected[metadata], baseline[metadata], "an untouched relevant key must remain in the fingerprint")
        let afterUploads = try await fingerprint(base)
        XCTAssertEqual(expected, afterUploads)
        try await tracking.delete(key: metadata)
        let afterDelete = try await fingerprint(base)
        XCTAssertEqual(tracking.expectedLegacyEtags(after: baseline), afterDelete)
        XCTAssertNil(afterDelete[metadata])
        _ = try await base.put(key: archive, contentType: "application/zip", body: Data("peer's newer archive".utf8))
        let afterPeerWrite = try await fingerprint(base)
        XCTAssertNotEqual(tracking.expectedLegacyEtags(after: baseline), afterPeerWrite,
                          "a concurrent payload change must still prevent map acknowledgement")
    }

    func testMissingETagOnlyPreventsAcknowledgingRelevantWrites() async throws {
        let preference = "app/reader_settings/device", statistics = "books/fixture/statistics"
        let bookmark = "books/fixture/bookmark", payload = "books/fixture/payload.manifest"
        let base = FingerprintMemoryKV(withoutEtags: [preference, statistics, bookmark, payload])
        let tracking = HttpSyncWriteTrackingTransport(base: base)
        for key in [preference, statistics, bookmark] {
            let response = try await tracking.put(key: key, contentType: "application/json", body: Data("reading state".utf8))
            XCTAssertNil(response.etag)
            XCTAssertEqual(tracking.expectedLegacyEtags(after: [:]), [:],
                           "an excluded key's missing ETag must not block map publication")
        }
        _ = try await tracking.put(key: payload, contentType: "application/json", body: Data("payload".utf8))
        XCTAssertNil(tracking.expectedLegacyEtags(after: [:]),
                     "a relevant write without an ETag cannot be safely acknowledged")
    }

    private func fingerprint(_ transport: any HttpSyncKvTransport) async throws -> [String: String] {
        let listing = try await transport.list(prefix: nil, since: nil, cursor: nil, limit: nil)
        return await HttpSyncListedKeys.index(listing).legacyEtags
    }

    // Uses the production background URLSession, its delegate and Foundation's real opaque
    // resume checkpoint, against the same HTTP server as the cross-platform integration suite.
    @MainActor func testNativeBackgroundDownloadCancelsResumesAndPreservesExactBytes() async throws {
        let (base, token) = try await connectToFixture()
        let data = Data((0..<(2 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
        let key = "tests/transfer-\(UUID()).zip"
        let client = HttpSyncKvClient(baseURL: base, bearerToken: token)
        _ = try await client.put(key: key, contentType: "application/zip", body: data)
        try await control(base: base, token: token, path: "/_test/download_next", body: ["pathPrefix": "/v1/kv/" + key, "chunkDelay": 0.04])
        let target = try temporaryDirectory().appendingPathComponent("payload.zip")
        var request = URLRequest(url: URL(string: base + "/v1/kv/" + key)!)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let began = expectation(description: "native delegate receives actual network bytes")
        let once = TransferSignal()
        let task = Task {
            try await HttpSyncBackgroundDownloads.shared.download(request, to: target) { written, _ in
                if written >= 128 * 1024, once.first() { began.fulfill() }
            }
        }
        await fulfillment(of: [began], timeout: 20)
        task.cancel()
        do { _ = try await task.value; XCTFail("cancelled transfer succeeded") }
        catch is CancellationError {} catch { XCTFail("unexpected cancellation: \(error)") }
        let record = HttpSyncDownloadRecord(request: request, destination: target)
        XCTAssertNotNil(record.resumeData, "Foundation checkpoint persisted for next sync")
        let result = try await HttpSyncBackgroundDownloads.shared.download(request, to: target) { _, _ in }
        XCTAssertNotNil(result)
        XCTAssertEqual(try Data(contentsOf: target), data)
        XCTAssertNil(record.resumeData, "completed download retires checkpoint")
        let requests = try await logs(base: base, token: token)
        XCTAssertTrue(requests.contains { ($0["path"] as? String) == "/v1/kv/" + key && ($0["range"] as? String)?.hasPrefix("bytes=") == true }, "resume must request remaining HTTP bytes")
    }
    @MainActor func testTruncatedBackgroundDownloadRecoversWithoutInstallingPartialData() async throws {
        let (base, token) = try await connectToFixture()
        let client = HttpSyncKvClient(baseURL: base, bearerToken: token)
        let data = Data(repeating: 37, count: 512 * 1024), key = "tests/retry-\(UUID()).zip"
        _ = try await client.put(key: key, contentType: "application/zip", body: data)
        try await control(base: base, token: token, path: "/_test/download_next", body: ["pathPrefix": "/v1/kv/" + key, "disconnectAfter": 65536])
        let target = try temporaryDirectory().appendingPathComponent("payload.zip")
        let result = try await client.downloadToFile(key: key, targetURL: target)
        XCTAssertNotNil(result)
        XCTAssertEqual(try Data(contentsOf: target), data)
    }
    @MainActor func testRateLimitedBackgroundDownloadUsesTheSharedRetryGate() async throws {
        let (base, token) = try await connectToFixture()
        let client = HttpSyncKvClient(baseURL: base, bearerToken: token)
        let key = "tests/limited-" + UUID().uuidString, body = Data("whole archive".utf8)
        _ = try await client.put(key: key, contentType: "application/zip", body: body)
        try await control(base: base, token: token, path: "/_test/fail_next", body: ["pathPrefix": "/v1/kv/" + key, "method": "GET", "status": 429])
        let target = try temporaryDirectory().appendingPathComponent("payload.zip")
        let fetched = try await client.downloadToFile(key: key, targetURL: target)
        XCTAssertNotNil(fetched)
        XCTAssertEqual(try Data(contentsOf: target), body)
        let attempts = try await logs(base: base, token: token).filter { ($0["path"] as? String) == "/v1/kv/" + key && ($0["method"] as? String) == "GET" }
        XCTAssertEqual(attempts.compactMap { $0["status"] as? Int }, [429, 200])
    }
    @MainActor func testCompletedBackgroundPartIsReusedOnlyForItsRequestAndSize() async throws {
        let (base, token) = try await connectToFixture()
        let dir = try temporaryDirectory()
        let client = HttpSyncKvClient(baseURL: base, bearerToken: token)
        let transport = HttpSyncWriteTrackingTransport(base: client)
        let bytes = Data("completed archive part".utf8)
        let target = dir.appendingPathComponent("0.part")
        let digestSource = dir.appendingPathComponent("source")
        try bytes.write(to: digestSource)
        let digest = try BookSyncArchive<String>.sha256OfFile(digestSource)
        let id = "restored-" + UUID().uuidString
        let key = HttpSyncBookParts.prefix(id, digest: digest) + "0.part"
        _ = try await client.put(key: key, contentType: "application/octet-stream", body: bytes)
        // Simulate the system delegate installing the part before the importer relaunches.
        let first = try await client.downloadToFile(key: key, targetURL: target)
        XCTAssertNotNil(first)
        try await client.delete(key: key)
        let archive = BookSyncArchive<String>(parts: .init(threshold: 1, partBytes: bytes.count))
        let manifest = BookSyncManifest(sha256: digest, sizeBytes: Int64(bytes.count), originalName: "book", format: "mokuro")
        let keys = HttpSyncPayloadKeys(syncId: id, manga: true, split: true)
        let zip = try await archive.downloadVerified(transport: transport, syncId: id, keys: keys,
                                                     manifest: manifest, directory: dir)
        XCTAssertEqual(try Data(contentsOf: zip), bytes)
        let requests = try await logs(base: base, token: token)
        XCTAssertEqual(requests.filter { ($0["path"] as? String) == "/v1/kv/" + key && ($0["method"] as? String) == "GET" }.count, 1)
    }

    @MainActor func testCompletedBackgroundArchiveSurvivesReconcileRestartWithoutAnotherDownload() async throws {
        let (base, token) = try await connectToFixture()
        let corpusPath = try XCTUnwrap(ProcessInfo.processInfo.environment["HOSHI_SYNC_CORPUS"])
        let corpus = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: corpusPath))) as! [String: Any]
        let entries = corpus["entries"] as! [[String: Any]]
        func fixture(_ suffix: String) throws -> Data {
            let entry = try XCTUnwrap(entries.first { ($0["key"] as? String) == "books/integration_manga/" + suffix })
            return try XCTUnwrap(Data(base64Encoded: entry["body"] as! String))
        }
        let zip = try fixture("payload.zip"), manifestData = try fixture("payload.manifest")
        let manifest = try JSONDecoder().decode(HttpSyncPayloadManifest.self, from: manifestData)
        let id = "cached-" + UUID().uuidString, keys = HttpSyncPayloadKeys.forFormat(.mokuro, syncId: id)
        let client = HttpSyncKvClient(baseURL: base, bearerToken: token)
        _ = try await client.put(key: keys.zip, contentType: "application/zip", body: zip)
        _ = try await client.put(key: keys.manifest, contentType: "application/json", body: manifestData)
        let books = try temporaryDirectory(), target = books.appendingPathComponent("installed")
        let checkpoint = HttpSyncDownloadCache.shared.directory(books: books, key: keys.zip, archiveSHA: manifest.sha256)
        let downloaded = try await client.downloadToFile(key: keys.zip, targetURL: checkpoint.appendingPathComponent("payload.zip"))
        XCTAssertNotNil(downloaded)
        // Model process termination after native completion but before the old reconciler installs it.
        try await client.delete(key: keys.zip)
        let before = try await logs(base: base, token: token).filter { ($0["path"] as? String) == "/v1/kv/" + keys.zip && ($0["method"] as? String) == "GET" }.count
        _ = try await HttpSyncPayloadCodec().downloadAndUnpack(transport: client, syncId: id, keys: keys, expectedFormat: .mokuro, targetDir: target)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("mokuro.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpoint.path))
        let after = try await logs(base: base, token: token).filter { ($0["path"] as? String) == "/v1/kv/" + keys.zip && ($0["method"] as? String) == "GET" }.count
        XCTAssertEqual(after, before)
    }
    /// Every read of a file returned an autoreleased buffer, so hashing a large book held all of
    /// it in memory and iOS closed the app.
    func testHashingALargeBookDoesNotHoldItInMemory() async throws {
        let book = try temporaryDirectory(), page = book.appendingPathComponent("page.bin")
        try Data().write(to: page)
        let file = try FileHandle(forWritingTo: page)
        try file.truncate(atOffset: 512 * 1024 * 1024)
        try file.close()
        @Sendable func footprint() -> UInt64 {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return result == KERN_SUCCESS ? info.phys_footprint : 0
        }
        let before = footprint()
        XCTAssertGreaterThan(before, 0)
        let sampler = Task.detached {
            var peak: UInt64 = 0
            while !Task.isCancelled { peak = max(peak, footprint()); try? await Task.sleep(for: .milliseconds(2)) }
            return peak
        }
        let sha = try await Task.detached { try HttpSyncPayloadCodec.contentSha(bookRoot: book) }.value
        sampler.cancel()
        let peak = await sampler.value
        XCTAssertTrue(sha.hasPrefix("sha256:"))
        XCTAssertGreaterThan(peak, 0)
        XCTAssertLessThan(Int64(peak) - Int64(before), 128 * 1024 * 1024)
    }

    func testPayloadReplacementDiscardsStaleCoverButKeepsReadingState() throws {
        let parent = try temporaryDirectory(), book = parent.appendingPathComponent("book"), staging = parent.appendingPathComponent("staged")
        for folder in [book, staging] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data("old cover".utf8).write(to: book.appendingPathComponent(FileNames.generatedCover))
        try Data("bookmark".utf8).write(to: book.appendingPathComponent("bookmark.json"))
        try Data("new page".utf8).write(to: staging.appendingPathComponent("page.txt"))
        try HttpSyncPayloadCodec().installReplacement(bookRoot: book, stagingRoot: staging, sha: "sha256:" + String(repeating: "a", count: 64))
        XCTAssertFalse(FileManager.default.fileExists(atPath: book.appendingPathComponent(FileNames.generatedCover).path))
        XCTAssertEqual(try String(contentsOf: book.appendingPathComponent("bookmark.json"), encoding: .utf8), "bookmark")
        XCTAssertEqual(try String(contentsOf: book.appendingPathComponent("page.txt"), encoding: .utf8), "new page")
    }
    /// The production client against the documented server: the keys are accepted, the listing
    /// reports the transcript's hash the way the backup compares it, and bytes come back intact.
    @MainActor func testRecordingBackupTransfersThroughTheRealSyncServer() async throws {
        let (base, token) = try await connectToFixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = String((0..<64).map { _ in "0123456789abcdef".randomElement() ?? "0" })
        let audio = root.appendingPathComponent("audio.mp3")
        try Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: audio)
        let transcript = try PodcastRules.encoder().encode(
            PodcastTranscript(episode: id, duration: 5, lines: [.init(start: 0, end: 2, text: "朝の散歩", english: nil)]))
        let meta = RecordingBackupMeta(id: id, title: "朝の散歩", addedAt: Date(timeIntervalSince1970: 1_800_000_000), durationSeconds: 5, fileExtension: "mp3")
        let store = BookSyncRecordingBackup(config: HttpSyncConfig(baseURL: base, token: token))

        try await store.upload(RecordingBackupUpload(meta: meta, audio: audio, transcript: transcript), replacing: nil) { _ in }
        let listed = try await store.list().first { $0.id == id }
        let entry = try XCTUnwrap(listed, "The server lists a backed-up recording.")
        XCTAssertEqual(entry.meta, meta)
        XCTAssertEqual(entry.audioBytes, 300_000)
        XCTAssertEqual(entry.transcriptHash, RecordingBackupCoding.hash(transcript), "The server's ETag is the transcript's SHA-256.")

        let restored = root.appendingPathComponent("restored.mp3")
        let fetched = try await store.download(entry, audioTo: restored) { _ in }
        XCTAssertEqual(fetched, transcript)
        XCTAssertEqual(try Data(contentsOf: restored), try Data(contentsOf: audio))
        let alone = try await store.transcript(entry)
        XCTAssertEqual(alone, transcript)

        try await store.delete(entry)
        let afterwards = try await store.list().contains { $0.id == id }
        XCTAssertFalse(afterwards)
    }

    @MainActor private func connectToFixture() async throws -> (String, String) {
        let env = ProcessInfo.processInfo.environment
        guard let base = env["HOSHI_KV_BASE_URL"], let token = env["HOSHI_KV_TOKEN"] else {
            throw XCTSkip("Run through Tests/Regression/test_sync_integration.py with the real HTTP server")
        }
        // Native background sessions belong to the currently authenticated private library.
        // Initialize that session just as a reader connecting to the fixture would.
        let settings = HttpSyncSettingsStore.shared
        let previousURL = settings.baseURL
        settings.baseURL = base
        let previousFixtureToken = settings.token
        addTeardownBlock { @MainActor in
            settings.token = previousFixtureToken
            settings.baseURL = previousURL
        }
        try await settings.connect(token)
        return (base, token)
    }
    private func control(base: String, token: String, path: String, body: [String: Any]) async throws {
        var request = URLRequest(url: URL(string: base + path)!)
        request.httpMethod = "POST"; request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }
    private func logs(base: String, token: String) async throws -> [[String: Any]] {
        var request = URLRequest(url: URL(string: base + "/_test/requests")!)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (body, _) = try await URLSession.shared.data(for: request)
        return (try JSONSerialization.jsonObject(with: body) as? [String: Any])?["requests"] as? [[String: Any]] ?? []
    }
}
nonisolated private final class TransferSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var sent = false
    func first() -> Bool { lock.withLock { if sent { return false }; sent = true; return true } }
}

private actor FingerprintMemoryKV: HttpSyncKvTransport {
    private struct Value {
        let body: Data
        let contentType: String
        let etag: String?
    }
    private var values: [String: Value] = [:]
    private let withoutEtags: Set<String>
    init(withoutEtags: Set<String> = []) { self.withoutEtags = withoutEtags }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse {
        let etag = withoutEtags.contains(key) ? nil : "body:" + body.base64EncodedString()
        values[key] = Value(body: body, contentType: contentType, etag: etag)
        return .init(key: key, lastModified: "2026-11-08T00:00:00Z", etag: etag, size: body.count)
    }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse {
        try await put(key: key, contentType: contentType, body: Data(contentsOf: fileURL))
    }
    func get(key: String) async throws -> HttpSyncKvFetched? {
        values[key].map { .init(body: $0.body, contentType: $0.contentType,
                               lastModified: "2026-11-08T00:00:00Z", etag: $0.etag ?? "") }
    }
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? { nil }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList {
        .init(keys: values.compactMap { key, value in
            guard prefix == nil || key.hasPrefix(prefix!) else { return nil }
            return .init(key: key, lastModified: "2026-11-08T00:00:00Z", etag: value.etag, size: value.body.count)
        })
    }
    func delete(key: String) async throws { values[key] = nil }
}
