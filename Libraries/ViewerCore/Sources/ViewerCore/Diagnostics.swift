import Foundation
import CryptoKit

/// Values accepted by diagnostics deliberately exclude free-form user text and URLs.
public enum DiagnosticValue: Sendable {
    case count(Int), number(Double), flag(Bool), label(StaticString), id(String)

    var text: String {
        switch self {
        case .count(let value): return String(value)
        case .number(let value): return value.isFinite ? String(format: "%.3f", value) : "nonfinite"
        case .flag(let value): return value ? "true" : "false"
        case .label(let value): return value.description
        case .id(let value): return SHA256.hash(data: Data(value.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        }
    }
}

public struct DiagnosticEvent: Codable, Sendable {
    public let timestamp: Date
    public let uptime: Double
    public let session: String
    public let event: String
    public let level: String
    public let fields: [String: String]
}

/// Synchronous storage primitive, owned by Diagnostics' serial queue (or a single test).
/// Four 2 MiB files retain recent sessions across force quits. Never writes to stdout or uploads.
public final class DiagnosticLog {
    public let directory: URL
    private let maximumBytes: Int
    private let fileCount: Int
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let session = UUID().uuidString

    public init(directory: URL, maximumBytes: Int = 2 * 1024 * 1024, fileCount: Int = 4) throws {
        self.directory = directory
        self.maximumBytes = max(1024, maximumBytes)
        self.fileCount = max(1, min(8, fileCount))
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        decoder.dateDecodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var excluded = directory; try excluded.setResourceValues(values)
        // A kill in the middle of an append can leave a partial line. Retain all complete events.
        if let bytes = try? Data(contentsOf: file(0)), bytes.last != 10 {
            let complete = bytes.lastIndex(of: 10).map { bytes.prefix(through: $0) } ?? Data()
            try Data(complete).write(to: file(0), options: .atomic)
        }
    }

    private func file(_ index: Int) -> URL { directory.appendingPathComponent("events-\(index).jsonl") }

    public func record(_ event: StaticString, fields: [String: DiagnosticValue] = [:], level: StaticString = "info",
                       timestamp: Date = Date(), uptime: Double = ProcessInfo.processInfo.systemUptime) throws {
        try append(event.description, fields: fields.mapValues(\.text), level: level.description, timestamp: timestamp, uptime: uptime)
    }

    /// Metadata comes only from Bundle/ProcessInfo; never pass app preferences or launch arguments.
    public func start(metadata: [String: String]) throws {
        var fields = metadata.mapValues { String($0.prefix(256)) }
        if let previous = try latestEvent() {
            fields["previous_session"] = previous.session
            fields["previous_event"] = previous.event
            fields["previous_timestamp"] = ISO8601DateFormatter().string(from: previous.timestamp)
        }
        try append("session.start", fields: fields, level: "info")
    }

    /// A launch only needs the last complete record. Do not decode up to 8 MB of history
    /// before the player can log its first action. Skip a damaged record or empty rotation.
    private func latestEvent() throws -> DiagnosticEvent? {
        for index in 0..<fileCount where FileManager.default.fileExists(atPath: file(index).path) {
            var tail = try Data(contentsOf: file(index), options: .mappedIfSafe)
            while !tail.isEmpty {
                if tail.last == 10 { tail = tail.dropLast() }
                let start = tail.lastIndex(of: 10).map { $0 + 1 } ?? tail.startIndex
                if let event = try? decoder.decode(DiagnosticEvent.self, from: tail[start...]) { return event }
                tail = tail[..<start]
            }
        }
        return nil
    }

    private func append(_ event: String, fields: [String: String], level: String,
                        timestamp: Date = Date(), uptime: Double = ProcessInfo.processInfo.systemUptime) throws {
        let value = DiagnosticEvent(timestamp: timestamp, uptime: uptime,
                                    session: session, event: event, level: level, fields: fields)
        var data = try encoder.encode(value); data.append(10)
        guard data.count <= maximumBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        let size = (try? FileManager.default.attributesOfItem(atPath: file(0).path)[.size] as? NSNumber)?.intValue ?? 0
        if size + data.count > maximumBytes {
            for index in (0..<fileCount).reversed() {
                let source = file(index)
                guard FileManager.default.fileExists(atPath: source.path) else { continue }
                if index == fileCount - 1 { try FileManager.default.removeItem(at: source) }
                else { try FileManager.default.moveItem(at: source, to: file(index + 1)) }
            }
        }
        if !FileManager.default.fileExists(atPath: file(0).path) {
            try Data().write(to: file(0), options: .atomic)
        }
        let handle = try FileHandle(forWritingTo: file(0))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        // A closed descriptor preserves written events across process death; errors/lifecycle
        // checkpoints also sync to storage. No custom signal handlers interfere with crash reports.
        if level == "error" || event.hasPrefix("app.") || event == "diagnostics.problem_marker" { try handle.synchronize() }
    }

    public func snapshot() throws -> Data {
        try Self.retainedSnapshot(directory: directory, fileCount: fileCount)
    }

    /// Reading retained history must not require creating a directory, repairing a tail, or
    /// appending a new session. This remains usable after a restart with full/read-only storage.
    public static func retainedSnapshot(directory: URL, fileCount: Int = 4) throws -> Data {
        var output = Data()
        for index in (0..<fileCount).reversed() {
            let file = directory.appendingPathComponent("events-\(index).jsonl")
            if FileManager.default.fileExists(atPath: file.path) { output.append(try Data(contentsOf: file)) }
        }
        return output
    }

    public func events() throws -> [DiagnosticEvent] {
        try snapshot().split(separator: 10).compactMap { try? decoder.decode(DiagnosticEvent.self, from: Data($0)) }
    }
}

/// Disabled until the real app configures an explicit directory. Standalone harnesses cannot
/// accidentally touch production logs. UI tests configure their isolated library's directory.
public enum Diagnostics {
    private final class State: @unchecked Sendable {
        let queue = DispatchQueue(label: "com.dragosristache.hoshivideo.diagnostics", qos: .utility)
        var log: DiagnosticLog?
        var error: String?
        var directory: URL?
        var metadata: [String: String] = [:]
        var playbackOnly = false
        var retryAt = 0.0
        var failedWrites = 0
        let pendingLock = NSLock()
        var pending = 0
        var dropped = 0
    }
    private static let state = State()

    /// Enqueue setup before the first event. All reads and writes use the same FIFO queue,
    /// so starting a session never waits for the filesystem on the caller's thread.
    public static func start(directory: URL, metadata: [String: String], playbackOnly: Bool = false) {
        state.queue.async {
            state.directory = directory; state.metadata = metadata; state.log = nil; state.failedWrites = 0
            state.playbackOnly = playbackOnly
            prepareLog()
        }
    }

    /// Runs only on the writer queue. A temporary startup failure must not disable logging forever.
    private static func prepareLog() {
        guard let directory = state.directory else { return }
        do {
            let log = try DiagnosticLog(directory: directory)
            try log.start(metadata: state.metadata)
            try recordRecovery(in: log)
            state.log = log; state.error = nil
        } catch { state.failedWrites += 1; state.error = failureCode(error); state.retryAt = ProcessInfo.processInfo.systemUptime + 1 }
    }

    private static func recordRecovery(in log: DiagnosticLog) throws {
        if state.failedWrites > 0 {
            try log.record("diagnostics.logging_recovered", fields: ["failed_writes_or_skipped_events": .count(state.failedWrites)], level: "warning")
            state.failedWrites = 0
        }
    }

    public static func record(_ event: StaticString, _ fields: [String: DiagnosticValue] = [:], level: StaticString = "info") {
        let accepted = state.pendingLock.withLock {
            guard state.pending < 512 else { state.dropped += 1; return false }
            state.pending += 1; return true
        }
        guard accepted else { return }
        let timestamp = Date(), uptime = ProcessInfo.processInfo.systemUptime
        state.queue.async {
            defer { state.pendingLock.withLock { state.pending -= 1 } }
            let values: [String: DiagnosticValue]
            if state.playbackOnly {
                let name = event.description
                guard name.hasPrefix("playback.") || name.hasPrefix("surface.") || name.hasPrefix("player.") else { return }
                // Keep only ephemeral session IDs. Even hashed movie identifiers can
                // link viewing sessions across launches.
                values = fields.filter { key, value in
                    if case .id = value { return key == "session" }
                    return true
                }
            } else {
                values = fields
            }
            if state.log == nil, ProcessInfo.processInfo.systemUptime >= state.retryAt { prepareLog() }
            guard let log = state.log else { if state.directory != nil { state.failedWrites += 1 }; return }
            do {
                let dropped = state.pendingLock.withLock { let count = state.dropped; state.dropped = 0; return count }
                if dropped > 0 { try log.record("diagnostics.events_dropped", fields: ["count": .count(dropped)], level: "warning") }
                try recordRecovery(in: log)
                try log.record(event, fields: values, level: level, timestamp: timestamp, uptime: uptime)
                state.error = nil
            }
            catch { state.failedWrites += 1; state.error = failureCode(error) }
        }
    }

    public static func failure(_ event: StaticString, _ error: Error, _ fields: [String: DiagnosticValue] = [:]) {
        var fields = fields
        let error = error as NSError
        fields["error_code"] = .count(error.code)
        // Unknown domains may themselves contain user input. Store a correlation hash instead.
        fields["error_domain"] = domain(error.domain)
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            fields["underlying_code"] = .count(underlying.code)
            fields["underlying_domain"] = domain(underlying.domain)
        }
        record(event, fields, level: "error")
    }

    private static func domain(_ value: String) -> DiagnosticValue {
        switch value {
        case NSCocoaErrorDomain: return .label("NSCocoaErrorDomain")
        case NSURLErrorDomain: return .label("NSURLErrorDomain")
        case NSPOSIXErrorDomain: return .label("NSPOSIXErrorDomain")
        case "CKErrorDomain": return .label("CKErrorDomain")
        default: return .id(value)
        }
    }
    private static func failureCode(_ error: Error) -> String {
        let value = error as NSError
        return "\(domain(value.domain).text) \(value.code)"
    }

    public static func flush() { state.queue.sync {} }

    public static func markProblem() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            state.queue.async {
                do {
                    if state.log == nil { prepareLog() }
                    guard let log = state.log else { throw CocoaError(.fileWriteUnknown) }
                    try recordRecovery(in: log)
                    try log.record("diagnostics.problem_marker")
                    state.error = nil; continuation.resume()
                } catch { state.failedWrites += 1; state.error = failureCode(error); continuation.resume(throwing: error) }
            }
        }
    }

    public static func report() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            state.queue.async {
                do {
                    guard let directory = state.directory else { throw CocoaError(.fileNoSuchFile) }
                    // Disk-full/read-only failures must not make retained bug evidence inaccessible.
                    var warning = state.error
                    if let log = state.log {
                        do { try log.record("diagnostics.export") }
                        catch { state.error = failureCode(error); warning = state.error }
                    }
                    var data = Data()
                    if let warning {
                        data = try JSONSerialization.data(withJSONObject: ["event": "diagnostics.incomplete_history",
                            "fields": ["write_error": warning, "note": "Recent events could not be saved; retained history follows."]], options: [.sortedKeys])
                        data.append(10)
                    }
                    let retained = try DiagnosticLog.retainedSnapshot(directory: directory)
                    guard !retained.isEmpty else { throw CocoaError(.fileReadUnknown) }
                    data.append(retained)
                    continuation.resume(returning: data)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    public static func status() async -> String {
        await withCheckedContinuation { continuation in
            state.queue.async {
                let status = state.error.map { "Logging could not save recent events (\($0))." }
                    ?? (state.log == nil ? "Logging is unavailable." : "Logging is active. Recent events are kept on this device (up to 8 MB).")
                continuation.resume(returning: status)
            }
        }
    }
}
