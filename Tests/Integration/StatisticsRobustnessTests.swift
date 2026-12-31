import XCTest
import CloudKit
import CryptoKit
import SwiftUI
@testable import Sui_Manga

nonisolated final class StatisticsRobustnessTests: XCTestCase {
    private func row(_ seconds: Int, device: String = "ios", samples: [Int: Int] = [:]) -> Statistics {
        var value = Statistics.empty(title: "Fixture", day: "2026-10-01", device: ReadingDevice(id: device, name: device))
        value.readingTime = Double(seconds); value.charactersRead = seconds; value.lastStatisticModified = seconds
        value.mangaPageSeconds = samples
        return value
    }
    /// Narrowing an iPad window leaves the reading grid inside its row. It is measured by what is
    /// drawn past the row's right edge, since the grid never took part in the row's own layout.
    @MainActor func testHeatmapShrinksWithItsRow() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene), container = UIViewController()
        defer { window.isHidden = true; previous?.makeKeyAndVisible() }
        let host = UIHostingController(rootView: ReadingHeatmap(days: []).background(.white).environment(\.colorScheme, .light))
        host.view.backgroundColor = .white
        container.view.backgroundColor = .white
        container.addChild(host)
        container.view.addSubview(host.view)
        host.didMove(toParent: container)
        window.rootViewController = container
        window.makeKeyAndVisible()

        /// The x position just past the last pixel that is not white.
        func drawnWidth() throws -> CGFloat {
            let bounds = CGRect(x: 0, y: 0, width: 760, height: 300), width = Int(bounds.width), height = Int(bounds.height)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
                container.view.drawHierarchy(in: container.view.bounds, afterScreenUpdates: true)
            }
            var pixels = [UInt8](repeating: 255, count: width * height)
            let context = try XCTUnwrap(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            context.draw(try XCTUnwrap(image.cgImage), in: bounds)
            let last = (0..<width).last { x in (0..<height).contains { pixels[$0 * width + x] < 250 } }
            return CGFloat((last ?? -1) + 1)
        }
        container.view.frame = CGRect(x: 0, y: 0, width: 760, height: 300)
        for (width, minimum) in [(700, 340), (290, 250), (240, 200), (700, 340)] as [(CGFloat, CGFloat)] {
            host.view.frame = CGRect(x: 0, y: 0, width: width, height: 260)
            try await Task.sleep(for: .milliseconds(400))
            let drawn = try drawnWidth()
            XCTAssertLessThanOrEqual(drawn, width, "the grid runs past a row \(width) points wide")
            XCTAssertGreaterThan(drawn, minimum, "the grid fills a row \(width) points wide")
        }
    }

    func testWeightedMedianKeepsExactWeightsBeyondTheIntegerTotalLimit() {
        XCTAssertEqual(row(1, samples: [30: .max, 60: .max]).medianPageSeconds, 45)
        XCTAssertEqual(row(1, samples: [10: .max, 20: .max, 30: .max]).medianPageSeconds, 20)
        XCTAssertEqual(row(1, samples: [10: .max, 20: .max - 1]).medianPageSeconds, 10)
        XCTAssertEqual(row(1, samples: [10: .max - 1, 20: .max]).medianPageSeconds, 20)
        XCTAssertEqual(row(1, samples: [10: 2, 20: 1, 30: 1]).medianPageSeconds, 15)
    }
    func testImportedTotalsAndFinishEstimatesStayWithinDurationsRange() throws {
        let cap = Duration.seconds(Int.max)
        XCTAssertEqual(StatisticsNumbers.safeDuration(.greatestFiniteMagnitude), cap)
        XCTAssertEqual(StatisticsNumbers.safeDuration(.infinity), cap)
        XCTAssertEqual(StatisticsNumbers.safeDuration(.nan), .zero)
        XCTAssertEqual(StatisticsNumbers.safeDuration(-1), .zero)
        XCTAssertEqual(StatisticsNumbers.safeDuration(1.5), .milliseconds(1500))
        var volume = row(1)
        volume.readingTime = Double(Int.max)
        let estimate = try XCTUnwrap(MangaStatisticsView.volumeProgress(volume, position: 1, pageCount: 101)?.remainingSeconds)
        XCTAssertEqual(StatisticsNumbers.safeDuration(estimate), cap)
        XCTAssertFalse(StatisticsNumbers.formattedDuration(estimate).isEmpty)
        XCTAssertFalse(StatisticsNumbers.formattedDuration(.greatestFiniteMagnitude).isEmpty)
    }

    @MainActor private func fixture() throws -> (URL, UserDefaults, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("statistics-robustness-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "StatisticsRobustness." + UUID().uuidString
        return (root, UserDefaults(suiteName: suite)!, suite)
    }
    @MainActor private func install(_ value: Statistics, in root: URL) throws -> URL {
        let folder = root.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try BookStorage.save(BookMetadata(title: "Fixture", cover: nil, folder: "fixture", lastAccess: .now, syncId: "fixture"), inside: folder, as: FileNames.metadata)
        try ReadingStatisticsStore.save([value], root: folder, scheduleSync: false)
        return folder
    }
    @MainActor func testReaderReloadsReplacedHistoryEvenWithMatchingSizeAndDate() throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let folder = try install(row(30), in: root)
        let file = folder.appendingPathComponent(FileNames.statistics)
        let before = try file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        XCTAssertEqual(ReadingStatisticsStore.reading(root: folder), [row(30)])
        try BookStorage.save([row(60)], inside: folder, as: FileNames.statistics)
        try FileManager.default.setAttributes([.modificationDate: try XCTUnwrap(before.contentModificationDate)], ofItemAtPath: file.path)
        XCTAssertEqual(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, before.fileSize)
        try ReadingStatisticsStore.save([row(40)], root: folder, scheduleSync: false)
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: folder), [row(60)])
        XCTAssertEqual(ReadingStatisticsStore.reading(root: folder), [row(60)])
    }

    @MainActor func testOwnReadingAndSettingsUploadsDoNotStartTheNextPollPass() async throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let clock = RobustnessClock(), kv = RobustnessKV()
        let folder = try install(row(30), in: root)
        let lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults, now: { clock.now })
        await lane.poll(transport: kv, listing: await kv.listing(), scope: "account-a")?.value
        try ReadingStatisticsStore.save([row(60)], root: folder, scheduleSync: false)
        StatisticsPreferencesStore.save(HttpStatisticsPreferences(streakMinimumMinutes: 20, dayResetHour: 3, updatedAt: 20), defaults: defaults)
        clock.now += 31
        let errors = await lane.run(transport: kv, listing: await kv.listing(), scope: "account-a")
        XCTAssertEqual(errors, [])
        let requests = await kv.requests
        let uploaded = await kv.listing()
        XCTAssertNil(lane.poll(transport: kv, listing: uploaded, scope: "account-a"), "our acknowledged uploads must not start another disk pass")
        let after = await kv.requests
        XCTAssertEqual(after, requests)
        clock.now += 60
        let retry = lane.poll(transport: kv, listing: await kv.listing(), scope: "account-a")
        XCTAssertNotNil(retry, "the periodic retry deadline must survive own-upload bookkeeping")
        await retry?.value
    }
    @MainActor func testUploadCannotReplaceAnotherScopesPollObservation() async throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let clock = RobustnessClock(), first = RobustnessKV(), second = RobustnessKV()
        let folder = try install(row(30), in: root)
        let lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults, now: { clock.now })
        await lane.poll(transport: first, listing: await first.listing(), scope: "account-a")?.value
        try ReadingStatisticsStore.save([row(60)], root: folder, scheduleSync: false)
        let errors = await lane.run(transport: second, listing: await second.listing(), scope: "account-b", flush: true)
        XCTAssertEqual(errors, [])
        let firstListing = await first.listing()
        XCTAssertNil(lane.poll(transport: first, listing: firstListing, scope: "account-a"))
    }
    @MainActor func testUploadCannotReplaceANewerObservationOfItsKey() async throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let clock = RobustnessClock(), kv = RobustnessKV()
        let folder = try install(row(30), in: root)
        let lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults, now: { clock.now })
        await lane.poll(transport: kv, listing: await kv.listing(), scope: "account-a")?.value
        try ReadingStatisticsStore.save([row(60)], root: folder, scheduleSync: false)
        let key = HttpStatisticsLane.prefix + "ios/2026-10.json"
        let newer = HttpStatisticsShard(deviceId: "ios", month: "2026-10", books: ["fixture": HttpStatisticsShardBook(title: "Fixture", reading: [row(90)])])
        let newerBody = try JSONEncoder().encode(newer)
        let queued = RobustnessPoll()
        await kv.afterNextPut(key) { @MainActor in
            _ = try? await kv.put(key: key, contentType: "application/json", body: newerBody)
            queued.task = lane.poll(transport: kv, listing: await kv.listing(), scope: "account-a")
        }
        clock.now += 31
        let errors = await lane.run(transport: kv, listing: await kv.listing(), scope: "account-a")
        XCTAssertEqual(errors, [])
        await queued.task?.value
        let latest = await kv.listing()
        XCTAssertNil(lane.poll(transport: kv, listing: latest, scope: "account-a"), "the older in-flight response must not replace the newer poll's key")
    }
    @MainActor func testUnchangedShardRepairsRemovedAndOlderLocalHistoryWithoutLegacyCopies() async throws {
        for removeFile in [true, false] {
            let (root, defaults, suite) = try fixture()
            defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
            let clock = RobustnessClock(), kv = RobustnessKV()
            let expected = row(90, device: "android", samples: [30: 3])
            let shard = HttpStatisticsShard(deviceId: "android", month: "2026-10", books: ["remote": HttpStatisticsShardBook(title: "Remote", contentType: "Mokuro", reading: [expected], mangaText: [MangaTextStatistic(dateKey: "2026-10-01", charactersRead: 900, lastModified: 90, deviceId: "android")])])
            let key = HttpStatisticsLane.prefix + "android/2026-10.json"
            _ = try await kv.put(key: key, contentType: "application/json", body: JSONEncoder().encode(shard))
            let lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults, now: { clock.now })
            var errors = await lane.run(transport: kv, listing: await kv.listing(), scope: "account-a")
            XCTAssertEqual(errors, [])
            for legacy in await kv.listing().keys where legacy.hasPrefix("books/") { try await kv.delete(key: legacy) }
            let kept = root.appendingPathComponent(StatisticsHistory.directoryName).appendingPathComponent("remote")
            if removeFile {
                try FileManager.default.removeItem(at: kept.appendingPathComponent(FileNames.statistics))
                try FileManager.default.removeItem(at: kept.appendingPathComponent(FileNames.mangaStatistics))
            } else {
                try BookStorage.save([row(30, device: "android")], inside: kept, as: FileNames.statistics)
                try BookStorage.save([MangaTextStatistic(dateKey: "2026-10-01", charactersRead: 300, lastModified: 30, deviceId: "android")], inside: kept, as: FileNames.mangaStatistics)
            }
            let before = await kv.gets[key, default: 0]
            clock.now += 10
            errors = await lane.run(transport: kv, listing: await kv.listing(), scope: "account-a")
            XCTAssertEqual(errors, [])
            XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: kept), [expected])
            XCTAssertEqual(try ReadingStatisticsStore.strictText(root: kept).first?.charactersRead, 900)
            let after = await kv.gets[key, default: 0]
            XCTAssertEqual(after, before + 1, "an unchanged ETag must be fetched again after the local cache regresses")
        }
    }
    @MainActor func testFailedRepairAfterRestoreCannotPublishOlderReadingOverTheServerMonth() async throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let kv = RobustnessKV(), folder = try install(row(90), in: root)
        let lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults)
        func sync() async -> [String] {
            await lane.run(transport: kv, listing: await kv.listing(), scope: "account-a", flush: true, retryFailed: true)
        }
        let first = await sync()
        XCTAssertEqual(first, [])
        let key = HttpStatisticsLane.prefix + "ios/2026-10.json"
        let saved = try await kv.get(key: key)
        XCTAssertNotNil(saved)
        for legacy in await kv.listing().keys where legacy.hasPrefix("books/") { try await kv.delete(key: legacy) }
        try BookStorage.save([row(30)], inside: folder, as: FileNames.statistics)
        await kv.failNextGet(key)
        let failed = await sync()
        XCTAssertFalse(failed.isEmpty)
        let after = try await kv.get(key: key)
        XCTAssertEqual(after?.body, saved?.body, "a cached ETag is not proof that the restored rows are complete")
        let retried = await sync()
        XCTAssertEqual(retried, [])
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: folder).first?.readingTime, 90)
    }

    @MainActor func testAdvancingLocalReadingDoesNotRefetchItsUnchangedShard() async throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let clock = RobustnessClock(), kv = RobustnessKV()
        let folder = try install(row(30), in: root)
        let lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults, now: { clock.now })
        _ = await lane.run(transport: kv, listing: await kv.listing(), scope: "account-a")
        let key = HttpStatisticsLane.prefix + "ios/2026-10.json", before = await kv.gets[key, default: 0]
        try ReadingStatisticsStore.save([row(60)], root: folder, scheduleSync: false)
        clock.now += 10
        let errors = await lane.run(transport: kv, listing: await kv.listing(), scope: "account-a")
        XCTAssertEqual(errors, [])
        let after = await kv.gets[key, default: 0]
        XCTAssertEqual(after, before)
    }

    @MainActor func testAccountChangeDuringShardGetCannotApplyUploadOrAcknowledgeOldRows() async throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let kv = RobustnessKV(), operation = RobustnessOperation()
        let folder = try install(row(30), in: root), original = try Data(contentsOf: folder.appendingPathComponent(FileNames.statistics))
        let key = HttpStatisticsLane.prefix + "android/2026-10.json"
        let shard = HttpStatisticsShard(deviceId: "android", month: "2026-10", books: ["fixture": HttpStatisticsShardBook(title: "Fixture", reading: [row(90, device: "android")])])
        _ = try await kv.put(key: key, contentType: "application/json", body: JSONEncoder().encode(shard))
        let lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults)
        lane.problem = "Existing account status"
        await kv.afterNextGet(key) { @MainActor in operation.current = false }
        let listing = await kv.listing(), beforePuts = await kv.puts
        let errors = await lane.run(transport: kv, listing: listing, scope: "account-a", flush: true, stillCurrent: { operation.current })
        XCTAssertEqual(errors, [])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(FileNames.statistics)), original)
        let afterPuts = await kv.puts
        XCTAssertEqual(afterPuts, beforePuts)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".http_sync_statistics_lane.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".http_sync_statistics_cache").path))
        XCTAssertEqual(lane.problem, "Existing account status")
        XCTAssertNil(lane.lastChecked)
    }

    @MainActor func testAStalePollDoesNotSuppressTheNextCurrentPollInTheSameScope() async throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let kv = RobustnessKV(), operation = RobustnessOperation()
        _ = try install(row(30), in: root)
        let key = HttpStatisticsLane.prefix + "android/2026-10.json"
        let shard = HttpStatisticsShard(deviceId: "android", month: "2026-10", books: ["fixture": HttpStatisticsShardBook(title: "Fixture", reading: [row(90, device: "android")])])
        _ = try await kv.put(key: key, contentType: "application/json", body: JSONEncoder().encode(shard))
        let lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults)
        await kv.afterNextGet(key) { @MainActor in operation.current = false }
        await lane.poll(transport: kv, listing: await kv.listing(), scope: "account-a", stillCurrent: { operation.current })?.value
        operation.current = true
        let retry = lane.poll(transport: kv, listing: await kv.listing(), scope: "account-a", stillCurrent: { operation.current })
        XCTAssertNotNil(retry)
        await retry?.value
    }

    @MainActor func testAccountChangeDuringLegacyGetCannotApplyOrUploadOldRows() async throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let kv = RobustnessKV(), operation = RobustnessOperation()
        let folder = try install(row(30), in: root), original = try Data(contentsOf: folder.appendingPathComponent(FileNames.statistics))
        let key = "books/fixture/statistics"
        _ = try await kv.put(key: key, contentType: "application/json", body: JSONEncoder().encode(ReadingStatisticsBlob(syncId: "fixture", entries: [row(90, device: "android")])))
        await kv.afterNextGet(key) { @MainActor in operation.current = false }
        let lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults)
        let before = await kv.puts
        let errors = await lane.run(transport: kv, listing: await kv.listing(), scope: "account-a", flush: true, stillCurrent: { operation.current })
        XCTAssertEqual(errors, [])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(FileNames.statistics)), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(HttpReadingStatisticsSync.stateFile).path))
        let after = await kv.puts
        XCTAssertEqual(after, before)
    }

    @MainActor func testAccountChangeDuringUsageGetCannotStoreOrAcknowledgeOldEvents() async throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let kv = RobustnessKV(), operation = RobustnessOperation(), log = UsageLog(directory: root.appendingPathComponent("usage"))
        let day = MangaStatisticsTracker.dateKey(for: .now)
        let key = HttpUsageLane.prefix + "android/" + day + HttpUsageLane.suffix
        let event = UsageEvent(at: Int64(Date().timeIntervalSince1970 * 1000), utcOffset: "+00:00", type: .lookup, session: "old-account", term: "old")
        var body = try JSONEncoder().encode(event); body.append(10)
        _ = try await kv.put(key: key, contentType: "application/gzip", body: UsageGzip.compress(body))
        await kv.afterNextGet(key) { @MainActor in operation.current = false }
        let lane = HttpUsageLane(log: log), before = await kv.puts
        let errors = await lane.run(transport: kv, listing: await kv.listing(), deviceID: "ios", scope: "account-a", flush: true, retryFailed: true, stillCurrent: { operation.current })
        XCTAssertEqual(errors, [])
        let snapshot = await log.read(), after = await kv.puts
        XCTAssertTrue(snapshot.events.isEmpty)
        XCTAssertEqual(after, before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.directory.appendingPathComponent(".http_sync_usage_lane.json").path))
    }

    @MainActor func testActivityCountsAsUncheckedUntilTheExchangeAfterAFullSync() async throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let kv = RobustnessKV(), usage = HttpUsageLane(log: UsageLog(directory: root.appendingPathComponent("usage-log")))
        let lane = HttpStatisticsLane(directory: root, device: ReadingDevice(id: "ios", name: "iOS"), defaults: defaults, usageLane: usage)
        for day in 1...8 {
            _ = try await kv.put(key: BookSyncStatistics.usageKey(device: "android", period: "2026-09-0\(day)"), contentType: "application/gzip", body: UsageGzip.compress(Data()))
        }
        let listing = await kv.listing(), fullSync = HttpSyncWriteTrackingTransport(base: kv)
        usage.beginFullSync(fullSync)
        var errors = await lane.run(transport: fullSync, listing: listing, scope: "account-a")
        XCTAssertTrue(usage.logsWaiting, "the sync reads its books before any log")
        errors += await lane.run(transport: kv, listing: listing, scope: "account-a")
        XCTAssertTrue(usage.logsWaiting, "a poll during the sync reads only a few logs")
        usage.endFullSync(fullSync)
        errors += await usage.run(transport: fullSync, listing: listing, deviceID: "ios", scope: "account-a", flush: true, retryFailed: true)
        XCTAssertFalse(usage.logsWaiting)
        XCTAssertEqual(errors, [])
    }
}

