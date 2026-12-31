import Foundation
import CryptoKit

/// One cumulative row set per book and date. Book titles, files, bookmarks, account details
/// and device names never enter the private CloudKit record.
nonisolated struct ICloudStatisticsDay: Codable, Equatable, Sendable {
    var version = 1
    private(set) var book: String
    let date: String
    let manga: Bool
    var reading: [Statistics]
    var text: [MangaTextStatistic]

    // Keep existing record names. Only a same-day collision needs another
    // record. Its link to the original is also a digest, never a title or ID.
    private(set) var primaryBook: String?
    var group: String { primaryBook ?? book }
    var key: String { book + "." + date }

    private static func alternateKey(_ digest: String, manga: Bool) -> String {
        bookKey(digest + (manga ? ":mokuro" : ":epub"))
    }

    func alternateEdition() throws -> Self {
        guard primaryBook == nil else { throw ICloudStatisticsError.invalidData }
        var other = self
        other.primaryBook = book
        other.book = Self.alternateKey(book, manga: manga)
        return other
    }

    /// Preserve whichever format already owns the original record, including
    /// when two formerly separate libraries are synced for the first time.
    static func uploads(_ local: [Self], matching cache: [String: Self]) throws -> [Self] {
        var rows: [String: Self] = [:]
        for day in local {
            let existing = rows[day.key] ?? cache[day.key]
            let value: Self
            if let existing, existing.manga != day.manga { value = try day.alternateEdition() }
            else { value = day }
            if let stored = cache[value.key], stored.manga != value.manga || stored.group != value.group {
                throw ICloudStatisticsError.invalidData
            }
            rows[value.key] = rows[value.key]?.merging(value) ?? value
        }
        return Array(rows.values)
    }

    static func bookKey(_ syncID: String) -> String {
        SHA256.hash(data: Data(syncID.utf8)).lowercaseHex
    }

    static func days(book: String, manga: Bool, reading: [Statistics], text: [MangaTextStatistic]) -> [Self] {
        let byDate = Dictionary(grouping: reading, by: \.dateKey)
        let textByDate = Dictionary(grouping: text, by: \.dateKey)
        return Set(byDate.keys).union(textByDate.keys).compactMap { date in
            guard ReadingDay.parse(date) != nil else { return nil }
            return Self(book: book, date: date, manga: manga,
                        reading: Statistics.merged((byDate[date] ?? []).map { $0.forPrivateCloud }),
                        text: MangaTextStatistic.merged((textByDate[date] ?? []).map {
                            var row = $0; row.deviceName = nil; return row
                        }))
        }
    }

    /// Unknown-format history can arrive via Book Sync before a book is installed.
    /// Match only a complete row after the same redaction as an upload. Date and
    /// device alone could belong to a different edition read on the same day.
    static func unmatchedHistory(_ local: [Statistics], against days: [Self]) -> [Statistics] {
        guard !local.isEmpty, !days.isEmpty else { return local }
        let cloud = Dictionary(grouping: days.flatMap(\.reading), by: \.key)
        return local.filter { row in
            cloud[row.key]?.contains(row.forPrivateCloud) != true
        }
    }

    func merging(_ other: Self) -> Self {
        guard key == other.key, manga == other.manga, group == other.group else { return self }
        var result = self
        result.reading = Statistics.merged(reading + other.reading)
        result.text = MangaTextStatistic.merged(text + other.text)
        return result
    }

    static func decode(_ data: Data, key: String) throws -> Self {
        let day = try JSONDecoder().decode(Self.self, from: data)
        guard day.version == 1, day.key == key, day.book.utf8.count == 64,
              day.book.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              ReadingDay.parse(day.date) != nil,
              day.reading.allSatisfy({ $0.dateKey == day.date && $0.title.isEmpty && $0.deviceName == nil }),
              day.text.allSatisfy({ $0.dateKey == day.date && $0.deviceName == nil }) else {
            throw ICloudStatisticsError.invalidData
        }
        if let primary = day.primaryBook {
            guard primary.utf8.count == 64,
                  primary.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  day.book == alternateKey(primary, manga: day.manga) else {
                throw ICloudStatisticsError.invalidData
            }
        }
        return day
    }

    /// Reread only changed local files while the app is running. Each complete record stands
    /// alone, so a damaged sidecar can be retried without blocking the rest of the library.
    struct LocalScan: Sendable {
        var books: [String: (stamp: String, days: [ICloudStatisticsDay])] = [:]
        var incomplete = false
        var waitingForFormat = false
        var days: [ICloudStatisticsDay] { books.values.flatMap(\.days) }
    }

    @concurrent static func localDays(directory: URL, previous: LocalScan) async throws -> LocalScan {
        guard FileManager.default.fileExists(atPath: directory.path) else { return LocalScan() }
        var disk = await HttpStatisticsDisk.read(booksDirectory: directory, stateFile: HttpReadingStatisticsSync.stateFile, includeEditions: true)
        if disk.needsAbsorb {
            _ = try await StatisticsHistory.roots(directory: directory)
            // Reinstalling the primary edition can move the other retained history.
            disk = await HttpStatisticsDisk.read(booksDirectory: directory, stateFile: HttpReadingStatisticsSync.stateFile, includeEditions: true)
        }
        return try await localDays(from: disk, previous: previous)
    }

    @concurrent static func localDays(from disk: HttpStatisticsDisk, previous: LocalScan) async throws -> LocalScan {
        var scan = LocalScan(incomplete: disk.needsAbsorb || !disk.errors.isEmpty)
        for item in disk.roots {
            try Task.checkCancellation()
            guard item.isCurrent else { scan.incomplete = true; continue }
            let stamp = disk.stamps[item.statisticsKey] ?? ""
            if !disk.needsAbsorb, let earlier = previous.books[item.statisticsKey], earlier.stamp == stamp {
                scan.books[item.statisticsKey] = earlier
                continue
            }
            do {
                let fm = FileManager.default
                let readingURL = item.root.appendingPathComponent(FileNames.statistics)
                let textURL = item.root.appendingPathComponent(FileNames.mangaStatistics)
                guard fm.fileExists(atPath: readingURL.path) || fm.fileExists(atPath: textURL.path) else { continue }
                if !fm.fileExists(atPath: item.root.appendingPathComponent(ReadingStatisticsStore.migration).path) {
                    try await MainActor.run {
                        guard item.isCurrent else { throw ICloudStatisticsError.unreadableLocalHistory }
                        try ReadingStatisticsStore.migrate(root: item.root)
                    }
                }
                // Absorbing the primary can move its sibling into this path during the scan.
                let folder = HttpStatisticsPreparedBook.Stamp.read(item.root)
                let reading = fm.fileExists(atPath: readingURL.path) ? try JSONDecoder().decode([Statistics].self, from: Data(contentsOf: readingURL)) : []
                let text = fm.fileExists(atPath: textURL.path) ? try JSONDecoder().decode([MangaTextStatistic].self, from: Data(contentsOf: textURL)) : []
                guard let folder, folder == HttpStatisticsPreparedBook.Stamp.read(item.root), item.isCurrent else {
                    scan.incomplete = true
                    continue
                }
                // Legacy reading-only histories have no format. Publishing one as an EPUB
                // would duplicate those rows if a manga later absorbs it.
                guard let format = item.contentType else {
                    if !reading.isEmpty || !text.isEmpty { scan.waitingForFormat = true }
                    continue
                }
                let days = days(book: bookKey(item.syncId), manga: format == .mokuro, reading: reading, text: text)
                scan.books[item.statisticsKey] = (stamp, days)
            } catch { scan.incomplete = true }
        }
        return scan
    }
}

