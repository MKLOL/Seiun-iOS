// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import UIKit
import ViewerCore

/// These names also form the event vocabulary of the versioned JSON Lines export.
nonisolated enum MediaEpisodeEvent: String, Codable, Sendable {
    case start, playing, paused, waiting, suspend, resume, close, completed, playbackError
    case input, playRequest, pauseRequest, seek, subtitleJump, cue, trackChanged
    case speed, delay, furigana, keepLast, zoom, crop, subtitleSize, subtitleInset, subtitleOpacity, audioTrack
    case wordTap, lookupResult, dictionaryTap, popupDismiss, pronunciation
    case translationOpen, translationView, translationRequest, translationSaved, translationResult, translationHistory
    case translationReplay, subtitleList, frameTranslation, frameSelection, panel, gesture
    case cardAttempt, cardSent, cardFailure

    func renewsFocus(source: String?) -> Bool {
        switch self {
        case .input, .wordTap, .dictionaryTap, .translationOpen, .translationReplay, .cardAttempt,
             .subtitleJump, .seek, .frameSelection: true
        case .pronunciation: source == "button"
        default: false
        }
    }
}

nonisolated struct MediaEpisodeMetrics: Codable, Sendable, Equatable {
    var watched = 0.0, paused = 0.0, focused = 0.0
    var pauses = 0, wordTaps = 0, lookups = 0, translations = 0, cues = 0
    var translationRequests = 0, linesSaved = 0, frameRequests = 0
    var inputs = 0, seeks = 0, replays = 0, completions = 0, cards = 0
    var elapsed: Double { watched + paused }

    mutating func count(_ kind: MediaEpisodeEvent, source: String?, value: Double?) {
        switch kind {
        case .pauseRequest: pauses += 1
        case .wordTap: wordTaps += 1
        case .lookupResult where value == 1: lookups += 1
        case .translationView: translations += 1
        case .translationRequest: translationRequests += 1
        case .translationSaved:
            if let value, let lines = Int(exactly: value), (1...1_000_000).contains(lines) { linesSaved += lines }
        case .frameTranslation: frameRequests += 1
        case .cue: cues += 1
        case .input: inputs += 1
        case .seek: seeks += 1
        case .translationReplay: replays += 1
        case .subtitleJump where source == "keyboardPrevious" || source == "transcriptReplay": replays += 1
        case .completed: completions += 1
        case .cardSent: cards += 1
        default: break
        }
    }

    var valid: Bool {
        [watched, paused, focused].allSatisfy { (0...1e12).contains($0) }
            && [pauses, wordTaps, lookups, translations, translationRequests, linesSaved, frameRequests,
                cues, inputs, seeks, replays, completions, cards]
                .allSatisfy { (0...1_000_000_000).contains($0) }
    }

    mutating func add(_ other: Self) {
        watched += other.watched; paused += other.paused; focused += other.focused
        pauses += other.pauses; wordTaps += other.wordTaps; lookups += other.lookups
        translations += other.translations; cues += other.cues; inputs += other.inputs
        translationRequests += other.translationRequests; linesSaved += other.linesSaved; frameRequests += other.frameRequests
        seeks += other.seeks; replays += other.replays; completions += other.completions; cards += other.cards
    }
}

/// One compact playback total per clock hour. Never infer activity from a
/// session's wall-clock length, which can include pauses and time away.
nonisolated struct MediaPlaybackHour: Codable, Sendable {
    let start: Date
    var seconds: Double
}

nonisolated struct MediaSessionSummary: Identifiable, Codable, Sendable {
    let id: String
    let movieID: String
    let title: String
    let show: String?
    let season: Int?
    let episode: Int?
    let started: Date
    var ended: Date
    let startPosition: Double
    var position: Double
    var duration: Double
    var metrics = MediaEpisodeMetrics()
    // Optional to keep all earlier video sessions readable.
    var hours: [MediaPlaybackHour]?
}

