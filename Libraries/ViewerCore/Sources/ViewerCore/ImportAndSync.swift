import Foundation

/// Select one sidecar per video, independent of file-picker or directory enumeration order.
public enum SubtitleSelection {
    public static let extensions: Set<String> = ["srt", "ass", "ssa", "vtt"]

    /// `<video name>.translated.srt` (also `-translated`, `_translated`, ` translated`) carries English
    /// translations for the app, never Japanese subtitles.
    public static func isTranslationSidecar(_ url: URL) -> Bool {
        guard extensions.contains(url.pathExtension.lowercased()) else { return false }
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        return stem.range(of: #"(?:^|[._ -])translated$"#, options: .regularExpression) != nil
    }

    public static func matches(_ subtitle: URL, movieStem: String) -> Bool {
        !isTranslationSidecar(subtitle) && belongs(subtitle, to: movieStem)
    }

    private static func belongs(_ subtitle: URL, to movieStem: String) -> Bool {
        guard extensions.contains(subtitle.pathExtension.lowercased()), !movieStem.isEmpty else { return false }
        let stem = subtitle.deletingPathExtension().lastPathComponent.lowercased()
        let movie = movieStem.lowercased()
        guard stem.hasPrefix(movie) else { return false }
        let suffix = stem.dropFirst(movie.count)
        return suffix.isEmpty || suffix.first.map { ". _-([".contains($0) } == true
    }

    /// Files the user selected carry their own access grant; a directory listing yields plain URLs
    /// for the same paths that the sandbox may refuse. Keep the selected instance of any path.
    public static func candidates(selected: [URL], listed: [URL]) -> [URL] {
        let chosen = Set(selected.map { $0.standardizedFileURL.path })
        return selected + listed.filter { !chosen.contains($0.standardizedFileURL.path) }
    }

    /// A translation sidecar names the complete video stem, followed only by a translation marker.
    /// Prefix matching would attach `Movie - 2.translated.srt` to `Movie` as well as its sequel.
    public static func translationSidecar(for movieStem: String, files: [URL]) -> URL? {
        guard !movieStem.isEmpty else { return nil }
        let movie = movieStem.lowercased()
        return files.filter {
            guard isTranslationSidecar($0) else { return false }
            let stem = $0.deletingPathExtension().lastPathComponent.lowercased()
            guard stem.hasPrefix(movie) else { return false }
            return String(stem.dropFirst(movie.count)).range(of: #"^[._ -]+translated$"#, options: .regularExpression) != nil
        }.sorted { $0.path < $1.path }.first
    }

    public static func best(for movieStem: String, files: [URL]) -> URL? {
        files.filter { matches($0, movieStem: movieStem) }.sorted {
            let left = rank($0), right = rank($1)
            return left == right ? $0.path < $1.path : left < right
        }.first
    }

    /// Prefer the most specific movie name when a subtitle could match several library titles.
    public static func assignments(movieStems: [String], files: [URL]) -> [String: URL] {
        let stems = Set(movieStems).sorted { $0.count == $1.count ? $0 < $1 : $0.count > $1.count }
        var candidates: [String: [URL]] = [:]
        for file in files {
            if let stem = stems.first(where: { matches(file, movieStem: $0) }) {
                candidates[stem, default: []].append(file)
            }
        }
        return candidates.compactMapValues { files in
            files.sorted {
                let left = rank($0), right = rank($1)
                return left == right ? $0.path < $1.path : left < right
            }.first
        }
    }

    private static func rank(_ url: URL) -> Int {
        let name = url.deletingPathExtension().lastPathComponent.lowercased()
        if name.contains("ja-synced") || name.contains("jp-synced") { return 0 }
        let tags = name.split { ". _-()[]".contains($0) }
        return tags.contains(where: { ["ja", "jp", "jpn", "japanese"].contains($0) }) ? 1 : 2
    }
}

/// A scheduled timer, an active request, and work arriving during that request are separate states.
/// Data-change requests are also spaced: a study session (progress, listening counters, lookups,
/// pauses) syncs at most once per `changeInterval` on its own, while lifecycle requests (launch,
/// foreground, background, closing the player, Sync now) begin whenever asked.
public struct SyncRequestQueue: Sendable {
    /// Debounce before a change-triggered sync starts.
    public static let changeDebounce = 12.0
    /// Minimum spacing between syncs that only data changes asked for.
    public static let changeInterval = 300.0
    public private(set) var isScheduled = false
    public private(set) var isSyncing = false
    public private(set) var lastSyncStartedAt: Double?
    private var requestedDuringSync = false
    private var directRequestedDuringSync = false
    /// After `finish`: the pending follow-up was asked for directly (background, closing the
    /// player, Sync now) while a pass was running, so it must not wait out the spacing.
    public private(set) var followUpIsDirect = false
    public init() {}

    /// Delay before a change-triggered sync may start: the debounce, extended so that syncs
    /// driven only by data changes start at most once per `changeInterval` after the last start.
    public func changeDelay(now: Double) -> Double {
        guard let last = lastSyncStartedAt, now.isFinite, last.isFinite else { return Self.changeDebounce }
        return max(Self.changeDebounce, last + Self.changeInterval - now)
    }
    /// Delay for the follow-up pass `finish` reported: immediate when a direct request was
    /// refused mid-pass, otherwise the change spacing.
    public func followUpDelay(now: Double) -> Double { followUpIsDirect ? 0 : changeDelay(now: now) }

    /// Returns true only when the caller should create a new timer. Existing timers never move.
    public mutating func schedule() -> Bool {
        if isSyncing { requestedDuringSync = true; return false }
        guard !isScheduled else { return false }
        isScheduled = true
        return true
    }

    public mutating func begin(at now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard !isSyncing else { requestedDuringSync = true; directRequestedDuringSync = true; return false }
        isScheduled = false; isSyncing = true; requestedDuringSync = false; directRequestedDuringSync = false
        lastSyncStartedAt = now
        return true
    }

    public mutating func finish(needsAnotherPass: Bool) -> Bool {
        isSyncing = false
        let pending = requestedDuringSync || needsAnotherPass
        followUpIsDirect = directRequestedDuringSync
        requestedDuringSync = false; directRequestedDuringSync = false
        return pending
    }

    public static func retryDelay(attempt: Int, serverDelay: Double? = nil) -> Double {
        let backoff = min(300, 12 * pow(2, Double(min(5, max(0, attempt)))))
        guard let serverDelay, serverDelay.isFinite else { return backoff }
        return max(backoff, serverDelay)
    }
}

public enum SyncCheckpoint {
    /// Replaying a partially persisted batch is safe; skipping an unpersisted change is not.
    public static func commit<Record>(_ records: [Record], persist: (Record) throws -> Void, advance: () throws -> Void) throws {
        for record in records { try persist(record) }
        try advance()
    }
}