@MainActor private final class RobustnessClock { var now = Date(timeIntervalSince1970: 1_791_000_000) }
@MainActor private final class RobustnessPoll { var task: Task<Void, Never>? }
@MainActor private final class RobustnessOperation { var current = true }
private actor RobustnessKV: HttpSyncKvTransport {
    private var bodies: [String: Data] = [:]
    private var failingGet: String?
    func failNextGet(_ key: String) { failingGet = key }
    private var hook: (key: String, work: @MainActor @Sendable () async -> Void)?
    private var getHook: (key: String, work: @MainActor @Sendable () async -> Void)?
    var gets: [String: Int] = [:]
    var requests = 0
    var puts = 0
    func afterNextPut(_ key: String, work: @escaping @MainActor @Sendable () async -> Void) { hook = (key, work) }
    func afterNextGet(_ key: String, work: @escaping @MainActor @Sendable () async -> Void) { getHook = (key, work) }
    func listing() -> [String: HttpSyncKvKeyMeta] {
        Dictionary(uniqueKeysWithValues: bodies.map { key, body in
            (key, HttpSyncKvKeyMeta(key: key, lastModified: "2026-10-01T00:00:00Z", etag: SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined(), size: body.count))
        })
    }
    func put(key: String, contentType: String, body: Data) async throws -> HttpSyncKvWriteResponse {
        requests += 1; puts += 1; bodies[key] = body
        let response = listing()[key]!
        if let pending = hook, pending.key == key { hook = nil; await pending.work() }
        return response
    }
    func get(key: String) async throws -> HttpSyncKvFetched? {
        requests += 1; gets[key, default: 0] += 1
        if failingGet == key { failingGet = nil; throw HttpSyncError("Unavailable", statusCode: 503) }
        if let pending = getHook, pending.key == key { getHook = nil; await pending.work() }
        return bodies[key].map { HttpSyncKvFetched(body: $0, contentType: "application/json", lastModified: "2026-10-01T00:00:00Z", etag: listing()[key]!.etag!) }
    }
    func putFile(key: String, contentType: String, fileURL: URL) async throws -> HttpSyncKvWriteResponse { try await put(key: key, contentType: contentType, body: Data(contentsOf: fileURL)) }
    func downloadToFile(key: String, targetURL: URL) async throws -> HttpSyncKvFileFetched? { nil }
    func list(prefix: String?, since: String?, cursor: String?, limit: Int?) async throws -> HttpSyncKvList { HttpSyncKvList(keys: Array(listing().values)) }
    func delete(key: String) async throws { requests += 1; bodies[key] = nil }
}

