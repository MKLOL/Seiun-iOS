import XCTest
import CryptoKit
@testable import Sui_Manga

nonisolated final class StatisticsDayParityTests: XCTestCase {
    private var calendar: Calendar { var value = Calendar(identifier: .gregorian); value.timeZone = .current; return value }
    private func date(_ day: String, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        calendar.date(bySettingHour: hour, minute: minute, second: 0, of: ReadingDay.parse(day, calendar: calendar)!)!
    }
    private func row(_ day: String, seconds: Double, count: Int = 10, hours: [String: Double] = [:], device: String = "phone", stamp: Int = 1) -> Statistics {
        var result = Statistics.empty(title: "Fixture", day: day, device: ReadingDevice(id: device, name: device))
        result.readingTime = seconds; result.charactersRead = count; result.readingTimeByHour = hours; result.lastStatisticModified = stamp
        return result
    }
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    @MainActor func testEditingOutOfRangeRestoredGoalKeepsHistoryUsable() {
        let legacy = HttpStatisticsPreferences(streakMinimumMinutes: .max, dayResetHour: 3, updatedAt: .max)
        let updated = StatisticsPreferencesStore.updated(legacy, goal: 15, now: date("2026-12-04", 12))
        XCTAssertEqual(updated.streakMinimumMinutes, 15)
        XCTAssertEqual(updated.updatedAt, .max)
        XCTAssertFalse(updated.goalHistory?.isEmpty ?? true)
    }

    @MainActor func testGoalHistoryMigratesTheSavedMinimumAndSurvivesReload() {
        let suite = "GoalHistory." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(7, forKey: ReadingDay.goalKey)
        let first = StatisticsPreferencesStore.updated(StatisticsPreferencesStore.load(defaults: defaults),
            goal: 15, now: date("2026-12-04", 2, 59))
        StatisticsPreferencesStore.save(first, defaults: defaults)
        let second = StatisticsPreferencesStore.updated(StatisticsPreferencesStore.load(defaults: defaults),
            goal: 5, now: date("2026-12-04", 3))
        StatisticsPreferencesStore.save(second, defaults: defaults)
        let restored = StatisticsPreferencesStore.load(defaults: defaults)
        let days = [("01", 419.0), ("02", 420.0), ("03", 899.0), ("04", 300.0)].map { day, seconds in
            DailyReading(date: date("2026-12-" + day), seconds: seconds, characters: 0)
        }
        let history = restored.goalHistory ?? ""
        let third = ReadingStreakRules.run(days, minimumSeconds: 300, through: days[2].date, today: days[2].date,
                                           calendar: calendar, history: history).progress
        XCTAssertEqual(third.todayGoal, 900)
        XCTAssertEqual(third.current, 1)
        XCTAssertEqual(third.qualifyingDays, 1)
        let fourth = ReadingStreakRules.run(days, minimumSeconds: 300, through: days[3].date, today: days[3].date,
                                            calendar: calendar, history: history).progress
        XCTAssertEqual(fourth.todayGoal, 300)
        XCTAssertEqual(fourth.qualifyingDays, 2)
        XCTAssertEqual(fourth.longest, 1)
    }

    func testOldHoursRebasedOutsideTheirRowUseTheSavedDateWithoutCreatingAnExtraDay() {
        var legacy = row("2026-01-10", seconds: 720,
            hours: ["2026-01-10T18:00": 120, "2026-01-11T07:00": 600])
        legacy.timeZone = "Asia/Tokyo"
        let days = ReadingDay.days(reading: [legacy], resetHour: 3, calendar: calendar)
        XCTAssertEqual(days.map(\.date), [date("2026-01-10")])
        XCTAssertEqual(days.map(\.seconds), [720])
    }

    func testNewSettingsDefaultToThreeAndMidnightRemainsAValidChoice() {
        let suite = "StatisticsDayParityTests." + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ReadingDay.resetHour(defaults: defaults), 3)
        defaults.set(0, forKey: ReadingDay.resetKey)
        XCTAssertEqual(ReadingDay.resetHour(defaults: defaults), 0)
        defaults.set(24, forKey: ReadingDay.resetKey)
        XCTAssertEqual(ReadingDay.resetHour(defaults: defaults), 23)
        XCTAssertEqual(ReadingDay.date(at: date("2026-10-01", 2, 59), resetHour: 3), date("2026-09-30"))
        XCTAssertEqual(ReadingDay.date(at: date("2026-10-01", 3), resetHour: 3), date("2026-10-01"))
    }
    func testADayWithoutAMidnightStillCounts() throws {
        var santiago = Calendar(identifier: .gregorian); santiago.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Santiago"))
        let day = try XCTUnwrap(ReadingDay.parse("2026-09-06", calendar: santiago))
        XCTAssertEqual(ReadingDay.key(day, calendar: santiago), "2026-09-06")
        let morning = try XCTUnwrap(santiago.date(bySettingHour: 10, minute: 0, second: 0, of: day))
        XCTAssertEqual(ReadingDay.date(at: morning, resetHour: 3, calendar: santiago), day)
        var reading = row("2026-09-06", seconds: 1200, hours: ["2026-09-06T10:00": 1200])
        reading.timeZone = "America/Santiago"
        XCTAssertEqual(ReadingDay.days(reading: [reading], resetHour: 3, calendar: santiago).map(\.seconds), [1200])
        XCTAssertEqual(ReadingDay.days(reading: [reading], resetHour: 3, calendar: santiago).map(\.date), [day])
        XCTAssertNil(ReadingDay.parse("2026-02-30", calendar: santiago))
    }
    func testStreaksAndResetHoursCrossDaysWithMissingOrRepeatedMidnights() throws {
        // Santiago has no 2026-09-06 00:00; Havana repeats 2026-11-01 00:00.
        for (zone, keys) in [("America/Santiago", ["2026-09-05", "2026-09-06", "2026-09-07"]),
                             ("America/Havana", ["2026-10-31", "2026-11-01", "2026-11-02"])] {
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            let days = try keys.map { try XCTUnwrap(ReadingDay.parse($0, calendar: calendar)) }
            for (earlier, later) in zip(days, days.dropFirst()) {
                XCTAssertEqual(ReadingDay.shift(earlier, by: 1, calendar: calendar), later, zone)
                XCTAssertEqual(ReadingDay.shift(later, by: -1, calendar: calendar), earlier, zone)
                let beforeReset = try XCTUnwrap(calendar.date(byAdding: .hour, value: 1, to: later))
                XCTAssertEqual(ReadingDay.date(at: beforeReset, resetHour: 3, calendar: calendar), earlier, zone)
            }
            let rows = keys.map { key -> Statistics in
                var reading = row(key, seconds: 1200, hours: [key + "T10:00": 1200])
                reading.timeZone = zone
                return reading
            }
            let history = ReadingDay.days(reading: rows, resetHour: 3, calendar: calendar, historyCalendar: calendar)
            let noon = try XCTUnwrap(calendar.date(byAdding: .hour, value: 12, to: days[2]))
            let streak = StatisticsMath.streak(history, goalMinutes: 10, now: noon, resetHour: 3, calendar: calendar, historyCalendar: calendar)
            XCTAssertEqual(streak.current, 3, zone)
            XCTAssertEqual(streak.longest, 3, zone)
        }
    }
    func testEqualStampDifferentZonesUseAndroidOrderForEachMergePath() {
        var tokyo = row("2026-10-01", seconds: 60, hours: ["2026-10-01T10:00": 60])
        tokyo.timeZone = "Asia/Tokyo"
        var newYork = tokyo
        newYork.timeZone = "America/New_York"
        XCTAssertEqual(Statistics.merged([tokyo, newYork]), [tokyo])
        XCTAssertEqual(Statistics.merged([newYork, tokyo]), [newYork])
        XCTAssertEqual(Statistics.mergedLegacy([tokyo, newYork]), [tokyo])
        XCTAssertEqual(Statistics.mergedLegacy([newYork, tokyo]), [tokyo])
    }
    func testLegacyJSONAndAndroidHourEvidenceRoundTripWithoutLosingFields() throws {
        let legacy = Data(#"{"title":"Fixture","dateKey":"2026-10-01","readingTime":600,"charactersRead":10}"#.utf8)
        XCTAssertTrue(try JSONDecoder().decode(Statistics.self, from: legacy).readingTimeByHour.isEmpty)
        let exact = row("2026-10-01", seconds: 600, hours: ["2026-10-01T01:00": 600])
        let encoded = try JSONEncoder().encode(exact)
        let decoded = try JSONDecoder().decode(Statistics.self, from: encoded)
        XCTAssertEqual(decoded, exact)
        XCTAssertEqual(ReadingDay.days(reading: [decoded], resetHour: 3).first?.date, date("2026-09-30"))
    }
    func testEqualStampOlderClientsCannotStripMoreCompleteTimingEvidence() {
        let exact = row("2026-10-01", seconds: 600, hours: ["2026-10-01T01:00": 600])
        var stripped = exact; stripped.readingTimeByHour = [:]
        XCTAssertEqual(Statistics.merged([exact, stripped]), [exact])
        XCTAssertEqual(Statistics.merged([stripped, exact]), [exact])
        var newer = stripped; newer.lastStatisticModified = 2
        XCTAssertEqual(Statistics.merged([exact, newer]), [newer])
    }
    @MainActor func testAllBookHistoryDeviceLastReadAndTrendsUseOneReadingDay() {
        let rows = [row("2026-09-30", seconds: 600, count: 100, hours: ["2026-09-30T22:00": 600]),
                    row("2026-10-01", seconds: 900, count: 150, hours: ["2026-10-01T01:00": 900])]
        let book = BookMetadata(title: "Fixture", cover: nil, folder: "fixture", lastAccess: .now, contentType: .epub)
        let summary = BookReadingSummary(book: book, reading: rows, mangaText: [], finished: false, resetHour: 3)
        XCTAssertEqual(summary.days.count, 1)
        XCTAssertEqual(summary.days[0].date, date("2026-09-30"))
        XCTAssertEqual(summary.days[0].seconds, 1500)
        XCTAssertEqual(summary.days[0].characters, 250)
        XCTAssertEqual(summary.devices.first?.lastRead, date("2026-09-30"))
        let points = ReadingTrends.series(values: [summary.days[0].date: 25], days: 1, now: date("2026-10-01", 1), resetHour: 3)
        XCTAssertEqual(points[0].date, date("2026-09-30")); XCTAssertEqual(points[0].value, 25)
        let overview = StatisticsOverview(); overview.books = [summary]
        XCTAssertEqual(overview.days[0].seconds, 1500)
        XCTAssertEqual(StatisticsMath.streak(overview.days, goalMinutes: 25, now: date("2026-10-01", 1), resetHour: 3).current, 1)
        XCTAssertEqual(StatisticsMath.streak(overview.days, goalMinutes: 26, now: date("2026-10-01", 1), resetHour: 3).current, 0)
    }
    func testLegacyTimeWithoutHoursCountsOnceOnItsStoredDate() {
        let legacy = row("2026-10-01", seconds: 600, count: 19)
        let days = ReadingDay.days(reading: [legacy], resetHour: 3)
        XCTAssertEqual(days.map(\.date), [date("2026-10-01")])
        XCTAssertEqual(days.map(\.seconds), [600])
        XCTAssertEqual(days.map(\.characters), [19])
        XCTAssertEqual(StatisticsMath.streak(days, goalMinutes: 10, now: date("2026-10-01", 4), resetHour: 3).current, 1)
    }
    func testPartialUnknownTimingAndMangaCharactersKeepTotalsWithLargestRemainderRounding() {
        let reading = [row("2026-10-01", seconds: 90, count: 3, hours: ["2026-10-01T01:00": 30, "2026-10-01T04:00": 30])]
        let text = [MangaTextStatistic(dateKey: "2026-10-01", charactersRead: 7, deviceId: "phone")]
        let days = ReadingDay.days(reading: reading, text: text, resetHour: 3)
        XCTAssertEqual(days.map(\.seconds), [30, 60])
        XCTAssertEqual(days.map(\.characters), [2, 5])
        XCTAssertEqual(days.reduce(0) { $0 + $1.characters }, 7)
        XCTAssertEqual(ReadingDay.days(reading: reading, resetHour: 3).map(\.characters), [1, 2])
        let noTime = ReadingDay.days(reading: [], text: text, resetHour: 3)
        XCTAssertEqual(noTime[0].date, date("2026-10-01")); XCTAssertEqual(noTime[0].characters, 7)
    }
    func testMidnightResetCountsBothDaysAndMalformedHoursCannotInflateTotals() {
        let crossing = row("2026-10-01", seconds: 60, hours: ["2026-09-30T23:00": 30, "2026-10-01T00:00": 30])
        let split = ReadingDay.days(reading: [crossing], resetHour: 0)
        XCTAssertEqual(split.map(\.date), [date("2026-09-30"), date("2026-10-01")])
        XCTAssertEqual(split.map(\.seconds), [30, 30])
        let malformed = row("2026-10-01", seconds: 60, hours: ["2026-10-01T01:00": 600, "invalid": 30, "2020-01-01T01:00": 50])
        let days = ReadingDay.days(reading: [malformed], resetHour: 3)
        XCTAssertEqual(days.reduce(0) { $0 + $1.seconds }, 60)
        XCTAssertEqual(days.map(\.date), [date("2026-09-30")])
    }
    func testTrackerRecordsBothHoursAcrossMidnightAndReadsLiveResetSetting() {
        let start = date("2026-09-30", 23, 59), end = date("2026-10-01", 0, 1)
        var tracker = MangaStatisticsTracker(title: "Fixture", initialStatistics: [], enabled: true, now: start, device: ReadingDevice(id: "phone", name: "Phone"))
        tracker.start(currentPage: 0, now: start); tracker.pause(currentPage: 2, now: end)
        let saved = tracker.statisticsForPersistence()!
        XCTAssertEqual(saved.first { $0.dateKey == "2026-10-01" }?.readingTimeByHour, ["2026-09-30T23:00": 60, "2026-10-01T00:00": 60])
        XCTAssertEqual(tracker.dayTotal(at: end, resetHour: 3).readingTime, 120)
        XCTAssertEqual(tracker.dayTotal(at: date("2026-10-01", 3), resetHour: 3).readingTime, 0)
        XCTAssertEqual(tracker.dayTotal(at: date("2026-10-01", 3), resetHour: 0).readingTime, 60)
        XCTAssertEqual(tracker.allTime.readingTime, 120)
        let text = [MangaTextStatistic(dateKey: "2026-10-01", charactersRead: 12, deviceId: "phone")]
        XCTAssertEqual(tracker.textTotal(text, at: end, resetHour: 3), 12)
        XCTAssertEqual(tracker.textTotal(text, at: date("2026-10-01", 3), resetHour: 3), 0)
    }
    func testISOHistoryKeepsGregorianDatesUnderOtherSystemCalendars() {
        var buddhist = Calendar(identifier: .buddhist); buddhist.timeZone = calendar.timeZone
        let expected = date("2026-10-01")
        XCTAssertEqual(ReadingDay.parse("2026-10-01", calendar: buddhist), expected)
        XCTAssertEqual(ReadingDay.key(expected, calendar: buddhist), "2026-10-01")
        XCTAssertEqual(ReadingDay.hour("2026-10-01T01:00", calendar: buddhist)?.date, expected)
        XCTAssertEqual(ReadingDay.days(reading: [row("2026-10-01", seconds: 60, hours: ["2026-10-01T01:00": 60])], resetHour: 3, calendar: buddhist).first?.date, date("2026-09-30"))
    }
    func testDSTBoundariesUseCalendarDaysAndRepeatedHourKeepsElapsedSeconds() {
        var eastern = Calendar(identifier: .gregorian); eastern.timeZone = TimeZone(identifier: "America/New_York")!
        let spring = ReadingDay.parse("2026-03-07", calendar: eastern)!, springNext = eastern.date(byAdding: .day, value: 1, to: spring)!
        XCTAssertEqual(ReadingDay.boundary(on: springNext, resetHour: 3, calendar: eastern).timeIntervalSince(ReadingDay.boundary(on: spring, resetHour: 3, calendar: eastern)), 23 * 3600)
        let fall = ReadingDay.parse("2026-10-31", calendar: eastern)!, fallNext = eastern.date(byAdding: .day, value: 1, to: fall)!
        XCTAssertEqual(ReadingDay.boundary(on: fallNext, resetHour: 3, calendar: eastern).timeIntervalSince(ReadingDay.boundary(on: fall, resetHour: 3, calendar: eastern)), 25 * 3600)
        let parser = ISO8601DateFormatter()
        let start = parser.date(from: "2026-11-01T05:00:00Z")!, end = parser.date(from: "2026-11-01T07:00:00Z")!
        XCTAssertEqual(ReadingDay.hours(from: start, to: end, calendar: eastern), ["2026-11-01T01:00": 7200])
    }
    @MainActor func testUsageTodayAndTrendCountsReadBothCalendarFilesAndChangeWithReset() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let log = UsageLog(directory: root)
        func event(_ type: UsageEventType, _ time: Date, started: Date? = nil) -> UsageEvent {
            UsageEvent(at: Int64(time.timeIntervalSince1970 * 1000), utcOffset: ReaderDateFormatting.utcOffset(for: time), type: type, session: "s", bookTitle: "Fixture", startedAt: started.map { Int64($0.timeIntervalSince1970 * 1000) })
        }
        log.append(event(.lookup, date("2026-09-30", 23, 59)))
        log.append(event(.lookup, date("2026-10-01", 1)))
        log.append(event(.stopped, date("2026-10-01", 1), started: date("2026-09-30", 23, 59)))
        let model = UsageStatisticsModel()
        await model.reload(resetHour: 3, now: date("2026-10-01", 2), log: log, historyCalendar: calendar)
        XCTAssertEqual(model.today.date, date("2026-09-30")); XCTAssertEqual(model.today.lookups, 2)
        XCTAssertEqual(model.today.spans.first?.seconds, 3660)
        XCTAssertEqual(model.values(\.lookups)[date("2026-09-30")], 2)
        await model.reload(resetHour: 0, now: date("2026-10-01", 2), log: log, historyCalendar: calendar)
        XCTAssertEqual(model.today.date, date("2026-10-01")); XCTAssertEqual(model.today.lookups, 1)
        XCTAssertEqual(model.today.spans.first?.seconds, 3600)
        XCTAssertEqual(model.values(\.lookups)[date("2026-09-30")], 1)
    }
    func testUsageHistoryResolvesSessionsOnceAndSplitsClosedAndInterruptedSpansAtReset() {
        func event(_ type: UsageEventType, _ at: Date, session: String = "closed", word: String? = nil) -> UsageEvent {
            UsageEvent(at: Int64(at.timeIntervalSince1970 * 1000), utcOffset: ReaderDateFormatting.utcOffset(for: at), type: type, session: session,
                       bookTitle: "Fixture", contentType: "manga", term: word, source: "page", outcome: "found")
        }
        let events = [
            event(.started, date("2026-09-30", 2, 59)),
            event(.lookup, date("2026-09-30", 23, 59), word: "猫"),
            event(.lookup, date("2026-10-01", 1), word: "猫"),
            event(.lookup, date("2026-10-01", 3), word: "犬"),
            event(.stopped, date("2026-10-01", 3, 1)), // No startedAt: resolve from the prior day's start.
            event(.started, date("2026-10-01", 3, 10), session: "interrupted"),
            event(.page, date("2026-10-01", 3, 12), session: "interrupted")
        ]
        let first = date("2026-09-30"), second = date("2026-10-01")
        let days = UsageDay.summarize(Array(events.reversed()), dates: [first, second], calendar: calendar, resetHour: 3, historyCalendar: calendar)
        XCTAssertEqual(days[first]?.lookups, 2); XCTAssertEqual(days[second]?.lookups, 1)
        XCTAssertEqual(days[first]?.repeated.first?.word, "猫"); XCTAssertEqual(days[first]?.repeated.first?.count, 2)
        XCTAssertTrue(days[second]!.repeated.isEmpty)
        XCTAssertEqual(days[first]?.spans.map(\.seconds), [24 * 3600])
        XCTAssertEqual(days[second]?.spans.map(\.seconds), [60, 120])
        XCTAssertEqual(days[first]?.firstActivity, date("2026-09-30", 3))
        XCTAssertEqual(days[second]?.pages, 1)
        XCTAssertEqual(days[second]?.lastActivity, date("2026-10-01", 3, 12))
    }
    @MainActor func testExchangedHourEvidenceConvergesAndMissingTabletHistoryRecovers() async throws {
        let phone = try directory(), tablet = try directory(); defer { try? FileManager.default.removeItem(at: phone); try? FileManager.default.removeItem(at: tablet) }
        let original = [row("2026-09-30", seconds: 600, hours: ["2026-09-30T22:00": 600]), row("2026-10-01", seconds: 900, hours: ["2026-10-01T01:00": 900])]
        try ReadingStatisticsStore.save(original, root: phone, scheduleSync: false)
        let kv = DayParityKV(), sync = HttpReadingStatisticsSync(), key = "books/fixture/statistics"
        try await sync.exchange(root: phone, syncId: "fixture", transport: kv)
        let metadata = await kv.metadata(key)!
        try await sync.exchange(root: tablet, syncId: "fixture", transport: kv, listing: [key: metadata])
        func verify() {
            let saved = ReadingStatisticsStore.reading(root: tablet)
            XCTAssertEqual(saved, original)
            XCTAssertEqual(ReadingDay.days(reading: saved, resetHour: 3).map(\.seconds), [1500])
        }
        verify()
        try FileManager.default.removeItem(at: tablet.appendingPathComponent(FileNames.statistics))
        try await sync.exchange(root: tablet, syncId: "fixture", transport: kv, listing: [key: metadata])
        verify()
        let requests = await kv.requests
        try await sync.exchange(root: tablet, syncId: "fixture", transport: kv, listing: [key: metadata])
        let after = await kv.requests; XCTAssertEqual(after, requests)
    }
    @MainActor func testSameSizeSameStampRemoteEditAndListingAbsenceCannotLoseHistory() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let kv = DayParityKV(), sync = HttpReadingStatisticsSync(), key = "books/fixture/statistics"
        let first = row("2026-10-01", seconds: 600)
        try ReadingStatisticsStore.save([first], root: root, scheduleSync: false)
        try await sync.exchange(root: root, syncId: "fixture", transport: kv)
        let before = await kv.metadata(key)!
        let updated = row("2026-10-01", seconds: 900, stamp: 2)
        _ = try await kv.put(key: key, contentType: "application/json", body: JSONEncoder().encode(ReadingStatisticsBlob(syncId: "fixture", entries: [updated])))
        let after = await kv.metadata(key)!
        XCTAssertEqual(before.size, after.size); XCTAssertEqual(before.lastModified, after.lastModified); XCTAssertNotEqual(before.etag, after.etag)
        try await sync.exchange(root: root, syncId: "fixture", transport: kv, listing: [key: after])
        XCTAssertEqual(ReadingStatisticsStore.reading(root: root).first?.readingTime, 900)
        let peer = row("2026-09-30", seconds: 300, device: "tablet")
        _ = try await kv.put(key: key, contentType: "application/json", body: JSONEncoder().encode(ReadingStatisticsBlob(syncId: "fixture", entries: [updated, peer])))
        try await sync.exchange(root: root, syncId: "fixture", transport: kv, listing: [:])
        XCTAssertEqual(Statistics.total(ReadingStatisticsStore.reading(root: root)).readingTime, 1200)
    }
    /// A pass goes through every book. After a big sync none has anything to exchange, so no request
    /// gave the main thread a break, and the shelf stood still until the last book was done.
    @MainActor func testBooksWithoutChangesLeaveTheMainThreadABreak() async throws {
        let kv = DayParityKV(), sync = HttpReadingStatisticsSync()
        var books: [(root: URL, id: String)] = []
        defer { for book in books { try? FileManager.default.removeItem(at: book.root) } }
        for index in 0..<20 {
            let root = try directory(); books.append((root, "book\(index)"))
            try ReadingStatisticsStore.save([row("2026-10-01", seconds: 600)], root: root, scheduleSync: false)
            try await sync.exchange(root: root, syncId: "book\(index)", transport: kv)
        }
        let listing = Dictionary(uniqueKeysWithValues: try await kv.list(prefix: nil, since: nil, cursor: nil, limit: nil).keys.map { ($0.key, $0) })
        let requests = await kv.requests
        var turns = 0
        let others = Task { @MainActor in
            while !Task.isCancelled { turns += 1; await Task.yield() }
        }
        await Task.yield()
        let before = turns
        for book in books {
            let exchanged = try await sync.exchange(root: book.root, syncId: book.id, transport: kv, listing: listing)
            XCTAssertFalse(exchanged, book.id)
        }
        let during = turns - before
        others.cancel()
        XCTAssertGreaterThanOrEqual(during, books.count, "\(books.count) books went through the main thread in one go")
        let after = await kv.requests
        XCTAssertEqual(after, requests, "nothing had changed")
    }
    /// Only a book whose rows and whose copy on the server are as the last exchange left them is skipped.
    @MainActor func testEveryChangeToABookIsStillExchanged() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try Data("{}".utf8).write(to: root.appendingPathComponent(FileNames.mokuro))
        let kv = DayParityKV(), sync = HttpReadingStatisticsSync(), reading = "books/fixture/statistics", text = "books/fixture/manga_statistics"
        func exchange(uploadLocal: Bool = true, listed: Bool = true) async throws -> (exchanged: Bool, requests: Int) {
            let listing = Dictionary(uniqueKeysWithValues: try await kv.list(prefix: nil, since: nil, cursor: nil, limit: nil).keys.map { ($0.key, $0) })
            let before = await kv.requests
            let exchanged = try await sync.exchange(root: root, syncId: "fixture", transport: kv, listing: listed ? listing : nil, uploadLocal: uploadLocal)
            let after = await kv.requests
            return (exchanged, after - before)
        }
        func seconds() async throws -> Double {
            let body = try await kv.get(key: reading)?.body
            return Statistics.total(try JSONDecoder().decode(ReadingStatisticsBlob.self, from: XCTUnwrap(body)).entries).readingTime
        }
        func assertQuiet(_ name: String) async throws {
            for listed in [true, false] {
                let result = try await exchange(listed: listed)
                XCTAssertFalse(result.exchanged, name); XCTAssertEqual(result.requests, 0, name)
            }
        }
        try await assertQuiet("a book that was never read")

        try ReadingStatisticsStore.save([row("2026-10-01", seconds: 600)], root: root, scheduleSync: false)
        var result = try await exchange()
        XCTAssertTrue(result.exchanged)
        var uploaded = try await seconds(); XCTAssertEqual(uploaded, 600)
        try await assertQuiet("reading that was uploaded")

        var characters = MangaTextStatistic(dateKey: "2026-10-01", charactersRead: 40, lastModified: 1)
        characters.deviceId = "phone"; characters.deviceName = "phone"
        try ReadingStatisticsStore.saveText([characters], root: root, scheduleSync: false)
        result = try await exchange()
        XCTAssertTrue(result.exchanged, "only the characters read changed")
        let stored = await kv.metadata(text); XCTAssertNotNil(stored)
        try await assertQuiet("characters that were uploaded")

        _ = try await kv.put(key: reading, contentType: "application/json", body: JSONEncoder().encode(ReadingStatisticsBlob(syncId: "fixture", entries: [
            row("2026-10-01", seconds: 600), row("2026-10-02", seconds: 300, device: "tablet")])))
        result = try await exchange()
        XCTAssertTrue(result.exchanged, "another device's reading")
        XCTAssertEqual(Statistics.total(ReadingStatisticsStore.reading(root: root)).readingTime, 900)
        try await assertQuiet("reading from another device")

        // Between two uploads the reading only waits, and is still known to wait.
        try ReadingStatisticsStore.save([row("2026-10-03", seconds: 100)], root: root, scheduleSync: false)
        for _ in 0..<2 {
            result = try await exchange(uploadLocal: false)
            XCTAssertTrue(result.exchanged, "an upload that waits is not finished")
        }
        XCTAssertEqual(result.requests, 0, "it was compared with the server's copy already")
        uploaded = try await seconds(); XCTAssertEqual(uploaded, 900)
        result = try await exchange()
        XCTAssertTrue(result.exchanged)
        uploaded = try await seconds(); XCTAssertEqual(uploaded, 1_000)
        try await assertQuiet("the upload that waited")

        // One book on its own is exchanged without the server's listing.
        try ReadingStatisticsStore.save([row("2026-10-04", seconds: 50)], root: root, scheduleSync: false)
        result = try await exchange(listed: false)
        XCTAssertTrue(result.exchanged, "new reading, without a listing")
        uploaded = try await seconds(); XCTAssertEqual(uploaded, 1_050)
    }
    func testFutureEditionCannotBeMistakenForUntypedLegacyHistory() {
        let future = HttpStatisticsShardBook(title: nil, contentType: "FutureEdition")
        for edition: ContentType? in [nil, .epub, .mokuro] {
            XCTAssertTrue(future.conflicts(with: edition))
            XCTAssertFalse(HttpStatisticsShardBook(title: nil, contentType: nil).conflicts(with: edition))
        }
        XCTAssertFalse(HttpStatisticsShardBook(title: nil, contentType: "Mokuro").conflicts(with: .mokuro))
        XCTAssertFalse(HttpStatisticsShardBook(title: nil, contentType: "Epub").conflicts(with: .epub))
    }

    @MainActor func testFailedRefetchAfterChangingFormatKeepsCachedEditionOutOfLegacySync() async throws {
        let root = try directory(), suite = "CachedEdition." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let kv = FailingGetKV(), device = ReadingDevice(id: "ios", name: "iOS")
        let month = HttpStatisticsLane.prefix + "android/2026-10.json"
        let old = row("2026-10-02", seconds: 600, device: "android")
        let local = row("2026-10-01", seconds: 30, device: "ios")
        let dir = root.appendingPathComponent("novel")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let book = BookMetadata(title: "Novel", cover: nil, folder: "novel", lastAccess: .now, contentType: .epub, syncId: "novel")
        try BookStorage.save(book, inside: dir, as: FileNames.metadata)
        let encoder = JSONEncoder(), key = "books/novel/statistics"
        let shard = HttpStatisticsShard(deviceId: "android", month: "2026-10", books: [
            "novel": HttpStatisticsShardBook(title: nil, contentType: "epub", reading: [old])
        ])
        _ = try await kv.put(key: month, contentType: "application/json", body: encoder.encode(shard))
        let lane = HttpStatisticsLane(directory: root, device: device, defaults: defaults)
        let errors = await lane.run(transport: kv, listing: try await kv.listing(), flush: true)
        XCTAssertEqual(errors, [])
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: dir).map(\.dateKey), [old.dateKey])
        // The same folder now holds manga, but the last verified shard belongs to the novel.
        try Data("{}".utf8).write(to: dir.appendingPathComponent(FileNames.mokuro))
        // A replacement supplies a fresh sidecar. Normal reading saves merge into the old one.
        try BookStorage.save([local], inside: dir, as: FileNames.statistics)
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: dir).map(\.dateKey), [local.dateKey])
        let blob = ReadingStatisticsBlob(syncId: "novel", entries: [old])
        _ = try await kv.put(key: key, contentType: "application/json", body: encoder.encode(blob))
        await kv.failNextGet(month)
        let restarted = HttpStatisticsLane(directory: root, device: device, defaults: defaults)
        let failed = await restarted.run(transport: kv, listing: try await kv.listing(), flush: true)
        XCTAssertFalse(failed.isEmpty)
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: dir).map(\.dateKey), [local.dateKey])
        let remote = try await kv.base.get(key: key)
        XCTAssertEqual(try JSONDecoder().decode(ReadingStatisticsBlob.self, from: XCTUnwrap(remote).body).entries.map(\.dateKey), [old.dateKey])
    }

    @MainActor func testWrongEditionShardCannotReenterThroughLegacyStatistics() async throws {
        let root = try directory(), suite = "EditionRetry." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let kv = FailingGetKV(), device = ReadingDevice(id: "ios", name: "iOS")
        let month = HttpStatisticsLane.prefix + "android/2026-10.json"
        let conflicts = ["novel", "comic", "untyped"]
        let local = row("2026-10-01", seconds: 30, device: "ios")
        let old = row("2026-10-02", seconds: 600, device: "android")
        let corrected = row("2026-10-03", seconds: 60, device: "android")
        func folder(_ id: String) -> URL { root.appendingPathComponent(id) }
        func legacy(_ id: String) -> String { "books/\(id)/statistics" }
        func format(_ id: String) -> ContentType { id == "comic" ? .mokuro : .epub }
        for id in conflicts + ["healthy"] {
            let dir = folder(id)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let book = BookMetadata(title: id, cover: nil, folder: id, lastAccess: .now, contentType: format(id), syncId: id)
            try BookStorage.save(book, inside: dir, as: FileNames.metadata)
            if format(id) == .mokuro { try Data("{}".utf8).write(to: dir.appendingPathComponent(FileNames.mokuro)) }
            try ReadingStatisticsStore.save([local], root: dir, scheduleSync: false)
        }
        let encoder = JSONEncoder()
        var books = [
            "novel": HttpStatisticsShardBook(title: nil, contentType: "Mokuro", reading: [old]),
            "comic": HttpStatisticsShardBook(title: nil, contentType: "Epub", reading: [old]),
            "untyped": HttpStatisticsShardBook(title: nil, contentType: nil, reading: [old], mangaText: [
                MangaTextStatistic(dateKey: old.dateKey, charactersRead: 10, deviceId: "android")
            ]),
            "healthy": HttpStatisticsShardBook(title: nil, contentType: "Epub", reading: [old])
        ]
        for id in conflicts {
            let blob = ReadingStatisticsBlob(syncId: id, entries: [old])
            _ = try await kv.put(key: legacy(id), contentType: "application/json", body: encoder.encode(blob))
        }
        let shard = HttpStatisticsShard(deviceId: "android", month: "2026-10", books: books)
        _ = try await kv.put(key: month, contentType: "application/json", body: encoder.encode(shard))
        var lane = HttpStatisticsLane(directory: root, device: device, defaults: defaults)
        for pass in 0...2 {
            if pass == 2 {
                lane = HttpStatisticsLane(directory: root, device: device, defaults: defaults)
                await kv.failNextGet(month)
            }
            let errors = await lane.run(transport: kv, listing: try await kv.listing(), flush: true)
            if pass == 0 { XCTAssertFalse(errors.isEmpty) }
            for id in conflicts {
                XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: folder(id)).map(\.dateKey), [local.dateKey], id)
                XCTAssertTrue(try ReadingStatisticsStore.strictText(root: folder(id)).isEmpty)
                let remote = try await kv.base.get(key: legacy(id))
                let blob = try JSONDecoder().decode(ReadingStatisticsBlob.self, from: XCTUnwrap(remote).body)
                XCTAssertEqual(blob.entries.map(\.dateKey), [old.dateKey], id)
            }
            let healthy = try await kv.base.get(key: legacy("healthy"))
            let rows = try JSONDecoder().decode(ReadingStatisticsBlob.self, from: XCTUnwrap(healthy).body).entries
            XCTAssertEqual(Set(rows.map(\.dateKey)), [local.dateKey, old.dateKey])
        }
        // A corrected shard and legacy copy unblock just these books even during backoff.
        for id in conflicts {
            books[id] = HttpStatisticsShardBook(title: nil, contentType: format(id).rawValue, reading: [corrected])
            let blob = ReadingStatisticsBlob(syncId: id, entries: [corrected])
            _ = try await kv.put(key: legacy(id), contentType: "application/json", body: encoder.encode(blob))
        }
        let repaired = HttpStatisticsShard(deviceId: "android", month: "2026-10", books: books)
        _ = try await kv.put(key: month, contentType: "application/json", body: encoder.encode(repaired))
        let errors = await lane.run(transport: kv, listing: try await kv.listing(), flush: true)
        XCTAssertEqual(errors, [])
        for id in conflicts {
            let remote = try await kv.base.get(key: legacy(id))
            let rows = try JSONDecoder().decode(ReadingStatisticsBlob.self, from: XCTUnwrap(remote).body).entries
            XCTAssertEqual(Set(rows.map(\.dateKey)), [local.dateKey, corrected.dateKey], id)
        }
    }

    @MainActor func testAndroidMonthlyShardsCountRemoteOnlyAndDeletedBooks() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let suite = "Lane." + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let kv = DayParityKV(), lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults)
        let first = row("2026-10-01", seconds: 600, device: "android")
        let shard = HttpStatisticsShard(deviceId: "android", month: "2026-10", books: ["remote_book": HttpStatisticsShardBook(title: "Remote book", contentType: "epub", reading: [first])])
        let key = HttpStatisticsLane.prefix + "android/2026-10.json"
        _ = try await kv.put(key: key, contentType: "application/json", body: JSONEncoder().encode(shard))
        var listing = try await kv.list(prefix: nil, since: nil, cursor: nil, limit: nil)
        var errors = await lane.run(transport: kv, listing: Dictionary(uniqueKeysWithValues: listing.keys.map { ($0.key, $0) }), flush: true)
        XCTAssertTrue(errors.isEmpty, "\(errors)")
        let kept = try StatisticsHistory.historyRoot("remote_book", directory: root)
        XCTAssertEqual(ReadingStatisticsStore.reading(root: kept), [first])
        let roots = try StatisticsHistory.roots(directory: root)
        XCTAssertEqual(roots.count, 1); XCTAssertNil(roots[0].book)
        let meta = StatisticsHistory.metadata(for: roots[0])
        XCTAssertNil(meta.folder); XCTAssertEqual(meta.title, "Remote book")
        XCTAssertEqual(meta.id, StatisticsHistory.metadata(for: roots[0]).id)
        let count = await kv.requests
        listing = try await kv.list(prefix: nil, since: nil, cursor: nil, limit: nil)
        errors = await lane.run(transport: kv, listing: Dictionary(uniqueKeysWithValues: listing.keys.map { ($0.key, $0) }))
        XCTAssertTrue(errors.isEmpty)
        let after = await kv.requests; XCTAssertEqual(after, count)
    }
    @MainActor func testRetainedHistoryStaysWithItsEditionWhenAnIDIsReused() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = "fixture", installed = root.appendingPathComponent(id)
        let novel = try StatisticsHistory.historyRoot(id, type: .epub, directory: root)
        let manga = try StatisticsHistory.historyRoot(id, type: .mokuro, directory: root)
        XCTAssertNotEqual(novel, manga)
        try BookStorage.save([row("2026-10-01", seconds: 600)], inside: novel, as: FileNames.statistics)
        try BookStorage.save([row("2026-10-02", seconds: 45)], inside: manga, as: FileNames.statistics)
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        // Old manga metadata did not always contain a format.
        try Data("{}".utf8).write(to: installed.appendingPathComponent(FileNames.mokuro))
        let book = BookMetadata(title: "Fixture", cover: nil, folder: id, lastAccess: .now, syncId: id)
        try BookStorage.save(book, inside: installed, as: FileNames.metadata)
        let roots = try StatisticsHistory.roots(directory: root)
        XCTAssertEqual(roots.map(\.contentType), [.mokuro])
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: installed).map(\.readingTime), [45])
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: novel).map(\.readingTime), [600])
        XCTAssertFalse(FileManager.default.fileExists(atPath: manga.path))
        let disk = await HttpStatisticsDisk.read(booksDirectory: root, stateFile: "test")
        XCTAssertEqual(disk.errors, [])
        XCTAssertFalse(disk.needsAbsorb)
        try StatisticsHistory.absorb(history: novel, into: installed)
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: installed).map(\.readingTime), [45])
        XCTAssertTrue(FileManager.default.fileExists(atPath: novel.path))
    }

    @MainActor func testDamagedRetainedDescriptorCannotRelabelEarlierRows() throws {
        let root = try directory(), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let old = try StatisticsHistory.historyRoot("fixture", type: .epub, directory: root)
        let earlier = row("2026-10-01", seconds: 600)
        try BookStorage.save([earlier], inside: old, as: FileNames.statistics)
        let sibling = try StatisticsHistory.historyRoot("fixture", type: .mokuro, directory: root)
        let keep = row("2026-10-02", seconds: 45)
        try BookStorage.save([keep], inside: sibling, as: FileNames.statistics)
        try Data("bad".utf8).write(to: old.appendingPathComponent("history.json"))
        let next = try StatisticsHistory.historyRoot("fixture", type: .mokuro, directory: root)
        XCTAssertEqual(StatisticsHistory.info(next)?.contentType, .mokuro)
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: next), [keep])
        XCTAssertFalse(fm.fileExists(atPath: sibling.path))
        let backup = old.deletingLastPathComponent().appendingPathComponent("@recovery")
        let folder = try XCTUnwrap(fm.contentsOfDirectory(at: backup, includingPropertiesForKeys: nil).first)
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: folder), [earlier])
    }

    @MainActor func testTemporarilyUnreadableHistoryCannotBeRelabelledOrHidden() throws {
        let root = try directory(), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let primary = try StatisticsHistory.historyRoot("fixture", directory: root)
        let sidecar = primary.appendingPathComponent(FileNames.mangaStatistics)
        try fm.createDirectory(at: sidecar, withIntermediateDirectories: true)
        XCTAssertThrowsError(try StatisticsHistory.historyRoot("fixture", type: .epub, directory: root))
        try fm.removeItem(at: sidecar)
        XCTAssertNil(StatisticsHistory.info(primary)?.contentType)
        let text = MangaTextStatistic(dateKey: "2026-10-01", charactersRead: 10, deviceId: "android")
        try BookStorage.save([text], inside: primary, as: FileNames.mangaStatistics)
        let sibling = try StatisticsHistory.historyRoot("fixture", type: .epub, directory: root)
        try fm.removeItem(at: primary)
        let file = sibling.appendingPathComponent("history.json")
        let original = try Data(contentsOf: file)
        try fm.removeItem(at: file)
        try fm.createDirectory(at: file, withIntermediateDirectories: true)
        XCTAssertThrowsError(try StatisticsHistory.historyRoot("fixture", type: .epub, directory: root))
        XCTAssertFalse(fm.fileExists(atPath: primary.path))
        try fm.removeItem(at: file)
        try original.write(to: file)
        _ = try StatisticsHistory.historyRoot("fixture", type: .epub, directory: root)
        XCTAssertFalse(fm.fileExists(atPath: sibling.path))
        XCTAssertEqual(StatisticsHistory.info(primary)?.contentType, .epub)
    }

    func testCorrectedMonthlyHistoryDoesNotUnblockUnchangedLegacyKeys() {
        let reading = "books/book/statistics", text = "books/book/manga_statistics"
        var versions: [String: LegacyStatisticsAccess.Rejection]?
        func policy(_ rejected: Set<String>, _ keys: [String: String], type: ContentType = .epub,
                    modified: String = "first") -> LegacyStatisticsAccess {
            let listing = keys.map { key, etag in (key, HttpSyncKvKeyMeta(key: key, lastModified: modified, etag: etag)) }
            return LegacyStatisticsAccess.check(held: ["replacement"], conflicting: rejected, editions: ["book": type],
                listing: Dictionary(uniqueKeysWithValues: listing), rejected: &versions, unreadableMonth: false)
        }
        let failed = policy(["book"], [reading: "v1", text: "old"])
        XCTAssertFalse(failed.allows("book", afterMetadata: true))
        XCTAssertTrue(failed.allows("unrelated"))
        XCTAssertFalse(failed.allows("replacement"))
        XCTAssertTrue(failed.allows("replacement", afterMetadata: true))
        XCTAssertFalse(policy([], [reading: "v1", text: "old"]).allows("book"))
        XCTAssertFalse(policy([], [reading: "v2", text: "old"]).allows("book"))
        XCTAssertTrue(policy([], [reading: "v2"]).allows("book"))
        XCTAssertNil(versions)
        _ = policy(["book"], [reading: "sha256:abc"])
        XCTAssertFalse(policy([], [reading: "sha256:abc"], modified: "republished").allows("book"))
        // A failed fetch can leave the old month conflict in force for
        // another pass. That cannot reassign the rejection to the new edition.
        XCTAssertFalse(policy(["book"], [reading: "sha256:abc"], type: .mokuro).allows("book"))
        let restored = policy([], [reading: "sha256:abc"], type: .mokuro)
        XCTAssertTrue(restored.allows("book", format: .mokuro))
        XCTAssertFalse(restored.allows("book", format: .epub))
        XCTAssertFalse(restored.allows("book", format: .epub, afterMetadata: true))
        XCTAssertNil(versions)
    }

    @MainActor func testReinstalledBookAbsorbsHistoryWithoutDoubleCounting() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let history = try StatisticsHistory.historyRoot("fixture", title: "Fixture", type: .epub, directory: root)
        let first = row("2026-10-01", seconds: 600)
        try ReadingStatisticsStore.save([first], root: history, scheduleSync: false)
        let installed = root.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        try BookStorage.save(BookMetadata(title: "Fixture", cover: nil, folder: "fixture", lastAccess: .now, syncId: "fixture"), inside: installed, as: FileNames.metadata)
        try BookStorage.save([first, row("2026-10-01", seconds: 120, device: "tablet")], inside: installed, as: FileNames.statistics)
        let roots = try StatisticsHistory.roots(directory: root)
        XCTAssertEqual(roots.count, 1); XCTAssertNotNil(roots[0].book)
        XCTAssertEqual(Statistics.total(ReadingStatisticsStore.reading(root: installed)).readingTime, 720)
        XCTAssertFalse(FileManager.default.fileExists(atPath: history.path))
    }
    @MainActor func testShardRejectsWrongDeviceAndUnsafeBookNamesAndRetriesAfterRepair() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let kv = DayParityKV(), lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"))
        let key = HttpStatisticsLane.prefix + "android/2026-10.json"
        var shard = HttpStatisticsShard(deviceId: "wrong", month: "2026-10", books: [:])
        _ = try await kv.put(key: key, contentType: "application/json", body: JSONEncoder().encode(shard))
        var meta = await kv.metadata(key)!
        let errors = await lane.run(transport: kv, listing: [key: meta])
        XCTAssertFalse(errors.isEmpty); XCTAssertNotNil(lane.problem)
        shard.deviceId = "android"
        shard.books = ["../escape": HttpStatisticsShardBook(reading: [row("2026-10-01", seconds: 600, device: "android")]), "safe": HttpStatisticsShardBook(reading: [row("2026-10-01", seconds: 600, device: "android")])]
        _ = try await kv.put(key: key, contentType: "application/json", body: JSONEncoder().encode(shard))
        meta = await kv.metadata(key)!
        let recovered = await lane.run(transport: kv, listing: [key: meta])
        XCTAssertTrue(recovered.isEmpty); XCTAssertNil(lane.problem)
        XCTAssertEqual(try StatisticsHistory.roots(directory: root).map(\.syncId), ["safe"])
    }
    @MainActor func testStreakPreferencesConvergeAndOlderChoicesCannotUndoNewerOnes() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let suite = "Lane." + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let kv = DayParityKV(), lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults)
        let key = HttpStatisticsLane.prefix + "android/settings.json"
        _ = try await kv.put(key: key, contentType: "application/json", body: JSONEncoder().encode(HttpStatisticsPreferences(streakMinimumMinutes: 25, dayResetHour: 4, updatedAt: 100)))
        let meta = await kv.metadata(key)!
        let errors = await lane.run(transport: kv, listing: [key: meta], flush: true)
        XCTAssertTrue(errors.isEmpty)
        XCTAssertEqual(StatisticsPreferencesStore.load(defaults: defaults).streakMinimumMinutes, 25)
        XCTAssertEqual(StatisticsPreferencesStore.load(defaults: defaults).dayResetHour, 4)
        StatisticsPreferencesStore.save(HttpStatisticsPreferences(streakMinimumMinutes: 30, dayResetHour: 3, updatedAt: 101), defaults: defaults)
        _ = await lane.run(transport: kv, listing: [key: meta], flush: true)
        XCTAssertEqual(StatisticsPreferencesStore.load(defaults: defaults).streakMinimumMinutes, 30)
    }

    @MainActor func testAndroidCapitalizedMangaTypeAndIOSOwnShardWireFormat() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let kv = DayParityKV(), lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"))
        let fixture = Data(#"{"version":1,"deviceId":"android","month":"2026-10","books":{"manga":{"title":"Manga","contentType":"Mokuro","reading":[{"title":"Manga","dateKey":"2026-10-01","charactersRead":3,"readingTime":60.0,"minReadingSpeed":0,"altMinReadingSpeed":0,"lastReadingSpeed":0,"maxReadingSpeed":0,"lastStatisticModified":1,"deviceId":"android","deviceName":"Android","readingTimeByHour":{},"timeZone":null}],"mangaText":[]}}}"#.utf8)
        let key = HttpStatisticsLane.prefix + "android/2026-10.json"
        _ = try await kv.put(key: key, contentType: "application/json", body: fixture)
        var meta = await kv.metadata(key)!
        let errors = await lane.run(transport: kv, listing: [key: meta], flush: true)
        XCTAssertTrue(errors.isEmpty, "\(errors)")
        let kept = try StatisticsHistory.historyRoot("manga", directory: root)
        XCTAssertEqual(ReadingStatisticsStore.contentType(root: kept), .mokuro)
        try ReadingStatisticsStore.save([row("2026-10-01", seconds: 120, device: "ios")], root: kept, scheduleSync: false)
        meta = await kv.metadata(key)!
        _ = await lane.run(transport: kv, listing: [key: meta], flush: true)
        let uploaded = try await kv.get(key: HttpStatisticsLane.prefix + "ios/2026-10.json")!
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: uploaded.body) as? [String: Any])
        let books = try XCTUnwrap(object["books"] as? [String: [String: Any]])
        XCTAssertEqual(books["manga"]?["contentType"] as? String, "Mokuro")
    }
    @MainActor func testUnsuccessfulOwnShardReadWithoutETagCannotOverwriteServerHistory() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let kept = try StatisticsHistory.historyRoot("fixture", directory: root)
        try ReadingStatisticsStore.save([row("2026-10-01", seconds: 120, device: "ios")], root: kept, scheduleSync: false)
        let kv = DayParityKV(), lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"))
        let key = HttpStatisticsLane.prefix + "ios/2026-10.json", unreadable = Data("bad JSON".utf8)
        _ = try await kv.put(key: key, contentType: "application/json", body: unreadable)
        let errors = await lane.run(transport: kv, listing: [key: HttpSyncKvKeyMeta(key: key, lastModified: "2026-10-01T00:00:00Z", size: unreadable.count)], flush: true, retryFailed: true)
        XCTAssertFalse(errors.isEmpty)
        let server = try await kv.get(key: key)
        XCTAssertEqual(server?.body, unreadable)
    }
    @MainActor func testUnreadableMetadataCannotRemoveBookFromOwnPublishedMonth() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let installed = root.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        try BookStorage.save(BookMetadata(title: "Fixture", cover: nil, folder: "fixture", lastAccess: .now, syncId: "fixture"), inside: installed, as: FileNames.metadata)
        try ReadingStatisticsStore.save([row("2026-10-01", seconds: 120, device: "ios")], root: installed, scheduleSync: false)
        let kv = DayParityKV(), lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"))
        _ = await lane.run(transport: kv, listing: [:], flush: true)
        let key = HttpStatisticsLane.prefix + "ios/2026-10.json"
        let before = try await kv.get(key: key)!
        try Data("broken".utf8).write(to: installed.appendingPathComponent(FileNames.metadata))
        let meta = await kv.metadata(key)!
        let errors = await lane.run(transport: kv, listing: [key: meta], flush: true)
        XCTAssertFalse(errors.isEmpty)
        let after = try await kv.get(key: key)!
        XCTAssertEqual(before.body, after.body)
    }

    /// One unreadable book stopped every other book's reading from being uploaded.
    @MainActor func testAnUnreadableBookDoesNotHoldBackTheOthersReading() async throws {
        for damaged in [FileNames.metadata, FileNames.statistics] { try await publishBesideADamagedBook(damaged) }
    }
    @MainActor private func publishBesideADamagedBook(_ damaged: String) async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        func install(_ id: String) throws -> URL {
            let folder = root.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try BookStorage.save(BookMetadata(title: id, cover: nil, folder: id, lastAccess: .now, syncId: id), inside: folder, as: FileNames.metadata)
            return folder
        }
        let broken = try install("broken"), healthy = try install("healthy")
        for folder in [broken, healthy] {
            try ReadingStatisticsStore.save([row("2026-10-01", seconds: 120, device: "ios")], root: folder, scheduleSync: false)
        }
        let kv = DayParityKV(), device = ReadingDevice(id: "ios", name: "iOS"), lane = HttpStatisticsLane(directory: root, device: device)
        let first = await lane.run(transport: kv, listing: [:], flush: true)
        XCTAssertTrue(first.isEmpty, "\(first)")
        let october = HttpStatisticsLane.prefix + "ios/2026-10.json", november = HttpStatisticsLane.prefix + "ios/2026-11.json"
        func rows(_ key: String) async throws -> [String: Double] {
            let fetched = try await kv.get(key: key)
            let shard = try JSONDecoder().decode(HttpStatisticsShard.self, from: try XCTUnwrap(fetched, key).body)
            return shard.books.mapValues { $0.reading.reduce(0) { $0 + $1.readingTime } }
        }
        func listing() async throws -> [String: HttpSyncKvKeyMeta] {
            Dictionary(uniqueKeysWithValues: try await kv.list(prefix: nil, since: nil, cursor: nil, limit: nil).keys.map { ($0.key, $0) })
        }
        try Data("broken".utf8).write(to: broken.appendingPathComponent(damaged))
        try ReadingStatisticsStore.save([row("2026-10-01", seconds: 300, device: "ios", stamp: 2), row("2026-11-02", seconds: 60, device: "ios")],
                                        root: healthy, scheduleSync: false)
        var errors = await lane.run(transport: kv, listing: try await listing(), flush: true)
        XCTAssertFalse(errors.isEmpty, "the unreadable book is still reported")
        var published = try await rows(october)
        XCTAssertEqual(published, ["broken": 120, "healthy": 300], damaged)
        published = try await rows(november)
        XCTAssertEqual(published, ["healthy": 60], damaged)
        // The same rows are not sent again on every pass.
        let before = try await kv.get(key: october)
        let listed = try await listing(), requests = await kv.requests
        errors = await lane.run(transport: kv, listing: listed, flush: true)
        let after = try await kv.get(key: october), later = await kv.requests
        XCTAssertEqual(after?.body, before?.body)
        XCTAssertEqual(later - requests, 1, "only this test's own read, \(damaged)")
        // Without its own copy of the published month, the app cannot tell what it would erase.
        let caches = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        XCTAssertFalse(caches.isEmpty)
        for file in caches where (try? Data(contentsOf: file)) == before?.body { try FileManager.default.removeItem(at: file) }
        try ReadingStatisticsStore.save([row("2026-10-01", seconds: 900, device: "ios", stamp: 3)], root: healthy, scheduleSync: false)
        _ = await lane.run(transport: kv, listing: try await listing(), flush: true)
        published = try await rows(october)
        XCTAssertEqual(published["broken"], 120, damaged)
    }

    /// 1. The server's month of this device holds one more day of "locked" than this device does,
    ///    as after restoring an older backup.
    /// 2. A pass reads the month but cannot save that day: the book's folder is read-only.
    /// 3. The events a test chose happen, then one more pass runs with the folder still read-only.
    /// 4. The folder works again and three more passes run.
    /// `during` and `after` are the server's days of "locked" after steps 3 and 4, `local` this device's.
    @MainActor private func unsavedOwnMonth(failGet: Bool, relaunch: Bool, legacyHasRow: Bool, readHealthy: Bool) async throws -> (during: Set<String>, after: Set<String>, local: Set<String>) {
        let root = try directory(), suite = "UnsavedOwnMonth." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        func reading(_ day: String, _ seconds: Double) -> Statistics {
            row(day, seconds: seconds, count: Int(seconds), device: "ios", stamp: Int(seconds))
        }
        func install(_ id: String, _ rows: [Statistics]) throws -> URL {
            let folder = root.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try BookStorage.save(BookMetadata(title: id, cover: nil, folder: id, lastAccess: .now, syncId: id), inside: folder, as: FileNames.metadata)
            try ReadingStatisticsStore.save(rows, root: folder, scheduleSync: false)
            return folder
        }
        let locked = try install("locked", [reading("2026-10-01", 120)])
        defer {
            // A read-only folder cannot be emptied, so make it writable before removing the library.
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        let healthy = try install("healthy", [reading("2026-10-01", 60)])
        let device = ReadingDevice(id: "ios", name: "iOS"), kv = FailingGetKV(), month = HttpStatisticsLane.prefix + "ios/2026-10.json"
        var lane = HttpStatisticsLane(directory: root, device: device, defaults: defaults)

        // Two passes, so the lane has accepted the files on disk as matching what it published
        // (`validatedDisk`). That is what hides the missing day from the later passes.
        for _ in 0..<2 {
            let errors = await lane.run(transport: kv, listing: try await kv.listing(), flush: true)
            XCTAssertEqual(errors, [])
        }

        // Step 1.
        let published = [reading("2026-10-01", 120), reading("2026-10-05", 600)]
        let shard = HttpStatisticsShard(deviceId: "ios", month: "2026-10", books: [
            "locked": HttpStatisticsShardBook(title: "locked", contentType: "Epub", reading: published),
            "healthy": HttpStatisticsShardBook(title: "healthy", contentType: "Epub", reading: [reading("2026-10-01", 60)]),
        ])
        _ = try await kv.put(key: month, contentType: "application/json", body: JSONEncoder().encode(shard))
        if legacyHasRow {
            _ = try await kv.put(key: "books/locked/statistics", contentType: "application/json",
                                 body: JSONEncoder().encode(ReadingStatisticsBlob(syncId: "locked", entries: published)))
        }
        // Reads past the fake, so looking at the server never uses up a failure set for the lane.
        func serverDays() async throws -> Set<String> {
            let fetched = try await kv.base.get(key: month)
            let shard = try JSONDecoder().decode(HttpStatisticsShard.self, from: try XCTUnwrap(fetched).body)
            return Set(shard.books["locked"]?.reading.map(\.dateKey) ?? [])
        }

        // Step 2.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        let refused = await lane.run(transport: kv, listing: try await kv.listing(), flush: true, retryFailed: true)
        XCTAssertFalse(refused.isEmpty, "the day could not be saved")
        let kept = try await serverDays()
        XCTAssertEqual(kept, ["2026-10-01", "2026-10-05"], "the server still has both days")

        // Step 3.
        if relaunch { lane = HttpStatisticsLane(directory: root, device: device, defaults: defaults) }
        if readHealthy { try ReadingStatisticsStore.save([reading("2026-10-01", 90)], root: healthy, scheduleSync: false) }
        if failGet { await kv.failNextGet(month) }
        _ = await lane.run(transport: kv, listing: try await kv.listing(), flush: true, retryFailed: true)
        let during = try await serverDays()

        // Step 4.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        for _ in 0..<3 { _ = await lane.run(transport: kv, listing: try await kv.listing(), flush: true, retryFailed: true) }
        let after = try await serverDays()
        return (during, after, Set(ReadingStatisticsStore.reading(root: locked).map(\.dateKey)))
    }

    @MainActor private func checkUnsavedOwnMonth(failGet: Bool = false, relaunch: Bool = false, legacyHasRow: Bool = false, readHealthy: Bool = false) async throws {
        let both: Set<String> = ["2026-10-01", "2026-10-05"]
        let days = try await unsavedOwnMonth(failGet: failGet, relaunch: relaunch, legacyHasRow: legacyHasRow, readHealthy: readHealthy)
        XCTAssertEqual(days.during, both, "on the server after the next pass")
        XCTAssertEqual(days.after, both, "on the server once the folder can be written")
        XCTAssertEqual(days.local, both, "on this device once the folder can be written")
    }

    /// The month counted as applied, so the day never reached this device.
    @MainActor func testADayThatCouldNotBeSavedIsTriedAgain() async throws {
        try await checkUnsavedOwnMonth()
    }

    /// The books with unsaved rows were remembered only in memory, while the
    /// month was recorded on disk as applied, so the next pass publishes the month without the day.
    @MainActor func testADayThatCouldNotBeSavedStaysOnTheServerAfterARelaunch() async throws {
        try await checkUnsavedOwnMonth(relaunch: true)
    }

    @MainActor func testADayThatCouldNotBeSavedStaysOnTheServerAfterARelaunchWithTheOlderKey() async throws {
        try await checkUnsavedOwnMonth(relaunch: true, legacyHasRow: true)
    }

    /// Reading another book changes the files on disk, so the month is read again. When that request
    /// failed, the books with unsaved rows were forgotten, and the same pass published.
    @MainActor func testADayThatCouldNotBeSavedStaysOnTheServerWhenReadingTheMonthAgainFails() async throws {
        try await checkUnsavedOwnMonth(failGet: true, readHealthy: true)
    }

    @MainActor func testADayThatCouldNotBeSavedIsKeptWhenAnotherBookIsRead() async throws {
        try await checkUnsavedOwnMonth(readHealthy: true)
    }

    func testConsecutiveLocalReadingDatesKeepStreakAcrossTravelAfterMoreThan24Hours() throws {
        let eastern = StatisticsZone.legacyZone
        let honolulu = try XCTUnwrap(TimeZone(identifier: "Pacific/Honolulu"))
        let parser = ISO8601DateFormatter()
        let homeStart = try XCTUnwrap(parser.date(from: "2027-01-10T17:00:00Z"))
        let travelStart = try XCTUnwrap(parser.date(from: "2027-01-12T05:00:00Z"))
        XCTAssertGreaterThan(travelStart.timeIntervalSince(homeStart), 24 * 3600)

        var tracker = MangaStatisticsTracker(title: "Fixture", initialStatistics: [], enabled: true,
                                             now: homeStart, timeZone: eastern)
        tracker.start(currentPage: 0, now: homeStart, timeZone: eastern)
        tracker.pause(currentPage: 1, now: homeStart.addingTimeInterval(600))
        tracker.start(currentPage: 1, now: travelStart, timeZone: honolulu)
        tracker.update(currentPage: 2, now: travelStart.addingTimeInterval(600), timeZone: honolulu)
        let rows = try XCTUnwrap(tracker.statisticsForPersistence()).filter { $0.readingTime > 0 }
        XCTAssertEqual(rows.map(\.dateKey), ["2027-01-10", "2027-01-11"])
        XCTAssertEqual(rows.map(\.timeZone), [eastern.identifier, honolulu.identifier])
        let local = StatisticsZone.calendar(zone: honolulu)
        let days = ReadingDay.days(reading: rows, resetHour: 3, calendar: local)
        XCTAssertEqual(days.map { ReadingDay.key($0.date, calendar: local) }, ["2027-01-10", "2027-01-11"])
        XCTAssertEqual(days.map(\.seconds), [600, 600])
        let now = travelStart.addingTimeInterval(600)
        XCTAssertEqual(StatisticsMath.streak(days, goalMinutes: 10, now: now, resetHour: 3, calendar: local).current, 2)
        XCTAssertEqual(tracker.dayTotal(at: now, resetHour: 3, calendar: local).readingTime, 600)
    }
    @MainActor func testCutoffRestoresSixtyTwoDayStreakWithoutAddingUntimedSecondsToHistory() async throws {
        let calendar = StatisticsZone.calendar(zone: StatisticsZone.legacyZone)
        let first = try XCTUnwrap(ReadingDay.parse("2026-09-11", calendar: calendar))
        let today = ReadingDay.shift(first, by: 61, calendar: calendar)
        let now = today.addingTimeInterval(12 * 3600)
        var rows = (1...61).compactMap { offset -> Statistics? in
            let key = ReadingDay.key(ReadingDay.shift(first, by: offset, calendar: calendar), calendar: calendar)
            guard key != "2026-10-02" else { return nil }
            return row(key, seconds: 660, hours: offset == 1 ? [:] : [key + "T12:00": 660])
        }
        var shifted = row("2026-10-03", seconds: 720, hours: ["2026-10-03T08:00": 720], device: "tablet")
        shifted.timeZone = "Asia/Shanghai"
        rows.append(shifted)

        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let book = root.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: book, withIntermediateDirectories: true)
        try BookStorage.save(BookMetadata(title: "Fixture", cover: nil, folder: "fixture", lastAccess: .now, syncId: "fixture"),
                             inside: book, as: FileNames.metadata)
        try ReadingStatisticsStore.save(rows, root: book, scheduleSync: false)
        let snapshot = await StatisticsOverviewSnapshot.read(directory: root, resetHour: 3,
            calendar: calendar, historyCalendar: calendar, now: now)
        let restored = try XCTUnwrap(ReadingDay.parse("2026-10-02", calendar: calendar))
        XCTAssertEqual(snapshot.days.first { $0.date == restored }?.seconds, 720)
        XCTAssertFalse(snapshot.days.contains { $0.date == first })
        XCTAssertEqual(snapshot.days.reduce(0) { $0 + $1.seconds }, rows.reduce(0) { $0 + $1.readingTime })
        XCTAssertEqual(snapshot.streakDays.first?.legacyStreakCredit, 660)
        let boundary = snapshot.streakDays.lowerBound(for: ReadingDay.shift(today, by: -2, calendar: calendar))
        let progress = ReadingStreakCache().compute(older: snapshot.streakDays[..<boundary],
            recent: snapshot.streakDays[boundary...], historyRevision: snapshot.historyRevision,
            minimumSeconds: 600, today: today, calendar: calendar)
        XCTAssertEqual(progress.current, 62)
        XCTAssertEqual(progress.todaySeconds, 660)
    }
    func testCutoverUsesThePreviousReadingDayBoundaryAndSplitsRecordedZones() throws {
        let history = StatisticsZone.calendar(zone: StatisticsZone.legacyZone)
        let viewer = StatisticsZone.calendar(zone: try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo")))
        let october = try XCTUnwrap(ReadingDay.parse("2026-10-31", calendar: viewer))
        let november = try XCTUnwrap(ReadingDay.parse("2026-11-01", calendar: viewer))
        let cutover = ReadingDay.travelCutover(resetHour: 3, historyCalendar: history)
        XCTAssertEqual(ReadingDay.today(at: cutover.addingTimeInterval(-1), resetHour: 3, calendar: viewer, historyCalendar: history), october)
        XCTAssertEqual(ReadingDay.today(at: cutover, resetHour: 3, calendar: viewer, historyCalendar: history), november)

        var mixed = row("2026-11-01", seconds: 1500, hours: ["2026-11-01T12:00": 1200])
        mixed.readingTimeByZone = ["Asia/Tokyo": ["2026-11-01T12:00": 600],
                                   "America/New_York": ["2026-11-01T12:00": 600]]
        let days = ReadingDay.days(reading: [mixed], resetHour: 3, calendar: viewer,
                                   historyCalendar: history, includeLegacyStreakCredit: true)
        XCTAssertEqual(days.map(\.date), [october, november])
        XCTAssertEqual(days.map(\.seconds), [600, 900])
        XCTAssertEqual(days.map(\.legacyStreakCredit), [0, 0])
    }
    func testCutoverSplitsTheRecordedHourInAHalfHourZone() throws {
        let history = StatisticsZone.calendar(zone: StatisticsZone.legacyZone)
        let viewer = StatisticsZone.calendar(zone: try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata")))
        let cutoff = ReadingDay.travelCutover(resetHour: 3, historyCalendar: history)
        let from = cutoff.addingTimeInterval(-300), to = cutoff.addingTimeInterval(300)
        let hours = ReadingDay.hours(from: from, to: to, calendar: viewer, splitAt: cutoff)
        XCTAssertEqual(hours, ["2026-11-01T13:00": 300, "2026-11-01T13:30": 300])
        XCTAssertEqual(ReadingDay.hours(from: cutoff, to: to, calendar: viewer, splitAt: cutoff),
                       ["2026-11-01T13:30": 300])
        var reading = row("2026-11-01", seconds: 600, hours: hours)
        reading.timeZone = viewer.timeZone.identifier
        let days = ReadingDay.days(reading: [reading], resetHour: 3, calendar: viewer, historyCalendar: history)
        XCTAssertEqual(days.map { ReadingDay.key($0.date, calendar: viewer) }, ["2026-10-31", "2026-11-01"])
        XCTAssertEqual(days.map(\.seconds), [300, 300])
    }
    func testEachDevicesCharactersFollowItsOwnLocalReset() {
        let calendar = StatisticsZone.calendar(zone: TimeZone(identifier: "America/New_York")!)
        var phone = row("2026-11-10", seconds: 3600, count: 1000, hours: ["2026-11-10T20:00": 3600])
        phone.timeZone = "America/New_York"
        var tablet = row("2026-11-10", seconds: 1200, count: 5000, hours: ["2026-11-10T02:00": 1200], device: "tablet")
        tablet.timeZone = "Asia/Shanghai"
        let days = ReadingDay.days(reading: [phone, tablet], resetHour: 3, calendar: calendar)
        XCTAssertEqual(days.map(\.characters), [5000, 1000])
        XCTAssertEqual(days.map(\.seconds), [1200, 3600])
        let manga = [MangaTextStatistic(dateKey: phone.dateKey, charactersRead: 1000, deviceId: "phone"), MangaTextStatistic(dateKey: tablet.dateKey, charactersRead: 5000, deviceId: "tablet")]
        XCTAssertEqual(ReadingDay.days(reading: [phone, tablet], text: manga, resetHour: 3, calendar: calendar).map(\.characters), [5000, 1000])
    }
    func testSameDayZoneChangePreservesBothWallClocksAndSurvivesOlderPeers() throws {
        let eastern = StatisticsZone.legacyZone, tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let parser = ISO8601DateFormatter()
        let start = try XCTUnwrap(parser.date(from: "2026-01-10T16:00:00Z"))
        var tracker = MangaStatisticsTracker(title: "Fixture", initialStatistics: [], enabled: true,
                                             now: start, timeZone: eastern)
        tracker.start(currentPage: 0, now: start, timeZone: eastern)
        // Choose Tokyo as the clock changes across its calendar midnight.
        let switched = start.addingTimeInterval(600)
        tracker.update(currentPage: 0, now: switched, timeZone: tokyo)
        tracker.update(currentPage: 0, now: switched.addingTimeInterval(600), timeZone: tokyo)
        let acrossMidnight = try XCTUnwrap(tracker.statisticsForPersistence()).filter { $0.readingTime > 0 }
        XCTAssertEqual(acrossMidnight.map(\.dateKey), ["2026-01-10", "2026-01-11"])
        XCTAssertEqual(acrossMidnight.map(\.readingTimeByHour), [["2026-01-10T11:00": 600], ["2026-01-11T01:00": 600]])

        var tagged = row("2026-01-10", seconds: 1200, hours: ["2026-01-10T02:00": 600])
        tagged.record(hours: ["2026-01-10T20:00": 600], in: tokyo)
        XCTAssertNil(tagged.timeZone)
        XCTAssertEqual(tagged.readingTimeByHour, ["2026-01-10T02:00": 600, "2026-01-10T20:00": 600])
        XCTAssertEqual(tagged.readingTimeByZone, [
            "America/New_York": ["2026-01-10T02:00": 600], "Asia/Tokyo": ["2026-01-10T20:00": 600]
        ])
        var older = tagged; older.readingTimeByZone = [:]; older.timeZone = tokyo.identifier
        XCTAssertEqual(Statistics.merged([tagged, older]), [tagged])
        XCTAssertEqual(Statistics.merged([older, tagged]), [tagged])
        XCTAssertEqual(try JSONDecoder().decode(Statistics.self, from: JSONEncoder().encode(tagged)), tagged)
        for zone in [eastern, tokyo] {
            let viewer = StatisticsZone.calendar(zone: zone)
            let days = ReadingDay.days(reading: [tagged], resetHour: 3, calendar: viewer)
            XCTAssertEqual(days.map { ReadingDay.key($0.date, calendar: viewer) }, ["2026-01-09", "2026-01-10"])
            XCTAssertEqual(days.map(\.seconds), [600, 600])
        }
    }
    func testHistoricalDayInfersTheZoneWithoutChangingTheStoredFallback() {
        var edited = row("2026-10-03", seconds: 600, hours: ["2026-10-03T12:00": 600], stamp: 1791001743483)
        XCTAssertEqual(edited.recordingZone, StatisticsZone.legacyZone)
        edited.timeZone = "invalid/zone"
        XCTAssertEqual(edited.recordingZone, StatisticsZone.legacyZone)
        let calendar = StatisticsZone.calendar(zone: TimeZone(identifier: "America/Los_Angeles")!)
        XCTAssertEqual(ReadingDay.days(reading: [edited], resetHour: 3, calendar: calendar).map { ReadingDay.key($0.date, calendar: calendar) }, ["2026-10-02"])
    }
    @MainActor func testStatisticsTimeZoneSyncPreservesExplicitZoneFromOlderPeers() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let suite = "Zone." + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let kv = DayParityKV(), lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults)
        let key = HttpStatisticsLane.prefix + "android/settings.json"
        let chosen = HttpStatisticsPreferences(streakMinimumMinutes: 25, dayResetHour: 3, updatedAt: 100, timeZone: "Asia/Shanghai")
        _ = try await kv.put(key: key, contentType: "application/json", body: JSONEncoder().encode(chosen))
        var meta = await kv.metadata(key)!
        _ = await lane.run(transport: kv, listing: [key: meta], flush: true)
        XCTAssertEqual(defaults.string(forKey: StatisticsPreferencesStore.zoneKey), "Asia/Shanghai")
        var old = chosen; old.updatedAt = 101; old.timeZone = nil
        _ = try await kv.put(key: key, contentType: "application/json", body: JSONEncoder().encode(old))
        meta = await kv.metadata(key)!
        _ = await lane.run(transport: kv, listing: [key: meta], flush: true)
        XCTAssertEqual(defaults.string(forKey: StatisticsPreferencesStore.zoneKey), "Asia/Shanghai")
    }

    func testAndroidFixedOffsetTagsRemainAuthoritativeAfterAggregateEdit() {
        let calendar = StatisticsZone.calendar(zone: TimeZone(identifier: "America/New_York")!)
        for zone in ["+08:00", "+08"] {
            var entry = row("2026-10-03", seconds: 1800, hours: ["2026-10-03T12:00": 1200], stamp: 1791072000000)
            entry.timeZone = zone
            let days = ReadingDay.days(reading: [entry], resetHour: 3, calendar: calendar)
            XCTAssertEqual(days.map(\.seconds), [1200, 600], zone)
            XCTAssertEqual(days.map { ReadingDay.key($0.date, calendar: calendar) }, ["2026-10-02", "2026-10-03"])
        }
        XCTAssertEqual(StatisticsZone.zone("Z")?.secondsFromGMT(), 0)
        XCTAssertEqual(StatisticsZone.zone("+05:30")?.secondsFromGMT(), 19_800)
    }
    @MainActor func testAggregateImportPreservesTheZoneOfRetainedHourlyEvidence() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        var own = row("2026-10-03", seconds: 1200, hours: ["2026-10-03T12:00": 1200], device: ReadingDevice.current.id)
        own.timeZone = "Asia/Shanghai"
        try ReadingStatisticsStore.save([own], root: root, scheduleSync: false)
        var total = own; total.readingTime = 1800; total.readingTimeByHour = [:]; total.timeZone = nil; total.lastStatisticModified = 1791072000000
        try ReadingStatisticsStore.applyDayTotals([total], root: root, replace: false)
        let saved = ReadingStatisticsStore.reading(root: root)
        XCTAssertEqual(saved[0].timeZone, "Asia/Shanghai")
        let calendar = StatisticsZone.calendar(zone: TimeZone(identifier: "America/New_York")!)
        XCTAssertEqual(ReadingDay.days(reading: saved, resetHour: 3, calendar: calendar).map(\.seconds), [1200, 600])
    }
    @MainActor func testUsageRecordingStartUsesRecordedDayRatherThanItsFileName() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let calendar = StatisticsZone.calendar(zone: TimeZone(identifier: "America/New_York")!)
        let at = calendar.date(bySettingHour: 15, minute: 30, second: 0, of: ReadingDay.parse("2026-12-08", calendar: calendar)!)!
        let event = UsageEvent(at: Int64(at.timeIntervalSince1970 * 1000), utcOffset: "+08:00", type: .lookup, term: "猫")
        var data = try JSONEncoder().encode(event); data.append(10)
        try data.write(to: root.appendingPathComponent("2026-12-08.ndjson"))
        let model = UsageStatisticsModel()
        await model.reload(resetHour: 3, now: at.addingTimeInterval(86400), log: UsageLog(directory: root))
        XCTAssertEqual(model.firstDay, ReadingDay.parse("2026-12-09"))
        XCTAssertEqual(model.values(\.lookups)[ReadingDay.parse("2026-12-09")!], 1)
    }

}

