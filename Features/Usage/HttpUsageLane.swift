import Foundation
import CryptoKit

/// Each installation owns only its own gzip keys. Other devices' raw logs stay in a separate cache.
@MainActor final class HttpUsageLane {
    static let shared = HttpUsageLane()
    static let prefix = BookSyncStatistics.usagePrefix
    static let suffix = BookSyncStatistics.usageSuffix
    nonisolated struct Key: Sendable { let device: String; let day: String?; let month: String }
    private struct Index: Codable {
        var scope = ""
        var applied: [String: String] = [:]
        var hashes: [String: String] = [:]
        var stamps: [String: String] = [:]
        var days: [String: [String]] = [:]
    }
    private struct Failure { var etag: String?; var attempts: Int; var retry: Date; var message: String? }
    nonisolated private struct LineStamp: Decodable {
        let at: Int64
        let utcOffset: String?
        let timeZone: String?
    }
    private var failures: [String: Failure] = [:]
    private var lastPush = Date.distantPast
    private let log: UsageLog
    private let clock: () -> Date
    var problem: String? { failures.values.compactMap(\.message).first }
    init(log: UsageLog = .shared, now: @escaping () -> Date = Date.init) { self.log = log; clock = now }
    static func parse(_ key: String) -> Key? {
        guard key.hasPrefix(prefix), key.hasSuffix(suffix) else { return nil }
        let parts = key.dropFirst(prefix.count).dropLast(suffix.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, StatisticsHistory.validID(parts[0]) else { return nil }
        let date = parts[1]
        if date.count == 10, ReadingDay.isDay(date) { return Key(device: parts[0], day: date, month: String(date.prefix(7))) }
        if date.count == 7, ReadingDay.isDay(date + "-01") { return Key(device: parts[0], day: nil, month: date) }
        return nil
    }
    nonisolated private static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    nonisolated private static func days(_ data: Data, key: Key) throws -> [String: Data] {
        if let day = key.day { return [day: data] }
        let first = key.month + "-01"
        let utc = StatisticsZone.calendar(zone: TimeZone(secondsFromGMT: 0)!)
        guard let start = ReadingDay.parse(first, calendar: utc),
              let daysInMonth = utc.range(of: .day, in: .month, for: start)?.count else {
            throw HttpSyncError("Invalid usage month")
        }
        let last = key.month + "-" + String(daysInMonth)
        var result: [String: Data] = [:]
        var formatters: [String: DateFormatter] = [:]
        let decoder = JSONDecoder()
        for line in data.split(separator: 10) {
            try Task.checkCancellation()
            guard let stamp = try? decoder.decode(LineStamp.self, from: Data(line)) else { continue }
            let zone = UsageEvent.instantZone(timeZone: stamp.timeZone, utcOffset: stamp.utcOffset)
            let formatter: DateFormatter
            if let old = formatters[zone.identifier] { formatter = old }
            else {
                formatter = DateFormatter(); formatter.calendar = StatisticsZone.calendar(zone: zone); formatter.timeZone = zone
                formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd"
                formatters[zone.identifier] = formatter
            }
            let day = formatter.string(from: Date(timeIntervalSince1970: Double(stamp.at) / 1000))
            // Keep older records even if the source writer filed them in a neighboring month.
            // Only the cache filename is constrained; statistics use the event's actual clock.
            let fileDay = min(last, max(first, day))
            result[fileDay, default: Data()].append(contentsOf: line); result[fileDay]!.append(10)
        }
        return result
    }
    /// Called under the statistics lane's serialization, so manual, periodic and close passes cannot overlap.
    func run(transport: any HttpSyncKvTransport, listing: [String: HttpSyncKvKeyMeta], deviceID: String, scope: String, flush: Bool, retryFailed: Bool, stillCurrent: @escaping @MainActor () -> Bool = { true }) async -> [String] {
        guard !Task.isCancelled, stillCurrent() else { return [] }
        let now = clock(), currentDay = MangaStatisticsTracker.dateKey(for: now), currentMonth = String(currentDay.prefix(7))
        var failures = self.failures, lastPush = self.lastPush
        var errors: [String] = []
        func checkCurrent() throws {
            try Task.checkCancellation()
            guard stillCurrent() else { throw CancellationError() }
        }
        do {
            let indexURL = log.directory.appendingPathComponent(".http_sync_usage_lane.json")
            var index = BookStorage.load(Index.self, from: indexURL) ?? Index()
            if index.scope != scope {
                try await log.clearDeviceDays()
                try checkCurrent()
                index = Index(scope: scope); failures = [:]; lastPush = .distantPast
            }
            // Every pass, including one that finds nothing to do, runs on the main actor between
            // frames. Each key is parsed once here and never inside another loop.
            var keys: [String: Key] = [:], ownKeysByMonth: [String: [String]] = [:]
            for key in listing.keys {
                guard let parsed = Self.parse(key) else { continue }
                keys[key] = parsed
                if parsed.device == deviceID { ownKeysByMonth[parsed.month, default: []].append(key) }
            }
            let metas = listing.filter { keys[$0.key] != nil }
            // The server cannot delete a day conditionally. Keep it alongside the month
            // and merge overlapping snapshots in either arrival order.
            let overlappingMonths = Set(keys.values.compactMap { parsed -> String? in
                guard parsed.day != nil else { return nil }
                let month = BookSyncStatistics.usageKey(device: parsed.device, period: parsed.month)
                return metas[month] == nil ? nil : month
            })
            func blocked(_ key: String, _ etag: String?) -> Bool {
                guard !retryFailed, let failure = failures[key] else { return false }
                return failure.etag == etag && failure.retry > now
            }
            func fail(_ key: String, _ etag: String?, _ error: Error, quiet: Bool = false) {
                let attempts = failures[key]?.etag == etag ? (failures[key]?.attempts ?? 0) + 1 : 1
                let message = quiet ? nil : "\(key): \(error.localizedDescription)"
                failures[key] = Failure(etag: etag, attempts: attempts, retry: now.addingTimeInterval(min(600, 30 * pow(2, Double(min(5, attempts - 1))))), message: message)
                if let message { errors.append(message) }
            }
            var readThisPass = Set<String>()
            let sorted = metas.sorted(by: { $0.key < $1.key })
            // Check day files off the main actor before trusting an applied ETag.
            let applied = sorted.compactMap { key, meta -> UsageLog.CachedDays? in
                guard let etag = meta.etag, !etag.isEmpty, index.applied[key] == etag, let parsed = keys[key] else { return nil }
                var stamp = index.stamps[key]
                if parsed.device == deviceID, let day = parsed.day, parsed.month < currentMonth {
                    // A day retained after compaction may have gained events from the month.
                    let month = BookSyncStatistics.usageKey(device: deviceID, period: parsed.month)
                    if let included = index.stamps[month]?.split(separator: "|").first(where: { $0.hasPrefix(day + ":") }) {
                        stamp = String(included)
                    }
                }
                return UsageLog.CachedDays(key: key, days: index.days[key] ?? [], device: parsed.device == deviceID ? nil : parsed.device, stamp: stamp)
            }
            let cached = await log.complete(applied)
            try checkCurrent()
            func absorb(_ fetched: HttpSyncKvFetched, key: String, parsed: Key) async throws {
                try checkCurrent()
                let own = parsed.device == deviceID
                let decode = Task.detached(priority: .utility) { (try Self.days(UsageGzip.expand(fetched.body), key: parsed), Self.hash(fetched.body)) }
                let decoded = try await withTaskCancellationHandler { try await decode.value } onCancel: { decode.cancel() }
                try checkCurrent()
                let grouped = decoded.0
                let month = BookSyncStatistics.usageKey(device: parsed.device, period: parsed.month)
                try await log.store(days: grouped, device: own ? nil : parsed.device, mergeOwn: own || overlappingMonths.contains(month))
                try checkCurrent()
                index.applied[key] = fetched.etag; index.hashes[key] = decoded.1; index.days[key] = grouped.keys.sorted()
                if own { index.stamps.removeValue(forKey: key) }
                readThisPass.insert(key); failures.removeValue(forKey: key)
            }
            for (key, meta) in sorted {
                let parsed = keys[key]!
                if cached.contains(key) { continue }
                if blocked(key, meta.etag) { continue }
                do {
                    try checkCurrent()
                    let fetched = try await BookSyncStatistics.fetchUsage(key, transport: transport)
                    try await absorb(fetched, key: key, parsed: parsed)
                } catch {
                    try checkCurrent()
                    fail(key, meta.etag, error, quiet: (error as? HttpSyncError)?.skip == true)
                }
            }
            let ownFiles = try await log.ownFiles()
            try checkCurrent()
            let byMonth = Dictionary(grouping: ownFiles, by: { String($0.day.prefix(7)) })
            var units: [(key: String, files: [UsageLog.DayFile], finished: Bool)] = []
            for (month, files) in byMonth {
                if month < currentMonth { units.append((BookSyncStatistics.usageKey(device: deviceID, period: month), files, true)) }
                else { for file in files { units.append((BookSyncStatistics.usageKey(device: deviceID, period: file.day), [file], file.day < currentDay)) } }
            }
            var pushed = false
            for unit in units.sorted(by: { $0.key < $1.key }) {
                try checkCurrent()
                guard unit.finished || flush || now.timeIntervalSince(lastPush) >= 120, !blocked(unit.key, metas[unit.key]?.etag) else { continue }
                guard let parsed = Self.parse(unit.key) else { continue }
                // Merge every server copy for the month before a compaction or restore can replace it.
                let unread = (ownKeysByMonth[parsed.month] ?? []).contains { key in
                    guard parsed.day == nil || key == unit.key else { return false }
                    return !readThisPass.contains(key) && !cached.contains(key)
                }
                guard !unread else { continue }
                do {
                    var files = unit.files
                    var exists = metas[unit.key] != nil
                    // A queued pass may predate another writer's first day or month.
                    // Recheck an absent key and rebuild the snapshot after any merge.
                    if !exists, let latest = try await transport.getBounded(key: unit.key, maxBytes: UsageGzip.compressedLimit) {
                        try await absorb(latest, key: unit.key, parsed: parsed)
                        files = try await log.ownFiles().filter { file in
                            parsed.day.map { file.day == $0 } ?? file.day.hasPrefix(parsed.month + "-")
                        }
                        exists = true
                    }
                    try checkCurrent()
                    guard !files.isEmpty else { continue }
                    let stamp = files.map(\.stamp).joined(separator: "|")
                    if exists, index.stamps[unit.key] == stamp { continue }
                    let raw = try await log.bytes(files: files)
                    try checkCurrent()
                    let compressed = try await Task.detached { let body = try UsageGzip.compress(raw); return (body, Self.hash(body)) }.value
                    try checkCurrent()
                    let body = compressed.0
                    if !exists || index.hashes[unit.key] != compressed.1 {
                        let response = try await BookSyncStatistics.publishUsage(unit.key, body: body, transport: transport)
                        try checkCurrent()
                        index.applied[unit.key] = response.etag; index.hashes[unit.key] = compressed.1; pushed = true
                    }
                    index.stamps[unit.key] = stamp; index.days[unit.key] = files.map(\.day)
                    failures.removeValue(forKey: unit.key)
                } catch { try checkCurrent(); fail(unit.key, metas[unit.key]?.etag, error) }
            }
            if pushed { lastPush = now }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(index)
            try FileManager.default.createDirectory(at: log.directory, withIntermediateDirectories: true)
            if (try? Data(contentsOf: indexURL)) != data { try data.write(to: indexURL, options: .atomic) }
            self.failures = failures; self.lastPush = lastPush
        } catch {
            guard !Task.isCancelled, stillCurrent() else { return [] }
            errors.append(error.localizedDescription)
        }
        return errors
    }
}
