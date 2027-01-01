// SPDX-License-Identifier: GPL-3.0-or-later

import Compression
import CryptoKit
import Foundation
import SQLite3

/// Body bytes are also the idempotency key. A lost HTTP response must replay
/// exactly these bytes, even after an OS upgrade or further journal writes.
nonisolated struct MediaInteractionBatch: Sendable {
    let data: Data
    let more: Bool
    var id: String { SHA256.hash(data: data).lowercaseHex }
    fileprivate static let limit = 128 * 1024
}

/// Stored only inside the journal. One cursor per medium and at most one
/// unconfirmed request. A new opt-in starts AFTER the previous journal tail.
nonisolated private struct InteractionCursor: Codable {
    let scope: String
    var through: Int64
    var pending: Data?
    let session: String?
    let watched: Double
    let paused: Double
    let focused: Double

    init(scope: String, through: Int64, baseline: MediaSessionSummary?) {
        self.scope = scope
        self.through = through
        session = baseline?.id
        watched = baseline?.metrics.watched ?? 0
        paused = baseline?.metrics.paused ?? 0
        focused = baseline?.metrics.focused ?? 0
    }

    // Only stable application codes. A future arbitrary source string must
    // not silently become a new way to forward text to the staff journal.
    private static let sources: Set<String> = [
        "accessibilityToggle", "archive", "autoDetectBars", "automatic", "autoplay", "background",
        "backward", "batch", "button", "cancelled", "close", "connect", "controls", "decoder",
        "definition", "detectBars", "dictionary", "doubleTap", "english", "failed", "follow",
        "forward", "frame", "fullScreen", "generated", "hidden", "history", "inactive", "interruption",
        "invalidated", "key", "keyboard", "keyboardPrevious", "keyboardSeek", "keyboardToggle",
        "line", "list", "menu", "mobile", "next", "open", "opening", "otherMedia", "panel",
        "picture", "pictureTap", "preparation", "prepare", "previous", "redirect", "region",
        "remote", "return", "routeLoss", "saved", "savedLesson", "scrub", "seekInterval",
        "skipIntro", "statistics", "study", "subtitle", "subtitles", "system", "touch",
        "transcribe", "transcript", "transcriptReplay", "translation", "transport",
        "transportSeek", "transportToggle", "unfollow", "whole"
    ]

    func opaqueID(_ category: String, _ value: String) -> String {
        SHA256.hash(data: Data("\(scope):\(category):\(value)".utf8)).prefix(16).lowercaseHex
    }

    /// Wire v1 uses positional values, not a dictionary per interaction. No
    /// titles, subtitles, filenames, cue IDs, account keys or raw media IDs.
    func row(_ event: MediaEpisodeAction, sessionID: String, movie: String) throws -> [Any] {
        func ms(_ seconds: Double, signed: Bool = false) throws -> Int64 {
            guard ((signed ? -1e12 : 0)...1e12).contains(seconds) else { throw CocoaError(.fileReadCorruptFile) }
            return Int64((seconds * 1000).rounded())
        }
        func cue(_ value: Double?) -> Any {
            guard let value, let stamp = try? ms(value) else { return NSNull() }
            return stamp
        }
        let same = session == event.sessionID
        let source = event.source.flatMap { Self.sources.contains($0) ? $0 : nil }
        let value = event.value.flatMap { abs($0) <= 1e15 ? $0 : nil }
        guard (0...100).contains(event.rate) else { throw CocoaError(.fileReadCorruptFile) }
        return [
            sessionID, movie, try ms(event.at.timeIntervalSince1970, signed: true), event.kind.rawValue,
            try ms(event.position), event.rate,
            try ms(max(0, event.watched - (same ? watched : 0))),
            try ms(max(0, event.paused - (same ? paused : 0))),
            try ms(max(0, event.focused - (same ? focused : 0))),
            source as Any? ?? NSNull(), value as Any? ?? NSNull(), cue(event.cueStart), cue(event.cueEnd)
        ]
    }
}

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

    // Set before this process can create an export. Never remove another live
    // sheet's file, even if the user reopens the same library during a share.
    private static let launched = Date()

    init(root: URL, kind: MediaStudyKind) {
        folder = root.appendingPathComponent(kind.folderName, isDirectory: true)
        let cutoff = Self.launched
        queue.async { [folder] in
            let files = FileManager.default
            let prefix = "Seiun-\(kind.name)-"
            let exports = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])
            for url in exports ?? [] where url.pathExtension == "jsonl" {
                let name = url.deletingPathExtension().lastPathComponent
                guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
                      let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                      values.isRegularFile == true, let modified = values.contentModificationDate, modified < cutoff else { continue }
                try? files.removeItem(at: url)
            }
        }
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

    // One connection runs each operation to completion on the journal queue.
    // A caller must supply a fresh scope after consent or account changes.
    private var uploadScope: String?

    func beginInteractionUpload(scope: String, baseline: MediaSessionSummary?) async throws {
        guard !scope.isEmpty else { throw Failure.database }
        let hash = SHA256.hash(data: Data(scope.utf8)).lowercaseHex
        try await read { [self] db in
            try db.beginUpload(hash, baseline: baseline)
            uploadScope = hash
        }
    }

    func nextInteractionBatch(scope: String) async throws -> MediaInteractionBatch? {
        let hash = SHA256.hash(data: Data(scope.utf8)).lowercaseHex
        return try await read { db in try db.nextUpload(hash) }
    }

    func acknowledgeInteractionBatch(_ batch: MediaInteractionBatch, scope: String) async throws {
        let hash = SHA256.hash(data: Data(scope.utf8)).lowercaseHex
        try await read { db in try db.acknowledge(batch, scope: hash) }
    }

    func endInteractionUpload(scope: String) async throws {
        let hash = SHA256.hash(data: Data(scope.utf8)).lowercaseHex
        try await read { [self] db in
            try db.endUpload(hash)
            if uploadScope == hash { uploadScope = nil }
        }
    }

    func summaries() async throws -> [MediaEpisodeSummary] { try await summaryReport().rows }

    func summaryReport() async throws -> (rows: [MediaEpisodeSummary], skipped: Int) {
        try await read { db in
            var episodes: [String: MediaEpisodeSummary] = [:]
            try db.eachSession { session in
                episodes[session.movieID, default: MediaEpisodeSummary(session)].include(session)
            }
            let rows = episodes.values.sorted {
                $0.lastViewed == $1.lastViewed ? $0.id < $1.id : $0.lastViewed > $1.lastViewed
            }
            return (rows, db.skipped)
        }
    }

    /// Use intervals on the session summaries, never a scan through every interaction.
    func playbackSpans(on date: Date, calendar: Calendar) async throws -> [UsageSpan] {
        try await read { db in
            guard let day = calendar.dateInterval(of: .day, for: date) else { return [] }
            var result: [UsageSpan] = []
            try db.eachSession(playingSince: day.start.addingTimeInterval(-3600)) { session in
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

    /// Read the database file size once when opening History Options. The
    /// temporary uncompressed share file is intentionally separate.
    func storageBytes() async throws -> Int64 {
        let url = folder.appendingPathComponent("episodes.sqlite")
        return try await read { _ in
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let size = attributes[.size] as? NSNumber else { throw Failure.database }
            return size.int64Value
        }
    }

    func export() async throws -> URL { try await exportReport().url }
    func exportReport() async throws -> (url: URL, skipped: Int) {
        try await read { db in
            let url = try db.export()
            return (url, db.skipped)
        }
    }

    func clear() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    // This folder is owned solely by this journal. Explicit deletion also
                    // lets the user recover from a damaged file without touching old goals.
                    if FileManager.default.fileExists(atPath: folder.path) {
                        // After an offline relaunch the journal may be cleared
                        // before the first staff verification. Keep just the
                        // scope, never the pending body or pre-clear counters.
                        do { uploadScope = try Connection(folder).storedCursor()?.scope }
                        catch { /* A missing or damaged cursor must never block erasure. */ }
                        try FileManager.default.removeItem(at: folder)
                    }
                    backlog.removeAll()
                    dropped = false
                    if let uploadScope {
                        try Connection(folder).beginUpload(uploadScope, baseline: nil)
                    }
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
            case .incomplete: "Some episode activity couldn’t be saved. Refresh to see the available history."
            }
        }
    }

    private final class Connection {
        private(set) var skipped = 0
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
            // Version zero stored a JSON object per action. Keep those rows in
            // place, in the same order. No rewritten copy or large migration.
            if try version() == 0 {
                try execute("BEGIN IMMEDIATE")
                do {
                    if try version() == 0 {
                        try execute("""
                            CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, movie TEXT NOT NULL, data BLOB NOT NULL);
                            CREATE INDEX IF NOT EXISTS byMovie ON sessions(movie);
                            CREATE TABLE IF NOT EXISTS actions (data BLOB NOT NULL);
                            ALTER TABLE actions ADD COLUMN expandedBytes INTEGER;
                            ALTER TABLE sessions ADD COLUMN lastHour REAL;
                            CREATE INDEX byHour ON sessions(lastHour);
                            PRAGMA user_version=1;
                            """)
                    }
                    try execute("COMMIT")
                } catch {
                    try? execute("ROLLBACK")
                    throw error
                }
            }
            guard try version() == 1 else { throw Failure.database }
        }

        func storedCursor() throws -> InteractionCursor? {
            var stored: InteractionCursor?
            try rows("SELECT state FROM interaction_upload WHERE id = 1") { bytes, _ in
                stored = try PropertyListDecoder().decode(InteractionCursor.self, from: bytes)
            }
            guard skipped == 0 else { throw Failure.incomplete }
            return stored
        }

        // The default app never creates this table. Keeping it beside actions
        // prevents an old high-water mark from skipping rows after a reset.
        private func cursor<T>(_ perform: (InteractionCursor?) throws -> T) throws -> T {
            try execute("BEGIN IMMEDIATE")
            do {
                try execute("CREATE TABLE IF NOT EXISTS interaction_upload (id INTEGER PRIMARY KEY, state BLOB NOT NULL)")
                let result = try perform(storedCursor())
                try execute("COMMIT")
                return result
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }

        private func save(_ cursor: InteractionCursor) throws {
            let stmt = try statement("INSERT OR REPLACE INTO interaction_upload(id, state) VALUES (1, ?)")
            defer { sqlite3_finalize(stmt) }
            try insertBytes(PropertyListEncoder().encode(cursor), with: stmt, at: 1)
        }

        private func latestRow() throws -> Int64 {
            let stmt = try statement("SELECT COALESCE(MAX(rowid),0) FROM actions")
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw Failure.database }
            return sqlite3_column_int64(stmt, 0)
        }

        func beginUpload(_ scope: String, baseline: MediaSessionSummary?) throws {
            try cursor { current in
                guard current?.scope != scope else { return }
                try save(InteractionCursor(scope: scope, through: latestRow(), baseline: baseline))
            }
        }

        func endUpload(_ scope: String) throws {
            try cursor { current in
                if current?.scope == scope { try execute("DELETE FROM interaction_upload") }
            }
        }

        func acknowledge(_ batch: MediaInteractionBatch, scope: String) throws {
            try cursor { current in
                guard var current, current.scope == scope, current.pending == batch.data else { return }
                current.pending = nil
                try save(current)
            }
        }

        func nextUpload(_ scope: String) throws -> MediaInteractionBatch? {
            try cursor { stored in
                guard var current = stored, current.scope == scope else { return nil }
                let last = try latestRow()
                if let pending = current.pending {
                    return MediaInteractionBatch(data: pending, more: current.through < last)
                }
                guard current.through < last else { return nil }
                let payload = try uploadBody(after: &current)
                current.pending = payload
                try save(current)
                return MediaInteractionBatch(data: payload, more: current.through < last)
            }
        }

        private struct RecordedEvent: Decodable {
            let data: MediaEpisodeAction
        }

        // An action block is immutable after INSERT. Step over the next few
        // blocks using the rowid index. Never export or read an entire journal.
        private func uploadBody(after cursor: inout InteractionCursor) throws -> Data {
            let stmt = try statement("SELECT rowid,data,expandedBytes FROM actions WHERE rowid > ? ORDER BY rowid LIMIT 64")
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_bind_int64(stmt, 1, cursor.through) == SQLITE_OK else { throw Failure.database }
            var events: [[Any]] = []
            var prior = "", session = "", movie = ""
            var budget = 0
            while true {
                let status = sqlite3_step(stmt)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else { throw Failure.database }
                let count = Int(sqlite3_column_bytes(stmt, 1))
                let expanded = Int(sqlite3_column_int64(stmt, 2))
                guard (1...Self.blockLimit).contains(count), (0...Self.blockLimit).contains(expanded),
                      let bytes = sqlite3_column_blob(stmt, 1) else { throw Failure.incomplete }
                let size = max(count, expanded)
                // The source envelope and full field names exceed wire overhead.
                // Still measure the serialized body exactly before reserving it.
                if budget + size > MediaInteractionBatch.limit { break }
                budget += size
                let raw = Data(bytes: bytes, count: count)
                let block = expanded == 0 ? raw : try expand(raw, to: expanded)
                let rows = block.split(separator: 10)
                guard !rows.isEmpty else { throw Failure.incomplete }
                if rows.count + events.count > 1024 { break }
                var additions: [[Any]] = []
                for line in rows {
                    let event = try decoder.decode(RecordedEvent.self, from: line).data
                    guard !event.sessionID.isEmpty else { throw Failure.incomplete }
                    if prior != event.sessionID {
                        let query = try statement("SELECT movie FROM sessions WHERE id=?")
                        defer { sqlite3_finalize(query) }
                        try bind(event.sessionID, to: query, at: 1)
                        guard sqlite3_step(query) == SQLITE_ROW, let key = sqlite3_column_text(query, 0) else {
                            throw Failure.incomplete
                        }
                        prior = event.sessionID
                        session = cursor.opaqueID("session", prior)
                        movie = cursor.opaqueID("movie", String(cString: key))
                    }
                    additions.append(try cursor.row(event, sessionID: session, movie: movie))
                }
                events += additions
                cursor.through = sqlite3_column_int64(stmt, 0)
            }
            guard !events.isEmpty else { throw Failure.incomplete }
            let data = try JSONSerialization.data(withJSONObject: ["v": 1, "events": events], options: .sortedKeys)
            guard data.count <= MediaInteractionBatch.limit else { throw Failure.incomplete }
            return data
        }

        private func version() throws -> Int32 {
            let query = try statement("PRAGMA user_version")
            defer { sqlite3_finalize(query) }
            guard sqlite3_step(query) == SQLITE_ROW else { throw Failure.database }
            return sqlite3_column_int(query, 0)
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

        // A row is one checkpoint (or part of one), never an unbounded session.
        // Compress the final JSONL bytes once, away from the playback thread.
        // expandedBytes NULL = legacy object, 0 = plain lines, positive = zlib.
        private static let blockLimit = 64 * 1024
        private static let eventPrefix = Data("{\"type\":\"event\",\"data\":".utf8)
        private static let suffix = Data("}\n".utf8)

        private func writeEvents(_ events: [MediaEpisodeAction], with stmt: OpaquePointer) throws {
            guard !events.isEmpty else { return }
            var block = Data()
            for item in events {
                let bytes = try encoder.encode(item)
                let count = Self.eventPrefix.count + bytes.count + Self.suffix.count
                guard count <= Self.blockLimit else { throw Failure.database }
                if block.count + count > Self.blockLimit {
                    try writeBlock(block, with: stmt)
                    block.removeAll(keepingCapacity: true)
                }
                block.append(Self.eventPrefix)
                block.append(bytes)
                block.append(Self.suffix)
            }
            try writeBlock(block, with: stmt)
        }

        private func writeBlock(_ data: Data, with stmt: OpaquePointer) throws {
            // If the result would be larger, keep the original bytes.
            var compressed = Data(count: data.count - 1)
            let count = compressed.withUnsafeMutableBytes { dest in
                data.withUnsafeBytes { src in
                    compression_encode_buffer(dest.bindMemory(to: UInt8.self).baseAddress!, dest.count,
                                              src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
                }
            }
            compressed.count = count
            guard sqlite3_bind_int(stmt, 2, count > 0 ? Int32(data.count) : 0) == SQLITE_OK else { throw Failure.database }
            try insertBytes(count > 0 ? compressed : data, with: stmt, at: 1)
        }

        private func expand(_ bytes: Data, to size: Int) throws -> Data {
            guard (1...Self.blockLimit).contains(size) else { throw Failure.database }
            // One extra byte lets us detect a truncated output buffer.
            var result = Data(count: size + 1)
            let count = result.withUnsafeMutableBytes { dest in
                bytes.withUnsafeBytes { src in
                    compression_decode_buffer(dest.bindMemory(to: UInt8.self).baseAddress!, dest.count,
                                              src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
                }
            }
            guard count == size else { throw Failure.database }
            result.count = size
            return result
        }

        private func insertBytes(_ data: Data, with statement: OpaquePointer, at index: Int32) throws {
            let result = data.withUnsafeBytes {
                sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), Self.copyBytes)
            }
            guard result == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE,
                  sqlite3_reset(statement) == SQLITE_OK else { throw Failure.database }
        }

        func write(_ batches: [Batch]) throws {
            let summary = try statement("""
                INSERT INTO sessions(id, movie, data, lastHour) VALUES(?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET data=excluded.data, lastHour=excluded.lastHour
                """)
            defer { sqlite3_finalize(summary) }
            let action = try statement("INSERT INTO actions(data, expandedBytes) VALUES(?, ?)")
            defer { sqlite3_finalize(action) }
            try execute("BEGIN IMMEDIATE")
            do {
                for batch in batches {
                    try bind(batch.session.id, to: summary, at: 1)
                    try bind(batch.session.movieID, to: summary, at: 2)
                    let latest = batch.session.hours?.map(\.start).max() ?? .distantPast
                    guard sqlite3_bind_double(summary, 4, latest.timeIntervalSince1970) == SQLITE_OK else { throw Failure.database }
                    try insertBytes(encoder.encode(batch.session), with: summary, at: 3)
                    try writeEvents(batch.events, with: action)
                }
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }

        private func rows(_ sql: String, movieID: String? = nil, since: Date? = nil, _ body: (Data, Int?) throws -> Void) throws {
            let query = try statement(sql)
            defer { sqlite3_finalize(query) }
            if let movieID { try bind(movieID, to: query, at: 1) }
            if let since, sqlite3_bind_double(query, 1, since.timeIntervalSince1970) != SQLITE_OK { throw Failure.database }
            let hasSize = sqlite3_column_count(query) > 1
            while true {
                let result = sqlite3_step(query)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else { throw Failure.database }
                // A malformed record must not obscure other sessions. Only skip
                // invalid payloads. SQLite, access and output errors still propagate.
                guard let bytes = sqlite3_column_blob(query, 0) else { skipped += 1; continue }
                let size = Int(sqlite3_column_bytes(query, 0))
                guard (1...1_048_576).contains(size) else { skipped += 1; continue }
                var length: Int?
                if hasSize && sqlite3_column_type(query, 1) != SQLITE_NULL {
                    let value = Int(sqlite3_column_int64(query, 1))
                    guard sqlite3_column_type(query, 1) == SQLITE_INTEGER,
                          (0...Self.blockLimit).contains(value) else { skipped += 1; continue }
                    length = value
                }
                try body(Data(bytes: bytes, count: size), length)
            }
        }

        func eachSession(movieID: String? = nil, playingSince: Date? = nil, _ body: (MediaSessionSummary) -> Void) throws {
            // NULL marks pre-index sessions. Keep their existing hourly data visible.
            let filter = playingSince != nil ? " WHERE lastHour >= ? OR lastHour IS NULL"
                : movieID == nil ? "" : " WHERE movie = ?"
            // Ordering by rowid here would force a full scan for today's timeline.
            let order = playingSince == nil ? " ORDER BY rowid" : ""
            try rows("SELECT data FROM sessions" + filter + order, movieID: movieID, since: playingSince) { bytes, _ in
                guard let row = session(bytes) else { skipped += 1; return }
                body(row)
            }
        }

        private func session(_ bytes: Data) -> MediaSessionSummary? {
            guard let row = try? decoder.decode(MediaSessionSummary.self, from: bytes),
                  row.metrics.valid, (0...1e12).contains(row.position), (0...1e12).contains(row.duration),
                  (0...1e12).contains(row.startPosition) else { return nil }
            return row
        }

        private func validEvents(_ block: Data) -> Bool {
            guard block.count <= Self.blockLimit, block.starts(with: Self.eventPrefix),
                  block.suffix(Self.suffix.count) == Self.suffix else { return false }
            return block.split(separator: 10).allSatisfy { line in
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return false }
                return object["type"] as? String == "event" && object["data"] is [String: Any]
            }
        }

        /// Stream one row at a time. Session IDs link actions to episodes. All data
        /// is already JSON-encoded and a read transaction keeps the export consistent.
        func export() throws -> URL {
            // A force quit can bypass the share sheet's cleanup. Keep exports in
            // the journal so Clear History also removes abandoned copies.
            let url = folder
                .appendingPathComponent("Seiun-\(folder.lastPathComponent == MediaStudyKind.podcast.folderName ? "Podcast" : "Video")-\(UUID().uuidString).jsonl")
            let medium = folder.lastPathComponent == MediaStudyKind.podcast.folderName ? "podcast" : "video"
            let header = #"{"type":"format","version":1,"medium":"\#(medium)","dates":"unixMilliseconds","times":"seconds"}"# + "\n"
            try Data(header.utf8).write(to: url, options: [.atomic, .completeFileProtection])
            do {
                let file = try FileHandle(forWritingTo: url)
                defer { try? file.close() }
                try file.seekToEnd()
                try execute("BEGIN")
                defer { try? execute("ROLLBACK") }
                // Batch file writes too. An export may span years of activity.
                var buffer = Data()
                func emit(_ bytes: Data) throws {
                    buffer.append(bytes)
                    if buffer.count >= Self.blockLimit {
                        try file.write(contentsOf: buffer)
                        buffer.removeAll(keepingCapacity: true)
                    }
                }
                let sessionPrefix = Data("{\"type\":\"session\",\"data\":".utf8)
                try rows("SELECT data FROM sessions ORDER BY rowid") { bytes, _ in
                    guard session(bytes) != nil else { skipped += 1; return }
                    try emit(sessionPrefix)
                    try emit(bytes)
                    try emit(Self.suffix)
                }
                try rows("SELECT data, expandedBytes FROM actions ORDER BY rowid") { bytes, size in
                    if let size {
                        guard let block = size == 0 ? bytes : try? expand(bytes, to: size),
                              validEvents(block) else { skipped += 1; return }
                        try emit(block)
                    } else {
                        guard (try? JSONSerialization.jsonObject(with: bytes)) is [String: Any] else { skipped += 1; return }
                        try emit(Self.eventPrefix)
                        try emit(bytes)
                        try emit(Self.suffix)
                    }
                }
                if !buffer.isEmpty { try file.write(contentsOf: buffer) }
                try file.synchronize()
                return url
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        }
    }
}
