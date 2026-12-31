import Foundation
import CryptoKit

nonisolated struct StatisticsHistoryInfo: Codable, Sendable {
    var syncId: String
    var title: String?
    var contentType: ContentType?
    var progress: Double?
}
nonisolated struct StatisticsRoot: Sendable {
    var syncId: String
    var root: URL
    var title: String?
    var contentType: ContentType?
    var book: BookMetadata?

    // A retained folder can be promoted into the exact path just vacated
    // by a different edition. Re-read identity before acting after an await.
    nonisolated var isCurrent: Bool {
        if let book {
            guard let current = BookStorage.load(BookMetadata.self, from: root.appendingPathComponent(FileNames.metadata)) else { return false }
            return current.id == book.id && current.syncId == book.syncId &&
                (current.syncId != nil || current.title == book.title) && ContentType.detect(bookDir: root) == contentType
        }
        guard let info = StatisticsHistory.info(root) else { return false }
        return info.syncId == syncId && info.contentType == contentType
    }

    // The transport uses one title ID. The stats UI can show two deleted
    // editions with that ID, each with its own stable identity and totals.
    var statisticsKey: String {
        guard book == nil, let contentType else { return syncId }
        return "@\(contentType.rawValue):\(syncId)"
    }
}

/// History belongs to the reader. Hidden folders travel with Books backups but stay off the shelf.
@MainActor enum StatisticsHistory {
    nonisolated static let directoryName = ".reading_history"
    nonisolated static func validID(_ id: String) -> Bool {
        BookSyncStatistics.validID(id)
    }
    private nonisolated static func readInfo(_ root: URL) throws -> StatisticsHistoryInfo {
        let data = try Data(contentsOf: root.appendingPathComponent("history.json"))
        var value = try JSONDecoder().decode(StatisticsHistoryInfo.self, from: data)
        // Old backups can omit the format. A nonempty manga text history is
        // positive evidence, unlike the empty sidecar written for novels too.
        if value.contentType == nil {
            do {
                if try !ReadingStatisticsStore.strictText(root: root).isEmpty { value.contentType = .mokuro }
            } catch {
                // Keep the descriptor in place until its edition can be read.
                throw HttpSyncError("Could not verify manga history for \(value.syncId)")
            }
        }
        return value
    }

    nonisolated static func info(_ root: URL) -> StatisticsHistoryInfo? {
        try? readInfo(root)
    }
    // A sync ID can be reused by a book of the other format. Keep both
    // histories separate, preserving the original location for older clients.
    nonisolated static func alternate(_ history: URL, _ type: ContentType) -> URL {
        // @ is not a valid sync ID, so neither history scanner treats this
        // container as a book, including when a book has a dot-prefixed ID.
        history.deletingLastPathComponent().appendingPathComponent("@editions")
            .appendingPathComponent(type.rawValue).appendingPathComponent(history.lastPathComponent)
    }

