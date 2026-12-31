import XCTest
import CryptoKit
@testable import Sui_Manga

nonisolated final class UsageParityTests: XCTestCase {
    private func event(_ type: UsageEventType, date: Date, started: Date? = nil, text: String? = nil, term: String? = nil, source: String? = nil, found: Bool = true) -> UsageEvent {
        let offset = DateFormatter(); offset.locale = Locale(identifier: "en_US_POSIX"); offset.dateFormat = "xxx"
        return UsageEvent(at: Int64(date.timeIntervalSince1970 * 1000), utcOffset: offset.string(from: date), type: type, session: "session", bookId: "book", bookTitle: "Fixture", contentType: "manga", startedAt: started.map { Int64($0.timeIntervalSince1970 * 1000) }, text: text, term: term, source: source, outcome: found ? "found" : "not-found")
    }
    func testRepeatedWordsUseDictionaryFormAndIgnoreMisses() {
        let today = Calendar.current.startOfDay(for: .now).addingTimeInterval(12 * 3600)
        let events = [event(.lookup, date: today, text: "食べた", term: "食べる", source: "page"), event(.lookup, date: today.addingTimeInterval(1), text: "食べて", term: "食べる", source: "popup"), event(.lookup, date: today.addingTimeInterval(2), text: "unknown", source: "page", found: false), event(.lookup, date: today.addingTimeInterval(3), text: "猫", term: "猫", source: "page")]
        let summary = UsageDay.summarize(events, date: today, historyCalendar: .current)
        XCTAssertEqual(summary.lookups, 4)
        XCTAssertEqual(summary.mangaLookups, 3)
        XCTAssertEqual(summary.repeated.count, 1)
        XCTAssertEqual(summary.repeated.first?.word, "食べる")
        XCTAssertEqual(summary.repeated.first?.count, 2)
    }
    func testReadingSpanClipsAtMidnightAndCrashStopsAtLastActivity() throws {
        let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-15T12:00:00Z"))
        let today = Calendar.current.startOfDay(for: instant)
        let start = today.addingTimeInterval(-60), end = today.addingTimeInterval(120)
        let stopped = event(.stopped, date: end, started: start)
        XCTAssertEqual(UsageDay.summarize([stopped], date: today, historyCalendar: .current).spans.first?.seconds, 120)
        let crashed = [event(.started, date: today), event(.page, date: end)]
        XCTAssertEqual(UsageDay.summarize(crashed, date: today, historyCalendar: .current).spans.first?.seconds, 120)
    }
    func testEachEventUsesItsOwnDateAndMissingZoneUsesEastern() throws {
        let iso = ISO8601DateFormatter()
        let newYork = try XCTUnwrap(iso.date(from: "2027-01-10T10:00:00Z"))
        let tokyo = try XCTUnwrap(iso.date(from: "2027-01-11T14:00:00Z"))
        let legacy = try XCTUnwrap(iso.date(from: "2027-01-12T05:30:00Z"))
        let events = [
            UsageEvent(at: Int64(newYork.timeIntervalSince1970 * 1000), utcOffset: "-05:00", type: .lookup),
            UsageEvent(at: Int64(tokyo.timeIntervalSince1970 * 1000), utcOffset: "+09:00", type: .lookup),
            UsageEvent(at: Int64(legacy.timeIntervalSince1970 * 1000), utcOffset: nil, type: .lookup)
        ]
        let viewer = StatisticsZone.calendar(zone: try XCTUnwrap(TimeZone(identifier: "Pacific/Honolulu")))
        let jan10 = try XCTUnwrap(ReadingDay.parse("2027-01-10", calendar: viewer))
        let jan11 = try XCTUnwrap(ReadingDay.parse("2027-01-11", calendar: viewer))
        let jan12 = try XCTUnwrap(ReadingDay.parse("2027-01-12", calendar: viewer))
        XCTAssertEqual(tokyo.timeIntervalSince(newYork), 28 * 3600)
        let days = UsageDay.summarize(events, dates: [jan10, jan11, jan12], calendar: viewer, resetHour: 3)
        XCTAssertEqual([jan10, jan11, jan12].map { days[$0]?.lookups }, [1, 2, 0])
    }

    @MainActor func testUsageKeepsOctoberInThePreviousZoneAndSplitsASessionAtCutover() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let iso = ISO8601DateFormatter()
        let start = try XCTUnwrap(iso.date(from: "2026-11-01T10:50:00Z"))
        let end = try XCTUnwrap(iso.date(from: "2026-11-01T11:10:00Z"))
        let history = StatisticsZone.calendar(zone: try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles")))
        let viewer = StatisticsZone.calendar(zone: try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo")))
        let october = try XCTUnwrap(ReadingDay.parse("2026-10-31", calendar: viewer))
        let november = try XCTUnwrap(ReadingDay.parse("2026-11-01", calendar: viewer))
        let log = UsageLog(directory: directory)
        func event(_ type: UsageEventType, at date: Date, started: Date? = nil) -> UsageEvent {
            UsageEvent(at: Int64(date.timeIntervalSince1970 * 1000), utcOffset: "+09:00", type: type,
                session: "cutover", startedAt: started.map { Int64($0.timeIntervalSince1970 * 1000) }, timeZone: viewer.timeZone.identifier)
        }
        log.append(event(.started, at: start))
        log.append(event(.lookup, at: start))
        log.append(event(.lookup, at: end))
        log.append(event(.stopped, at: end, started: start))

        let model = UsageStatisticsModel()
        await model.reload(resetHour: 3, now: start, log: log, calendar: viewer, historyCalendar: history)
        XCTAssertEqual(model.today.date, october)
        XCTAssertEqual(model.today.lookups, 1)
        XCTAssertEqual(model.today.spans.map(\.seconds), [600])
        XCTAssertEqual(model.today.spans.first?.zone, history.timeZone)
        XCTAssertEqual(model.firstDay, october)

        await model.reload(resetHour: 3, now: end, log: log, calendar: viewer, historyCalendar: history)
        XCTAssertEqual(model.today.date, november)
        XCTAssertEqual(model.today.lookups, 1)
        XCTAssertEqual(model.today.spans.map(\.seconds), [600])
        XCTAssertEqual(model.today.spans.first?.zone, viewer.timeZone)
        XCTAssertEqual(model.values(\.lookups)[october], 1)
    }

    func testSpanCanRestartAtTheSameInstantOnThePreviousLocalDate() throws {
        let iso = ISO8601DateFormatter()
        let transition = try XCTUnwrap(iso.date(from: "2027-01-11T15:00:00Z"))
        let at = Int64(transition.timeIntervalSince1970 * 1000)
        let priorStart = at - 600_000
        let events = [
            UsageEvent(at: priorStart, utcOffset: "+14:00", type: .started, session: "s", timeZone: "Pacific/Kiritimati"),
            UsageEvent(at: at, utcOffset: "-10:00", type: .started, session: "s", timeZone: "Pacific/Honolulu"),
            UsageEvent(at: at, utcOffset: "+14:00", type: .stopped, session: "s", startedAt: priorStart,
                timeZone: "Pacific/Kiritimati", startedTimeZone: "Pacific/Kiritimati"),
            UsageEvent(at: at + 1_200_000, utcOffset: "-10:00", type: .page, session: "s")
        ]
        let viewer = StatisticsZone.calendar(zone: TimeZone(secondsFromGMT: 0)!)
        let jan11 = try XCTUnwrap(ReadingDay.parse("2027-01-11", calendar: viewer))
        let jan12 = try XCTUnwrap(ReadingDay.parse("2027-01-12", calendar: viewer))
        let days = UsageDay.summarize(events, dates: [jan11, jan12], calendar: viewer, resetHour: 3)
        XCTAssertEqual(days[jan11]?.spans.map(\.seconds), [1200])
        XCTAssertEqual(days[jan12]?.spans.map(\.seconds), [600])
    }

    func testJumpDoesNotCountAsPageTurn() {
        let now = Date()
        let day = UsageDay.summarize([event(.page, date: now, source: "jump"), event(.page, date: now)], date: now, historyCalendar: .current)
        XCTAssertEqual(day.pages, 1)
    }
    func testRollingRatioUsesWindowTotalsAndRespectsRecordingStart() {
        let calendar = Calendar.current, today = calendar.startOfDay(for: .now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
        let points = ReadingTrends.series(values: [yesterday: 3, today: 10], denominators: [yesterday: 1, today: 50], days: 14, since: yesterday, now: today, historyCalendar: calendar)
        XCTAssertEqual(points.count, 2)
        XCTAssertEqual(points[0].average, 3)
        XCTAssertEqual(points[1].value, 0.2, accuracy: 0.0001)
        XCTAssertEqual(points[1].average, 13.0 / 51, accuracy: 0.0001)
    }
    func testFirstChartDayUsesHistoryBeforeTheVisibleRange() {
        let calendar = Calendar.current, today = calendar.startOfDay(for: .now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
        let dayBefore = calendar.date(byAdding: .day, value: -2, to: today)!
        let points = ReadingTrends.series(values: [today: 3, yesterday: 6, dayBefore: 9], days: 1, now: today, historyCalendar: calendar)
        XCTAssertEqual(points.first?.average, 6)
    }
    func testTornLogLineDoesNotSwallowNextEvent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let now = Date(), file = directory.appendingPathComponent(MangaStatisticsTracker.dateKey(for: .now) + ".ndjson")
        try Data("{broken".utf8).write(to: file)
        let log = UsageLog(directory: directory)
        log.append(event(.page, date: now))
        let saved = await log.read()
        XCTAssertEqual(saved.events.count, 1)
        XCTAssertEqual(saved.events[0].type, .page)
        XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }
    func testCachedUsageFilesDetectHistoricalReplacementAndRemoval() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = UsageLog(directory: directory)
        let instant = Date(timeIntervalSince1970: 1_792_872_000)
        let now = instant.addingTimeInterval(7 * 24 * 3600)
        let stamp = Int64(instant.timeIntervalSince1970 * 1000)
        let day = ReaderDateFormatting.shared.dayKey(for: instant, timeZone: TimeZone(secondsFromGMT: 0)!)
        func payload(term: String) throws -> Data {
            var data = try JSONEncoder().encode(UsageEvent(at: stamp, utcOffset: "+00:00", type: .lookup, term: term))
            data.append(10)
            return data
        }
        try await log.store(days: [day: payload(term: "one")], device: "remote", mergeOwn: false)
        let before = await log.read(now: now)
        XCTAssertEqual(before.events.map(\.term), ["one"])

        let file = directory.appendingPathComponent("devices/remote/\(day).ndjson")
        let modified = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        try await log.store(days: [day: payload(term: "two")], device: "remote", mergeOwn: false)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        let replaced = await log.read(now: now)
        XCTAssertEqual(replaced.events.map(\.term), ["two"])

        try await log.clearDeviceDays()
        let removed = await log.read(now: now)
        XCTAssertTrue(removed.events.isEmpty)
    }

    @MainActor func testBubbleRevealIsCountedOncePerSessionAndCloseIsIdempotent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = UsageLog(directory: directory)
        let book = BookMetadata(title: "Fixture", cover: nil, folder: "fixture", lastAccess: .now, contentType: .mokuro)
        let session = ReaderUsageSession(book: book, log: log)
        session.reading(true)
        session.reveal(text: "猫", block: "p0b0", page: 1)
        session.reveal(text: "猫", block: "p0b0", page: 1)
        session.reveal(text: "犬", block: "p0b1", page: 1)
        session.reveal(text: "鳥", block: "p1b0", page: 2)
        session.close(); session.close(); session.record(.copied, text: "ignored")
        let snapshot = await log.read()
        XCTAssertEqual(snapshot.events.filter { $0.type == .revealed }.count, 3)
        XCTAssertEqual(snapshot.events.filter { $0.type == .closed }.count, 1)
        XCTAssertFalse(snapshot.events.contains { $0.type == .copied })
    }
    @MainActor func testUnidentifiedBubbleRevealsAreNotCollapsedTogether() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = UsageLog(directory: directory)
        let book = BookMetadata(title: "Fixture", cover: nil, folder: "fixture", lastAccess: .now, contentType: .mokuro)
        let session = ReaderUsageSession(book: book, log: log)
        session.reveal(text: "猫", block: "", page: 1)
        session.reveal(text: "犬", block: "", page: 1)
        session.reveal(text: "鳥", block: nil, page: 2)
        let snapshot = await log.read()
        XCTAssertEqual(snapshot.events.filter { $0.type == .revealed }.map(\.text), ["猫", "犬", "鳥"])
    }
    private func directory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
    @MainActor func testJavaGzipRemoteActivityConvergesAndUnchangedCheckTransfersNothing() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let log = UsageLog(directory: directory), lane = HttpUsageLane(log: log), kv = UsageMemoryKV()
        #if !targetEnvironment(simulator)
        try XCTSkipIf(true, "Reads its file from the Mac's checkout, which a device cannot.")
        #endif
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/usage/android-day.ndjson.gz")
        let key = HttpUsageLane.prefix + "android/2026-10-04" + HttpUsageLane.suffix
        _ = try await kv.put(key: key, contentType: "application/gzip", body: Data(contentsOf: fixture))
        let listing = await kv.metadata()
        var errors = await lane.run(transport: kv, listing: listing, deviceID: "ios", scope: "account-a", flush: true, retryFailed: true)
        XCTAssertTrue(errors.isEmpty, "\(errors)")
        let snapshot = await log.read(now: Date(timeIntervalSince1970: 1791043200))
        XCTAssertEqual(snapshot.events.count, 1); XCTAssertEqual(snapshot.events[0].term, "猫")
        XCTAssertTrue(snapshot.events[0].session?.hasPrefix("device:android|") == true)
        let count = await kv.requests
        errors = await lane.run(transport: kv, listing: listing, deviceID: "ios", scope: "account-a", flush: true, retryFailed: true)
        XCTAssertTrue(errors.isEmpty)
        let after = await kv.requests; XCTAssertEqual(count, after)
        let writes = await kv.writes; XCTAssertEqual(writes, [key])
    }
    @MainActor func testLegacyEventsAtCompactedMonthBoundariesKeepTheirRecordedDay() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let iso = ISO8601DateFormatter()
        let now = try XCTUnwrap(iso.date(from: "2026-02-02T12:00:00Z"))
        let log = UsageLog(directory: directory), lane = HttpUsageLane(log: log, now: { now }), kv = UsageMemoryKV()
        func upload(month: String, utc: String, offset: String?, term: String) async throws {
            let instant = try XCTUnwrap(iso.date(from: utc))
            let event = UsageEvent(at: Int64(instant.timeIntervalSince1970 * 1000), utcOffset: offset, type: .lookup, term: term)
            var line = try JSONEncoder().encode(event); line.append(10)
            let key = HttpUsageLane.prefix + "android/" + month + HttpUsageLane.suffix
            _ = try await kv.put(key: key, contentType: "application/gzip", body: UsageGzip.compress(line))
        }
        try await upload(month: "2026-01", utc: "2026-02-01T01:00:00Z", offset: "-05:00", term: "雨")
        try await upload(month: "2026-02", utc: "2026-02-01T02:00:00Z", offset: nil, term: "雪")
        let listing = await kv.metadata()
        let errors = await lane.run(transport: kv, listing: listing, deviceID: "ios", scope: "a", flush: true, retryFailed: true)
        XCTAssertTrue(errors.isEmpty, "\(errors)")
        let snapshot = await log.read(now: now)
        XCTAssertEqual(snapshot.events.map(\.term), ["雨", "雪"])
        let calendar = StatisticsZone.calendar(zone: TimeZone(secondsFromGMT: 0)!)
        let january = try XCTUnwrap(ReadingDay.parse("2026-01-31", calendar: calendar))
        let february = try XCTUnwrap(ReadingDay.parse("2026-02-01", calendar: calendar))
        let history = StatisticsZone.calendar(zone: StatisticsZone.legacyZone)
        let days = UsageDay.summarize(snapshot.events, dates: [january, february], calendar: calendar, resetHour: 3, historyCalendar: history)
        XCTAssertEqual(days[january]?.lookups, 2)
        XCTAssertEqual(days[february]?.lookups, 0)
        let requests = await kv.requests
        _ = await lane.run(transport: kv, listing: listing, deviceID: "ios", scope: "a", flush: true, retryFailed: true)
        let after = await kv.requests
        XCTAssertEqual(requests, after)
    }

    @MainActor func testOwnRestoredLogMergesBeforeUploadAndCompactionRetainsDays() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let calendar = StatisticsZone.calendar(zone: TimeZone(secondsFromGMT: 0)!)
        let now = ReadingDay.parse("2026-10-12", calendar: calendar)!
        let log = UsageLog(directory: directory), lane = HttpUsageLane(log: log, now: { now }), kv = UsageMemoryKV()
        let a = ReadingDay.parse("2026-09-29", calendar: calendar)!.addingTimeInterval(3600)
        let b = a.addingTimeInterval(3600)
        log.append(event(.lookup, date: a, term: "猫", source: "page"))
        var raw = try JSONEncoder().encode(event(.lookup, date: b, term: "犬", source: "page")); raw.append(10)
        let ownDay = HttpUsageLane.prefix + "ios/2026-09-29" + HttpUsageLane.suffix
        let peerDay = HttpUsageLane.prefix + "android/2026-09-29" + HttpUsageLane.suffix
        _ = try await kv.put(key: ownDay, contentType: "application/gzip", body: UsageGzip.compress(raw))
        _ = try await kv.put(key: peerDay, contentType: "application/gzip", body: UsageGzip.compress(raw))
        let errors = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "account-a", flush: true, retryFailed: true)
        XCTAssertTrue(errors.isEmpty, "\(errors)")
        let snapshot = await log.read(now: now)
        XCTAssertEqual(snapshot.events.filter { $0.session?.hasPrefix("local|") == true }.count, 2)
        let monthKey = HttpUsageLane.prefix + "ios/2026-09" + HttpUsageLane.suffix
        let uploaded = try await kv.get(key: monthKey)!
        XCTAssertEqual(try UsageGzip.expand(uploaded.body).split(separator: 10).count, 2)
        let deleted = await kv.deleted; XCTAssertTrue(deleted.isEmpty)
        let ownSaved = try await kv.get(key: ownDay); XCTAssertNotNil(ownSaved)
        let peerSaved = try await kv.get(key: peerDay); XCTAssertNotNil(peerSaved)
        let previous = await kv.requests
        _ = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "account-a", flush: true, retryFailed: true)
        let after = await kv.requests
        XCTAssertEqual(previous, after, "Keeping days must not cause a new transfer on every pass")
    }

    @MainActor func testTruncatedLocalDayCannotReplaceItsCompleteServerDayOrMonth() async throws {
        let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-12T12:00:00Z"))
        for monthly in [false, true] {
            let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
            let now = instant.addingTimeInterval(monthly ? 30 * 86400 : 0)
            let log = UsageLog(directory: directory), kv = UsageMemoryKV()
            log.append(event(.lookup, date: instant, term: "first"))
            log.append(event(.lookup, date: instant.addingTimeInterval(1), term: "second"))
            let lane = HttpUsageLane(log: log, now: { now })
            _ = await lane.run(transport: kv, listing: [:], deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            let day = MangaStatisticsTracker.dateKey(for: instant)
            let key = BookSyncStatistics.usageKey(device: "ios", period: monthly ? String(day.prefix(7)) : day)
            let file = directory.appendingPathComponent(day + ".ndjson")
            let original = try Data(contentsOf: file)
            var partial = Data(try XCTUnwrap(original.split(separator: 10).first)); partial.append(10)
            try partial.write(to: file, options: .atomic)
            let restart = HttpUsageLane(log: log, now: { now })
            await kv.failRead(of: key)
            let failed = await restart.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            XCTAssertFalse(failed.isEmpty)
            let writesAfterFailure = await kv.writes
            XCTAssertEqual(writesAfterFailure, [key])
            let errors = await restart.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            XCTAssertTrue(errors.isEmpty)
            XCTAssertEqual(try Data(contentsOf: file), original)
            let server = try await kv.get(key: key)
            XCTAssertEqual(try UsageGzip.expand(XCTUnwrap(server).body), original)
        }
    }

    @MainActor func testStaleListingMergesNewlyPublishedDayOrMonthBeforeReplacingIt() async throws {
        let at = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-12T12:00:00Z"))
        for monthly in [false, true] {
            let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
            let now = at.addingTimeInterval(monthly ? 30 * 86400 : 0)
            let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
            log.append(event(.lookup, date: at, term: "local"))
            let day = MangaStatisticsTracker.dateKey(for: at)
            let key = BookSyncStatistics.usageKey(device: "ios", period: monthly ? String(day.prefix(7)) : day)
            let remoteAt = at.addingTimeInterval(monthly ? 86400 : 60)
            var line = try JSONEncoder().encode(event(.lookup, date: remoteAt, term: "remote")); line.append(10)
            _ = try await kv.put(key: key, contentType: "application/gzip", body: UsageGzip.compress(line))
            let errors = await lane.run(transport: kv, listing: [:], deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            XCTAssertTrue(errors.isEmpty)
            let updated = try await kv.get(key: key)
            let lines = try UsageGzip.expand(XCTUnwrap(updated).body).split(separator: 10)
            XCTAssertEqual(try lines.map { try JSONDecoder().decode(UsageEvent.self, from: Data($0)).term }, ["local", "remote"])
            let before = await kv.requests
            _ = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            let after = await kv.requests
            XCTAssertEqual(before, after)
        }
    }

    @MainActor func testConcurrentCreateAndReplaceMergeDayAndMonthThenTransferNothing() async throws {
        let at = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-12T12:00:00Z"))
        for monthly in [false, true] {
            for replacing in [false, true] {
                let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
                let now = at.addingTimeInterval(monthly ? 30 * 86400 : 0)
                let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
                let transport = HttpSyncWriteTrackingTransport(base: kv)
                log.append(event(.lookup, date: at, term: "local"))
                let day = MangaStatisticsTracker.dateKey(for: at)
                let key = BookSyncStatistics.usageKey(device: "ios", period: monthly ? String(day.prefix(7)) : day)
                func line(_ term: String, _ seconds: TimeInterval) throws -> Data {
                    var data = try JSONEncoder().encode(event(.lookup, date: at.addingTimeInterval(seconds), term: term))
                    data.append(10)
                    return data
                }
                let old = try replacing ? line("old", 10) : Data()
                if replacing { _ = try await kv.put(key: key, contentType: "application/gzip", body: UsageGzip.compress(old)) }
                let winner = try UsageGzip.compress(old + line("winner", monthly ? 86400 : 60))
                await kv.race(with: [winner])
                let listing = await kv.metadata()
                let errors = await lane.run(transport: transport, listing: listing, deviceID: "ios", scope: "a", flush: true, retryFailed: true)
                XCTAssertTrue(errors.isEmpty, "\(errors)")
                let attempts = await kv.attempts
                XCTAssertEqual(attempts, [listing[key]?.etag, "sha256:" + BookSyncStatistics.hash(winner)])
                let updated = try await kv.get(key: key)
                let lines = try UsageGzip.expand(XCTUnwrap(updated).body).split(separator: 10)
                let expected = replacing ? ["local", "old", "winner"] : ["local", "winner"]
                XCTAssertEqual(try lines.compactMap { try JSONDecoder().decode(UsageEvent.self, from: Data($0)).term }, expected)
                let snapshot = await log.read(now: now)
                XCTAssertEqual(snapshot.events.compactMap(\.term), expected)
                let before = await kv.requests
                _ = await lane.run(transport: transport, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
                let after = await kv.requests, deleted = await kv.deleted
                XCTAssertEqual(before, after)
                XCTAssertTrue(deleted.isEmpty)
            }
        }
    }

    @MainActor func testUnknownMonthlyRecordsAlreadyInRetainedDaysAreNotDuplicatedOnRestore() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-12T12:00:00Z"))
        let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
        let unknown = Data("{\"futureTime\":\"later\"}\n".utf8)
        let keys = ["2026-09-12", "2026-09-13", "2026-09"].map { BookSyncStatistics.usageKey(device: "ios", period: $0) }
        for (key, data) in zip(keys, [unknown, unknown, unknown + unknown + unknown]) {
            _ = try await kv.put(key: key, contentType: "application/gzip", body: UsageGzip.compress(data))
        }
        let errors = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
        XCTAssertTrue(errors.isEmpty, "\(errors)")
        let writes = await kv.writes, files = try await log.ownFiles()
        XCTAssertEqual(writes, keys)
        let raw = try await log.bytes(files: files)
        XCTAssertEqual(raw, unknown + unknown + unknown)
        let before = await kv.requests
        _ = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
        let after = await kv.requests
        XCTAssertEqual(before, after)
    }

    @MainActor func testOlderMonthCheckpointCannotDropUnknownRecordsOnReplacement() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let at = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-12T12:00:00Z"))
        let now = at.addingTimeInterval(30 * 86400)
        let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
        let key = BookSyncStatistics.usageKey(device: "ios", period: "2026-09")
        let unknown = Data("{\"futureTime\":\"later\",\"extra\":[1,2]}\n".utf8)
        let day = MangaStatisticsTracker.dateKey(for: at)
        var known = try JSONEncoder().encode(event(.lookup, date: at, term: "known")); known.append(10)
        let file = directory.appendingPathComponent(day + ".ndjson")
        try known.write(to: file)
        let body = try UsageGzip.compress(known + unknown + unknown)
        let meta = try await kv.put(key: key, contentType: "application/gzip", body: body)
        // An older client acknowledged only the day it knew how to decode.
        let index: [String: Any] = ["scope": "a", "applied": [key: try XCTUnwrap(meta.etag)],
            "hashes": [key: BookSyncStatistics.hash(body)], "days": [key: [day]],
            "stamps": [key: try UsageLog.DayFile(day: day, file: file).stamp]]
        try JSONSerialization.data(withJSONObject: index).write(to: directory.appendingPathComponent(".http_sync_usage_lane.json"))
        log.append(event(.lookup, date: at.addingTimeInterval(86400), term: "new"))
        let errors = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
        XCTAssertTrue(errors.isEmpty, "\(errors)")
        let updated = try await kv.get(key: key)
        let raw = try UsageGzip.expand(XCTUnwrap(updated).body)
        XCTAssertTrue(raw.starts(with: unknown + unknown + known))
        XCTAssertEqual(raw.split(separator: 10).count, 4)
        let before = await kv.requests
        _ = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
        let after = await kv.requests
        XCTAssertEqual(before, after)
    }

    @MainActor func testTwoWritersConvergeDespiteDifferentLineOrderAndGzipHeaders() async throws {
        let at = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-12T12:00:00Z"))
        let day = MangaStatisticsTracker.dateKey(for: at)
        // Only the unknown field distinguishes these records. One event also occurs twice.
        func line(_ value: String) -> Data {
            Data("{\"at\":\(Int64(at.timeIntervalSince1970 * 1000)),\"utcOffset\":\"+00:00\",\"type\":\"word-looked-up\",\"future\":\"\(value)\"}\n".utf8)
        }
        let a = line("A"), b = line("B")
        for monthly in [false, true] {
            let one = try directory(), two = try directory()
            defer { for dir in [one, two] { try? FileManager.default.removeItem(at: dir) } }
            let now = at.addingTimeInterval(monthly ? 30 * 86400 : 0), kv = UsageMemoryKV()
            let key = BookSyncStatistics.usageKey(device: "ios", period: monthly ? String(day.prefix(7)) : day)
            let file1 = one.appendingPathComponent(day + ".ndjson"), file2 = two.appendingPathComponent(day + ".ndjson")
            try (a + a).write(to: file1)
            try (b + a).write(to: file2)
            let first = HttpUsageLane(log: UsageLog(directory: one), now: { now })
            let second = HttpUsageLane(log: UsageLog(directory: two), now: { now })
            func sync(_ lane: HttpUsageLane) async {
                let errors = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
                XCTAssertTrue(errors.isEmpty, "\(errors)")
            }
            await sync(first)
            await sync(second)
            await sync(first)
            await sync(second)
            let writes = await kv.writes
            XCTAssertEqual(writes, [key, key])
            XCTAssertEqual(try Data(contentsOf: file1), a + a + b)
            XCTAssertEqual(try Data(contentsOf: file2), b + a + a)

            var otherGzip = try UsageGzip.compress(b + a + a)
            otherGzip[9] ^= 1 // Different encoder OS byte, identical records.
            _ = try await kv.put(key: key, contentType: "application/gzip", body: otherGzip)
            await sync(first)
            await sync(second)
            let remote = try await kv.get(key: key)
            XCTAssertEqual(remote?.body, otherGzip)
            let before = await kv.requests
            await sync(first)
            await sync(second)
            let after = await kv.requests
            XCTAssertEqual(before, after)
        }
    }

    @MainActor func testRepeatedUsageConflictsStopAfterThreeAttemptsAndRemainRetryable() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(), log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
        log.append(event(.lookup, date: now, term: "local"))
        let key = BookSyncStatistics.usageKey(device: "ios", period: MangaStatisticsTracker.dateKey(for: now))
        let winners = try (1...3).map { index in
            var data = try JSONEncoder().encode(event(.lookup, date: now, term: "winner-\(index)"))
            data.append(10)
            return try UsageGzip.compress(data)
        }
        await kv.race(with: winners)
        let errors = await lane.run(transport: kv, listing: [:], deviceID: "ios", scope: "a", flush: true, retryFailed: true)
        XCTAssertEqual(errors.count, 1)
        let writes = await kv.writes, attempts = await kv.attempts, saved = try await kv.get(key: key)
        XCTAssertEqual(attempts.count, 3)
        XCTAssertTrue(writes.isEmpty)
        XCTAssertEqual(saved?.body, winners.last)
        let retried = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
        XCTAssertTrue(retried.isEmpty, "\(retried)")
        let updated = try await kv.get(key: key)
        let lines = try UsageGzip.expand(XCTUnwrap(updated).body).split(separator: 10)
        XCTAssertEqual(try lines.compactMap { try JSONDecoder().decode(UsageEvent.self, from: Data($0)).term }, ["local", "winner-1", "winner-2", "winner-3"])
    }

    @MainActor func testOverlappingDaysAndMonthsKeepMaximumIdenticalEventCountForOwnAndPeer() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let at = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-12T12:00:00Z"))
        let now = at.addingTimeInterval(30 * 86400)
        let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
        let day = MangaStatisticsTracker.dateKey(for: at), month = String(day.prefix(7))
        var a = try JSONEncoder().encode(event(.lookup, date: at, term: "a")); a.append(10)
        var b = try JSONEncoder().encode(event(.lookup, date: at, term: "b")); b.append(10)
        for device in ["ios", "peer"] {
            for (period, body) in [(day, a + a + b), (month, a + b + b)] {
                let key = BookSyncStatistics.usageKey(device: device, period: period)
                _ = try await kv.put(key: key, contentType: "application/gzip", body: UsageGzip.compress(body))
            }
        }
        for _ in 0..<2 {
            let errors = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            XCTAssertTrue(errors.isEmpty)
            for folder in [directory, directory.appendingPathComponent("devices/peer")] {
                let data = try Data(contentsOf: folder.appendingPathComponent(day + ".ndjson"))
                XCTAssertEqual(data, a + a + b + b)
            }
        }
        let monthKey = BookSyncStatistics.usageKey(device: "ios", period: month)
        let uploaded = try await kv.get(key: monthKey)
        XCTAssertEqual(try UsageGzip.expand(XCTUnwrap(uploaded).body), a + a + b + b)
    }

    @MainActor func testLaterPeerDayAndCompactedMonthKeepEachOthersEvents() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let at = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-12T12:00:00Z"))
        let now = at.addingTimeInterval(30 * 86400)
        let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
        for (i, period) in ["2026-09", "2026-09-12", "2026-09"].enumerated() {
            let key = BookSyncStatistics.usageKey(device: "peer", period: period)
            var line = try JSONEncoder().encode(event(.lookup, date: at.addingTimeInterval(Double(i)), term: "event-\(i)")); line.append(10)
            _ = try await kv.put(key: key, contentType: "application/gzip", body: UsageGzip.compress(line))
            let errors = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            XCTAssertTrue(errors.isEmpty)
        }
        let snapshot = await log.read(now: now)
        XCTAssertEqual(snapshot.events.compactMap(\.term), ["event-0", "event-1", "event-2"])
    }
    @MainActor func testInterruptedAccountSwitchCannotReusePeerDaysAfterRestartOrDisconnect() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let log = UsageLog(directory: directory), lane = HttpUsageLane(log: log), now = Date()
        let a = UsageMemoryKV(), b = UsageMemoryKV(), session = UsageClock(now)
        log.append(event(.lookup, date: now, term: "local"))
        _ = await lane.run(transport: a, listing: [:], deviceID: "ios", scope: "a", flush: true, retryFailed: true)
        for name in ["first", "second"] {
            var peer = try JSONEncoder().encode(event(.lookup, date: now, term: name)); peer.append(10)
            let key = BookSyncStatistics.usageKey(device: name, period: MangaStatisticsTracker.dateKey(for: now))
            _ = try await b.put(key: key, contentType: "application/gzip", body: UsageGzip.compress(peer))
        }
        // The first B day is already on disk when the second request is interrupted.
        await b.onRead(2) { @MainActor in session.now = now.addingTimeInterval(1) }
        _ = await lane.run(transport: b, listing: await b.metadata(), deviceID: "ios", scope: "b",
                           flush: true, retryFailed: true, stillCurrent: { session.now == now })
        let interrupted = await log.read()
        XCTAssertEqual(interrupted.events.compactMap(\.term).sorted(), ["first", "local"])
        // A Statistics read may precede cleanup and the next network pass.
        let cold = UsageLog(directory: directory)
        for scope in ["", "a", "b", "a"] {
            let visible = await cold.read(peerScope: scope)
            XCTAssertEqual(visible.events.compactMap(\.term).sorted(), scope == "b" ? ["first", "local"] : ["local"])
        }
        let restarted = HttpUsageLane(log: log)
        _ = await restarted.run(transport: a, listing: [:], deviceID: "ios", scope: "a", flush: true, retryFailed: true)
        let restored = await log.read()
        XCTAssertEqual(restored.events.map(\.term), ["local"])
        _ = await restarted.run(transport: b, listing: await b.metadata(), deviceID: "ios", scope: "b", flush: true, retryFailed: true)
        let connected = await log.read(peerScope: "b")
        XCTAssertEqual(connected.events.compactMap(\.term).sorted(), ["first", "local", "second"])
        let previous = await log.read(peerScope: "a")
        XCTAssertEqual(previous.events.compactMap(\.term), ["local"])
        restarted.disconnect()
        let disconnected = await log.read()
        XCTAssertEqual(disconnected.events.map(\.term), ["local"])
        for path in ["devices", ".http_sync_usage_lane.json"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(path).path))
        }
    }

    @MainActor func testUsageAccountSwitchDropsOnlyOtherDevicesAndKeepsLocalReading() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let log = UsageLog(directory: directory), lane = HttpUsageLane(log: log), kv = UsageMemoryKV(), now = Date()
        log.append(event(.lookup, date: now, term: "local"))
        var peer = try JSONEncoder().encode(event(.lookup, date: now, term: "remote")); peer.append(10)
        let day = MangaStatisticsTracker.dateKey(for: now), key = HttpUsageLane.prefix + "android/" + day + HttpUsageLane.suffix
        _ = try await kv.put(key: key, contentType: "application/gzip", body: UsageGzip.compress(peer))
        _ = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "account-a", flush: true, retryFailed: true)
        let before = await log.read(); XCTAssertEqual(before.events.count, 2)
        _ = await lane.run(transport: kv, listing: [:], deviceID: "ios", scope: "account-b", flush: true, retryFailed: true)
        let events = await log.read()
        XCTAssertEqual(events.events.map(\.term), ["local"])
    }
    @MainActor func testBadGzipAndFailedOwnReadCannotOverwriteServerOrRemoveDays() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let log = UsageLog(directory: directory), lane = HttpUsageLane(log: log), kv = UsageMemoryKV()
        let day = MangaStatisticsTracker.dateKey(for: .now), key = HttpUsageLane.prefix + "ios/" + day + HttpUsageLane.suffix
        log.append(event(.lookup, date: .now, term: "local"))
        let bad = Data("broken gzip".utf8)
        _ = try await kv.put(key: key, contentType: "application/gzip", body: bad)
        let metadata = HttpSyncKvKeyMeta(key: key, lastModified: "2026-10-04T00:00:00Z", size: bad.count)
        let errors = await lane.run(transport: kv, listing: [key: metadata], deviceID: "ios", scope: "account-a", flush: true, retryFailed: true)
        XCTAssertFalse(errors.isEmpty)
        let server = try await kv.get(key: key); XCTAssertEqual(server?.body, bad)
        let deleted = await kv.deleted; XCTAssertTrue(deleted.isEmpty)
    }
    func testGzipIsDeterministicAndRejectsCorruptionTruncationAndExpansionBombs() throws {
        let raw = Data("日本語\n".utf8), compressed = try UsageGzip.compress(raw)
        XCTAssertEqual(compressed, try UsageGzip.compress(raw))
        XCTAssertEqual(try UsageGzip.expand(compressed), raw)
        XCTAssertThrowsError(try UsageGzip.expand(Data(compressed.dropLast())))
        var bad = compressed; bad[bad.count - 5] ^= 1
        XCTAssertThrowsError(try UsageGzip.expand(bad))
        XCTAssertThrowsError(try UsageGzip.expand(compressed, maxBytes: 2))
        XCTAssertEqual(try UsageGzip.expand(compressed, maxBytes: raw.count), raw)
    }

    @MainActor func testEarlierOwnServerMonthIsRepairedBeforeConfirmingCompaction() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let calendar = StatisticsZone.calendar(zone: TimeZone(secondsFromGMT: 0)!)
        let now = ReadingDay.parse("2026-10-12", calendar: calendar)!
        let log = UsageLog(directory: directory), lane = HttpUsageLane(log: log, now: { now }), kv = UsageMemoryKV()
        let at = ReadingDay.parse("2026-09-29", calendar: calendar)!.addingTimeInterval(3600)
        let first = event(.lookup, date: at, term: "A"), second = event(.lookup, date: at.addingTimeInterval(60), term: "B")
        log.append(first); log.append(second)
        var errors = await lane.run(transport: kv, listing: [:], deviceID: "ios", scope: "a", flush: true, retryFailed: true)
        XCTAssertTrue(errors.isEmpty)
        let key = HttpUsageLane.prefix + "ios/2026-09" + HttpUsageLane.suffix
        let original = try await kv.get(key: key)!
        var older = Data(try UsageGzip.expand(original.body).split(separator: 10).first!); older.append(10)
        _ = try await kv.put(key: key, contentType: "application/gzip", body: UsageGzip.compress(older))
        errors = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
        XCTAssertTrue(errors.isEmpty)
        let restored = try await kv.get(key: key)!
        XCTAssertEqual(try UsageGzip.expand(restored.body).split(separator: 10).count, 2)
    }
    @MainActor func testCorruptPastOwnDayDoesNotBlockIndependentTodayUpload() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(), log = UsageLog(directory: directory), lane = HttpUsageLane(log: log), kv = UsageMemoryKV()
        let calendar = Calendar.current, old = calendar.date(byAdding: .day, value: -1, to: now)!
        log.append(event(.lookup, date: now, term: "today"))
        let badKey = HttpUsageLane.prefix + "ios/" + MangaStatisticsTracker.dateKey(for: old) + HttpUsageLane.suffix
        _ = try await kv.put(key: badKey, contentType: "application/gzip", body: Data("bad gzip".utf8))
        let errors = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
        XCTAssertFalse(errors.isEmpty)
        let todayKey = HttpUsageLane.prefix + "ios/" + MangaStatisticsTracker.dateKey(for: now) + HttpUsageLane.suffix
        let today = try await kv.get(key: todayKey)
        XCTAssertNotNil(today)
    }
    @MainActor func testOwnServerLogRestoresMissingLocalDayEvenWithCachedETag() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(), log = UsageLog(directory: directory), lane = HttpUsageLane(log: log), kv = UsageMemoryKV()
        log.append(event(.lookup, date: now, term: "restored"))
        _ = await lane.run(transport: kv, listing: [:], deviceID: "ios", scope: "a", flush: true, retryFailed: true)
        let file = directory.appendingPathComponent(MangaStatisticsTracker.dateKey(for: now) + ".ndjson")
        try FileManager.default.removeItem(at: file)
        let errors = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
        XCTAssertTrue(errors.isEmpty)
        let restored = await log.read()
        XCTAssertEqual(restored.events.map(\.term), ["restored"])
    }

    private func line(_ term: String, _ date: Date) throws -> Data {
        var data = try JSONEncoder().encode(event(.lookup, date: date, term: term)); data.append(10)
        return data
    }
    /// One log per day of another device, as a new phone finds them.
    private func peerDays(_ count: Int, before now: Date, on kv: UsageMemoryKV) async throws {
        for index in 1...count {
            let date = now.addingTimeInterval(Double(-index) * 86400)
            let key = BookSyncStatistics.usageKey(device: "peer", period: MangaStatisticsTracker.dateKey(for: date))
            _ = try await kv.put(key: key, contentType: "application/gzip", body: UsageGzip.compress(line("peer-\(index)", date)))
        }
    }

    @MainActor func testAStoppedOrKilledFirstPassContinuesWithTheLogsItHasNotRead() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-12T12:00:00Z"))
        for killed in [false, true] {
            let first = try directory(), copy = try directory().appendingPathComponent("log")
            defer { for dir in [first, copy.deletingLastPathComponent()] { try? FileManager.default.removeItem(at: dir) } }
            let kv = UsageMemoryKV()
            try await peerDays(45, before: now, on: kv)
            let listing = await kv.metadata()
            // A killed app leaves its files as they are at that moment. A stopped pass still ends itself.
            await kv.onRead(killed ? 41 : 31) {
                if killed { try? FileManager.default.copyItem(at: first, to: copy) }
                else { withUnsafeCurrentTask { $0?.cancel() } }
            }
            let lane = HttpUsageLane(log: UsageLog(directory: first), now: { now })
            await Task { _ = await lane.run(transport: kv, listing: listing, deviceID: "ios", scope: "a", flush: true, retryFailed: true) }.value
            let before = await kv.reads.count
            XCTAssertEqual(before, killed ? 45 : 31)

            let log = UsageLog(directory: killed ? copy : first), relaunched = HttpUsageLane(log: log, now: { now })
            let errors = await relaunched.run(transport: kv, listing: listing, deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            XCTAssertEqual(errors, [])
            let after = await kv.reads.count, snapshot = await log.read(now: now)
            XCTAssertEqual(after - before, killed ? 5 : 15, "logs that were already stored are not downloaded again")
            XCTAssertEqual(Set(snapshot.events.compactMap(\.term)).count, 45)
        }
    }

    @MainActor func testAFullSyncLeavesUsageForTheEndAndStopsARunningPollEarly() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-12T12:00:00Z"))
        let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
        let fullSync = HttpSyncWriteTrackingTransport(base: kv)
        try await peerDays(45, before: now, on: kv)
        log.append(event(.lookup, date: now, term: "local"))
        func run(_ transport: any HttpSyncKvTransport) async -> Int {
            let before = await kv.reads.count
            let errors = await lane.run(transport: transport, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            XCTAssertEqual(errors, [])
            return await kv.reads.count - before
        }
        // The sync starts while a poll is still reading and holds the lane that sync waits for.
        await kv.onRead(10) { await lane.beginFullSync(fullSync) }
        let today = BookSyncStatistics.usageKey(device: "ios", period: MangaStatisticsTracker.dateKey(for: now))
        var reads = await run(kv)
        XCTAssertLessThanOrEqual(reads, 11, "the poll stops at the next log")
        let writes = await kv.writes
        XCTAssertEqual(writes.last, today, "this device's reading is still uploaded")
        reads = await run(fullSync)
        XCTAssertEqual(reads, 0, "the sync itself reads no logs before its books")
        reads = await run(kv)
        XCTAssertEqual(reads, 5, "polls continue slowly during a long sync")
        lane.endFullSync(fullSync)
        _ = await run(fullSync)
        let snapshot = await log.read(now: now)
        XCTAssertEqual(Set(snapshot.events.compactMap(\.term)).count, 46, "the pass after the books reads everything that is left")
        reads = await run(kv)
        XCTAssertEqual(reads, 0)
    }

    @MainActor func testAPollThatOutlivesAFullSyncKeepsItsLimitForTheExchangeBehindIt() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-12T12:00:00Z"))
        let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
        let fullSync = HttpSyncWriteTrackingTransport(base: kv)
        try await peerDays(45, before: now, on: kv)
        let listing = await kv.metadata()
        @MainActor func readsAfterPass(_ transport: any HttpSyncKvTransport) async -> Int {
            let errors = await lane.run(transport: transport, listing: listing, deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            XCTAssertEqual(errors, [])
            return await kv.reads.count
        }
        let third = expectation(description: "the poll reads its third log"), (gate, open) = AsyncStream<Void>.makeStream()
        await kv.onRead(3) { third.fulfill(); for await _ in gate { break } }
        lane.beginFullSync(fullSync)
        let poll = Task { await readsAfterPass(kv) }
        await fulfillment(of: [third], timeout: 5)
        // The sync is over. Two exchanges wait for the poll, and the first is cancelled.
        lane.endFullSync(fullSync)
        let cancelled = Task { await readsAfterPass(fullSync) }
        for _ in 0..<5 { await Task.yield() }
        let exchange = Task { await readsAfterPass(fullSync) }
        for _ in 0..<5 { await Task.yield() }
        cancelled.cancel()
        open.yield()
        let stopped = await cancelled.value
        XCTAssertLessThan(stopped, 20, "a cancelled exchange does not wait for every log of the poll")
        _ = await poll.value
        let reads = await exchange.value, snapshot = await log.read(now: now)
        XCTAssertEqual(reads, 45, "the exchange after the sync reads the rest, each log once")
        XCTAssertEqual(Set(snapshot.events.compactMap(\.term)).count, 45)
    }

    @MainActor func testALostConnectionEndsThePassButOneBadLogDoesNot() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-12T12:00:00Z"))
        for error in [URLError(.notConnectedToInternet), HttpSyncError("Server error", statusCode: 500)] as [any Error] {
            let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
            let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
            try await peerDays(30, before: now, on: kv)
            let first = BookSyncStatistics.usageKey(device: "aaa", period: "2026-09-01"), lost = error is URLError
            _ = try await kv.put(key: first, contentType: "application/gzip", body: UsageGzip.compress(line("first", now)))
            _ = try await kv.put(key: BookSyncStatistics.usageKey(device: "aab", period: "2026-09-01"), contentType: "application/gzip", body: Data("bad gzip".utf8))
            log.append(event(.lookup, date: now, term: "local"))
            let listing = await kv.metadata(), written = await kv.writes.count
            await kv.failRead(of: first, with: error)
            var errors = await lane.run(transport: kv, listing: listing, deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            let reads = await kv.reads.count, writes = await kv.writes.count
            XCTAssertEqual(errors.count, lost ? 1 : 2)
            XCTAssertGreaterThanOrEqual(reads, lost ? 1 : 32)
            if lost { XCTAssertEqual(reads, 1, "every other request would wait for its own timeout") }
            XCTAssertEqual(writes - written, lost ? 0 : 1)

            // With the connection back, the next pass reads and sends everything that is left.
            errors = await lane.run(transport: kv, listing: listing, deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            XCTAssertEqual(errors.count, 1, "only the damaged log")
            let snapshot = await log.read(now: now), sent = await kv.writes.count
            XCTAssertEqual(Set(snapshot.events.compactMap(\.term)).count, 32)
            XCTAssertEqual(sent - written, 1)
        }
    }

    @MainActor func testActivityUploadsStopAfterAWrappedNetworkFailureButRetryAfterStorageIsFreed() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-12T12:00:00Z"))
        for status in [nil, 507] as [Int?] {
            let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
            let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
            log.append(event(.lookup, date: now.addingTimeInterval(-86400), term: "yesterday"))
            log.append(event(.lookup, date: now, term: "today"))
            await kv.failWrites(status: status)
            let errors = await lane.run(transport: kv, listing: [:], deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            XCTAssertEqual(errors.count, 1)
            let writes = await kv.writes
            XCTAssertEqual(writes.count, status == nil ? 0 : 1, "a 507 can still leave room for a smaller log")
            let retry = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            XCTAssertEqual(retry, [])
            let listing = await kv.metadata()
            XCTAssertEqual(listing.count, 2)
        }
    }

    /// Both histories need the same requests and file checks, so only the lookup of the retained
    /// days in their months can make this device's own history cost more.
    @MainActor func testOwnRetainedDaysCostNoMoreMainThreadTimeThanAnotherDevices() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-12T12:00:00Z"))
        func idleCost(_ device: String) async throws -> UInt64 {
            let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
            let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
            var months: [String: Data] = [:]
            for index in 30..<730 {
                let date = now.addingTimeInterval(Double(-index) * 86400), day = MangaStatisticsTracker.dateKey(for: date)
                let data = try line("word", date)
                months[String(day.prefix(7)), default: Data()].append(data)
                _ = try await kv.put(key: BookSyncStatistics.usageKey(device: device, period: day), contentType: "application/gzip", body: UsageGzip.compress(data))
            }
            for (month, data) in months {
                _ = try await kv.put(key: BookSyncStatistics.usageKey(device: device, period: month), contentType: "application/gzip", body: UsageGzip.compress(data))
            }
            let listing = await kv.metadata()
            func pass() async -> UInt64 {
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                let errors = await lane.run(transport: kv, listing: listing, deviceID: "ios", scope: "a", flush: true, retryFailed: true)
                XCTAssertEqual(errors, [])
                return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
            }
            _ = await pass(); _ = await pass()
            let requests = await kv.requests
            var best = UInt64.max
            for _ in 0..<7 { best = min(best, await pass()) }
            let after = await kv.requests
            XCTAssertEqual(requests, after, "a settled history transfers nothing")
            return best
        }
        let own = try await idleCost("ios"), other = try await idleCost("peer")
        print("usage pass over 700 retained days: own \(own / 1000) µs, another device's \(other / 1000) µs on the main thread")
        XCTAssertLessThan(Double(own), Double(other) * 2.5)
    }

    @MainActor func testReadingDoesNotDownloadTodaysOwnLogAgain() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-12T12:00:00Z")), clock = UsageClock(start)
        let log = UsageLog(directory: directory), kv = UsageMemoryKV()
        let key = BookSyncStatistics.usageKey(device: "ios", period: MangaStatisticsTracker.dateKey(for: start))
        var lane = HttpUsageLane(log: log, now: { clock.now })
        func pass(flush: Bool = false) async -> [String] {
            await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: flush, retryFailed: false)
        }
        log.append(event(.lookup, date: start, term: "0"))
        var errors = await pass(flush: true)
        var reads = await kv.reads.count
        for index in 1...3 {
            clock.now += 30
            log.append(event(.lookup, date: clock.now, term: "\(index)"))
            errors += await pass()
        }
        var after = await kv.reads.count
        XCTAssertEqual(after, reads, "a log that only grew still holds its server copy")
        clock.now += 60
        errors += await pass()
        let server = try await kv.get(key: key)
        XCTAssertEqual(try UsageGzip.expand(XCTUnwrap(server).body).split(separator: 10).count, 4, "the growth is uploaded")

        // Another launch cannot know that, so it reads the copy once and then trusts its own file again.
        log.append(event(.lookup, date: clock.now, term: "4"))
        errors += await pass(flush: true)
        log.append(event(.lookup, date: clock.now, term: "5"))
        lane = HttpUsageLane(log: log, now: { clock.now })
        await kv.failWrites()
        reads = await kv.reads.count
        errors += await pass().filter { !$0.contains("offline") }
        clock.now += 600
        await kv.failWrites()
        errors += await pass().filter { !$0.contains("offline") }
        after = await kv.reads.count
        XCTAssertEqual(after, reads + 1, "an upload that keeps failing does not download the log each time")

        // A copy that another installation changed is still merged before it is replaced.
        clock.now += 600
        _ = try await kv.put(key: key, contentType: "application/gzip", body: UsageGzip.compress(line("elsewhere", start)))
        errors += await pass()
        let merged = try await kv.get(key: key)
        let terms = try UsageGzip.expand(XCTUnwrap(merged).body).split(separator: 10).map { try JSONDecoder().decode(UsageEvent.self, from: Data($0)).term }
        XCTAssertEqual(terms, ["0", "1", "2", "3", "4", "5", "elsewhere"])
        XCTAssertEqual(errors, [])
    }

    @MainActor func testReadingAMonthAgainDoesNotCopyAnEventKeptUnderAnotherDay() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let at = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-12T12:00:00Z")), now = at.addingTimeInterval(30 * 86400)
        let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
        // Its own clock says the 12th, but the file it was saved in is another day's. It occurs twice.
        let misfiled = try line("misfiled", at), kept = directory.appendingPathComponent("2026-09-20.ndjson")
        try (misfiled + misfiled).write(to: kept)
        let key = BookSyncStatistics.usageKey(device: "ios", period: "2026-09")
        for pass in 0..<4 {
            if pass > 0 {
                // The same records from another encoder have a new ETag, so the month is read again.
                let current = try await kv.get(key: key)
                var body = try XCTUnwrap(current).body
                body[9] ^= 1
                _ = try await kv.put(key: key, contentType: "application/gzip", body: body)
            }
            let errors = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            XCTAssertEqual(errors, [])
            let files = try await log.ownFiles(), snapshot = await log.read(now: now)
            XCTAssertEqual(files.map(\.day), ["2026-09-20"])
            XCTAssertEqual(try Data(contentsOf: kept), misfiled + misfiled)
            XCTAssertEqual(snapshot.events.count, 2, "pass \(pass)")
        }
    }

    /// Older versions could file an event under a day that its own clock does not give. The server
    /// keeps that day next to its month, and both hold the event.
    @MainActor func testAnEventKeptUnderAnotherDayIsCountedOnceAcrossItsDayAndMonth() async throws {
        let at = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-12T12:00:00Z")), now = at.addingTimeInterval(30 * 86400)
        // It really occurred twice in the same millisecond, and the month knows one more event.
        let misfiled = try line("misfiled", at), later = try line("later", at.addingTimeInterval(1))
        for device in ["ios", "peer"] {
            let day = BookSyncStatistics.usageKey(device: device, period: "2026-09-20"), month = BookSyncStatistics.usageKey(device: device, period: "2026-09")
            for scenario in ["both at once", "the month later", "the day later", "a failed day"] {
                let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
                let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
                func pass() async -> [String] {
                    await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
                }
                if scenario == "the day later" {
                    _ = try await kv.put(key: month, contentType: "application/gzip", body: UsageGzip.compress(misfiled + misfiled + later))
                    let errors = await pass()
                    XCTAssertEqual(errors, [])
                }
                _ = try await kv.put(key: day, contentType: "application/gzip", body: UsageGzip.compress(misfiled + misfiled))
                if scenario == "the month later" {
                    // This device would compact its own day itself, so its month is on the server first.
                    if device == "ios" { continue }
                    let errors = await pass()
                    XCTAssertEqual(errors, [])
                }
                _ = try await kv.put(key: month, contentType: "application/gzip", body: UsageGzip.compress(misfiled + misfiled + later))
                if scenario == "a failed day" {
                    await kv.failRead(of: day, with: HttpSyncError("Server error", statusCode: 500))
                    let errors = await pass(), reads = await kv.reads
                    XCTAssertEqual(errors.count, 1)
                    XCTAssertEqual(reads, [day], "the month waits for the day it is matched with")
                }
                let errors = await pass()
                XCTAssertEqual(errors, [], "\(device), \(scenario)")
                let before = await kv.requests
                let again = await pass(), after = await kv.requests
                XCTAssertEqual(again, [])
                XCTAssertEqual(before, after, "an unchanged history transfers nothing")
                let snapshot = await log.read(now: now)
                XCTAssertEqual(snapshot.events.compactMap(\.term), ["misfiled", "misfiled", "later"], "\(device), \(scenario)")
                let server = try await kv.get(key: month)
                XCTAssertEqual(try UsageGzip.expand(XCTUnwrap(server).body).split(separator: 10).count, 3, "\(device), \(scenario)")
            }
        }
    }

    @MainActor func testAMonthDoesNotWaitForADamagedDay() async throws {
        let at = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-12T12:00:00Z")), now = at.addingTimeInterval(30 * 86400)
        for device in ["ios", "peer"] {
            let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
            let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
            _ = try await kv.put(key: BookSyncStatistics.usageKey(device: device, period: "2026-09-11"), contentType: "application/gzip", body: Data("bad gzip".utf8))
            _ = try await kv.put(key: BookSyncStatistics.usageKey(device: device, period: "2026-09"), contentType: "application/gzip", body: UsageGzip.compress(line("kept", at)))
            let errors = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
            XCTAssertEqual(errors.count, 1)
            let snapshot = await log.read(now: now)
            XCTAssertEqual(snapshot.events.compactMap(\.term), ["kept"], device)
        }
    }

    @MainActor func testEmptyDaysDoNotHideTheFirstRecordedDay() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let first = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-20T12:00:00Z")), now = first.addingTimeInterval(200 * 86400)
        let log = UsageLog(directory: directory)
        var days: [String: Data] = ["2026-01-20": try line("first", first)]
        for month in ["2025-10", "2025-11", "2025-12"] { days[month + "-01"] = Data() }
        try await log.store(days: days, device: "peer", mergeOwn: false)
        let snapshot = await log.read(now: now)
        XCTAssertEqual(snapshot.firstDayKey, "2026-01-20")
    }

    @MainActor func testALineCutInsideACharacterLosesOnlyThatLine() async throws {
        let at = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-12T12:00:00Z")), now = at.addingTimeInterval(30 * 86400)
        let day = MangaStatisticsTracker.dateKey(for: at)
        let whole = try line("猫", at.addingTimeInterval(1))
        let character = try XCTUnwrap(whole.range(of: Data("猫".utf8)))
        let cut = whole[..<(character.lowerBound + 2)] + Data([10])
        XCTAssertNil(String(data: cut, encoding: .utf8))
        let body = try line("before", at) + cut + line("after", at.addingTimeInterval(2))
        for device in ["ios", "peer"] {
            for period in [day, String(day.prefix(7))] {
                let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
                let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
                let key = BookSyncStatistics.usageKey(device: device, period: period)
                _ = try await kv.put(key: key, contentType: "application/gzip", body: UsageGzip.compress(body))
                let errors = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
                XCTAssertEqual(errors, [])
                let snapshot = await log.read(now: now)
                XCTAssertEqual(snapshot.events.map(\.term), ["before", "after"], key)
            }
        }
    }

    @MainActor func testAFailureOfADeletedLogIsForgottenButAnUnsentOneStaysVisible() async throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(), log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
        func pass() async {
            _ = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: false)
        }
        let key = BookSyncStatistics.usageKey(device: "peer", period: "2026-09-12")
        _ = try await kv.put(key: key, contentType: "application/gzip", body: Data("bad gzip".utf8))
        await pass()
        XCTAssertNotNil(lane.problem)
        await pass()
        XCTAssertNotNil(lane.problem, "the damaged log is still there")
        try await kv.delete(key: key)
        await pass()
        XCTAssertNil(lane.problem)

        log.append(event(.lookup, date: now, term: "unsent"))
        await kv.failWrites()
        await pass()
        await pass()
        XCTAssertNotNil(lane.problem, "reading that could not be sent has no key on the server yet")
    }

    @MainActor func testAnEmptyServerLogIsReadOnlyOnce() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-12T12:00:00Z"))
        for device in ["ios", "peer"] {
            for period in [MangaStatisticsTracker.dateKey(for: now), "2026-09-12", "2026-09"] {
                for body in [Data(), Data([10])] {
                    let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
                    let log = UsageLog(directory: directory), kv = UsageMemoryKV(), lane = HttpUsageLane(log: log, now: { now })
                    let key = BookSyncStatistics.usageKey(device: device, period: period)
                    _ = try await kv.put(key: key, contentType: "application/gzip", body: UsageGzip.compress(body))
                    func pass() async {
                        let errors = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
                        XCTAssertEqual(errors, [])
                    }
                    await pass()
                    let before = await kv.requests
                    await pass()
                    await pass()
                    let after = await kv.requests
                    XCTAssertEqual(before, after, "\(key) with \(body.count) bytes")
                }
            }
        }
    }

    @MainActor func testAnEmptyDayDoesNotMakeTwoInstallationsReplaceEachOthersMonth() async throws {
        // A phone and its restored backup can share one device ID. Each keeps its own line order,
        // so their months have different bytes even when they hold the same records.
        let clock = UsageClock(try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-12T12:00:00Z")))
        let kv = UsageMemoryKV()
        let empty = BookSyncStatistics.usageKey(device: "ios", period: "2026-09-12")
        _ = try await kv.put(key: empty, contentType: "application/gzip", body: UsageGzip.compress(Data()))
        var logs: [UsageLog] = [], lanes: [HttpUsageLane] = []
        for hour in [10, 11] {
            let directory = try directory(); addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let log = UsageLog(directory: directory)
            let at = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-20T\(hour):00:00Z"))
            log.append(UsageEvent(at: Int64(at.timeIntervalSince1970 * 1000), utcOffset: "+00:00", type: .lookup, term: "\(hour)"))
            logs.append(log); lanes.append(HttpUsageLane(log: log, now: { clock.now }))
        }
        func round() async {
            clock.now += 200
            for lane in lanes {
                let errors = await lane.run(transport: kv, listing: await kv.metadata(), deviceID: "ios", scope: "a", flush: true, retryFailed: true)
                XCTAssertEqual(errors, [])
            }
        }
        for _ in 0..<3 { await round() }
        let before = await kv.requests
        for _ in 0..<3 { await round() }
        let after = await kv.requests
        XCTAssertEqual(before, after)
        for log in logs {
            let terms = await log.read(now: clock.now).events.compactMap(\.term)
            XCTAssertEqual(terms, ["10", "11"])
        }
    }
}

