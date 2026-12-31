import Foundation

nonisolated enum UsageEventType: String, Codable, Sendable {
    case opened = "reader-opened", closed = "reader-closed"
    case started = "reading-started", stopped = "reading-stopped", page = "page-turned"
    case lookup = "word-looked-up", revealed = "bubble-revealed", translated = "bubble-translated"
    case copied = "bubble-copied", screenshot = "screenshot-translated"
}
nonisolated struct UsageEvent: Codable, Sendable {
    let at: Int64
    let utcOffset: String?
    let type: UsageEventType
    var session: String?
    var bookId: String?
    var bookTitle: String?
    var contentType: String?
    var page: Int?
    var fromPage: Int?
    var toPage: Int?
    var chapter: Int?
    var character: Int?
    var startedAt: Int64?
    var text: String?
    var term: String?
    var source: String?
    var outcome: String?
    var timeZone: String?
    var startedTimeZone: String?
    var recordedZone: TimeZone { StatisticsZone.zone(timeZone) ?? instantZone }
    var instantZone: TimeZone { Self.instantZone(timeZone: timeZone, utcOffset: utcOffset) }
    static func instantZone(timeZone: String?, utcOffset: String?) -> TimeZone {
        StatisticsZone.zone(utcOffset) ?? StatisticsZone.zone(timeZone) ?? StatisticsZone.legacyZone
    }
    var date: Date { Date(timeIntervalSince1970: Double(at) / 1000) }
}