extension StatisticsRobustnessTests {
    func testPrivateCloudMergeKeepsEachDeviceOnceAndRedactsItsLabels() throws {
        let id = ICloudStatisticsDay.bookKey("private-title")
        func record(_ time: Int, device: String) throws -> ICloudStatisticsDay {
            var source = row(time, device: device)
            source.deviceName = "Private device name"
            return try XCTUnwrap(ICloudStatisticsDay.days(book: id, manga: true, reading: [source],
                text: [MangaTextStatistic(dateKey: source.dateKey, charactersRead: time * 2, lastModified: time, deviceId: device, deviceName: source.deviceName)]).first)
        }
        let old = try record(10, device: "one"), changed = try record(30, device: "one"), other = try record(20, device: "two")
        let merged = old.merging(other).merging(changed)
        XCTAssertEqual(merged, other.merging(changed).merging(old))
        XCTAssertEqual(merged, merged.merging(merged))
        XCTAssertEqual(merged.reading.map(\.readingTime).reduce(0, +), 50)
        XCTAssertEqual(merged.text.map(\.charactersRead).reduce(0, +), 100)
        let payload = try JSONEncoder().encode(merged)
        let string = String(decoding: payload, as: UTF8.self)
        for label in ["private-title", "Private device name", "Fixture"] { XCTAssertFalse(string.contains(label)) }
        XCTAssertEqual(try ICloudStatisticsDay.decode(payload, key: merged.key), merged)
        XCTAssertThrowsError(try ICloudStatisticsDay.decode(payload, key: "different"))
    }

