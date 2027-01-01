// SPDX-License-Identifier: GPL-3.0-or-later

import CloudKit
import XCTest
@testable import Sui_Manga

private actor MediaStatisticsTestCloud: MediaStatisticsTransport {
    private var accountID = "fixture-one"
    private var offline = false
    private var records: [String: MediaStatisticsSnapshot] = [:]
    private var calls = 0

    func account() async throws -> String {
        if offline { throw ICloudStatisticsError.unavailable }
        return accountID
    }

    func exchange(_ local: MediaStatisticsSnapshot, kind: MediaStudyKind,
                  account expected: String) async throws -> MediaStatisticsSnapshot {
        guard expected == accountID else { throw ICloudStatisticsError.accountChanged }
        calls += 1
        let id = accountID + kind.rawValue
        var next = records[id] ?? MediaStatisticsSnapshot()
        next.include(local)
        let verified = try MediaStatisticsSnapshot.decode(next.encoded())
        records[id] = verified
        return verified
    }

    func changeAccount() { accountID = "fixture-two" }
    func setOffline(_ value: Bool) { offline = value }
    func exchanges() -> Int { calls }
}

nonisolated final class MediaStatisticsSyncTests: XCTestCase {
    @MainActor private func client(_ server: MediaStatisticsTestCloud, kind: MediaStudyKind = .video,
                                   defaults: UserDefaults, now: Date,
                                   notifications: NotificationCenter = NotificationCenter()) -> MediaStudy {
        let cloud = ICloudMediaStatistics(kind: kind, defaults: defaults, notifications: notifications, makeCloud: { server })
        return MediaStudy(kind: kind, defaults: defaults, cloud: cloud, wallClock: { now })
    }

    @MainActor private func play(_ seconds: Int, on study: MediaStudy) {
        for tick in 0..<seconds {
            study.sample(playing: true, cues: [], time: Double(tick), now: Double(tick))
        }
        study.finish(now: Double(seconds))
    }

    @MainActor private func enable(_ study: MediaStudy) async {
        study.cloud.setEnabled(true)
        await study.cloud.synchronize()?.value
        XCTAssertTrue(study.cloud.enabled)
        XCTAssertFalse(study.cloud.working)
    }

    @MainActor func testNewIPadUsesOldVideoTotalsWithoutDuplicatingThemOnRefreshOrRestart() async throws {
        // This is the pre-sync VideoStudy.json format. No episode data is needed.
        struct ExistingFile: Encodable {
            let lifetime: MediaStudyCounts
            let days: [String: MediaStudyCounts]
        }
        let a = UUID().uuidString, b = UUID().uuidString
        let first = try XCTUnwrap(UserDefaults(suiteName: a)), second = try XCTUnwrap(UserDefaults(suiteName: b))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            first.removePersistentDomain(forName: a)
            second.removePersistentDomain(forName: b)
            try? FileManager.default.removeItem(at: file)
        }
        let now = Calendar.current.startOfDay(for: .now).addingTimeInterval(3600)
        let today = ReadingDay.key(now, calendar: .current)
        let counts = MediaStudyCounts(watched: 2475, studied: 3456, cues: 215, lookups: 80, translations: 17)
        let original = try JSONEncoder().encode(ExistingFile(lifetime: counts, days: [today: counts]))
        try original.write(to: file)
        let server = MediaStatisticsTestCloud()
        let mini = client(server, defaults: first, now: now)
        mini.load(from: file)
        let pro = client(server, defaults: second, now: now)
        XCTAssertFalse(mini.cloud.enabled)
        XCTAssertNil(pro.cloud.synchronize())
        XCTAssertEqual(pro.streak().current, 0)
        let before = await server.exchanges()
        XCTAssertEqual(before, 0)
        await enable(mini)
        await enable(pro)
        XCTAssertEqual(pro.lifetime, counts)
        XCTAssertEqual(pro.recent(days: 1, now: now), counts)
        XCTAssertEqual(pro.streak().current, 1)
        XCTAssertEqual(pro.streak().todaySeconds, 2475)
        XCTAssertEqual(pro.localTotals, MediaStudy.Totals())
        XCTAssertEqual(try Data(contentsOf: file), original)
        for _ in 0..<3 {
            await mini.cloud.synchronize()?.value
            await pro.cloud.synchronize()?.value
        }
        XCTAssertEqual(mini.lifetime, counts)
        XCTAssertEqual(pro.lifetime, counts)
        let reopened = client(server, defaults: first, now: now)
        reopened.load(from: file)
        await reopened.cloud.synchronize()?.value
        XCTAssertEqual(reopened.lifetime, counts)
        pro.cloud.setEnabled(false)
        XCTAssertEqual(pro.lifetime.watched, 0)
        XCTAssertEqual(pro.streak().current, 0)
        XCTAssertEqual(mini.lifetime, counts)
    }

    @MainActor func testTwoDevicesEarnOneGoalAndKeepVideoSeparateFromPodcasts() async throws {
        let a = UUID().uuidString, b = UUID().uuidString
        let first = try XCTUnwrap(UserDefaults(suiteName: a)), second = try XCTUnwrap(UserDefaults(suiteName: b))
        defer { first.removePersistentDomain(forName: a); second.removePersistentDomain(forName: b) }
        let now = Calendar.current.startOfDay(for: .now).addingTimeInterval(3600)
        let server = MediaStatisticsTestCloud()
        let mini = client(server, defaults: first, now: now)
        let pro = client(server, defaults: second, now: now)
        play(300, on: mini)
        play(300, on: pro)
        XCTAssertEqual(mini.streak().current, 0)
        await enable(mini)
        await enable(pro)
        await mini.cloud.synchronize()?.value
        XCTAssertEqual(pro.streak().current, 1)
        XCTAssertEqual(mini.streak().todaySeconds, 600)
        pro.setGoalMinutes(15)
        await pro.cloud.synchronize()?.value
        await mini.cloud.synchronize()?.value
        XCTAssertEqual(mini.goalMinutes, 15)
        XCTAssertEqual(mini.streak().current, 0)
        play(300, on: mini)
        await mini.cloud.synchronize()?.value
        await pro.cloud.synchronize()?.value
        XCTAssertEqual(pro.streak().current, 1)
        XCTAssertEqual(pro.streak().todaySeconds, 900)
        let podcast = client(server, kind: .podcast, defaults: first, now: now)
        XCTAssertFalse(podcast.cloud.enabled)
        play(12, on: podcast)
        await enable(podcast)
        let other = client(server, kind: .podcast, defaults: second, now: now)
        await enable(other)
        XCTAssertEqual(other.lifetime.watched, 12)
        XCTAssertEqual(other.goalMinutes, 10)
        XCTAssertEqual(pro.lifetime.watched, 900)
        mini.cloud.setEnabled(false)
        XCTAssertEqual(mini.goalMinutes, 10)
        XCTAssertEqual(mini.lifetime.watched, 600)
    }

    @MainActor func testOfflineRetryAndAccountChangesIsolatePrivateStatistics() async throws {
        let a = UUID().uuidString, b = UUID().uuidString
        let first = try XCTUnwrap(UserDefaults(suiteName: a)), second = try XCTUnwrap(UserDefaults(suiteName: b))
        defer { first.removePersistentDomain(forName: a); second.removePersistentDomain(forName: b) }
        let server = MediaStatisticsTestCloud(), center = NotificationCenter()
        let now = Calendar.current.startOfDay(for: .now).addingTimeInterval(3600)
        let mini = client(server, defaults: first, now: now, notifications: center)
        let pro = client(server, defaults: second, now: now)
        play(25, on: mini)
        play(10, on: pro)
        await enable(mini)
        await enable(pro)
        await server.setOffline(true)
        play(5, on: pro)
        await pro.cloud.synchronize()?.value
        XCTAssertEqual(pro.lifetime.watched, 40)
        XCTAssertTrue(pro.cloud.enabled)
        await server.setOffline(false)
        await pro.cloud.synchronize()?.value
        await mini.cloud.synchronize()?.value
        XCTAssertEqual(mini.lifetime.watched, 40)
        center.post(name: .CKAccountChanged, object: nil)
        XCTAssertFalse(mini.cloud.enabled)
        XCTAssertEqual(mini.lifetime.watched, 25)
        let previous = await server.exchanges()
        await server.changeAccount()
        await pro.cloud.synchronize()?.value
        let next = await server.exchanges()
        XCTAssertEqual(previous, next)
        XCTAssertFalse(pro.cloud.enabled)
        XCTAssertEqual(pro.lifetime.watched, 15)
        XCTAssertEqual(pro.cloud.snapshot.sources.count, 0)
    }

    @MainActor func testCombinedGoalSurvivesTheYearOfDetailedDailyTotals() async throws {
        let a = UUID().uuidString, b = UUID().uuidString
        let first = try XCTUnwrap(UserDefaults(suiteName: a)), second = try XCTUnwrap(UserDefaults(suiteName: b))
        defer { first.removePersistentDomain(forName: a); second.removePersistentDomain(forName: b) }
        let server = MediaStatisticsTestCloud()
        var date = Calendar.current.startOfDay(for: .now).addingTimeInterval(3600)
        let mini = MediaStudy(defaults: first, cloud: ICloudMediaStatistics(kind: .video, defaults: first,
            makeCloud: { server }), wallClock: { date })
        let pro = MediaStudy(defaults: second, cloud: ICloudMediaStatistics(kind: .video, defaults: second,
            makeCloud: { server }), wallClock: { date })
        mini.setGoalMinutes(1)
        pro.setGoalMinutes(1)
        for i in 0..<368 {
            if i > 0 { date = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: date)) }
            play(30, on: mini)
            play(30, on: pro)
        }
        XCTAssertEqual(mini.streak().current, 0)
        await enable(mini)
        await enable(pro)
        await mini.cloud.synchronize()?.value
        XCTAssertEqual(mini.dailyCounts.count, 366)
        XCTAssertEqual(mini.streak().current, 368)
        XCTAssertEqual(pro.streak().qualifyingDays, 368)
    }

    @MainActor func testMigratingToAnotherIPadPreservesOriginalAndPostMigrationActivity() throws {
        let day = "2026-12-31"
        func counters(_ seconds: Double) -> MediaStudy.Totals {
            var value = MediaStudy.Totals()
            value.lifetime = MediaStudyCounts(watched: seconds, studied: seconds)
            value.days = [day: value.lifetime]
            return value
        }
        var original = MediaStatisticsWriter()
        XCTAssertTrue(original.attach(vendor: "first", local: counters(40)))
        var restored = try PropertyListDecoder().decode(MediaStatisticsWriter.self, from: PropertyListEncoder().encode(original))
        XCTAssertTrue(restored.attach(vendor: "second", local: counters(40)))
        XCTAssertFalse(restored.attach(vendor: "second", local: counters(42)))
        var remote = original.contribution(counters(45))
        let local = restored.contribution(counters(50))
        remote.include(local)
        XCTAssertEqual(remote.sources.count, 2)
        XCTAssertEqual(remote.combined(with: local), counters(55))
        XCTAssertEqual(remote.combined(with: original.contribution(counters(45))), counters(55))
        XCTAssertFalse(String(decoding: try remote.encoded(), as: UTF8.self).contains("second"))
    }

    @MainActor func testStaleUploadDoesNotEraseProgressAndMalformedRecordsAreRejected() throws {
        let id = UUID().uuidString, day = "2026-12-31"
        var snapshot = MediaStatisticsSnapshot(), early = MediaStudy.Totals()
        early.lifetime = MediaStudyCounts(watched: 60, studied: 70, lookups: 2)
        early.days[day] = early.lifetime
        var later = early
        later.lifetime = MediaStudyCounts(watched: 200, studied: 290, lookups: 4)
        later.days[day] = later.lifetime
        snapshot.include(later, source: id)
        snapshot.include(early, source: id)
        XCTAssertEqual(snapshot.sources[id], later)
        XCTAssertEqual(try MediaStatisticsSnapshot.decode(snapshot.encoded()), snapshot)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot.encoded()) as? [String: Any])
        let sources = try XCTUnwrap(object["sources"] as? [String: Any])
        let item = try XCTUnwrap(sources[id] as? [String: Any])
        XCTAssertEqual(Set(item.keys), ["days", "lifetime"])
        snapshot.sources[id]?.days["invalid"] = MediaStudyCounts()
        XCTAssertThrowsError(try MediaStatisticsSnapshot.decode(snapshot.encoded()))
        snapshot.sources[id] = later
        snapshot.sources[id]?.lifetime.watched = -1
        XCTAssertThrowsError(try MediaStatisticsSnapshot.decode(snapshot.encoded()))
        snapshot.sources[id] = later
        snapshot.version = 2
        XCTAssertThrowsError(try MediaStatisticsSnapshot.decode(snapshot.encoded()))
    }
}
