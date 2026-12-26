import Foundation

nonisolated struct ReadingStatisticsBlob: Codable {
    var version = 2
    var syncId: String
    var entries: [Statistics]
}
nonisolated struct MangaStatisticsBlob: Codable {
    var version = 2
    var syncId: String
    var entries: [MangaTextStatistic]
}

/// Serializes each book's read/merge/write exchange across manual sync and reader pushes.
@MainActor final class HttpReadingStatisticsSync {
    static let shared = HttpReadingStatisticsSync()
    nonisolated static let stateFile = ".http_sync_statistics_state.json"
    private typealias Stamp = BookSyncStatistics.Stamp
    private var busy: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func schedule(root: URL, delay: Duration = .seconds(30)) {
        HttpStatisticsLane.shared.schedule(flush: delay < .seconds(30))
    }

    /// Whether the book needed any exchange: false when its rows and the server's copy were as
    /// the last exchange left them, with nothing waiting to upload.
    @discardableResult
    func exchange(root: URL, syncId: String, transport: any HttpSyncKvTransport, listing: [String: HttpSyncKvKeyMeta]? = nil, uploadLocal: Bool = true, stillCurrent: @escaping @MainActor () -> Bool = { true }) async throws -> Bool {
        let lock = root.standardizedFileURL.path
        if busy.contains(lock) { await withCheckedContinuation { waiters[lock, default: []].append($0) } }
        busy.insert(lock)
        defer {
            if var pending = waiters[lock], !pending.isEmpty {
                let next = pending.removeFirst(); waiters[lock] = pending; next.resume()
            } else { busy.remove(lock) }
        }
        try checkCurrent(stillCurrent)
        let unchanged = await Self.isUnchanged(root: root, id: syncId, listing: listing, uploadLocal: uploadLocal)
        try checkCurrent(stillCurrent)
        guard !unchanged, FileManager.default.fileExists(atPath: root.path) else { return false }
        try ReadingStatisticsStore.migrate(root: root)
        var exchanged = false
        var oversizedReading: HttpSyncError?
        do {
            exchanged = try await exchangeReading(root: root, id: syncId, transport: transport, listing: listing, uploadLocal: uploadLocal, stillCurrent: stillCurrent)
        } catch let error as HttpSyncError where error.oversizedStatisticsWrite {
            // The merged rows are already safe on disk. Give the independent text key
            // its turn before reporting the refused upload, without acknowledging it.
            oversizedReading = error
        }
        try checkCurrent(stillCurrent)
        if ReadingStatisticsStore.contentType(root: root) == .mokuro {
            exchanged = try await exchangeText(root: root, id: syncId, transport: transport, listing: listing, uploadLocal: uploadLocal, stillCurrent: stillCurrent) || exchanged
            try checkCurrent(stillCurrent)
        }
        if let oversizedReading { throw oversizedReading }
        return exchanged
    }

