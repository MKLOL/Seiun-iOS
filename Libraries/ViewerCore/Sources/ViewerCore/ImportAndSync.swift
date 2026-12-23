import Foundation

/// Select one sidecar per video, independent of file-picker or directory enumeration order.
public enum SubtitleSelection {
    public static let extensions: Set<String> = ["srt", "ass", "ssa", "vtt"]

    private struct Request: Encodable {
        let videos: [String]
        let files: [String]
    }
    private struct Answer: Decodable {
        struct Files: Decodable {
            let japanese: Int?
            let translation: Int?
            let other: Int?
        }
        var roles: [String?] = []
        var videos: [Files] = []
    }

    /// The shared core decides from names alone. Never expected to fail, and then nothing matches.
    private static func match(_ files: [URL], to videos: [String] = []) -> Answer {
        // Files from a Mac can store が as two characters. The core compares names as they are given.
        let request = Request(videos: videos.map(\.precomposedStringWithCanonicalMapping),
                              files: files.map(\.path.precomposedStringWithCanonicalMapping))
        return (try? SharedCore.call("videos.subtitle-files", request)) ?? Answer()
    }

    /// `<video name>.translated.srt` (also `-translated`, `_translated`, ` translated`) carries English
    /// translations for the app, never Japanese subtitles.
    public static func isTranslationSidecar(_ url: URL) -> Bool {
        match([url]).roles.first == "translation"
    }

    public static func matches(_ subtitle: URL, movieStem: String) -> Bool {
        best(for: movieStem, files: [subtitle]) != nil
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
        match(files, to: [movieStem]).videos.first?.translation.map { files[$0] }
    }

    public static func best(for movieStem: String, files: [URL]) -> URL? {
        assignments(movieStems: [movieStem], files: files)[movieStem]
    }

    /// A file named after one of the videos but marked with another language, as in `Movie.en.srt`.
    /// It is never taken for the Japanese track.
    public static func otherLanguage(movieStems: [String], files: [URL]) -> URL? {
        match(files, to: movieStems).videos.lazy.compactMap(\.other).first.map { files[$0] }
    }

    /// Prefer the most specific movie name when a subtitle could match several library titles.
    public static func assignments(movieStems: [String], files: [URL]) -> [String: URL] {
        let stems = Array(Set(movieStems))
        let japanese = match(files, to: stems).videos.map { $0.japanese.map { files[$0] } }
        return Dictionary(uniqueKeysWithValues: zip(stems, japanese)).compactMapValues { $0 }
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