/// One serial writer for the whole process. Reads follow pending writes, and a torn final
/// JSON line is separated before appending so it cannot swallow the next valid event.
nonisolated final class UsageLog: @unchecked Sendable {
    static let shared = UsageLog()
    let directory: URL
    private let queue = DispatchQueue(label: "hoshi.usage-log", qos: .utility)
    private struct DecodedFile {
        let stamp: HttpStatisticsPreparedBook.Stamp
        let events: [UsageEvent]
    }
    // Accessed only on queue. Keep the bounded chart window and the first log dates.
    private var decodedFiles: [URL: DecodedFile] = [:]

    init(directory: URL? = nil) {
        #if DEBUG && targetEnvironment(simulator)
        if directory == nil, let fixture = HoshiAutomation.statisticsFixtureRoot {
            self.directory = fixture.appendingPathComponent("usage-log", isDirectory: true)
            return
        }
        #endif
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("usage-log", isDirectory: true)
    }
    func append(_ event: UsageEvent) {
        queue.async { [self] in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var root = directory, values = URLResourceValues(); values.isExcludedFromBackup = true
                try root.setResourceValues(values)
                let file = directory.appendingPathComponent(ReaderDateFormatting.shared.dayKey(for: event.date, timeZone: event.instantZone) + ".ndjson")
                if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
                let handle = try FileHandle(forUpdating: file); defer { try? handle.close() }
                let size = try handle.seekToEnd()
                if size > 0 {
                    try handle.seek(toOffset: size - 1)
                    let last = try handle.read(upToCount: 1)
                    try handle.seekToEnd()
                    if last != Data([10]) { try handle.write(contentsOf: Data([10])) }
                }
                var data = try JSONEncoder().encode(event); data.append(10)
                try handle.write(contentsOf: data)
                NotificationCenter.default.post(name: .usageLogChanged, object: nil)
            } catch { /* Logging cannot interrupt reading. */ }
        }
    }
    private static func validDevice(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64 && id.contains { $0 != "." } && id.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45,46,95].contains($0) }
    }
    struct DayFile: Sendable {
        let day: String
        let file: URL
        let stamp: String
        let isEmpty: Bool

        init(day: String, file: URL) throws {
            self.day = day
            self.file = file
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate.bitPattern ?? 0
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            let number = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            stamp = "\(day):\(size):\(modified):\(number)"
            isEmpty = size == 0
        }
        /// Appending keeps the file and makes it longer. A restored log is another file or a shorter one.
        func extends(_ earlier: Substring) -> Bool {
            if earlier == stamp { return true }
            let old = earlier.split(separator: ":"), new = stamp.split(separator: ":")
            guard old.count == 4, new.count == 4, let before = UInt64(old[1]), let now = UInt64(new[1]) else { return false }
            return old[0] == new[0] && old[3] == new[3] && now > before
        }
    }
    /// What merging a copy of this device's own log left on disk.
    struct Merged: Sendable {
        /// The merged files, which hold every record of that copy.
        let stamp: String
        /// Whether the copy also held every local record, so there is nothing to upload.
        let covered: Bool
    }
    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var root = directory, values = URLResourceValues(); values.isExcludedFromBackup = true
        try root.setResourceValues(values)
    }
    /// The days that hold records. An empty file only notes that an empty server log was read, and
    /// counting it as a day would make two installations with one device ID replace each other's month forever.
    func ownFiles() async throws -> [DayFile] { try await files(device: nil, month: nil) }
    /// The days of one device that hold records, or only those of one month; `device` is nil for this device.
    func files(device: String?, month: String?) async throws -> [DayFile] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    let folder = device.map { directory.appendingPathComponent("devices").appendingPathComponent($0) } ?? directory
                    guard FileManager.default.fileExists(atPath: folder.path) else { continuation.resume(returning: []); return }
                    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                    let result = try files.filter { $0.pathExtension == "ndjson" && $0.lastPathComponent.hasPrefix(month.map { $0 + "-" } ?? "") }.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { file -> DayFile? in
                        let day = file.deletingPathExtension().lastPathComponent
                        guard day.count == 10, ReadingDay.isDay(day) else { return nil }
                        let entry = try DayFile(day: day, file: file)
                        return entry.isEmpty ? nil : entry
                    }
                    continuation.resume(returning: result)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    func bytes(files: [DayFile]) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    var result = Data()
                    for file in files {
                        let data = try Data(contentsOf: file.file)
                        guard result.count + data.count <= UsageGzip.expandedLimit else { throw HttpSyncError("Usage log exceeds the size limit") }
                        result.append(data)
                        if result.last != 10 { result.append(10) }
                    }
                    continuation.resume(returning: result)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    /// Return the merged files of this device's own log, or nil for another device's.
    /// Capture them on the writer queue so a subsequent append cannot be acknowledged by mistake.
    @discardableResult
    func store(days: [String: Data], device: String?, mergeOwn: Bool) async throws -> Merged? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Merged?, Error>) in
            queue.async { [self] in
                do {
                    try prepareDirectory()
                    let folder: URL
                    if let device {
                        guard Self.validDevice(device) else { throw HttpSyncError("Invalid usage device ID") }
                        folder = directory.appendingPathComponent("devices").appendingPathComponent(device)
                    } else { folder = directory }
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    var changed = false
                    var covered = device == nil && mergeOwn
                    var stamps: [String] = []
                    for (day, data) in days {
                        guard day.count == 10, ReadingDay.parse(day) != nil else { throw HttpSyncError("Invalid usage day") }
                        let file = folder.appendingPathComponent(day + ".ndjson")
                        let exists = FileManager.default.fileExists(atPath: file.path)
                        let old = exists ? try Data(contentsOf: file) : Data()
                        var next = data
                        if mergeOwn {
                            // Legitimate events can share an identical millisecond and payload.
                            // Match copies one for one, retaining the higher count from either log.
                            var unmatched: [Data: Int] = [:]
                            for line in old.split(separator: 10) { unmatched[Data(line), default: 0] += 1 }
                            next = old
                            if !next.isEmpty && next.last != 10 { next.append(10) }
                            for line in data.split(separator: 10) {
                                let event = Data(line)
                                if let count = unmatched[event] {
                                    unmatched[event] = count == 1 ? nil : count - 1
                                } else {
                                    next.append(event); next.append(10)
                                }
                            }
                            if !unmatched.isEmpty { covered = false }
                        }
                        // The file also records that an empty log was read.
                        if next != old || !exists { try next.write(to: file, options: .atomic) }
                        if next != old { changed = true }
                        if device == nil { stamps.append(try DayFile(day: day, file: file).stamp) }
                    }
                    if changed { NotificationCenter.default.post(name: .usageLogChanged, object: nil) }
                    continuation.resume(returning: device == nil ? Merged(stamp: stamps.sorted().joined(separator: "|"), covered: covered) : nil)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    // Checkpoints, peer writes and disconnects share one queue. A slow checkpoint
    // from an old session cannot recreate the index after disconnect has cleared it.
    private var syncIndexURL: URL { directory.appendingPathComponent(".http_sync_usage_lane.json") }

    // The chart can open before the first sync, including after an interrupted
    // disconnect. Check ownership on the log queue, even if cleanup never ran.
    private struct IndexHeader: Decodable { let scope: String }
    private var cachedPeerScope: String?
    private func canReadPeers(_ scope: String?) -> Bool {
        // Standalone journals are also used for offline statistics fixtures.
        guard let scope else { return self !== UsageLog.shared }
        guard !scope.isEmpty else { return false }
        if cachedPeerScope == nil {
            cachedPeerScope = BookStorage.load(IndexHeader.self, from: syncIndexURL)?.scope ?? ""
        }
        return cachedPeerScope == scope
    }

    func loadSyncIndex() async -> HttpUsageLane.Index? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let index = BookStorage.load(HttpUsageLane.Index.self, from: syncIndexURL)
                cachedPeerScope = index?.scope ?? ""
                continuation.resume(returning: index)
            }
        }
    }

    func saveSyncIndex(_ index: HttpUsageLane.Index) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                    let data = try encoder.encode(index)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    if (try? Data(contentsOf: syncIndexURL)) != data { try data.write(to: syncIndexURL, options: .atomic) }
                    cachedPeerScope = index.scope
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func removeDeviceDays() throws {
        let folder = directory.appendingPathComponent("devices")
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        decodedFiles.removeAll()
        NotificationCenter.default.post(name: .usageLogChanged, object: nil)
    }

    /// Enqueue cleanup before returning from the account change, ahead of new reads.
    /// Only other devices' files are disposable. This device's journal stays intact.
    func disconnectPeers() {
        queue.async { [self] in
            cachedPeerScope = ""
            try? FileManager.default.removeItem(at: syncIndexURL)
            try? removeDeviceDays()
        }
    }

    func clearDeviceDays() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    try removeDeviceDays()
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    /// A synchronized key and the day files it was unpacked into; `device` is nil for this device.
    struct CachedDays: Sendable {
        let key: String
        let days: [String]
        let device: String?
        let stamp: String?
        /// This device's files when this process last merged or uploaded the key.
        let merged: String?
    }
    /// The keys whose day files are all still present, checked on the log's own queue.
    func complete(_ entries: [CachedDays]) async -> Set<String> {
        guard !entries.isEmpty else { return [] }
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: Set(entries.filter { entry in
                    if let device = entry.device { return hasDeviceDays(entry.days, device: device) }
                    // This device can replace its own remote copy. Re-merge it after a restore,
                    // even if every day still exists and the server ETag has not changed.
                    guard !entry.days.isEmpty, let current = try? entry.days.map({ day in
                        try DayFile(day: day, file: directory.appendingPathComponent(day + ".ndjson"))
                    }) else { return false }
                    if let stamp = entry.stamp, current.map(\.stamp).joined(separator: "|") == stamp { return true }
                    // Reading only appends to the files, which then still hold all of the server's copy.
                    guard let merged = entry.merged?.split(separator: "|"), merged.count == current.count else { return false }
                    return zip(current, merged).allSatisfy { $0.extends($1) }
                }.map(\.key)))
            }
        }
    }
    func hasDeviceDays(_ days: [String], device: String) -> Bool {
        days.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent("devices").appendingPathComponent(device).appendingPathComponent($0 + ".ndjson").path) }
    }
    func read(historyDays: Int = 92, now: Date = .now, resetHour: Int = 0,
              historyCalendar: Calendar = StatisticsZone.historyCalendar, peerScope: String? = nil) async -> (events: [UsageEvent], firstDayKey: String?) {
        let cutover = ReadingDay.travelCutover(resetHour: resetHour, historyCalendar: historyCalendar)
        return await withCheckedContinuation { continuation in
            // Statistics is on screen and waits for this. The log's own priority is for events that
            // nobody waits for: on a busy device today's activity came seconds after the rest.
            queue.async(qos: .userInitiated, flags: .enforceQoS) { [self] in
                var folders: [(URL, String)] = [(directory, "local")]
                if canReadPeers(peerScope) {
                    let devices = directory.appendingPathComponent("devices")
                    for folder in (try? FileManager.default.contentsOfDirectory(at: devices, includingPropertiesForKeys: nil)) ?? [] where Self.validDevice(folder.lastPathComponent) {
                        folders.append((folder, "device:" + folder.lastPathComponent))
                    }
                }
                // Adjacent files can contain overnight spans or pre-update events saved after a zone change.
                let since = StatisticsZone.calendar.date(byAdding: .day, value: -(historyDays + 4), to: now) ?? now
                let sinceKey = ReadingDay.key(since)
                var events: [UsageEvent] = [], firstDayKey: String?
                var retained: [URL: DecodedFile] = [:]
                for (folder, namespace) in folders {
                    let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "ndjson" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
                    // An empty file, or one with no event this version knows, has no first day.
                    var dated = 0
                    for file in files {
                        guard file.deletingPathExtension().lastPathComponent >= sinceKey || dated < 3,
                              let stamp = HttpStatisticsPreparedBook.Stamp.read(file) else { continue }
                        let decoded = decodedFiles[file].flatMap { $0.stamp == stamp ? $0 : nil }
                            ?? Self.decode(file, stamp: stamp, namespace: namespace)
                        guard let decoded else { continue }
                        retained[file] = decoded
                        if dated < 3, !decoded.events.isEmpty {
                            dated += 1
                            for event in decoded.events {
                                let calendar = event.date < cutover ? historyCalendar : StatisticsZone.calendar(zone: event.instantZone)
                                let localDay = ReadingDay.date(at: event.date, resetHour: resetHour, calendar: calendar)
                                let key = ReaderDateFormatting.shared.dayKey(for: localDay, timeZone: calendar.timeZone)
                                firstDayKey = min(firstDayKey ?? key, key)
                            }
                        }
                        events.append(contentsOf: decoded.events.lazy.filter { $0.date >= since })
                    }
                }
                decodedFiles = retained
                continuation.resume(returning: (events.sorted { $0.at == $1.at ? ($0.session ?? "") < ($1.session ?? "") : $0.at < $1.at }, firstDayKey))
            }
        }
    }

    private static func decode(_ file: URL, stamp: HttpStatisticsPreparedBook.Stamp, namespace: String) -> DecodedFile? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let decoder = JSONDecoder()
        var events: [UsageEvent] = [], pending = Data()
        do {
            while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                pending.append(chunk)
                while let end = pending.firstIndex(of: 10) {
                    if var event = try? decoder.decode(UsageEvent.self, from: pending[..<end]) {
                        event.session = namespace + "|" + (event.session ?? "")
                        events.append(event)
                    }
                    pending.removeSubrange(...end)
                }
                if pending.count > 1024 * 1024 { pending.removeAll() }
            }
            return DecodedFile(stamp: stamp, events: events)
        } catch { return nil }
    }
}