nonisolated struct MediaEpisodeSummary: Identifiable, Sendable {
    let id: String
    var title: String
    var show: String?
    var season: Int?
    var episode: Int?
    var lastViewed: Date
    var position: Double
    var duration: Double
    var sessionCount = 0
    var metrics = MediaEpisodeMetrics()
    var firstCompletionElapsed: Double?

    init(_ session: MediaSessionSummary) {
        id = session.movieID
        title = session.title
        show = session.show
        season = session.season
        episode = session.episode
        lastViewed = session.ended
        position = session.position
        duration = session.duration
    }

    /// Sessions arrive in insertion order, including multiple sessions of the same episode.
    mutating func include(_ session: MediaSessionSummary) {
        metrics.add(session.metrics)
        if firstCompletionElapsed == nil, session.metrics.completions > 0 {
            firstCompletionElapsed = metrics.elapsed
        }
        sessionCount += 1
        title = session.title
        show = session.show
        season = session.season
        episode = session.episode
        lastViewed = session.ended
        position = session.position
        if session.duration > 0 { duration = session.duration }
    }
}

/// No tapped text, subtitle content, typed keys, coordinates, URLs or account identifiers.
nonisolated struct MediaEpisodeAction: Codable, Sendable {
    let sessionID: String
    let at: Date
    let kind: MediaEpisodeEvent
    let position: Double
    let rate: Double
    let watched: Double
    let paused: Double
    let focused: Double
    let source: String?
    let value: Double?
    let cueID: String?
    let cueStart: Double?
    let cueEnd: Double?
}

/// A session begins with the first usable frame and ends on close, completion or a
/// different movie. Reading statistics never carry over from the legacy aggregate file.
/// Use the player's existing poll and a monotonic clock, never the media playhead.
@MainActor final class MediaEpisodeHistory {
    enum Phase { case playing, paused, waiting, suspended }
    private let defaults: UserDefaults
    private let kind: MediaStudyKind
    private var currentHour: DateInterval?
    var enabled: Bool {
        didSet {
            guard oldValue != enabled else { return }
            defaults.set(enabled, forKey: kind.trackingPreference)
            if !enabled { recordingStopped?(); finish() }
        }
    }

    private let wallClock: () -> Date
    private let clock: () -> TimeInterval
    var recordingStopped: (() -> Void)?
    var interactionsChanged: (() -> Void)?
    private var database: MediaEpisodeDatabase?
    private var session: MediaSessionSummary?
    var hasSession: Bool { session != nil }
    private var pending: [MediaEpisodeAction] = []
    private var phase = Phase.suspended
    private var lastTick = 0.0
    private var lastActive = 0.0
    private var lastWrite = 0.0
    private var rate = 1.0
    private var heard: Set<String> = []
    private var dirty = false
    private(set) var root: URL?

    init(kind: MediaStudyKind = .video, defaults: UserDefaults = .standard, wallClock: @escaping () -> Date = { .now },
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.kind = kind
        self.defaults = defaults
        self.wallClock = wallClock
        self.clock = clock
        enabled = defaults.object(forKey: kind.trackingPreference) as? Bool ?? true
    }

    func configure(root: URL) {
        guard root != self.root else { return }
        finish()
        self.root = root
        database = MediaEpisodeDatabase(root: root, kind: kind)
    }

    func sample(movie: LocalMovie, position: Double, duration: Double, rate: Double,
                phase next: Phase, cues: [SubtitleCue] = [], subtitleTime: Double = 0) {
        // Filename inference is needed once per session, not at the player frame rate.
        guard enabled, database != nil else { return }
        let info = session?.movieID == movie.id ? nil : movie.episodeInfo
        sample(id: movie.id, title: movie.title, show: info?.show, season: info?.season, episode: info?.episode,
               position: position, duration: duration, rate: rate, phase: next, cues: cues, subtitleTime: subtitleTime)
    }