private actor DayParityKV: HttpSyncKvTransport {
    private var bodies: [String: Data] = [:]
    var requests = 0
    func metadata(_ key: String) -> HttpSyncKvKeyMeta? {
        bodies[key].map { HttpSyncKvKeyMeta(key: key, lastModified: "2026-10-01T00:00:00Z", etag: "sha256:" + SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined(), size: $0.count) }
    }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse { requests += 1; bodies[key] = body; return metadata(key)! }
    func get(key: String) async throws -> HttpSyncKvFetched? {
        requests += 1
        return bodies[key].map { HttpSyncKvFetched(body: $0, contentType: "application/json", lastModified: "2026-10-01T00:00:00Z", etag: metadata(key)!.etag!) }
    }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse { try await put(key: key, contentType: contentType, body: Data(contentsOf: fileURL)) }
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? { nil }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList { HttpSyncKvList(keys: bodies.keys.compactMap(metadata)) }
    func delete(key: String) async throws { bodies[key] = nil }
}

/// DayParityKV whose next GET of a chosen key fails like a lost connection.
private actor FailingGetKV: HttpSyncKvTransport {
    let base = DayParityKV()
    private var failing: Set<String> = []
    func failNextGet(_ key: String) { failing.insert(key) }
    func listing() async throws -> [String: HttpSyncKvKeyMeta] {
        Dictionary(uniqueKeysWithValues: try await base.list(prefix: nil, since: nil, cursor: nil, limit: nil).keys.map { ($0.key, $0) })
    }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse { try await base.put(key: key, contentType: contentType, body: body) }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse { try await base.putFile(key: key, contentType: contentType, fileURL: fileURL) }
    func get(key: String) async throws -> HttpSyncKvFetched? {
        if failing.remove(key) != nil { throw URLError(.timedOut) }
        return try await base.get(key: key)
    }
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? { nil }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList { try await base.list(prefix: prefix, since: since, cursor: cursor, limit: limit) }
    func delete(key: String) async throws { try await base.delete(key: key) }
}