private nonisolated extension Statistics {
    var forPrivateCloud: Self {
        Self(title: "", dateKey: dateKey, charactersRead: charactersRead, readingTime: readingTime,
             minReadingSpeed: minReadingSpeed, altMinReadingSpeed: altMinReadingSpeed, lastReadingSpeed: lastReadingSpeed,
             maxReadingSpeed: maxReadingSpeed, lastStatisticModified: lastStatisticModified,
             deviceId: deviceId, deviceName: nil, readingTimeByHour: readingTimeByHour, timeZone: timeZone,
             readingTimeByZone: readingTimeByZone, importedBaseline: importedBaseline, mangaPageSeconds: mangaPageSeconds)
    }
}

nonisolated enum ICloudStatisticsError: LocalizedError {
    case invalidData, unreadableLocalHistory, unavailable, signedOut, accountChanged
    var errorDescription: String? {
        switch self {
        case .invalidData: "An iCloud statistics record could not be read. Update the app and try again."
        case .unreadableLocalHistory: "Some local reading history could not be read. Your history is still on this device."
        case .unavailable: "iCloud is unavailable. Your reading history will sync when it reconnects."
        case .signedOut: "Sign in to iCloud in Settings to sync reading statistics."
        case .accountChanged: "Your iCloud account changed. Turn sync on to use the new account."
        }
    }
}
