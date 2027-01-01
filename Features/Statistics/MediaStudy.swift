// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import ViewerCore

/// Aggregate counts only. No movie titles, subtitle text, tap history or account IDs.
nonisolated struct MediaStudyCounts: Codable, Equatable, Sendable {
    var watched = 0.0
    var studied = 0.0
    var cues = 0
    var lookups = 0
    var translations = 0

    // Reject corrupted values before incrementing counters or formatting a Duration.
    var valid: Bool {
        (0...1e12).contains(watched) && (0...1e12).contains(studied)
            && (0...Int.max / 64).contains(cues) && (0...Int.max / 64).contains(lookups)
            && (0...Int.max / 64).contains(translations)
    }

    mutating func add(_ other: Self) {
        watched += other.watched
        studied += other.studied
        cues = StatisticsNumbers.adding(cues, other.cues)
        lookups = StatisticsNumbers.adding(lookups, other.lookups)
        translations = StatisticsNumbers.adding(translations, other.translations)
    }
}

nonisolated enum MediaStudyKind: String, Sendable {
    case video, podcast

    var name: String { self == .video ? "Video" : "Podcast" }
    var action: String { self == .video ? "Watching" : "Listening" }
    var lines: String { self == .video ? "Subtitles heard" : "Transcript lines heard" }
    var folderName: String { name + "Activity" }
    var trackingPreference: String { "record" + name + "EpisodeHistory" }
}

/// Driven by the existing VLC poll or AVPlayer time observer. The clock
/// measures elapsed real time, independent of playback rate and skipped footage.
@MainActor final class MediaStudy {
    let kind: MediaStudyKind
    let episodes: MediaEpisodeHistory
    // Keep one year of chart data. Older days retain only playback seconds
    // so fractional progress on different devices can still earn a shared goal.
    nonisolated static let retainedDays = 366
    /// Keep the shared streak engine's running totals when a day ages out of
    /// the detail window. Only the last qualifying date is needed.
    nonisolated struct EarlierDays: Codable, Equatable, Sendable {
        let lastDay: String
        let trailing: UInt32
        let longest: UInt32
        let count: UInt32

        init?(_ state: [String: Any]) {
            guard let date = state["lastDay"] as? String,
                  let trailing = state["trailing"] as? UInt32, let longest = state["longest"] as? UInt32,
                  let count = state["count"] as? UInt32 else { return nil }
            lastDay = date
            self.trailing = trailing
            self.longest = longest
            self.count = count
        }

        var valid: Bool {
            guard case .valid = ReadingDay.fixedKey(lastDay) else { return false }
            return trailing > 0 && trailing <= longest && longest <= count
        }

        var state: [String: Any] {
            ["lastDay": lastDay, "trailing": trailing, "longest": longest, "count": count]
        }
    }