// MARK: - A skipped statistics pass must never drop an upload

/// DayParityKV plus a hook that runs on the main actor (where the reader saves statistics)
/// just before one key is fetched, i.e. while the lane is suspended on the network.
private actor HookedKV: HttpSyncKvTransport {
    let base = DayParityKV()
    private(set) var gets: [String] = []
    private var hooks: [String: @MainActor @Sendable () -> Void] = [:]
    func beforeGet(_ key: String, _ hook: @escaping @MainActor @Sendable () -> Void) { hooks[key] = hook }
    func listing() async throws -> [String: HttpSyncKvKeyMeta] {
        Dictionary(uniqueKeysWithValues: try await base.list(prefix: nil, since: nil, cursor: nil, limit: nil).keys.map { ($0.key, $0) })
    }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse { try await base.put(key: key, contentType: contentType, body: body) }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse { try await base.putFile(key: key, contentType: contentType, fileURL: fileURL) }
    func get(key: String) async throws -> HttpSyncKvFetched? {
        gets.append(key)
        if let hook = hooks.removeValue(forKey: key) { await hook() }
        return try await base.get(key: key)
    }
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? { nil }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList { try await base.list(prefix: prefix, since: since, cursor: cursor, limit: limit) }
    func delete(key: String) async throws { try await base.delete(key: key) }
}