    // A termination after merging the primary and before promoting its
    // sibling can leave only the alternate directory on disk.
    private static func recoverPrimary(_ primary: URL) throws {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: primary.path) else { return }
        for type in [ContentType.epub, .mokuro] {
            let sibling = alternate(primary, type)
            guard manager.fileExists(atPath: sibling.path) else { continue }
            let value = try readInfo(sibling)
            if value.syncId == primary.lastPathComponent, value.contentType == type {
                try manager.moveItem(at: sibling, to: primary)
                return
            }
        }
    }

    static func historyRoot(_ id: String, title: String? = nil, type: ContentType? = nil, directory: URL? = nil) throws -> URL {
        guard validID(id) else { throw HttpSyncError("Invalid statistics book ID") }
        let books = try directory ?? BookStorage.getBooksDirectory()
        var root = books.appendingPathComponent(directoryName).appendingPathComponent(id)
        let manager = FileManager.default
        // Preserve unidentifiable rows, but propagate temporary I/O failures.
        // Repair the primary before looking for an existing alternate edition.
        func validated(_ folder: URL, requiring format: ContentType? = nil) throws -> StatisticsHistoryInfo? {
            guard manager.fileExists(atPath: folder.path) else { return nil }
            do {
                let value = try readInfo(folder)
                if value.syncId == id && (format == nil || value.contentType == format) { return value }
            } catch is DecodingError {
            } catch CocoaError.fileReadNoSuchFile {
            } catch CocoaError.fileNoSuchFile {
            }
            let backup = books.appendingPathComponent(directoryName).appendingPathComponent("@recovery")
            try manager.createDirectory(at: backup, withIntermediateDirectories: true)
            try manager.moveItem(at: folder, to: backup.appendingPathComponent(UUID().uuidString))
            return nil
        }
        var retained = try validated(root)
        if retained == nil {
            try recoverPrimary(root)
            retained = try validated(root)
        }
        if let type, let previous = retained?.contentType, previous != type {
            root = alternate(root, type)
            retained = try validated(root, requiring: type)
        }
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        var value = retained ?? StatisticsHistoryInfo(syncId: id)
        if let title, !title.isEmpty { value.title = title }
        if let type { value.contentType = type }
        try BookStorage.save(value, inside: root, as: "history.json")
        // Received history must never be attributed to this installation by the legacy migration.
        try Data().write(to: root.appendingPathComponent(".statistics_devices_v2"), options: .atomic)
        return root
    }
    static func roots(directory: URL? = nil, onError: ((String, Error) -> Void)? = nil) throws -> [StatisticsRoot] {
        let books = try directory ?? BookStorage.getBooksDirectory()
        let foldersOnShelf: [URL]
        do { foldersOnShelf = try FileManager.default.contentsOfDirectory(at: books, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) }
        catch { if let onError { onError("Books", error); foldersOnShelf = [] } else { throw error } }
        var library: [BookMetadata] = []
        for folder in foldersOnShelf {
            if var book = BookStorage.loadMetadata(root: folder) {
                book.contentType = ContentType.detect(bookDir: folder)
                library.append(book)
            }
            else if FileManager.default.fileExists(atPath: folder.appendingPathComponent(FileNames.metadata).path) || FileManager.default.fileExists(atPath: folder.appendingPathComponent(FileNames.statistics).path) {
                let error = HttpSyncError("Unreadable book metadata at \(folder.lastPathComponent)")
                if let onError { onError(folder.lastPathComponent, error) } else { throw error }
            }
        }
        var installed: [String: StatisticsRoot] = [:]
        for book in library {
            guard let id = syncId(for: book), let folder = book.folder else { continue }
            installed[id] = StatisticsRoot(syncId: id, root: books.appendingPathComponent(folder), title: book.title, contentType: book.resolvedContentType, book: book)
        }
        let parent = books.appendingPathComponent(directoryName)
        let folders: [URL]
        if FileManager.default.fileExists(atPath: parent.path) {
            do {
                let alternates = parent.appendingPathComponent("@editions")
                if FileManager.default.fileExists(atPath: alternates.path) {
                    for format in [ContentType.epub, .mokuro] {
                        let subdir = alternates.appendingPathComponent(format.rawValue)
                        guard FileManager.default.fileExists(atPath: subdir.path) else { continue }
                        for id in try FileManager.default.contentsOfDirectory(atPath: subdir.path) where validID(id) {
                            try recoverPrimary(parent.appendingPathComponent(id))
                        }
                    }
                }
                folders = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isDirectoryKey])
            }
            catch { if let onError { onError(directoryName, error); folders = [] } else { throw error } }
        } else { folders = [] }
        for folder in folders {
            guard validID(folder.lastPathComponent) else { continue }
            guard let value = info(folder), value.syncId == folder.lastPathComponent else {
                let error = HttpSyncError("Unreadable retained history at \(folder.lastPathComponent)")
                if let onError { onError(folder.lastPathComponent, error); continue } else { throw error }
            }
            if let local = installed[value.syncId] {
                do { try absorb(history: folder, into: local.root) }
                catch { if let onError { onError(value.syncId, error) } else { throw error } }
            }
            else {
                installed[value.syncId] = StatisticsRoot(syncId: value.syncId, root: folder, title: value.title, contentType: value.contentType, book: nil)
            }
        }
        return installed.values.sorted { $0.syncId < $1.syncId }
    }
    static func absorb(history: URL, into root: URL) throws {
        guard let book = BookStorage.loadMetadata(root: root), let id = syncId(for: book),
              let retained = info(history), retained.syncId == id else { return }
        let edition = ContentType.detect(bookDir: root)
        if let previous = retained.contentType, previous != edition {
            let matching = alternate(history, edition)
            guard let other = info(matching), other.syncId == id, other.contentType == edition else { return }
            try merge(history: matching, into: root)
            return
        }
        try merge(history: history, into: root)
        // If the original returns, promote the other history into its place.
        let other = alternate(history, edition == .epub ? .mokuro : .epub)
        if FileManager.default.fileExists(atPath: other.path) {
            try FileManager.default.moveItem(at: other, to: history)
        }
    }
    private static func merge(history: URL, into root: URL) throws {
        try ReadingStatisticsStore.migrate(root: root)
        let reading = Statistics.merged(try ReadingStatisticsStore.strictReading(root: history) + ReadingStatisticsStore.strictReading(root: root))
        let text = MangaTextStatistic.merged(try ReadingStatisticsStore.strictText(root: history) + ReadingStatisticsStore.strictText(root: root))
        try BookStorage.save(reading, inside: root, as: FileNames.statistics)
        if !text.isEmpty { try BookStorage.save(text, inside: root, as: FileNames.mangaStatistics) }
        try FileManager.default.removeItem(at: history)
    }
    static func absorbIfPresent(root: URL) throws {
        guard let book = BookStorage.loadMetadata(root: root), let id = syncId(for: book) else { return }
        let history = try BookStorage.getBooksDirectory().appendingPathComponent(directoryName).appendingPathComponent(id)
        if !FileManager.default.fileExists(atPath: history.path) {
            // Normal reads with no saved history should not decode missing files.
            guard FileManager.default.fileExists(atPath: alternate(history, ContentType.detect(bookDir: root)).path) else { return }
            try recoverPrimary(history)
        }
        try absorb(history: history, into: root)
    }
    static func retain(root: URL) throws {
        guard let book = BookStorage.loadMetadata(root: root), let id = syncId(for: book) else { return }
        // Retaining runs before every deletion. A sidecar that cannot be decoded must not make
        // its book impossible to delete, here or when another device removed it: the file is
        // copied aside for recovery and the history that can be read is kept.
        do { try ReadingStatisticsStore.migrate(root: root) } catch is DecodingError {}
        var unreadable = false
        let reading = try ReadingStatisticsStore.preserveUnreadable(root: root, filename: FileNames.statistics, recovered: &unreadable) {
            try ReadingStatisticsStore.strictReading(root: root)
        }
        let text = try ReadingStatisticsStore.preserveUnreadable(root: root, filename: FileNames.mangaStatistics, recovered: &unreadable) {
            try ReadingStatisticsStore.strictText(root: root)
        }
        guard !reading.isEmpty || !text.isEmpty else { return }
        let type = ContentType.detect(bookDir: root)
        let kept = try historyRoot(id, title: book.title, type: type)
        try BookStorage.save(Statistics.merged(reading + (try ReadingStatisticsStore.strictReading(root: kept))), inside: kept, as: FileNames.statistics)
        try BookStorage.save(MangaTextStatistic.merged(text + (try ReadingStatisticsStore.strictText(root: kept))), inside: kept, as: FileNames.mangaStatistics)
        guard var value = info(kept), value.syncId == id, value.contentType == type else {
            throw HttpSyncError("Could not verify retained history for \(id)")
        }
        let bookmark = BookStorage.loadBookmark(root: root)
        if let total = BookStorage.loadBookInfo(root: root)?.characterCount, total > 0, let bookmark {
            value.progress = Double(bookmark.characterCount) / Double(total)
        } else if type == .mokuro { value.progress = bookmark?.progress }
        try BookStorage.save(value, inside: kept, as: "history.json")
    }
    nonisolated static func metadata(for root: StatisticsRoot) -> BookMetadata {
        if let book = root.book { return book }
        // Deterministic detail-page identity survives reloads and app restarts.
        let bytes = Array(SHA256.hash(data: Data(root.statisticsKey.utf8)).prefix(16))
        let id = UUID(uuid: (bytes[0],bytes[1],bytes[2],bytes[3],bytes[4],bytes[5],bytes[6],bytes[7],bytes[8],bytes[9],bytes[10],bytes[11],bytes[12],bytes[13],bytes[14],bytes[15]))
        return BookMetadata(id: id, title: root.title ?? root.syncId, cover: nil, folder: nil, lastAccess: .distantPast, contentType: root.contentType, syncId: root.syncId)
    }
}
