import Foundation
import CryptoKit
import Observation

/// Each installation owns only its own gzip keys. Other devices' raw logs stay in a separate cache.
@Observable @MainActor final class HttpUsageLane {
    static let shared = HttpUsageLane()
    static let prefix = BookSyncStatistics.usagePrefix
    static let suffix = BookSyncStatistics.usageSuffix
    private static let maxWriteAttempts = 3
    private static let readsPerCheckpoint = 20
    private static let readsDuringFullSync = 5
    nonisolated struct Key: Sendable { let device: String; let day: String?; let month: String }
    nonisolated struct Index: Codable, Sendable {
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
    /// Own files known to hold their server copies. Only this process's appends can be trusted to
    /// have kept them, so a relaunch reads a changed file's server copy once more.
    private var merged: [String: String] = [:]
    private var lastPush = Date.distantPast
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private weak var fullSync: AnyObject?
    /// Set once a full sync starts, and kept by the running pass until it ends: the exchange after
    /// that sync waits for this pass, also when the sync itself is already over.
    private var yielding = false
    /// Whether the last pass left logs for the exchange after a full sync.
    private(set) var logsWaiting = false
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
    nonisolated private static func days(_ data: Data, key: Key, own: Bool, log: UsageLog, monthRestored: Bool) async throws -> [String: Data] {
        if let day = key.day, !monthRestored { return [day: data] }
        let first = key.month + "-01"
        let utc = StatisticsZone.calendar(zone: TimeZone(secondsFromGMT: 0)!)
        guard let start = ReadingDay.parse(first, calendar: utc),
              let daysInMonth = utc.range(of: .day, in: .month, for: start)?.count else {
            throw HttpSyncError("Invalid usage month")
        }
        let last = key.month + "-" + String(daysInMonth)
        var result: [String: Data] = [:]
        func file(_ line: Data, on day: String) { result[day, default: Data()].append(line); result[day]!.append(10) }
        let lines = data.split(separator: 10).map { Data($0) }
        var remaining: [Data: Int] = [:]
        func take(_ line: Data) -> Bool {
            guard let count = remaining[line] else { return false }
            remaining[line] = count == 1 ? nil : count - 1
            return true
        }
        // Retained day files may already contain these records, even on a day that their
        // clock does not give. Match copies one for one on their original days first.
        for line in lines { remaining[line, default: 0] += 1 }
        var scanned = 0
        for local in try await log.files(device: own ? nil : key.device, month: key.month) {
            try Task.checkCancellation()
            if remaining.isEmpty { break }
            let bytes = try await log.bytes(files: [local])
            scanned += bytes.count
            guard scanned <= UsageGzip.expandedLimit else { throw HttpSyncError("Usage log exceeds the size limit") }
            for line in bytes.split(separator: 10) where take(line) { file(line, on: local.day) }
        }
        // A retained day can arrive after its month was unpacked. Keep any matches in
        // their restored files and file only the additional events under the supplied day.
        if let day = key.day {
            for line in lines where take(line) { file(line, on: day) }
            if result.isEmpty { result[day] = Data() }
            return result
        }
        var formatters: [String: DateFormatter] = [:]
        let decoder = JSONDecoder()
        for line in lines where take(line) {
            try Task.checkCancellation()
            guard let stamp = try? decoder.decode(LineStamp.self, from: line) else {
                // Future formats may lack a timestamp we can read. Keep their bytes
                // before replacing our own month. Peer logs remain read-only.
                if own, line.contains(where: { $0 != 32 && $0 != 9 && $0 != 13 }) { file(line, on: first) }
                continue
            }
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
            file(line, on: min(last, max(first, day)))
        }
        // An empty month needs a file as well. Without one it would be read again on every pass.
        if own, result.isEmpty { result[first] = Data() }
        return result
    }
    private var generation: UInt64 = 0
    func disconnect() {
        generation &+= 1
        failures = [:]; merged = [:]; lastPush = .distantPast; logsWaiting = false
        log.disconnectPeers()
    }

    /// A new phone needs a request per device and day of history, so a full sync puts its books
    /// first and calls `run` itself after `endFullSync`. Until then its statistics exchange skips
    /// usage, and a poll reads only a few logs: it holds the statistics lane that sync waits for.
    func beginFullSync(_ transport: HttpSyncWriteTrackingTransport) { fullSync = transport; yielding = true }
    func endFullSync(_ transport: HttpSyncWriteTrackingTransport) { if fullSync === transport { fullSync = nil } }

    /// Called by the statistics lane and after a full sync. Passes never overlap.
    func run(transport: any HttpSyncKvTransport, listing: [String: HttpSyncKvKeyMeta], deviceID: String, scope: String, flush: Bool, retryFailed: Bool, stillCurrent connected: @escaping @MainActor () -> Bool = { true }) async -> [String] {
        let session = generation
        func stillCurrent() -> Bool { session == generation && connected() }
        if let fullSync, fullSync === (transport as AnyObject) { logsWaiting = true; return [] }
        if busy { await withCheckedContinuation { waiters.append($0) } }
        busy = true
        defer { if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() } }
        guard !Task.isCancelled, stillCurrent() else { return [] }
        yielding = fullSync != nil
        let now = clock(), currentDay = MangaStatisticsTracker.dateKey(for: now), currentMonth = String(currentDay.prefix(7))
        var failures = self.failures, lastPush = self.lastPush
        var errors: [String] = []
        func checkCurrent() throws {
            try Task.checkCancellation()
            guard stillCurrent() else { throw CancellationError() }
        }
        let stored = await log.loadSyncIndex()
        var index = stored ?? Index()
        var needsPeerScope = false
        do {
            try checkCurrent()
            if index.scope != scope {
                // Invalidate the previous scope *before* deleting its days. A killed or
                // cancelled pass must never make the old index vouch for a new peer.
                // On a clean install the missing index already serves as that marker.
                index = Index()
                if stored != nil {
                    try await log.saveSyncIndex(index)
                    try checkCurrent()
                }
                try await log.clearDeviceDays()
                try checkCurrent()
                index.scope = scope
                failures = [:]; merged = [:]; lastPush = .distantPast
                // A cancelled first download must leave no account marker. Set
                // ownership before the first write so a restart can still read it.
                needsPeerScope = true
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
            var daysOfListedMonths: [String: [String]] = [:]
            for (key, parsed) in keys where parsed.day != nil {
                let month = BookSyncStatistics.usageKey(device: parsed.device, period: parsed.month)
                if metas[month] != nil { daysOfListedMonths[month, default: []].append(key) }
            }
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
            var monthStamps: [String: [Substring: String]] = [:]
            func monthStamp(_ month: String, day: String) -> String? {
                if let days = monthStamps[month] { return days[day[...]] }
                var days: [Substring: String] = [:]
                for stamp in (index.stamps[month] ?? "").split(separator: "|") { days[stamp.prefix(10)] = String(stamp) }
                monthStamps[month] = days
                return days[day[...]]
            }
            var readThisPass = Set<String>(), answered = Set<String>()
            let sorted = metas.sorted(by: { $0.key < $1.key })
            // Check day files off the main actor before trusting an applied ETag.
            let applied = sorted.compactMap { key, meta -> UsageLog.CachedDays? in
                guard let etag = meta.etag, !etag.isEmpty, index.applied[key] == etag, let parsed = keys[key] else { return nil }
                var stamp = index.stamps[key]
                if parsed.device == deviceID, let day = parsed.day, parsed.month < currentMonth, index.days[key] == [day] {
                    // A day retained after compaction may have gained events from the month.
                    let month = BookSyncStatistics.usageKey(device: deviceID, period: parsed.month)
                    stamp = monthStamp(month, day: day) ?? stamp
                }
                return UsageLog.CachedDays(key: key, days: index.days[key] ?? [], device: parsed.device == deviceID ? nil : parsed.device, stamp: stamp, merged: merged[key])
            }
            let cached = await log.complete(applied)
            try checkCurrent()
            func absorb(_ fetched: HttpSyncKvFetched, key: String, parsed: Key) async throws {
                try checkCurrent()
                let own = parsed.device == deviceID
                let month = BookSyncStatistics.usageKey(device: parsed.device, period: parsed.month)
                // A current own day can still be published individually and must remain intact.
                let monthRestored = (!own || parsed.month < currentMonth) && metas[month] != nil && index.days[month] != nil
                let decode = Task.detached(priority: .utility) { [log] in
                    (try await Self.days(UsageGzip.expand(fetched.body), key: parsed, own: own, log: log, monthRestored: monthRestored), Self.hash(fetched.body))
                }
                let decoded = try await withTaskCancellationHandler { try await decode.value } onCancel: { decode.cancel() }
                try checkCurrent()
                let grouped = decoded.0
                if needsPeerScope {
                    try await log.saveSyncIndex(index)
                    try checkCurrent()
                    needsPeerScope = false
                }
                let stored = try await log.store(days: grouped, device: own ? nil : parsed.device, mergeOwn: own || daysOfListedMonths[month] != nil)
                try checkCurrent()
                index.applied[key] = fetched.etag; index.hashes[key] = decoded.1; index.days[key] = grouped.keys.sorted()
                // A complete remote history needs no rewrite for a different line order or gzip encoder.
                // Extra local days still change the full unit's stamp and trigger publication.
                if let stored { index.stamps[key] = stored.covered ? stored.stamp : nil; merged[key] = stored.stamp }
                readThisPass.insert(key); failures.removeValue(forKey: key)
            }
            var reads = 0, limited = false, cutOff = false
            for (key, meta) in sorted {
                let parsed = keys[key]!
                if cached.contains(key) { continue }
                if blocked(key, meta.etag) { continue }
                // A month is matched with the days that are here, so it waits for a day that could
                // not be fetched yet. A damaged or deleted day will never come: do not wait for it.
                if let days = daysOfListedMonths[key], days.contains(where: { !cached.contains($0) && !answered.contains($0) }) { continue }
                if yielding, reads >= Self.readsDuringFullSync { limited = true; break }
                reads += 1
                do {
                    try checkCurrent()
                    let fetched = try await BookSyncStatistics.fetchUsage(key, transport: transport)
                    answered.insert(key)
                    try await absorb(fetched, key: key, parsed: parsed)
                } catch {
                    try checkCurrent()
                    let deleted = (error as? HttpSyncError)?.skip == true
                    if deleted { answered.insert(key) }
                    fail(key, meta.etag, error, quiet: deleted)
                    cutOff = httpSyncIsCutOff(error)
                    if cutOff { break }
                }
                // iOS can end the app during a long first pass. The next one continues from here.
                if reads.isMultiple(of: Self.readsPerCheckpoint) { try? await log.saveSyncIndex(index) }
            }
            let ownFiles = try await log.ownFiles()
            try checkCurrent()
            let byMonth = Dictionary(grouping: ownFiles, by: { String($0.day.prefix(7)) })
            var units: [(key: String, files: [UsageLog.DayFile], finished: Bool)] = []
            for (month, files) in byMonth {
                if month < currentMonth { units.append((BookSyncStatistics.usageKey(device: deviceID, period: month), files, true)) }
                else { for file in files { units.append((BookSyncStatistics.usageKey(device: deviceID, period: file.day), [file], file.day < currentDay)) } }
            }
            // Nothing can clear a failure of a key that is gone, except one that is still to be sent.
            let unsent = Set(units.map(\.key))
            failures = failures.filter { metas[$0.key] != nil || unsent.contains($0.key) }
            var pushed = false
            for unit in units.sorted(by: { $0.key < $1.key }) {
                try checkCurrent()
                if cutOff { break }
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
                    var stamp = files.map(\.stamp).joined(separator: "|")
                    // Older month checkpoints can omit unknown records. Recheck before
                    // replacing a cached month, without refetching unchanged histories.
                    let changedMonth = parsed.day == nil && cached.contains(unit.key) && index.stamps[unit.key] != stamp
                    for attempt in 1...Self.maxWriteAttempts {
                        try checkCurrent()
                        // Recheck a missing target or a lost race. A month can gain whole days
                        // during the merge, so rebuild the file set before taking a new snapshot.
                        if !exists || changedMonth || attempt > 1 {
                            let latest = try await transport.getBounded(key: unit.key, maxBytes: UsageGzip.compressedLimit)
                            try checkCurrent()
                            exists = latest != nil
                            if let latest {
                                try await absorb(latest, key: unit.key, parsed: parsed)
                                files = try await log.ownFiles().filter { file in
                                    parsed.day.map { file.day == $0 } ?? file.day.hasPrefix(parsed.month + "-")
                                }
                                try checkCurrent()
                                stamp = files.map(\.stamp).joined(separator: "|")
                            }
                        }
                        guard !files.isEmpty else { break }
                        if exists, index.stamps[unit.key] == stamp { break }
                        let raw = try await log.bytes(files: files)
                        try checkCurrent()
                        let (body, hash) = try await Task.detached { let body = try UsageGzip.compress(raw); return (body, Self.hash(body)) }.value
                        try checkCurrent()
                        if !exists || index.hashes[unit.key] != hash {
                            // Only the GET we absorbed (or its verified cache entry) can authorize a replacement.
                            let condition: HttpSyncKvWriteCondition = exists ? try .matching(index.applied[unit.key] ?? "") : .absent
                            do {
                                let response = try await BookSyncStatistics.publishUsage(unit.key, body: body, condition: condition, transport: transport)
                                try checkCurrent()
                                index.applied[unit.key] = response.etag; index.hashes[unit.key] = hash; pushed = true
                            } catch let error as HttpSyncError where error.statusCode == 412 && attempt < Self.maxWriteAttempts {
                                continue
                            } catch let error as HttpSyncError where error.statusCode == nil {
                                // Core wraps a failed URLSession upload without an HTTP status.
                                // Local compression and decode errors must still affect only their own key.
                                cutOff = true
                                throw error
                            }
                        }
                        index.stamps[unit.key] = stamp; index.days[unit.key] = files.map(\.day); merged[unit.key] = stamp
                        failures.removeValue(forKey: unit.key)
                        break
                    }
                } catch { try checkCurrent(); fail(unit.key, metas[unit.key]?.etag, error); cutOff = cutOff || httpSyncIsCutOff(error) }
            }
            if pushed { lastPush = now }
            try checkCurrent()
            try await log.saveSyncIndex(index)
            guard stillCurrent() else { return [] }
            self.failures = failures; self.lastPush = lastPush; logsWaiting = limited
        } catch {
            // Logs read before a stop are already stored. After an account change they are not ours to note.
            guard stillCurrent() else { return [] }
            try? await log.saveSyncIndex(index)
            guard !Task.isCancelled, stillCurrent() else { return [] }
            errors.append(error.localizedDescription)
        }
        return errors
    }
}