@MainActor private final class PassClock { var now = Date(timeIntervalSince1970: 1_790_000_000) }

nonisolated final class StatisticsPassSkipTests: XCTestCase {
    private func row(_ day: String, seconds: Double, device: String = "ios") -> Statistics {
        var value = Statistics.empty(title: "Fixture", day: day, device: ReadingDevice(id: device, name: device))
        value.readingTime = seconds; value.charactersRead = Int(seconds); value.lastStatisticModified = Int(seconds)
        return value
    }
    @MainActor private func install(_ id: String, in root: URL, rows: [Statistics]) throws -> URL {
        let folder = root.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try BookStorage.save(BookMetadata(title: id, cover: nil, folder: id, lastAccess: .now, syncId: id), inside: folder, as: FileNames.metadata)
        try ReadingStatisticsStore.save(rows, root: folder, scheduleSync: false)
        return folder
    }
    @MainActor private func legacyDays(_ kv: HookedKV, _ id: String) async throws -> Set<String> {
        guard let fetched = try await kv.get(key: "books/\(id)/statistics") else { return [] }
        return Set(try JSONDecoder().decode(ReadingStatisticsBlob.self, from: fetched.body).entries.map { "\($0.deviceId ?? "?")@\($0.dateKey)" })
    }
    private func fixture() throws -> (URL, UserDefaults, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-stats-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "ReviewLane." + UUID().uuidString
        return (root, UserDefaults(suiteName: suite)!, suite)
    }

    /// A book found quiet early in a pass is remembered with the file stamps read at the END of the
    /// pass. A reading save that lands in between (the lane is suspended on another book's GET) is
    /// then recorded as already exchanged, and the legacy per-book key never receives it.
    @MainActor func testReadingSavedDuringAPassStillReachesTheLegacyKey() async throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let kv = HookedKV(), lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults)
        let first = try install("aaa_book", in: root, rows: [row("2026-10-01", seconds: 600)])
        let second = try install("bbb_book", in: root, rows: [row("2026-10-01", seconds: 300)])
        var errors = await lane.run(transport: kv, listing: try await kv.listing(), flush: true)
        XCTAssertEqual(errors, [])
        errors = await lane.run(transport: kv, listing: try await kv.listing(), flush: true)
        XCTAssertEqual(errors, [])
        // The user opens aaa_book (metadata rewritten) and reads bbb_book on another device's turn:
        // aaa_book is exchanged and found quiet, then bbb_book's GET suspends the lane, during which
        // the reader saves new reading to aaa_book.
        try BookStorage.save(BookMetadata(title: "aaa_book", cover: nil, folder: "aaa_book", lastAccess: .now.addingTimeInterval(5), syncId: "aaa_book"), inside: first, as: FileNames.metadata)
        try ReadingStatisticsStore.save([row("2026-10-01", seconds: 420)], root: second, scheduleSync: false)
        let saved = row("2026-10-02", seconds: 900)
        await kv.beforeGet("books/bbb_book/statistics") { try? ReadingStatisticsStore.save([saved], root: first, scheduleSync: false) }
        errors = await lane.run(transport: kv, listing: try await kv.listing(), flush: true)
        XCTAssertEqual(errors, [])
        XCTAssertTrue(ReadingStatisticsStore.reading(root: first).contains { $0.dateKey == "2026-10-02" }, "fixture: the save landed")
        // Two ordinary later passes (reader close / app background are flush passes).
        errors = await lane.run(transport: kv, listing: try await kv.listing(), flush: true)
        errors += await lane.run(transport: kv, listing: try await kv.listing(), flush: true)
        XCTAssertEqual(errors, [])
        let ownShard = try await kv.get(key: HttpStatisticsLane.prefix + "ios/2026-10.json")
        XCTAssertNotNil(ownShard, "the monthly shard is pushed")
        let legacy = try await legacyDays(kv, "aaa_book")
        XCTAssertTrue(legacy.contains("ios@2026-10-02"), "legacy key books/aaa_book/statistics never received the save; it holds \(legacy.sorted())")
    }

    /// Another device's rows applied from its monthly shard used to be relayed to the legacy
    /// per-book key by the next due legacy exchange. Now the book is skipped by its pre-apply
    /// signature, the pass is marked settled, and every non-flush pass skips until a flush pass.
    @MainActor func testRowsReceivedFromAShardAreRelayedToTheLegacyKeyByTheNextDuePass() async throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let clock = PassClock()
        let kv = HookedKV(), lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults, now: { clock.now })
        let folder = try install("aaa_book", in: root, rows: [row("2026-10-01", seconds: 600)])
        var errors = await lane.run(transport: kv, listing: try await kv.listing(), flush: true)
        errors += await lane.run(transport: kv, listing: try await kv.listing(), flush: true)
        XCTAssertEqual(errors, [])
        let shard = HttpStatisticsShard(deviceId: "android", month: "2026-10", books: ["aaa_book": HttpStatisticsShardBook(title: "aaa_book", contentType: "Epub", reading: [row("2026-10-03", seconds: 1200, device: "android")])])
        _ = try await kv.put(key: HttpStatisticsLane.prefix + "android/2026-10.json", contentType: "application/json", body: JSONEncoder().encode(shard))
        // The five-second poll's statistics passes (flush: false), the second after the 180 s legacy interval.
        clock.now += 60
        let before = await kv.gets.count
        errors = await lane.run(transport: kv, listing: try await kv.listing())
        let reads = await kv.gets.dropFirst(before)
        XCTAssertTrue(ReadingStatisticsStore.reading(root: folder).contains { $0.deviceId == "android" })
        XCTAssertEqual(reads.filter { $0.hasPrefix("books/") }, [], "a monthly import does not need unchanged legacy copies until upload")
        clock.now += 200
        errors += await lane.run(transport: kv, listing: try await kv.listing())
        XCTAssertEqual(errors, [])
        let legacy = try await legacyDays(kv, "aaa_book")
        XCTAssertTrue(legacy.contains("android@2026-10-03"), "legacy key not relayed after a due pass; it holds \(legacy.sorted())")
    }

    /// A pass throttled by the 30 s push interval marks itself settled when the hashes match even
    /// though the server no longer lists this device's month, so later polls never re-push it.
    @MainActor func testOwnMonthMissingFromTheServerIsPushedByTheNextUnthrottledPass() async throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let clock = PassClock()
        let kv = HookedKV(), lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults, now: { clock.now })
        _ = try install("aaa_book", in: root, rows: [row("2026-10-01", seconds: 600)])
        let key = HttpStatisticsLane.prefix + "ios/2026-10.json"
        var errors = await lane.run(transport: kv, listing: try await kv.listing(), flush: true)
        XCTAssertEqual(errors, [])
        let pushed = try await kv.get(key: key)
        XCTAssertNotNil(pushed)
        try await kv.delete(key: key)  // e.g. the server was restored from an older snapshot
        clock.now += 10
        errors = await lane.run(transport: kv, listing: try await kv.listing())
        clock.now += 300
        errors += await lane.run(transport: kv, listing: try await kv.listing())
        XCTAssertEqual(errors, [])
        let restored = try await kv.get(key: key)
        XCTAssertNotNil(restored, "this device's month was never pushed again")
    }

    /// Day and hour keys are read without an ICU formatter because a sync pass reads thousands of
    /// them. The formatter-only readers below are the definition they must keep agreeing with.
    func testFixedGrammarKeysAgreeWithTheFormatterInEveryZoneAndForMalformedText() throws {
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(secondsFromGMT: 0)!
        func formatter(_ format: String) -> DateFormatter {
            let formatter = DateFormatter()
            formatter.calendar = utc; formatter.timeZone = utc.timeZone
            formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = format; formatter.isLenient = false
            return formatter
        }
        let dayFormat = formatter("yyyy-MM-dd"), hourFormats = [formatter("yyyy-MM-dd'T'HH:mm"), formatter("yyyy-MM-dd'T'HH:mm:ss")]
        func zoned(_ zone: TimeZone) -> Calendar { var value = Calendar(identifier: .gregorian); value.timeZone = zone; return value }
        func referenceDay(_ key: String, _ calendar: Calendar) -> Date? {
            guard let parsed = dayFormat.date(from: key), dayFormat.string(from: parsed) == key else { return nil }
            var components = utc.dateComponents([.year, .month, .day], from: parsed)
            components.calendar = calendar; components.timeZone = calendar.timeZone
            return calendar.date(from: components).map(calendar.startOfDay(for:))
        }
        func referenceHour(_ key: String, _ calendar: Calendar) -> (date: Date, hour: Int)? {
            for format in hourFormats {
                guard let parsed = format.date(from: key), format.string(from: parsed) == key else { continue }
                var components = utc.dateComponents([.year, .month, .day], from: parsed)
                components.calendar = calendar; components.timeZone = calendar.timeZone
                if let date = calendar.date(from: components) { return (date, utc.component(.hour, from: parsed)) }
            }
            return nil
        }
        // Zones whose daylight-saving changes have skipped or repeated midnight, beside ordinary ones.
        let zones = try ["America/New_York", "Asia/Tokyo", "America/Sao_Paulo", "Asia/Beirut", "America/Havana", "Pacific/Apia", "UTC"]
            .map { try XCTUnwrap(TimeZone(identifier: $0)) }
        let first = try XCTUnwrap(utc.date(from: DateComponents(year: 1999, month: 12, day: 25, hour: 12)))
        var days = 0
        for offset in 0..<(42 * 366) {
            let key = dayFormat.string(from: first.addingTimeInterval(Double(offset) * 86_400))
            XCTAssertTrue(ReadingDay.isDay(key), key)
            for zone in zones {
                let calendar = zoned(zone)
                guard ReadingDay.parse(key, calendar: calendar) == referenceDay(key, calendar) else { return XCTFail("\(key) in \(zone.identifier)") }
            }
            if offset % 97 == 0 {
                for hour in 0..<24 {
                    for text in [key + String(format: "T%02d:00", hour), key + String(format: "T%02d:59:59", hour)] {
                        for zone in zones {
                            let calendar = zoned(zone), fast = ReadingDay.hour(text, calendar: calendar), reference = referenceHour(text, calendar)
                            guard fast?.date == reference?.date, fast?.hour == reference?.hour, fast != nil else { return XCTFail("\(text) in \(zone.identifier)") }
                        }
                    }
                }
            }
            days += 1
        }
        XCTAssertGreaterThan(days, 15_000)
        let eastern = zoned(zones[0])
        for key in ["2024-02-29", "2000-02-29", "2026-02-29", "1900-02-29", "2100-02-29", "2026-04-31", "2026-13-01", "2026-00-10",
                    "2026-01-00", "2026-01-32", "2026-1-05", "2026-01-5", "２０２６-01-01", "", " 2026-01-01", "2026-01-01 ", "2026/01/01",
                    "abcd-ef-gh", "1582-10-04", "1582-10-10", "1582-10-15", "1583-01-01", "1500-02-29", "0001-01-01", "0000-01-01",
                    "10000-01-01", "9999-12-31", "2026-01-01T00:00", "+026-01-01", "2026-01-0१"] {
            XCTAssertEqual(ReadingDay.parse(key, calendar: eastern), referenceDay(key, eastern), "day \(key.debugDescription)")
            XCTAssertEqual(ReadingDay.isDay(key), referenceDay(key, StatisticsZone.calendar) != nil, "validity of \(key.debugDescription)")
        }
        for key in ["2026-03-08T02:30", "2026-03-08T24:00", "2026-03-08T23:60", "2026-03-08T23:59:60", "2026-03-08T2:00", "2026-03-08 02:00",
                    "2026-03-08T02:00:0", "2026-03-08T02:00:00Z", "2026-02-30T10:00", "2026-03-08T02", "2026-03-08", "", "1500-02-29T10:00",
                    "2026-03-08t02:00", "2026-03-08T02-00", "2026-03-08T0２:00"] {
            let fast = ReadingDay.hour(key, calendar: eastern), reference = referenceHour(key, eastern)
            XCTAssertEqual(fast?.date, reference?.date, "hour \(key.debugDescription)")
            XCTAssertEqual(fast?.hour, reference?.hour, "hour \(key.debugDescription)")
        }
    }

    /// The usage lane reads every listed key on each pass; none of them may need a formatter.
    @MainActor func testUsageKeysParseWithoutAFormatterAndRejectWhatTheServerMustNotSend() {
        let prefix = HttpUsageLane.prefix + "tablet-1/", suffix = HttpUsageLane.suffix
        XCTAssertEqual(HttpUsageLane.parse(prefix + "2026-11-09" + suffix)?.day, "2026-11-09")
        XCTAssertEqual(HttpUsageLane.parse(prefix + "2026-11-09" + suffix)?.month, "2026-11")
        XCTAssertNil(HttpUsageLane.parse(prefix + "2026-11" + suffix)?.day)
        XCTAssertEqual(HttpUsageLane.parse(prefix + "2026-11" + suffix)?.month, "2026-11")
        for date in ["2026-11-31", "2026-13", "2026-00", "2026-1-09", "2026-11-9", "2026", "2026-11-09T10", "../2026-11", ""] {
            XCTAssertNil(HttpUsageLane.parse(prefix + date + suffix), date)
        }
        XCTAssertNil(HttpUsageLane.parse(HttpUsageLane.prefix + "../2026-11-09" + suffix))
        XCTAssertNil(HttpUsageLane.parse(prefix + "2026-11-09.json"))
        let started = ProcessInfo.processInfo.systemUptime
        for _ in 0..<20_000 { _ = HttpUsageLane.parse(prefix + "2026-11-09" + suffix) }
        // The formatter took about 165 µs a key, which is over three seconds here.
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 1)
    }
}
