// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import ViewerCore
import XCTest
@testable import Sui_Manga

private actor MediaTestKV: HttpSyncKvTransport {
    var records: [String: Data] = [:]
    var writes = 0
    var attempts = 0
    var rival: Data?
    var offline = false
    func setOffline(_ value: Bool) { offline = value }
    func setRival(_ value: Data) { rival = value }
    func seed(_ key: String, _ data: Data) { records[key] = data }
    func get(key: String) async throws -> HttpSyncKvFetched? {
        if offline { throw URLError(.notConnectedToInternet) }
        return records[key].map {
            .init(body: $0, contentType: "application/octet-stream", lastModified: "", etag: "sha256:" + ContentHash.data($0))
        }
    }
    func put(key: String, contentType: String, body: Data, condition: HttpSyncKvWriteCondition) async throws -> HttpSyncKvWriteResponse {
        attempts += 1
        if let rival { records[key] = rival; self.rival = nil }
        guard records[key].map({ "sha256:" + ContentHash.data($0) }) == condition.etag
        else { throw HttpSyncError("Concurrent update", statusCode: 412) }
        writes += 1
        records[key] = body
        return .init(key: key, lastModified: "", etag: "sha256:" + ContentHash.data(body), size: body.count)
    }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse {
        XCTFail("Unconditional writes lose other devices' updates")
        throw URLError(.badServerResponse)
    }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse { throw URLError(.badURL) }
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? { nil }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList { .init(keys: []) }
    func delete(key: String) async throws { XCTFail() }
}

private actor StaffTestServer {
    var allowed = false
    var lostReceipt = true
    var uploads: [Data] = []
    var requests = 0
    func authorize(_ value: Bool) { allowed = value }
    func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
        requests += 1
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        var reply: [String: Any] = ["enabled": allowed, "version": 1, "maxBytes": 131072]
        if request.httpMethod == "PUT" {
            XCTAssertTrue(allowed)
            let data = try XCTUnwrap(request.httpBody)
            uploads.append(data)
            XCTAssertEqual(url.lastPathComponent, ContentHash.data(data))
            XCTAssertTrue(url.path.contains("/media-interactions/video/"))
            reply = ["stored": true, "id": lostReceipt ? "wrong" : url.lastPathComponent]
            lostReceipt = false
        } else {
            XCTAssertEqual(url.path, "/api/book_sync/v1/media-interactions/capabilities")
        }
        return (try JSONSerialization.data(withJSONObject: reply),
                HTTPURLResponse(url: url, statusCode: allowed ? 200 : 403, httpVersion: nil, headerFields: nil)!)
    }
}

private actor MediaMirror: MediaStatisticsTransport {
    var data = MediaStatisticsSnapshot()
    func account() async throws -> String { "cloud" }
    func exchange(_ local: MediaStatisticsSnapshot, kind: MediaStudyKind, account: String) async throws -> MediaStatisticsSnapshot {
        data.include(local)
        return data
    }
}