    @MainActor func testPrivateCloudProjectionResolvesBookAndClearsOnSignOut() async throws {
        let (directory, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let folder = try install(row(30), in: directory)
        let item = try XCTUnwrap(StatisticsHistory.roots(directory: directory).first)
        let id = ICloudStatisticsDay.bookKey(item.syncId)
        let days = ICloudStatisticsDay.days(book: id, manga: false, reading: [row(30), row(20, device: "second")], text: [])
        let calendar = StatisticsZone.calendar
        let combined = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0, calendar: calendar, cloudBooks: [id: days])
        XCTAssertEqual(combined.books.count, 1)
        XCTAssertEqual(combined.books.first?.seconds, 50)
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: folder).map(\.readingTime), [30])
        let local = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0, calendar: calendar, reusing: combined)
        XCTAssertEqual(local.books.first?.seconds, 30)
        let noBooks = directory.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: noBooks, withIntermediateDirectories: true)
        let remote = await StatisticsOverviewSnapshot.read(directory: noBooks, resetHour: 0, calendar: calendar, cloudBooks: [id: days])
        XCTAssertEqual(remote.books.first?.seconds, 50)
        XCTAssertNil(remote.books.first?.book.folder)
    }
}

private actor PrivateStatisticsTestCloud: ICloudStatisticsTransport {
    let firstAccount = UUID().uuidString
    var currentAccount: String?
    var remote = ICloudStatisticsCache()
    var uploadCount = 0

    func account() async throws -> String {
        if let currentAccount { return currentAccount }
        throw ICloudStatisticsError.unavailable
    }
    func connect(_ account: String) { currentAccount = account }
    func prepareZone() async throws {}
    func pull(_ old: ICloudStatisticsCache) async throws -> ICloudStatisticsCache { remote }
    func push(_ local: [ICloudStatisticsDay], cached: ICloudStatisticsCache, account expectedAccount: String) async throws -> Bool {
        uploadCount += 1
        for day in try ICloudStatisticsDay.uploads(local, matching: cached.days) {
            remote.days[day.key] = remote.days[day.key]?.merging(day) ?? day
        }
        return true
    }
}