    /// Whether the book needs no exchange, read off the main thread. A pass goes through every
    /// book, and one after a big sync finds nothing to do in any of them. Without a request to wait
    /// for they all ran in one go on the main thread, and the shelf stood still meanwhile.
    @concurrent private nonisolated static func isUnchanged(root: URL, id: String, listing: [String: HttpSyncKvKeyMeta]?, uploadLocal: Bool) async -> Bool {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent(ReadingStatisticsStore.migration).path) else { return false }
        let state = BookStorage.load([String: Stamp].self, from: root.appendingPathComponent(stateFile)) ?? [:]
        func isUnchanged<T>(_ key: String, _ rows: [T], _ body: Data) -> Bool {
            BookSyncStatistics.pendingUpload(key: key, hasRows: !rows.isEmpty, localHash: BookSyncStatistics.hash(body), old: state[key], listing: listing, uploadLocal: uploadLocal) == false
        }
        do {
            let reading = try ReadingStatisticsStore.strictReading(root: root)
            guard isUnchanged(BookSyncStatistics.legacyKey(id, manga: false), reading, try encode(ReadingStatisticsBlob(syncId: id, entries: reading))) else { return false }
            guard ReadingStatisticsStore.contentType(root: root) == .mokuro else { return true }
            let text = try ReadingStatisticsStore.strictText(root: root)
            return isUnchanged(BookSyncStatistics.legacyKey(id, manga: true), text, try encode(MangaStatisticsBlob(syncId: id, entries: text)))
        } catch { return false } // The exchange itself reports what cannot be read.
    }

    private func exchangeReading(root: URL, id: String, transport: any HttpSyncKvTransport, listing: [String: HttpSyncKvKeyMeta]?, uploadLocal: Bool, stillCurrent: @escaping @MainActor () -> Bool) async throws -> Bool {
        try await exchangeRows(root: root, key: BookSyncStatistics.legacyKey(id, manga: false), transport: transport, listing: listing, uploadLocal: uploadLocal, stillCurrent: stillCurrent,
            load: { try ReadingStatisticsStore.strictReading(root: root) },
            save: { try ReadingStatisticsStore.save($0, root: root, scheduleSync: false) },
            merge: Statistics.merged, mergeConflicts: { latest, remote, document in
                StatisticsMerge.legacyReading(latest, remote, localDocument: {
                    try? Data(contentsOf: root.appendingPathComponent(FileNames.statistics))
                }, receivedDocument: document)
            },
            encode: { try Self.encode(ReadingStatisticsBlob(syncId: id, entries: $0)) },
            decode: { data in
                let blob = try JSONDecoder().decode(ReadingStatisticsBlob.self, from: data)
                if blob.version > 2 { throw HttpSyncError("Statistics need a newer app", skip: true) }
                guard (1...2).contains(blob.version), blob.syncId == id else { throw HttpSyncError("Unsupported reading statistics for \(id)") }
                return blob.entries
            })
    }
    private func exchangeText(root: URL, id: String, transport: any HttpSyncKvTransport, listing: [String: HttpSyncKvKeyMeta]?, uploadLocal: Bool, stillCurrent: @escaping @MainActor () -> Bool) async throws -> Bool {
        try await exchangeRows(root: root, key: BookSyncStatistics.legacyKey(id, manga: true), transport: transport, listing: listing, uploadLocal: uploadLocal, stillCurrent: stillCurrent,
            load: { try ReadingStatisticsStore.strictText(root: root) },
            save: { try ReadingStatisticsStore.saveText($0, root: root, scheduleSync: false) },
            merge: MangaTextStatistic.merged, mergeConflicts: { latest, remote, _ in
                MangaTextStatistic.mergedLegacy(latest + remote)
            },
            encode: { try Self.encode(MangaStatisticsBlob(syncId: id, entries: $0)) },
            decode: { data in
                let blob = try JSONDecoder().decode(MangaStatisticsBlob.self, from: data)
                if blob.version > 2 { throw HttpSyncError("Statistics need a newer app", skip: true) }
                guard (1...2).contains(blob.version), blob.syncId == id else { throw HttpSyncError("Unsupported manga statistics for \(id)") }
                return blob.entries
            })
    }
    private func checkCurrent(_ stillCurrent: @MainActor () -> Bool) throws {
        try Task.checkCancellation()
        guard stillCurrent() else { throw CancellationError() }
    }

    func pushLocalChanges(transport: any HttpSyncKvTransport, listing: [String: HttpSyncKvKeyMeta]? = nil) async -> [String] {
        do {
            let directory = try BookStorage.getBooksDirectory()
            let roots = try BookStorage.loadAllBooks().compactMap { book -> (root: URL, syncId: String)? in
                guard let folder = book.folder, let id = syncId(for: book) else { return nil }
                return (directory.appendingPathComponent(folder), id)
            }
            return await pushLocalChanges(roots: roots, transport: transport, listing: listing)
        } catch { return ["Statistics: \(error.localizedDescription)"] }
    }

    /// A damaged statistics sidecar must not prevent other books or bookmarks from syncing.
    func pushLocalChanges(roots: [(root: URL, syncId: String)], transport: any HttpSyncKvTransport, listing: [String: HttpSyncKvKeyMeta]? = nil) async -> [String] {
        var errors: [String] = []
        for book in roots {
            do { try await exchange(root: book.root, syncId: book.syncId, transport: transport, listing: listing) }
            catch { errors.append("Statistics \(book.syncId): \(error.localizedDescription)") }
        }
        return errors
    }

    private nonisolated static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
    private func exchangeRows<T: Equatable>(root: URL, key: String, transport: any HttpSyncKvTransport,
        listing: [String: HttpSyncKvKeyMeta]?, uploadLocal: Bool, stillCurrent: @MainActor () -> Bool, load: () throws -> [T], save: ([T]) throws -> Void,
        merge: ([T]) -> [T], mergeConflicts: ([T], [T], Data?) -> [T], encode: ([T]) throws -> Data, decode: (Data) throws -> [T]) async throws -> Bool {
        try await BookSyncStatistics.exchangeRows(
            stillExists: { FileManager.default.fileExists(atPath: root.path) },
            loadState: { BookStorage.load([String: Stamp].self, from: root.appendingPathComponent(Self.stateFile)) ?? [:] },
            saveState: { try BookStorage.save($0, inside: root, as: Self.stateFile) },
            key: key, transport: transport, listing: listing, uploadLocal: uploadLocal, stillCurrent: stillCurrent,
            load: load, save: save, merge: merge, mergeConflicts: mergeConflicts, encode: encode, decode: decode)
    }
}