nonisolated final class BookSyncMediaTests: XCTestCase {
    @MainActor private func fixture(_ kv: MediaTestKV, staff: StaffTestServer = .init(),
                                     cloud: MediaMirror = .init(), kind: MediaStudyKind = .video) throws -> (MediaStudy, UserDefaults) {
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        addTeardownBlock {
            UserDefaults(suiteName: id)?.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: root)
        }
        let config = HttpSyncConfig(baseURL: HttpSyncSettingsStore.defaultBaseURL, token: "fixture")
        let book = BookSyncMediaStatistics(kind: kind, defaults: defaults, connection: { config },
            transport: { _ in kv }, staff: MediaStaffService(send: { try await staff.respond($0) }), vendor: "fixture")
        let apple = ICloudMediaStatistics(kind: kind, defaults: defaults, notifications: NotificationCenter(), makeCloud: { cloud })
        let study = MediaStudy(kind: kind, defaults: defaults, cloud: apple, book: book)
        study.episodes.configure(root: root)
        study.load(from: root.appendingPathComponent("local.json"))
        return (study, defaults)
    }

    @MainActor private func play(_ seconds: Int, _ study: MediaStudy) {
        for index in 0..<seconds {
            study.sample(playing: true, cues: [], time: Double(index), now: Double(index))
        }
        study.finish(now: Double(seconds))
    }

    @MainActor func testFullYearCompressesAndMalformedDataIsNeverReplaced() async throws {
        var year = MediaStudy.Totals()
        for index in 0..<365 {
            let day = Date.now.addingTimeInterval(-Double(index) * 86400)
            let counts = MediaStudyCounts(watched: Double(index), studied: 458, cues: 19, lookups: 3, translations: 1)
            year.days[ReadingDay.key(day, calendar: .current)] = counts
            year.lifetime.add(counts)
        }
        var snapshot = MediaStatisticsSnapshot()
        snapshot.include(year, source: UUID().uuidString)
        let bytes = try MediaTotalsExchange.pack(snapshot)
        XCTAssertLessThan(bytes.count * 3, try snapshot.encoded().count)
        XCTAssertEqual(try MediaTotalsExchange.unpack(bytes), snapshot)
        XCTAssertThrowsError(try MediaTotalsExchange.unpack(Data(count: MediaTotalsExchange.limit + 1)))
        let kv = MediaTestKV()
        await kv.seed(MediaTotalsExchange.key(.video), Data("unknown".utf8))
        do { _ = try await MediaTotalsExchange.exchange(snapshot, kind: .video, via: kv); XCTFail() } catch {}
        let writes = await kv.attempts
        XCTAssertEqual(writes, 0)
    }

    @MainActor func testConcurrentFirstWriteAndUnchangedRetry() async throws {
        var a = MediaStatisticsSnapshot(), b = MediaStatisticsSnapshot(), one = MediaStudy.Totals()
        one.lifetime.watched = 5
        a.include(one, source: UUID().uuidString)
        b.include(one, source: UUID().uuidString)
        let kv = MediaTestKV()
        await kv.setRival(try MediaTotalsExchange.pack(a))
        let both = try await MediaTotalsExchange.exchange(b, kind: .video, via: kv)
        XCTAssertEqual(both.combined(with: .init()).lifetime.watched, 10)
        let replay = try await MediaTotalsExchange.exchange(b, kind: .video, via: kv)
        XCTAssertEqual(replay, both)
        let attempts = await kv.attempts, writes = await kv.writes
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(writes, 1)
    }

    @MainActor func testCombinedServicesCountOnceAndDontForwardOtherLibraries() async throws {
        let kv = MediaTestKV(), cloud = MediaMirror()
        let (mini, defaults) = try fixture(kv, cloud: cloud)
        let (pro, _) = try fixture(kv, cloud: cloud)
        let (phone, _) = try fixture(kv, cloud: cloud)
        play(300, mini)
        play(200, pro)
        play(100, phone)
        XCTAssertNil(mini.book.synchronize())
        pro.book.setEnabled(true)
        await pro.book.synchronize()?.value
        phone.cloud.setEnabled(true)
        await phone.cloud.synchronize()?.value
        mini.cloud.setEnabled(true)
        await mini.cloud.synchronize()?.value
        mini.book.setEnabled(true)
        await mini.book.synchronize()?.value
        XCTAssertEqual(mini.lifetime.watched, 600)
        XCTAssertEqual(mini.streak().current, 1)
        await pro.book.synchronize()?.value
        await phone.cloud.synchronize()?.value
        XCTAssertEqual(pro.lifetime.watched, 500)
        XCTAssertEqual(phone.lifetime.watched, 400)
        pro.cloud.setEnabled(true)
        await pro.cloud.synchronize()?.value
        await mini.cloud.synchronize()?.value
        XCTAssertEqual(mini.lifetime.watched, 600)
        XCTAssertEqual(pro.lifetime.watched, 600)
        let (podcast, _) = try fixture(kv, kind: .podcast)
        podcast.book.setEnabled(true)
        await podcast.book.synchronize()?.value
        XCTAssertEqual(podcast.lifetime.watched, 0)
        mini.cloud.setEnabled(false)
        XCTAssertEqual(mini.lifetime.watched, 500)
        BookSyncMediaStatistics.disconnect(defaults)
        XCTAssertFalse(mini.book.enabled)
        XCTAssertEqual(mini.lifetime.watched, 300)
        XCTAssertNil(mini.book.synchronize())
    }

    @MainActor func testPodcastOfflineRetryPreservesGoalAndStreak() async throws {
        let kv = MediaTestKV()
        let (a, _) = try fixture(kv, kind: .podcast), (b, _) = try fixture(kv, kind: .podcast)
        play(61, a)
        a.setGoalMinutes(1)
        await kv.setOffline(true)
        a.book.setEnabled(true)
        await a.book.synchronize()?.value
        XCTAssertEqual(a.lifetime.watched, 61)
        await kv.setOffline(false)
        a.book.flushPending()
        await a.book.synchronize()?.value
        b.book.setEnabled(true)
        await b.book.synchronize()?.value
        XCTAssertEqual(b.streak().current, 1)
        XCTAssertEqual(b.goalMinutes, 1)
        XCTAssertEqual(b.lifetime.watched, 61)
        XCTAssertEqual(b.localTotals.lifetime.watched, 0)
    }

    @MainActor func testLegacyBackupCountsOnceAndSubsequentActivityCountsTwice() {
        var a = MediaStatisticsWriter(), b = MediaStatisticsWriter(), c = MediaStatisticsWriter()
        var base = MediaStudy.Totals()
        base.lifetime.watched = 100
        let id = UUID().uuidString
        XCTAssertTrue(a.attach(vendor: "1", local: base, legacyID: id))
        XCTAssertTrue(b.attach(vendor: "2", local: base, legacyID: id))
        XCTAssertTrue(c.attach(vendor: "3", local: base, legacyID: UUID().uuidString))
        base.lifetime.watched += 10
        let first = a.contribution(base)
        XCTAssertEqual(first.combined(with: b.contribution(base)).lifetime.watched, 120)
        XCTAssertEqual(first.combined(with: c.contribution(base)).lifetime.watched, 220)
    }

    @MainActor func testOrdinaryAccountAndCancelledEnrollmentCannotUpload() async throws {
        let server = StaffTestServer()
        let (study, defaults) = try fixture(MediaTestKV(), staff: server)
        let book = study.book
        book.setEnabled(true)
        await book.synchronize()?.value
        let initial = await server.requests
        XCTAssertEqual(initial, 0)
        await book.checkAccess()
        XCTAssertFalse(book.staffAvailable)
        XCTAssertNil(book.setSharing(true))
        await server.authorize(true)
        await book.checkAccess()
        XCTAssertTrue(book.staffAvailable)
        let enrolling = book.setSharing(true)
        XCTAssertNotNil(enrolling)
        await book.setSharing(false)?.value
        await enrolling?.value
        XCTAssertFalse(book.sharing)
        await book.setSharing(true)?.value
        XCTAssertTrue(book.sharing)
        study.episodes.enabled = false
        XCTAssertFalse(book.sharing)
        study.episodes.enabled = true
        await book.synchronize()?.value
        XCTAssertFalse(book.sharing)
        await book.setSharing(true)?.value
        XCTAssertTrue(book.sharing)
        BookSyncMediaStatistics.disconnect(defaults)
        XCTAssertFalse(book.sharing)
        XCTAssertFalse(book.staffAvailable)
        XCTAssertNil(defaults.string(forKey: "bookMedia.v1.video.scope"))
        let uploads = await server.uploads
        XCTAssertTrue(uploads.isEmpty)
    }

    @MainActor func testStaffOnlyAfterConsentLostReceiptAndRevocation() async throws {
        let server = StaffTestServer()
        let (study, _) = try fixture(MediaTestKV(), staff: server)
        let book = study.book
        await server.authorize(true)
        await book.checkAccess()
        XCTAssertTrue(book.staffAvailable)
        study.episodes.sample(id: "private-id", title: "private-name", position: 3, duration: 90, rate: 1, phase: .paused)
        study.episodes.record(.translationView, source: "line")
        XCTAssertNil(book.synchronize())
        await book.setSharing(true)?.value
        XCTAssertTrue(book.sharing)
        study.episodes.record(.wordTap, source: "private-word")
        await book.synchronize()?.value
        await book.synchronize()?.value
        await book.synchronize()?.value
        let sent = await server.uploads
        XCTAssertEqual(sent.count, 2)
        let first = try XCTUnwrap(sent.first)
        XCTAssertEqual(first, sent.last)
        let text = String(decoding: first, as: UTF8.self)
        XCTAssertTrue(text.contains("wordTap"))
        XCTAssertFalse(text.contains("translationView"))
        XCTAssertFalse(text.contains("private"))
        await server.authorize(false)
        study.episodes.record(.wordTap, source: "line")
        await book.synchronize()?.value
        XCTAssertFalse(book.sharing)
        XCTAssertFalse(book.staffAvailable)
        let final = await server.uploads
        XCTAssertEqual(final.count, 2)
        study.episodes.finish()
    }

    @MainActor func testArchivedAndReplayedDetailForOneWriterCountOnce() {
        let source = UUID().uuidString
        let date = "2025-02-01"
        var detail = MediaStudy.Totals(), archive = MediaStudy.Totals()
        detail.days[date] = MediaStudyCounts(watched: 20)
        archive.earlierPlayback = [date: 20]
        for (a, b) in [(detail, archive), (archive, detail)] {
            var snapshot = MediaStatisticsSnapshot()
            snapshot.include(a, source: source)
            snapshot.include(b, source: source)
            let combined = snapshot.combined(with: .init())
            XCTAssertEqual((combined.days[date]?.watched ?? 0) + (combined.earlierPlayback?[date] ?? 0), 20)
        }
    }
}