@MainActor private final class UsageClock {
    var now: Date
    init(_ now: Date) { self.now = now }
}

private actor UsageMemoryKV: HttpSyncKvTransport {
    private var data: [String: Data] = [:]
    var requests = 0
    var reads: [String] = []
    var writes: [String] = []
    var deleted: [String] = []
    var attempts: [String?] = []
    private var winners: [Data] = []
    func race(with bodies: [Data]) { winners = bodies }
    private var failedRead: (key: String, error: any Error)?
    func failRead(of key: String, with error: any Error = URLError(.timedOut)) { failedRead = (key, error) }
    private var readHook: (number: Int, action: @Sendable () async -> Void)?
    /// Runs inside the pass's own request, before that read returns.
    func onRead(_ number: Int, _ action: @escaping @Sendable () async -> Void) { readHook = (number, action) }
    private var failedWrite: HttpSyncError?
    func failWrites(status: Int? = nil) { failedWrite = HttpSyncError(status == 507 ? "Storage full" : "offline", statusCode: status) }
    func metadata() -> [String: HttpSyncKvKeyMeta] {
        data.reduce(into: [:]) { result, value in result[value.key] = meta(value.key) }
    }
    private func meta(_ key: String) -> HttpSyncKvKeyMeta? {
        data[key].map { HttpSyncKvKeyMeta(key: key, lastModified: "2026-10-04T00:00:00Z", etag: "sha256:" + SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined(), size: $0.count) }
    }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse {
        requests += 1; writes.append(key); data[key] = body; return meta(key)!
    }
    func put(key: String, contentType: String, body: Data, condition: HttpSyncKvWriteCondition) async throws -> HttpSyncKvWriteResponse {
        requests += 1
        if let failedWrite { self.failedWrite = nil; throw failedWrite }
        attempts.append(condition.etag)
        if !winners.isEmpty { data[key] = winners.removeFirst() }
        guard meta(key)?.etag == condition.etag else { throw HttpSyncError("Changed", statusCode: 412) }
        writes.append(key); data[key] = body; return meta(key)!
    }
    func get(key: String) async throws -> HttpSyncKvFetched? {
        requests += 1; reads.append(key)
        if let hook = readHook, hook.number == reads.count { readHook = nil; await hook.action() }
        if let failure = failedRead, failure.key == key { failedRead = nil; throw failure.error }
        return data[key].map { HttpSyncKvFetched(body: $0, contentType: "application/gzip", lastModified: "2026-10-04T00:00:00Z", etag: meta(key)!.etag!) }
    }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse { try await put(key: key, contentType: contentType, body: Data(contentsOf: fileURL)) }
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? { nil }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList { HttpSyncKvList(keys: Array(metadata().values)) }
    func delete(key: String) async throws { requests += 1; deleted.append(key); data.removeValue(forKey: key) }
}