extension Notification.Name {
    nonisolated static let usageLogChanged = Notification.Name("usageLogChanged")
}

@MainActor final class ReaderUsageSession {
    let id = UUID().uuidString
    let book: BookMetadata
    private let log: UsageLog
    private let openedAt = Date()
    private var readingStart: (date: Date, zone: TimeZone)?
    private var closed = false
    private var revealed: Set<String> = []
    init(book: BookMetadata, log: UsageLog = .shared) {
        self.book = book; self.log = log
        record(.opened)
    }
    func reading(_ active: Bool) {
        guard !closed else { return }
        if active {
            guard readingStart == nil else { return }
            let now = Date(), zone = TimeZone.current
            readingStart = (now, zone)
            record(.started, now: now, timeZone: zone)
        } else {
            guard let start = readingStart else { return }
            readingStart = nil
            record(.stopped, startedAt: start.date, startedTimeZone: start.zone.identifier)
        }
    }
    func close() {
        guard !closed else { return }
        reading(false); record(.closed, startedAt: openedAt); closed = true
    }
    func reveal(text: String, block: String?, page: Int) {
        if let block, !block.isEmpty, !revealed.insert(block).inserted { return }
        record(.revealed, text: text, page: page)
    }
    func record(_ type: UsageEventType, text: String? = nil, term: String? = nil, source: String? = nil,
                found: Bool? = nil, page: Int? = nil, from: Int? = nil, to: Int? = nil,
                chapter: Int? = nil, character: Int? = nil, startedAt: Date? = nil, now: Date = .now,
                timeZone: TimeZone = .current, startedTimeZone: String? = nil) {
        guard !closed else { return }
        if type != .started, type != .stopped, let start = readingStart, now > start.date, start.zone != timeZone {
            // The first event observed on the new clock closes the old span.
            readingStart = (now, timeZone)
            record(.stopped, startedAt: start.date, now: now, timeZone: start.zone, startedTimeZone: start.zone.identifier)
            record(.started, now: now, timeZone: timeZone)
        }
        log.append(UsageEvent(at: Int64(now.timeIntervalSince1970 * 1000), utcOffset: ReaderDateFormatting.utcOffset(for: now, timeZone: timeZone), type: type,
            session: id, bookId: book.id.uuidString, bookTitle: book.title,
            contentType: book.resolvedContentType == .mokuro ? "manga" : "epub", page: page, fromPage: from, toPage: to,
            chapter: chapter, character: character, startedAt: startedAt.map { Int64($0.timeIntervalSince1970 * 1000) },
            text: text.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500)) },
            term: term.map { String($0.prefix(500)) }, source: source, outcome: found.map { $0 ? "found" : "not-found" },
            timeZone: timeZone.identifier, startedTimeZone: startedTimeZone))
    }
}