extension StatisticsRobustnessTests {
    @MainActor func testPrivateCloudAccountChangeDuringOptInRequiresFreshConsent() async throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let notifications = NotificationCenter()
        let cloud = PrivateStatisticsTestCloud()
        _ = try install(row(17), in: root)
        let sync = ICloudReadingStatistics(defaults: defaults, notifications: notifications,
                                           makeCloud: { cloud }, library: { root })
        sync.setEnabled(true)
        // The account changes before the first asynchronous identity lookup returns.
        notifications.post(name: .CKAccountChanged, object: nil)
        XCTAssertFalse(sync.enabled)
        await cloud.connect(UUID().uuidString)
        sync.onForeground()
        await sync.synchronize()?.value
        let uploads = await cloud.uploadCount
        XCTAssertEqual(uploads, 0)
        XCTAssertFalse(sync.enabled)
        XCTAssertTrue(sync.books.isEmpty)

        sync.setEnabled(true)
        await sync.synchronize()?.value
        let authorizedUploads = await cloud.uploadCount
        XCTAssertEqual(authorizedUploads, 1)
        sync.setEnabled(false)
    }

    @MainActor func testPrivateCloudRequiresOptInAndClearsProjectionWhenAccountChanges() async throws {
        let (root, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let cloud = PrivateStatisticsTestCloud()
        _ = try install(row(17), in: root)
        let sync = ICloudReadingStatistics(defaults: defaults, makeCloud: { cloud }, library: { root })
        sync.onForeground()
        XCTAssertNil(sync.synchronize())
        sync.setEnabled(true)
        await sync.synchronize()?.value
        XCTAssertFalse(sync.enabled, "Opting in while signed out cannot silently authorize a future account")
        await cloud.connect(cloud.firstAccount)
        sync.setEnabled(true)
        await sync.synchronize()?.value
        XCTAssertTrue(sync.enabled)
        XCTAssertEqual(sync.books.values.flatMap { $0 }.flatMap(\.reading).map(\.readingTime), [17])
        let firstUploads = await cloud.uploadCount
        await cloud.connect(UUID().uuidString)
        await sync.synchronize()?.value
        XCTAssertFalse(sync.enabled)
        XCTAssertTrue(sync.books.isEmpty)
        let finalUploads = await cloud.uploadCount
        XCTAssertEqual(finalUploads, firstUploads)
    }
}

