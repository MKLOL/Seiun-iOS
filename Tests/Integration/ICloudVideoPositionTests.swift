// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ViewerCore
import XCTest
@testable import Sui_Manga

private actor PositionTestCloud: VideoPositionCloud {
    var identity = "first-apple"
    var offline = false
    var calls = 0
    var records: [String: VideoProgress] = [:]
    func setOffline(_ value: Bool) { offline = value }
    func changeUser() { identity = "second-apple" }
    func account() throws -> String {
        calls += 1
        if offline { throw ICloudStatisticsError.unavailable }
        return identity
    }

    func exchangePositions(_ rows: [VideoPositionQuery], account: String) throws -> [String: VideoProgress] {
        guard account == identity else { throw ICloudStatisticsError.accountChanged }
        var result: [String: VideoProgress] = [:]
        for row in rows {
            if let local = row.point, records[row.name].map({ $0 < local }) ?? true { records[row.name] = local }
            result[row.name] = records[row.name]
        }
        return result
    }
}

nonisolated final class ICloudVideoPositionTests: XCTestCase {
    @MainActor private final class Account {
        var config: HttpSyncConfig?
    }
    private let id = String(repeating: "c", count: 64)

    @MainActor private func make(_ cloud: PositionTestCloud, account: Account? = nil,
                                 kv: MemoryVideoKV = MemoryVideoKV(), restart: VideoLibraryStore? = nil) throws -> VideoLibraryStore {
        let root = restart?.root ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = root.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        if restart == nil {
            let media = root.appendingPathComponent("Media")
            try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
            try Data().write(to: media.appendingPathComponent(id + ".mp4"))
            addTeardownBlock {
                try? FileManager.default.removeItem(at: root)
                UserDefaults.standard.removePersistentDomain(forName: suite)
            }
        }
        let sync = VideoProgressSync(iCloud: ICloudVideoPositions(defaults: defaults, makeCloud: { cloud }),
                                     connection: { account?.config }, transport: { _ in kv })
        return VideoLibraryStore(directory: root, defaults: defaults, progressSync: sync)
    }

    @MainActor func testPrivatePositionOptInRewindAndOfflineRestartWithoutBookSync() async throws {
        let cloud = PositionTestCloud()
        let a = try make(cloud), b = try make(cloud)
        a.savePosition(145, duration: 180, id: id)
        await a.progressSync.refresh(a)
        let calls = await cloud.calls
        XCTAssertEqual(calls, 0)
        await a.progressSync.iCloud.enable(a)?.value
        await b.progressSync.iCloud.enable(b)?.value
        let movie = try XCTUnwrap(b.movies.first)
        XCTAssertEqual(b.state(for: movie).position.value, 145)
        XCTAssertEqual(b.state(for: movie).duration.value, 180)
        await cloud.setOffline(true)
        b.savePosition(17, duration: 180, id: id)
        await b.progressSync.flush(b, id: id)?.value
        let restarted = try make(cloud, restart: b)
        XCTAssertTrue(restarted.progressSync.iCloud.enabled)
        await cloud.setOffline(false)
        await restarted.progressSync.refresh(restarted)
        await a.progressSync.beforeOpening(a, id: id)
        XCTAssertEqual(a.state(for: movie).position.value, 17)
        let records = await cloud.records
        XCTAssertEqual(records.count, 1, "Seeks and devices share a single position record")
        XCTAssertFalse(try XCTUnwrap(records.keys.first).contains(id))
        XCTAssertTrue(a.progressJournal.pending.isEmpty)
        a.progressSync.iCloud.disable()
        XCTAssertNil(a.progressSync.iCloud.sync(a))
        let copy = try make(cloud, restart: a)
        XCTAssertFalse(copy.progressSync.iCloud.enabled)
        XCTAssertEqual(copy.state(for: movie).position.value, 17)
    }

    @MainActor func testBookAndAppleAccountsCannotReadOtherLibrariesOrSilentlyReauthorize() async throws {
        let cloud = PositionTestCloud(), account = Account(), kv = MemoryVideoKV()
        let a = HttpSyncConfig(baseURL: "https://library.invalid", token: "fixture-one")
        account.config = a
        let library = try make(cloud, account: account, kv: kv)
        let movie = try XCTUnwrap(library.movies.first)
        library.savePosition(70, duration: 180, id: id)
        await library.progressSync.iCloud.enable(library)?.value
        account.config = HttpSyncConfig(baseURL: a.baseURL, token: "fixture-two")
        await library.progressSync.iCloud.sync(library)?.value
        XCTAssertEqual(library.state(for: movie).position.value, 0)
        library.savePosition(5, duration: 180, id: id)
        await library.progressSync.iCloud.sync(library)?.value
        let records = await cloud.records
        XCTAssertEqual(records.count, 2)
        account.config = a
        await library.progressSync.iCloud.sync(library)?.value
        XCTAssertEqual(library.state(for: movie).position.value, 70)
        await cloud.changeUser()
        await library.progressSync.iCloud.sync(library)?.value
        XCTAssertFalse(library.progressSync.iCloud.enabled)
        let after = await cloud.records
        XCTAssertEqual(after, records)
    }

    @MainActor func testBookRewindReachesCloudOnFirstRefreshAndSurvivesLaterOfflineEdits() async throws {
        let cloud = PositionTestCloud(), account = Account(), kv = MemoryVideoKV()
        account.config = HttpSyncConfig(baseURL: "https://library.invalid", token: "fixture")
        let library = try make(cloud, account: account, kv: kv)
        library.savePosition(145, duration: 180, id: id, now: Date(timeIntervalSince1970: 100))
        await library.progressSync.iCloud.enable(library)?.value
        let key = VideoProgress.prefix + id + "/" + String(repeating: "a", count: 32) + ".json"
        let rewind = VideoProgress(positionMs: 3_000, durationMs: 180_000, updatedAtMs: 120_000)
        _ = try await kv.put(key: key, contentType: "application/json", body: JSONEncoder().encode(rewind))
        await library.progressSync.refresh(library)
        let records = await cloud.records
        XCTAssertEqual(Array(records.values), [rewind])
        // An earlier cloud response cannot cancel a later offline edit.
        library.savePosition(7, duration: 180, id: id, now: Date(timeIntervalSince1970: 125))
        try library.mergeCloudPositions([id: rewind], book: account.config?.account)
        XCTAssertEqual(library.states[id]?.position.value, 7)
    }

    @MainActor func testNewerCloudRewindMirrorsToBookSyncWithoutPublishingVideoMetadata() async throws {
        let cloud = PositionTestCloud(), account = Account(), kv = MemoryVideoKV()
        account.config = HttpSyncConfig(baseURL: "https://library.invalid", token: "fixture")
        let first = try make(cloud, account: account, kv: kv), second = try make(cloud, account: account, kv: kv)
        second.savePosition(80, duration: 180, id: id, now: Date(timeIntervalSince1970: 1000))
        first.savePosition(10, duration: 180, id: id, now: Date(timeIntervalSince1970: 2000))
        await first.progressSync.iCloud.enable(first)?.value
        await second.progressSync.iCloud.enable(second)?.value
        await second.progressSync.refresh(second, id: id)
        let movie = try XCTUnwrap(second.movies.first)
        XCTAssertEqual(second.state(for: movie).position.value, 10)
        let path = VideoProgress.prefix + id + "/" + second.progressWriter + ".json"
        let bytes = await kv.bodies[path]
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(bytes)) as? [String: Int64])
        XCTAssertEqual(Set(object.keys), ["positionMs", "durationMs", "updatedAtMs"])
        XCTAssertEqual(object["positionMs"], 10_000)
        XCTAssertEqual(object["updatedAtMs"], 2_000_000)
    }
}