    func sample(id: String, title: String, show: String? = nil, season: Int? = nil, episode: Int? = nil,
                position: Double, duration: Double, rate: Double, phase next: Phase,
                cues: [SubtitleCue] = [], subtitleTime: Double = 0) {
        guard enabled, database != nil, position.isFinite, position >= 0, rate.isFinite else { return }
        if let session, session.movieID != id { finish() }
        let now = clock()
        let started = session == nil
        if started {
            guard next == .playing || next == .paused else { return }
            let date = wallClock()
            session = MediaSessionSummary(id: UUID().uuidString, movieID: id, title: title,
                show: show, season: season, episode: episode,
                started: date, ended: date, startPosition: position, position: position,
                duration: duration.isFinite ? max(0, duration) : 0)
            lastTick = now
            lastWrite = now
            lastActive = now
        }
        settle(now)
        session?.position = position
        if duration.isFinite && duration > 0 { session?.duration = duration }
        self.rate = rate
        if started { append(.start) }
        else if phase == .suspended { append(.resume) }
        if next != phase {
            phase = next
            if next == .paused { lastActive = now }
            switch next {
            case .playing: append(.playing)
            case .paused: append(.paused)
            case .waiting: append(.waiting)
            case .suspended: append(.suspend)
            }
        }
        if next == .playing {
            let active = cues.filter { $0.start <= subtitleTime && subtitleTime < $0.end }
            let ids = Set(active.map(\.id))
            if ids != heard {
                for cue in active where !heard.contains(cue.id) { append(.cue, cue: cue) }
                heard = ids
            }
        }
        if started || now - lastWrite >= 15 || pending.count >= 64 { checkpoint() }
    }

    func resetCues() { heard.removeAll() }

    func record(_ kind: MediaEpisodeEvent, position: Double? = nil, cue: SubtitleCue? = nil,
                source: String? = nil, value: Double? = nil) {
        guard enabled, session != nil else { return }
        // A lock-screen control can seek or resume a paused podcast without bringing
        // the transcript back. Log the command without restarting the paused clock.
        let remote = self.kind == .podcast && (kind == .seek || kind == .playRequest || kind == .speed)
        guard phase != .suspended || remote || kind == .cardSent || kind == .cardFailure else { return }
        let now = clock()
        settle(now)
        if let position, position.isFinite, position >= 0 { session?.position = position }
        if phase != .suspended && kind.renewsFocus(source: source) { lastActive = now }
        append(kind, cue: cue, source: source, value: value)
        if pending.count >= 64 || phase == .suspended { checkpoint() }
    }

    func suspend(_ reason: String) {
        guard session != nil, phase != .suspended else { return }
        settle(clock())
        phase = .suspended
        append(.suspend, source: reason)
        checkpoint()
    }

    func finish(_ reason: MediaEpisodeEvent = .close, position: Double? = nil) {
        guard session != nil else { return }
        settle(clock())
        if let position, position.isFinite && position >= 0 { session?.position = position }
        append(reason)
        checkpoint()
        resetSession()
    }

    private func resetSession() {
        session = nil
        currentHour = nil
        phase = .suspended
        heard.removeAll()
        pending.removeAll()
        dirty = false
    }

    private func settle(_ now: Double) {
        guard session != nil, now > lastTick else { return }
        defer { lastTick = now }
        switch phase {
        case .playing:
            // A stalled run loop should not turn a single decoded frame into minutes of playback.
            let seconds = min(1, now - lastTick)
            recordPlayback(seconds, ending: wallClock())
            session?.metrics.watched += seconds
            session?.metrics.focused += seconds
        case .paused:
            session?.metrics.paused += now - lastTick
            session?.metrics.focused += max(0, min(now, lastActive + 15) - lastTick)
        case .waiting, .suspended: return
        }
        dirty = true
    }