extension StatisticsRobustnessTests {
    @MainActor func testUntypedHistoryCountsCloudDuplicateOnceAcrossRefreshAndSignOut() async throws {
        let (directory, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let root = try StatisticsHistory.historyRoot("fixture", directory: directory)
        let duplicate = row(600)
        try BookStorage.save([duplicate], inside: root, as: FileNames.statistics)
        let key = ICloudStatisticsDay.bookKey("fixture"), calendar = StatisticsZone.calendar
        let days = ICloudStatisticsDay.days(book: key, manga: true, reading: [duplicate], text: [
            MangaTextStatistic(dateKey: duplicate.dateKey, charactersRead: 123, lastModified: 600, deviceId: "ios")
        ])
        let local = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0, calendar: calendar)
        let fresh = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0, calendar: calendar,
                                                          cloudBooks: [key: days])
        let updated = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0, calendar: calendar,
                                                            reusing: local, cloudBooks: [key: days])
        let cached = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0, calendar: calendar,
                                                           reusing: updated, cloudBooks: [key: days])
        for snapshot in [fresh, updated, cached] {
            XCTAssertEqual(snapshot.books.map(\.seconds), [600])
            XCTAssertEqual(snapshot.books.map(\.isManga), [true])
            XCTAssertEqual(snapshot.books.map(\.characters), [123])
            XCTAssertEqual(snapshot.days.reduce(0) { $0 + $1.seconds }, 600)
        }
        let offline = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0, calendar: calendar,
                                                            reusing: cached)
        XCTAssertEqual(offline.books.map(\.seconds), [600])
        XCTAssertEqual(offline.books.first?.reading, [duplicate])
        XCTAssertEqual(offline.days.reduce(0) { $0 + $1.seconds }, 600)
        XCTAssertNil(StatisticsHistory.info(root)?.contentType)
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: root), [duplicate])

        // Only history.json changes. Once the local edition is known to be an
        // EPUB the identical manga row belongs to a different book after all.
        let resolved = try StatisticsHistory.historyRoot("fixture", type: .epub, directory: directory)
        // Creating the directory can add a trailing slash to subsequent file URLs.
        XCTAssertEqual(resolved.path, root.path)
        let typed = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0, calendar: calendar,
                                                          reusing: cached, cloudBooks: [key: days])
        XCTAssertEqual(typed.books.map(\.seconds), [600, 600])
        XCTAssertEqual(typed.books.filter(\.isManga).count, 1)
        XCTAssertEqual(typed.days.reduce(0) { $0 + $1.seconds }, 1200)
    }

    @MainActor func testUntypedHistoryKeepsUnrelatedRowsAndSeparateCloudEditions() async throws {
        let (directory, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let root = try StatisticsHistory.historyRoot("fixture", directory: directory)
        let duplicate = row(600), other = row(45, device: "second")
        try BookStorage.save([duplicate, other], inside: root, as: FileNames.statistics)
        let key = ICloudStatisticsDay.bookKey("fixture"), calendar = StatisticsZone.calendar
        let manga = try XCTUnwrap(ICloudStatisticsDay.days(book: key, manga: true, reading: [duplicate], text: []).first)
        let novel = try XCTUnwrap(ICloudStatisticsDay.days(book: key, manga: false, reading: [duplicate], text: []).first)
        let days = [manga, try novel.alternateEdition()]
        let both = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0, calendar: calendar,
                                                         cloudBooks: [key: days])
        XCTAssertEqual(both.books.map(\.seconds), [600, 600, 45])
        XCTAssertEqual(both.books.filter(\.isManga).map(\.seconds), [600])
        XCTAssertEqual(both.days.reduce(0) { $0 + $1.seconds }, 1245)

        // Equal day, device and reading time alone do not identify the same row.
        var different = duplicate
        different.lastStatisticModified += 1
        let changed = ICloudStatisticsDay.days(book: key, manga: false, reading: [different], text: [])
        let restored = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0, calendar: calendar,
                                                             reusing: both, cloudBooks: [key: changed])
        XCTAssertEqual(restored.books.map(\.seconds), [645, 600])
        XCTAssertEqual(restored.days.reduce(0) { $0 + $1.seconds }, 1245)
        XCTAssertNil(StatisticsHistory.info(root)?.contentType)
    }

    @MainActor func testUntypedHistoryWaitsForItsFormatBeforeCloudUpload() async throws {
        let (directory, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let unknown = try StatisticsHistory.historyRoot("fixture", directory: directory)
        try BookStorage.save([row(600)], inside: unknown, as: FileNames.statistics)
        let empty = try StatisticsHistory.historyRoot("empty", directory: directory)
        try BookStorage.save([Statistics](), inside: empty, as: FileNames.statistics)
        let known = try StatisticsHistory.historyRoot("other", type: .epub, directory: directory)
        try BookStorage.save([row(45)], inside: known, as: FileNames.statistics)

        let calendar = StatisticsZone.calendar
        let local = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0, calendar: calendar)
        XCTAssertEqual(local.books.map(\.seconds), [600, 45])
        let pending = try await ICloudStatisticsDay.localDays(directory: directory, previous: .init())
        XCTAssertFalse(pending.incomplete)
        XCTAssertTrue(pending.waitingForFormat)
        XCTAssertEqual(pending.days.map(\.book), [ICloudStatisticsDay.bookKey("other")])
        let cache = Dictionary(uniqueKeysWithValues: pending.days.map { ($0.key, $0) })

        let installed = directory.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        let book = BookMetadata(title: "Fixture", cover: nil, folder: "fixture", lastAccess: .now, syncId: "fixture")
        try BookStorage.save(book, inside: installed, as: FileNames.metadata)
        try Data("{}".utf8).write(to: installed.appendingPathComponent(FileNames.mokuro))
        let resolved = try await ICloudStatisticsDay.localDays(directory: directory, previous: pending)
        XCTAssertFalse(resolved.incomplete)
        XCTAssertFalse(resolved.waitingForFormat)
        let records = try ICloudStatisticsDay.uploads(resolved.days, matching: cache)
        let grouped = Dictionary(grouping: records, by: \.group)
        XCTAssertEqual(grouped[ICloudStatisticsDay.bookKey("fixture")]?.map(\.manga), [true])
        let synced = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0, calendar: calendar,
                                                           reusing: local, cloudBooks: grouped)
        XCTAssertEqual(synced.books.map(\.seconds), [600, 45])
        XCTAssertEqual(synced.days.reduce(0) { $0 + $1.seconds }, 645)
    }

    @MainActor func testLegacyMangaTextIdentifiesRetainedEditionForCloudAndReinstall() async throws {
        let (directory, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let kept = try StatisticsHistory.historyRoot("fixture", directory: directory)
        try BookStorage.save([row(60)], inside: kept, as: FileNames.statistics)
        try BookStorage.save([MangaTextStatistic](), inside: kept, as: FileNames.mangaStatistics)
        let empty = try await ICloudStatisticsDay.localDays(directory: directory, previous: .init())
        XCTAssertTrue(empty.waitingForFormat)
        let text = MangaTextStatistic(dateKey: "2026-10-01", charactersRead: 300, lastModified: 30, deviceId: "ios")
        try BookStorage.save([text], inside: kept, as: FileNames.mangaStatistics)
        let resolved = try await ICloudStatisticsDay.localDays(directory: directory, previous: empty)
        XCTAssertFalse(resolved.waitingForFormat)
        XCTAssertEqual(resolved.days.map(\.manga), [true])
        let novel = try StatisticsHistory.historyRoot("fixture", type: .epub, directory: directory)
        XCTAssertNotEqual(novel, kept)
        XCTAssertTrue(try ReadingStatisticsStore.strictReading(root: novel).isEmpty)
        XCTAssertEqual(StatisticsHistory.info(kept)?.contentType, .mokuro)
    }

    @MainActor func testCloudScanRejectsAPathReusedByTheOtherEdition() async throws {
        let (directory, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let primary = try StatisticsHistory.historyRoot("fixture", type: .epub, directory: directory)
        let alternate = try StatisticsHistory.historyRoot("fixture", type: .mokuro, directory: directory)
        try BookStorage.save([row(600)], inside: primary, as: FileNames.statistics)
        try BookStorage.save([row(45)], inside: alternate, as: FileNames.statistics)
        let disk = await HttpStatisticsDisk.read(booksDirectory: directory, stateFile: "test", includeEditions: true)
        let original = try await ICloudStatisticsDay.localDays(from: disk, previous: .init())
        XCTAssertEqual(original.days.count, 2)

        // Reinstall the primary after enumerating the folders but before reading their rows.
        let installed = directory.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        let book = BookMetadata(title: "Fixture", cover: nil, folder: "fixture", lastAccess: .now, syncId: "fixture")
        try BookStorage.save(book, inside: installed, as: FileNames.metadata)
        _ = try StatisticsHistory.roots(directory: directory)
        XCTAssertEqual(StatisticsHistory.info(primary)?.contentType, .mokuro)
        for previous in [ICloudStatisticsDay.LocalScan(), original] {
            let stale = try await ICloudStatisticsDay.localDays(from: disk, previous: previous)
            XCTAssertTrue(stale.incomplete)
            XCTAssertTrue(stale.days.isEmpty)
        }
        let fresh = try await ICloudStatisticsDay.localDays(directory: directory, previous: original)
        XCTAssertFalse(fresh.incomplete)
        XCTAssertEqual(fresh.days.filter(\.manga).flatMap(\.reading).map(\.readingTime), [45])
        XCTAssertEqual(fresh.days.filter { !$0.manga }.flatMap(\.reading).map(\.readingTime), [600])
    }

    @MainActor func testRecoveredAlternateRecognizesMangaDespiteStaleMetadata() async throws {
        let (directory, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let old = try StatisticsHistory.historyRoot("fixture", type: .epub, directory: directory)
        let other = try StatisticsHistory.historyRoot("fixture", type: .mokuro, directory: directory)
        try BookStorage.save([row(45)], inside: other, as: FileNames.statistics)
        // Simulate an interruption between absorbing the old primary and promoting the other directory.
        try FileManager.default.removeItem(at: old)
        let installed = directory.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        let stale = BookMetadata(title: "Fixture", cover: nil, folder: "fixture", lastAccess: .now,
                                 contentType: .epub, syncId: "fixture")
        try BookStorage.save(stale, inside: installed, as: FileNames.metadata)
        try Data("{}".utf8).write(to: installed.appendingPathComponent(FileNames.mokuro))
        let scan = try await ICloudStatisticsDay.localDays(directory: directory, previous: .init())
        XCTAssertEqual(scan.days.map(\.manga), [true])
        XCTAssertEqual(scan.days.flatMap(\.reading).map(\.readingTime), [45])
        XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: installed).map(\.readingTime), [45])
        let key = ICloudStatisticsDay.bookKey("fixture")
        let days = ICloudStatisticsDay.days(book: key, manga: false, reading: [row(600)], text: [])
        let summary = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0,
                                                            calendar: StatisticsZone.calendar, cloudBooks: [key: days])
        XCTAssertEqual(summary.books.map(\.seconds), [600, 45])
        XCTAssertEqual(summary.books.map(\.isManga), [false, true])
        XCTAssertEqual(summary.books.first(where: { $0.book.folder != nil })?.seconds, 45)
    }

    @MainActor func testEditionTotalsSurviveDeletionAndReimportInEitherOrder() async throws {
        for first in [ContentType.mokuro, .epub] {
            let (directory, defaults, suite) = try fixture()
            defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
            let second: ContentType = first == .mokuro ? .epub : .mokuro
            let old = try StatisticsHistory.historyRoot("fixture", title: "Old", type: first, directory: directory)
            let new = try StatisticsHistory.historyRoot("fixture", title: "New", type: second, directory: directory)
            try BookStorage.save([row(600)], inside: old, as: FileNames.statistics)
            try BookStorage.save([row(45)], inside: new, as: FileNames.statistics)
            let calendar = StatisticsZone.calendar
            let removed = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0, calendar: calendar)
            XCTAssertEqual(removed.books.map(\.seconds), [600, 45])
            XCTAssertEqual(Set(removed.books.map(\.id)).count, 2)
            XCTAssertEqual(removed.days.reduce(0) { $0 + $1.seconds }, 645)
            let scanned = try await ICloudStatisticsDay.localDays(directory: directory, previous: .init())
            XCTAssertFalse(scanned.incomplete)
            XCTAssertEqual(scanned.days.count, 2)
            let firstSync = try ICloudStatisticsDay.uploads(scanned.days, matching: [:])
            XCTAssertEqual(Set(firstSync.map(\.key)).count, 2)
            XCTAssertEqual(Set(firstSync.map(\.group)), [ICloudStatisticsDay.bookKey("fixture")])
            let cache = Dictionary(uniqueKeysWithValues: firstSync.map { ($0.key, $0) })
            let secondSync = try ICloudStatisticsDay.uploads(scanned.days.reversed(), matching: cache)
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: secondSync.map { ($0.key, $0) }), cache)
            for record in firstSync {
                let data = try JSONEncoder().encode(record)
                XCTAssertFalse(String(decoding: data, as: UTF8.self).lowercased().contains("fixture"))
                XCTAssertEqual(try ICloudStatisticsDay.decode(data, key: record.key), record)
            }
            let installed = directory.appendingPathComponent("fixture")
            try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
            let book = BookMetadata(title: "Fixture", cover: nil, folder: "fixture", lastAccess: .now,
                                    contentType: second, syncId: "fixture")
            try BookStorage.save(book, inside: installed, as: FileNames.metadata)
            if second == .mokuro { try Data("{}".utf8).write(to: installed.appendingPathComponent(FileNames.mokuro)) }
            _ = try StatisticsHistory.roots(directory: directory)
            let local = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0, calendar: calendar, reusing: removed)
            XCTAssertEqual(local.books.map(\.seconds), [600, 45])
            XCTAssertEqual(local.books.map(\.isManga), [first == .mokuro, second == .mokuro])
            XCTAssertEqual(local.books.first(where: { $0.book.folder != nil })?.seconds, 45)
            XCTAssertEqual(local.days.reduce(0) { $0 + $1.seconds }, 645)
            let key = ICloudStatisticsDay.bookKey("fixture")
            let oldDays = ICloudStatisticsDay.days(book: key, manga: first == .mokuro, reading: [row(600)], text: [])
            let synced = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0, calendar: calendar,
                                                               reusing: local, cloudBooks: [key: oldDays])
            XCTAssertEqual(synced.books.map(\.seconds), [600, 45])
            XCTAssertEqual(synced.days.reduce(0) { $0 + $1.seconds }, 645)
            XCTAssertEqual(try ReadingStatisticsStore.strictReading(root: installed).map(\.readingTime), [45])
        }
    }

    @MainActor func testDifferentFormatCloudHistoryDoesNotBecomeLocalReadingTime() async throws {
        let (directory, defaults, suite) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        _ = try install(row(45), in: directory)
        let key = ICloudStatisticsDay.bookKey("fixture")
        let days = ICloudStatisticsDay.days(book: key, manga: true, reading: [row(600)], text: [])
        let snapshot = await StatisticsOverviewSnapshot.read(directory: directory, resetHour: 0,
                                                             calendar: StatisticsZone.calendar, cloudBooks: [key: days])
        XCTAssertEqual(snapshot.books.map(\.seconds), [600, 45])
        XCTAssertEqual(snapshot.books.map(\.isManga), [true, false])
        XCTAssertEqual(snapshot.books.first(where: { $0.book.folder != nil })?.seconds, 45)
        let remote = try XCTUnwrap(days.first)
        let local = try XCTUnwrap(ICloudStatisticsDay.days(book: key, manga: false,
                                                            reading: [row(45, device: "other")], text: []).first)
        XCTAssertEqual(remote.merging(local), remote)
        XCTAssertEqual(local.merging(remote), local)
        let uploaded = try XCTUnwrap(ICloudStatisticsDay.uploads([local], matching: [remote.key: remote]).first)
        XCTAssertNotEqual(uploaded.key, remote.key)
        XCTAssertEqual(uploaded.group, key)
        XCTAssertEqual(uploaded.reading.map(\.readingTime), [45])
        let copy = try await ICloudStatisticsDay.localDays(directory: directory, previous: .init())
        XCTAssertEqual(copy.days.first?.book, key)
        let empty = directory.appendingPathComponent("other-device")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let remoteOnly = await StatisticsOverviewSnapshot.read(directory: empty, resetHour: 0,
            calendar: StatisticsZone.calendar, cloudBooks: [key: [remote, uploaded]])
        XCTAssertEqual(remoteOnly.books.map(\.seconds), [600, 45])
        XCTAssertEqual(Set(remoteOnly.books.map(\.id)).count, 2)
    }
}
