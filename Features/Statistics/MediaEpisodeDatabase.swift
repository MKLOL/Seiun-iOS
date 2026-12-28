// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SQLite3

/// One queue per library. The player submits immutable batches and never opens SQLite,
/// encodes a record, or reads history on the main thread. Searches only read sessions.
nonisolated final class MediaEpisodeDatabase: @unchecked Sendable {
    private let queue = DispatchQueue(label: "seiun.media.episodes", qos: .utility)
    private let folder: URL
    private struct Batch {
        let session: MediaSessionSummary
        let events: [MediaEpisodeAction]
    }
    // Queue confined. Retry transient errors with a bounded backlog.
    private var backlog: [Batch] = []
    private var dropped = false

    init(root: URL, kind: MediaStudyKind) {
        folder = root.appendingPathComponent(kind.folderName, isDirectory: true)
    }

    func enqueue(_ session: MediaSessionSummary, events: [MediaEpisodeAction],
                 completion: (@MainActor @Sendable () -> Void)? = nil) {
        queue.async { [self] in
            if backlog.count == 32 {
                backlog.removeFirst()
                dropped = true
            }
            backlog.append(Batch(session: session, events: events))
            try? flush()
            if let completion { Task { @MainActor in completion() } }
        }
    }

    private func flush() throws {
        guard !backlog.isEmpty else { return }
        let db = try Connection(folder)
        try db.write(backlog)
        backlog.removeAll(keepingCapacity: true)
    }

    private func read<T: Sendable>(_ op: @escaping @Sendable (Connection) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    try flush()
                    if dropped {
                        dropped = false
                        throw Failure.incomplete
                    }
                    continuation.resume(returning: try op(Connection(folder)))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func summaries() async throws -> [MediaEpisodeSummary] {
        try await read { db in
            var episodes: [String: MediaEpisodeSummary] = [:]
            try db.eachSession { session in
                episodes[session.movieID, default: MediaEpisodeSummary(session)].include(session)
            }
            return episodes.values.sorted {
                $0.lastViewed == $1.lastViewed ? $0.id < $1.id : $0.lastViewed > $1.lastViewed
            }
        }
    }

    /// Use intervals on the session summaries, never a scan through every interaction.
    func playbackSpans(on date: Date, calendar: Calendar) async throws -> [UsageSpan] {
        try await read { db in
            guard let day = calendar.dateInterval(of: .day, for: date) else { return [] }
            var result: [UsageSpan] = []
            try db.eachSession { session in
                for hour in session.hours ?? [] where hour.seconds.isFinite && hour.seconds > 0 {
                    let start = max(day.start, hour.start)
                    let end = min(day.end, hour.start.addingTimeInterval(min(hour.seconds, 3600)))
                    if end > start {
                        result.append(UsageSpan(start: start, end: end, title: session.title,
                                                session: session.id, zone: calendar.timeZone))
                    }
                }
            }
            return result
        }
    }

    func sessions(for id: String) async throws -> [MediaSessionSummary] {
        try await read { db in
            var sessions: [MediaSessionSummary] = []
            try db.eachSession(movieID: id) { sessions.append($0) }
            return sessions.reversed()
        }
    }

    func export() async throws -> URL { try await read { try $0.export() } }

    func clear() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    // This folder is owned solely by this journal. Explicit deletion also
                    // lets the user recover from a damaged file without touching old goals.
                    if FileManager.default.fileExists(atPath: folder.path) {
                        try FileManager.default.removeItem(at: folder)
                    }
                    backlog.removeAll()
                    dropped = false
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private enum Failure: LocalizedError {
        case database, incomplete
        var errorDescription: String? {
            switch self {
            case .database: "Seiun couldn’t open or update episode history on this device."
            case .incomplete: "Some video activity couldn’t be saved. Refresh to see the available history."
            }
        }
    }

    private final class Connection {
        private let handle: OpaquePointer
        private let folder: URL
        private let encoder = JSONEncoder()
        private let decoder = JSONDecoder()
        private static let copyBytes = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        init(_ folder: URL) throws {
            self.folder = folder
            var directory = folder
            if !FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            if try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true {
                var flags = URLResourceValues()
                flags.isExcludedFromBackup = true
                try directory.setResourceValues(flags)
            }
            var opened: OpaquePointer?
            let path = directory.appendingPathComponent("episodes.sqlite").path
            guard sqlite3_open_v2(path, &opened, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
                  let opened else {
                sqlite3_close(opened)
                throw Failure.database
            }
            handle = opened
            sqlite3_busy_timeout(handle, 1500)
            encoder.dateEncodingStrategy = .millisecondsSince1970
            decoder.dateDecodingStrategy = .millisecondsSince1970
            try execute("""
                CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, movie TEXT NOT NULL, data BLOB NOT NULL);
                CREATE INDEX IF NOT EXISTS byMovie ON sessions(movie);
                CREATE TABLE IF NOT EXISTS actions (data BLOB NOT NULL);
                """)
        }

        deinit { sqlite3_close(handle) }

        private func execute(_ sql: String) throws {
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.database }
        }

        private func statement(_ sql: String) throws -> OpaquePointer {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw Failure.database }
            return stmt
        }

        private func bind(_ text: String, to statement: OpaquePointer, at index: Int32) throws {
            guard sqlite3_bind_text(statement, index, text, -1, Self.copyBytes) == SQLITE_OK else { throw Failure.database }
        }

        private func insert<T: Encodable>(_ row: T, with statement: OpaquePointer, at index: Int32) throws {
            let data = try encoder.encode(row)
            let result = data.withUnsafeBytes {
                sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), Self.copyBytes)
            }
            guard result == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE,
                  sqlite3_reset(statement) == SQLITE_OK else { throw Failure.database }
        }

        func write(_ batches: [Batch]) throws {
            let summary = try statement("""
                INSERT INTO sessions(id, movie, data) VALUES(?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET data=excluded.data
                """)
            defer { sqlite3_finalize(summary) }
            let action = try statement("INSERT INTO actions(data) VALUES(?)")
            defer { sqlite3_finalize(action) }
            try execute("BEGIN IMMEDIATE")
            do {
                for batch in batches {
                    try bind(batch.session.id, to: summary, at: 1)
                    try bind(batch.session.movieID, to: summary, at: 2)
                    try insert(batch.session, with: summary, at: 3)
                    for item in batch.events { try insert(item, with: action, at: 1) }
                }
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }

        private func rows(_ sql: String, movieID: String? = nil, _ body: (Data) throws -> Void) throws {
            let query = try statement(sql)
            defer { sqlite3_finalize(query) }
            if let movieID { try bind(movieID, to: query, at: 1) }
            while true {
                let result = sqlite3_step(query)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW, let bytes = sqlite3_column_blob(query, 0) else { throw Failure.database }
                let size = Int(sqlite3_column_bytes(query, 0))
                guard (1...1_048_576).contains(size) else { throw Failure.database }
                try body(Data(bytes: bytes, count: size))
            }
        }

        func eachSession(movieID: String? = nil, _ body: (MediaSessionSummary) -> Void) throws {
            let filter = movieID == nil ? "" : " WHERE movie = ?"
            try rows("SELECT data FROM sessions" + filter + " ORDER BY rowid", movieID: movieID) { bytes in
                let row = try decoder.decode(MediaSessionSummary.self, from: bytes)
                guard row.metrics.valid, (0...1e12).contains(row.position), (0...1e12).contains(row.duration),
                      (0...1e12).contains(row.startPosition) else { throw Failure.database }
                body(row)
            }
        }

        /// Stream one row at a time. Session IDs link actions to episodes. All data
        /// is already JSON-encoded and a read transaction keeps the export consistent.
        func export() throws -> URL {
            // A force quit can bypass the share sheet's cleanup. Keep exports in
            // the journal so Clear History also removes abandoned copies.
            let url = folder
                .appendingPathComponent("Seiun-\(folder.lastPathComponent == MediaStudyKind.podcast.folderName ? "Podcast" : "Video")-\(UUID().uuidString).jsonl")
            let header = #"{"type":"format","version":1,"dates":"unixMilliseconds","times":"seconds"}"# + "\n"
            try Data(header.utf8).write(to: url, options: [.atomic, .completeFileProtection])
            do {
                let file = try FileHandle(forWritingTo: url)
                defer { try? file.close() }
                try file.seekToEnd()
                try execute("BEGIN")
                defer { try? execute("ROLLBACK") }
                for (table, key) in [("sessions", "session"), ("actions", "event")] {
                    let prefix = Data("{\"type\":\"\(key)\",\"data\":".utf8)
                    let suffix = Data("}\n".utf8)
                    try rows("SELECT data FROM \(table) ORDER BY rowid") { bytes in
                        try file.write(contentsOf: prefix)
                        try file.write(contentsOf: bytes)
                        try file.write(contentsOf: suffix)
                    }
                }
                try file.synchronize()
                return url
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        }
    }
}