    private func recordPlayback(_ seconds: Double, ending: Date) {
        var cursor = ending.addingTimeInterval(-seconds)
        while cursor < ending {
            if currentHour.map({ cursor >= $0.start && cursor < $0.end }) != true {
                currentHour = Calendar.current.dateInterval(of: .hour, for: cursor)
            }
            guard let hour = currentHour, hour.end > cursor else { break }
            let next = min(ending, hour.end)
            let delta = next.timeIntervalSince(cursor)
            if session?.hours == nil { session?.hours = [] }
            if let index = session?.hours?.indices.last, session?.hours?[index].start == hour.start {
                session?.hours?[index].seconds += delta
            } else {
                session?.hours?.append(MediaPlaybackHour(start: hour.start, seconds: delta))
            }
            cursor = next
        }
    }

    private func append(_ kind: MediaEpisodeEvent, cue: SubtitleCue? = nil, source: String? = nil, value: Double? = nil) {
        session?.metrics.count(kind, source: source, value: value)
        guard let session else { return }
        let metrics = session.metrics
        pending.append(MediaEpisodeAction(sessionID: session.id, at: wallClock(), kind: kind,
            position: session.position, rate: rate, watched: metrics.watched, paused: metrics.paused,
            focused: metrics.focused, source: source, value: value?.isFinite == true ? value : nil,
            cueID: cue?.id, cueStart: cue?.start, cueEnd: cue?.end))
        dirty = true
    }

    private func checkpoint(notify: Bool = true) {
        guard dirty, var snapshot = session, let database else { return }
        snapshot.ended = wallClock()
        // Give the last batch and any delayed Anki callback a chance to reach disk
        // even when Book Sync is off. Never block the player on SQLite.
        if phase == .suspended && UIApplication.shared.applicationState != .active {
            var lease = UIBackgroundTaskIdentifier.invalid
            lease = UIApplication.shared.beginBackgroundTask(withName: "Save episode activity") {
                if lease != .invalid { UIApplication.shared.endBackgroundTask(lease); lease = .invalid }
            }
            database.enqueue(snapshot, events: pending) {
                if lease != .invalid { UIApplication.shared.endBackgroundTask(lease); lease = .invalid }
            }
        } else {
            database.enqueue(snapshot, events: pending)
        }
        let hasEvents = !pending.isEmpty
        pending = []
        lastWrite = clock()
        dirty = false
        if notify && hasEvents { interactionsChanged?() }
    }

    private func snapshot() throws -> MediaEpisodeDatabase {
        guard let database else { throw CocoaError(.fileNoSuchFile) }
        settle(clock())
        checkpoint(notify: false)
        return database
    }

    /// Only a verified Book Sync staff opt-in requests these batches. Establish
    /// a fresh lower bound after saving any activity queued before consent.
    func beginInteractionUpload(scope: String) async throws {
        let db = try snapshot()
        try await db.beginInteractionUpload(scope: scope, baseline: session)
    }

    func nextInteractionBatch(scope: String) async throws -> MediaInteractionBatch? {
        guard enabled else { return nil }
        return try await snapshot().nextInteractionBatch(scope: scope)
    }

    func acknowledgeInteractionBatch(_ batch: MediaInteractionBatch, scope: String) async throws {
        try await database?.acknowledgeInteractionBatch(batch, scope: scope)
    }

    func endInteractionUpload(scope: String) async throws {
        try await database?.endInteractionUpload(scope: scope)
    }

    func playbackSpans(on date: Date = .now, calendar: Calendar = .current) async throws -> [UsageSpan] {
        try await snapshot().playbackSpans(on: date, calendar: calendar)
    }
    func summaryReport() async throws -> (rows: [MediaEpisodeSummary], skipped: Int) { try await snapshot().summaryReport() }
    func exportReport() async throws -> (url: URL, skipped: Int) { try await snapshot().exportReport() }
    func summaries() async throws -> [MediaEpisodeSummary] { try await snapshot().summaries() }
    func sessions(for id: String) async throws -> [MediaSessionSummary] { try await snapshot().sessions(for: id) }
    func storageBytes() async throws -> Int64 { try await snapshot().storageBytes() }
    func export() async throws -> URL { try await snapshot().export() }
    func clear() async throws {
        guard let database else { return }
        resetSession()
        try await database.clear()
    }
}