    nonisolated struct Totals: Codable, Equatable, Sendable {
        var lifetime = MediaStudyCounts()
        /// By local date, `yyyy-MM-dd`. A stored instant would name another date after travel.
        var days: [String: MediaStudyCounts] = [:]
        // Optional so earlier files continue to supply their existing listening days.
        var earlier: EarlierDays?
        var earlierPlayback: [String: Double]?
        var goalMinutes: Int?
        var goalHistory: String?
        var goalUpdatedAt: Int64?

        var valid: Bool {
            lifetime.valid && days.count <= MediaStudy.retainedDays && days.values.allSatisfy(\.valid)
                && days.keys.allSatisfy { if case .valid = ReadingDay.fixedKey($0) { true } else { false } }
                && earlierPlayback?.allSatisfy { item in
                    guard case .valid = ReadingDay.fixedKey(item.key) else { return false }
                    return (0...1e12).contains(item.value)
                } != false
                && earlier?.valid != false && (1...600).contains(goalMinutes ?? 10)
                && (0..<Int64.max).contains(goalUpdatedAt ?? 0)
        }

        init() {}

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            lifetime = try values.decode(MediaStudyCounts.self, forKey: .lifetime)
            earlier = try values.decodeIfPresent(EarlierDays.self, forKey: .earlier)
            earlierPlayback = try values.decodeIfPresent([String: Double].self, forKey: .earlierPlayback)
            goalMinutes = try values.decodeIfPresent(Int.self, forKey: .goalMinutes)
            goalHistory = try values.decodeIfPresent(String.self, forKey: .goalHistory)
            goalUpdatedAt = try values.decodeIfPresent(Int64.self, forKey: .goalUpdatedAt)
            if let dated = try? values.decode([String: MediaStudyCounts].self, forKey: .days) {
                days = dated
                return
            }
            // Earlier versions stored the instant that began the day where the phone was. While it is
            // still a midnight here, that is the date. After travelling, the date is the one of its
            // noon in UTC: that names the same date for any place from twelve hours behind UTC to
            // twelve ahead, wherever the phone is now.
            let utc = StatisticsZone.calendar(zone: .gmt)
            for (midnight, counts) in try values.decode([Date: MediaStudyCounts].self, forKey: .days) {
                guard counts.valid else { throw CocoaError(.fileReadCorruptFile) }
                let key = Calendar.current.startOfDay(for: midnight) == midnight
                    ? ReadingDay.key(midnight, calendar: .current)
                    : ReadingDay.key(midnight.addingTimeInterval(12 * 3600), calendar: utc)
                days[key, default: MediaStudyCounts()].add(counts)
            }
        }
    }
    private let wallClock: () -> Date
    private var cachedStreak: (today: Date, zone: TimeZone, progress: ReadingStreakProgress)?
    private var totals = Totals()
    let cloud: ICloudMediaStatistics
    let book: BookSyncMediaStatistics
    var localTotals: Totals { totals }
    private var cachedProjection: Totals?
    private var projected: Totals {
        // Observe both providers even when we can return the cached projection.
        let cloudEmpty = cloud.snapshot.sources.isEmpty
        let bookEmpty = book.snapshot.sources.isEmpty
        guard !cloudEmpty || !bookEmpty else { return totals }
        if let cachedProjection { return cachedProjection }
        let result = cloud.projected(totals, book: book.snapshot)
        cachedProjection = result
        return result
    }

    func invalidateProjection() {
        cachedProjection = nil
        cachedStreak = nil
    }
    private var day: DateInterval?
    private var dayKey = ""
    private var dayZone: TimeZone?
    private var lastTick: TimeInterval?
    private var lastActive: TimeInterval = 0
    private var wasPlaying = false
    private var counted: Set<String> = []
    private var file: URL?
    private var blocked = false
    private var dirty = false
    private var lastSave: TimeInterval = 0
    private let writer = DispatchQueue(label: "seiun.media.study", qos: .utility)
    private(set) var warning: String?
    var lifetime: MediaStudyCounts { projected.lifetime }
    var goalMinutes: Int { projected.goalMinutes ?? 10 }
    var canEditGoal: Bool { !blocked }

    init(kind: MediaStudyKind = .video, defaults: UserDefaults = .standard, cloud: ICloudMediaStatistics? = nil,
         book: BookSyncMediaStatistics? = nil, wallClock: @escaping () -> Date = { .now }) {
        self.kind = kind
        episodes = MediaEpisodeHistory(kind: kind, defaults: defaults, wallClock: wallClock)
        self.wallClock = wallClock
        self.cloud = cloud ?? ICloudMediaStatistics(kind: kind, defaults: defaults)
        self.book = book ?? BookSyncMediaStatistics(kind: kind, defaults: defaults)
        self.cloud.study = self
        self.book.study = self
        episodes.recordingStopped = { [weak self] in self?.book.setSharing(false) }
        episodes.interactionsChanged = { [weak self] in self?.book.changed(flush: false, events: true) }
    }

    func load(from file: URL?) {
        guard self.file != file else { return }
        finish()
        self.file = file
        totals = Totals()
        day = nil
        invalidateProjection()
        blocked = false
        warning = nil
        dirty = false
        lastSave = ProcessInfo.processInfo.systemUptime
        guard let file else { return }
        defer {
            if !blocked {
                cloud.loaded(totals)
                book.synchronize()
            }
        }
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let values = try JSONDecoder().decode(Totals.self, from: Data(contentsOf: file))
            guard values.valid else { throw CocoaError(.fileReadCorruptFile) }
            totals = values
        } catch {
            blocked = true
            warning = "Saved \(kind.rawValue) statistics couldn’t be read. The original file has been preserved."
        }
    }

    /// Each date starts at midnight where the phone is now, for the charts and the streak alike.
    var dailyCounts: [Date: MediaStudyCounts] {
        let calendar = Calendar.current
        return projected.days.reduce(into: [:]) { result, item in
            guard let date = ReadingDay.parse(item.key, calendar: calendar) else { return }
            result[calendar.startOfDay(for: date), default: MediaStudyCounts()].add(item.value)
        }
    }

    func recent(days: Int, now: Date = .now) -> MediaStudyCounts {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        guard let start = calendar.date(byAdding: .day, value: 1 - days, to: today) else { return .init() }
        return dailyCounts.reduce(into: MediaStudyCounts()) { result, item in
            if item.key >= start && item.key <= today { result.add(item.value) }
        }
    }

    /// Share reading's calendar-day and dated-goal rules, but never touch reading
    /// preferences, sync queues or account data. Paused study earns no listening time.
    func streak() -> ReadingStreakProgress {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: wallClock())
        let visible = projected
        if let cachedStreak, cachedStreak.today == today, cachedStreak.zone == calendar.timeZone {
            return cachedStreak.progress
        }
        var history = dailyCounts.map { DailyReading(date: $0.key, seconds: $0.value.watched) }
        for (day, seconds) in visible.earlierPlayback ?? [:] {
            if let date = ReadingDay.parse(day, calendar: calendar) {
                history.append(DailyReading(date: calendar.startOfDay(for: date), seconds: seconds))
            }
        }
        let days = StatisticsMath.combine(history)
        let progress = ReadingStreakRules.run(days, minimumSeconds: Double(goalMinutes * 60), through: today,
            today: today, calendar: calendar, history: visible.goalHistory ?? "", state: visible.earlier?.state).progress
        cachedStreak = (today, calendar.timeZone, progress)
        return progress
    }

    func setGoalMinutes(_ minutes: Int) {
        let next = ReadingDay.normalizedGoal(minutes)
        guard canEditGoal, next != goalMinutes else { return }
        let now = wallClock()
        let previous = projected.goalUpdatedAt ?? 0
        guard previous < Int64.max - 1 else { return }
        let stamp = max(Int64(now.timeIntervalSince1970 * 1000), previous + 1)
        guard let history = try? HoshiCore.call("streak.edit-goal", payload: [
            "history": totals.goalHistory ?? "", "day": ReadingDay.key(now, calendar: .current),
            "old": goalMinutes, "new": next, "stamp": stamp
        ]) as? String else {
            warning = "The daily goal couldn’t be changed."
            return
        }
        totals.goalMinutes = next
        totals.goalHistory = history
        totals.goalUpdatedAt = stamp
        invalidateProjection()
        dirty = true
        save(flush: true)
    }

    private func add(_ delta: MediaStudyCounts, now: TimeInterval, endedAgo: TimeInterval = 0) {
        guard delta != MediaStudyCounts() else { return }
        let date = wallClock().addingTimeInterval(-endedAgo)
        let zone = Calendar.current.timeZone
        if dayZone != zone || day?.contains(date) != true || day?.end == date {
            day = Calendar.current.dateInterval(of: .day, for: date)
            dayKey = ReadingDay.key(date, calendar: .current)
            dayZone = zone
        }
        let start = day?.start ?? Calendar.current.startOfDay(for: date)
        cachedProjection = nil
        totals.lifetime.add(delta)
        // Split the earned interval at midnight, including paused study that
        // stopped earning time before the next callback.
        let elapsedToday = max(0, date.timeIntervalSince(start))
        if delta.studied > elapsedToday {
            let prior = MediaStudyCounts(watched: max(0, delta.watched - elapsedToday),
                                         studied: delta.studied - elapsedToday)
            record(prior, on: ReadingDay.key(start.addingTimeInterval(-1), calendar: .current))
            if elapsedToday > 0 {
                record(MediaStudyCounts(watched: min(delta.watched, elapsedToday), studied: elapsedToday), on: dayKey)
            }
        } else {
            record(delta, on: dayKey)
        }
        if delta.watched > 0 { cachedStreak = nil }
        dirty = true
        if now - lastSave >= 30 { save() }
    }

    private func record(_ delta: MediaStudyCounts, on key: String) {
        totals.days[key, default: MediaStudyCounts()].add(delta)
        if totals.days.count > Self.retainedDays, let oldest = totals.days.keys.min(),
           let expired = totals.days.removeValue(forKey: oldest), expired.watched > 0 {
            if totals.earlierPlayback == nil { totals.earlierPlayback = [:] }
            totals.earlierPlayback?[oldest, default: 0] += expired.watched
            cachedStreak = nil
        }
    }

    private func settle(at now: TimeInterval) {
        guard let lastTick, now > lastTick else { return }
        let end = wasPlaying ? now : min(now, lastActive + 15)
        let seconds = wasPlaying ? min(1, now - lastTick) : max(0, end - lastTick)
        add(MediaStudyCounts(watched: wasPlaying ? seconds : 0, studied: seconds), now: now, endedAgo: now - end)
    }

    func sample(playing: Bool, cues: [SubtitleCue], time: Double, waiting: Bool = false,
                now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        settle(at: now)
        if waiting {
            lastTick = nil
            wasPlaying = false
            return
        }
        if lastTick == nil || playing || wasPlaying { lastActive = now }
        lastTick = now
        wasPlaying = playing
        guard playing else {
            // After 15 s of paused study there may be no more counter changes.
            if dirty, now - lastSave >= 30 { save() }
            return
        }
        // The displayed list may include a line kept on screen beyond its actual end.
        let active = Set(cues.lazy.filter { $0.start <= time && time < $0.end }.map(\.id))
        if active != counted {
            add(MediaStudyCounts(cues: active.subtracting(counted).count), now: now)
            counted = active
        }
    }

    func activity(lookup: Bool = false, translation: Bool = false,
                  now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        // Settle before extending the deadline, so the entire idle gap stays excluded.
        if lastTick != nil {
            settle(at: now)
            lastTick = now
        }
        lastActive = now
        add(MediaStudyCounts(lookups: lookup ? 1 : 0, translations: translation ? 1 : 0), now: now)
    }

    func resetPass() { counted.removeAll() }

    func finish(reset: Bool = true, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        settle(at: now)
        lastTick = nil
        wasPlaying = false
        if reset { resetPass() }
        save(flush: true)
    }

    private func save(flush: Bool = false) {
        guard !blocked, let file else { return }
        // Serialize checkpoints so a periodic write cannot replace a newer final one.
        if dirty {
            dirty = false
            lastSave = ProcessInfo.processInfo.systemUptime
            writer.async { [totals, weak self] in
                do {
                    try JSONEncoder().encode(totals).write(to: file, options: .atomic)
                    Task { @MainActor [weak self] in
                        guard let self, self.file == file, !self.blocked else { return }
                        self.warning = nil
                    }
                } catch {
                    Task { @MainActor [weak self] in
                        guard let self, self.file == file, !self.blocked else { return }
                        self.dirty = true
                        self.warning = "\(self.kind.name) statistics couldn’t be saved. Seiun will try again."
                    }
                }
            }
            cloud.localChanged(flush: flush)
            book.changed(flush: flush)
        } else if flush {
            cloud.flushPending()
            book.flushPending()
        }
        if flush { writer.sync {} }
    }
}
