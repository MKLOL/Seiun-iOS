// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import ViewerCore

/// Local aggregates only. No movie titles, subtitle text, tap history or account IDs.
nonisolated struct VideoStudyCounts: Codable, Equatable, Sendable {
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
        cues += other.cues
        lookups += other.lookups
        translations += other.translations
    }
}

/// Driven by the existing VLC poll, never by a separate playback timer. The clock
/// measures elapsed real time, independent of playback rate and skipped footage.
@MainActor final class VideoStudy {
    let episodes = VideoEpisodeHistory()
    /// Keep the shared streak engine's running totals when a day ages out of
    /// the 32-day detail window. Only the last qualifying date is needed.
    private nonisolated struct EarlierDays: Codable, Sendable {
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

    private nonisolated struct Totals: Codable, Sendable {
        var lifetime = VideoStudyCounts()
        var days: [Date: VideoStudyCounts] = [:]
        // Optional so earlier files continue to supply their existing listening days.
        var earlier: EarlierDays?
        var goalMinutes: Int?
        var goalHistory: String?
        var goalUpdatedAt: Int64?
    }
    private let wallClock: () -> Date
    private var cachedStreak: (today: Date, zone: TimeZone, progress: ReadingStreakProgress)?
    private var totals = Totals()
    private var day: DateInterval?
    private var lastTick: TimeInterval?
    private var lastActive: TimeInterval = 0
    private var wasPlaying = false
    private var counted: Set<String> = []
    private var file: URL?
    private var blocked = false
    private var dirty = false
    private var lastSave: TimeInterval = 0
    private let writer = DispatchQueue(label: "seiun.video.study", qos: .utility)
    private(set) var warning: String?
    var lifetime: VideoStudyCounts { totals.lifetime }
    var goalMinutes: Int { totals.goalMinutes ?? 10 }
    var canEditGoal: Bool { !blocked }

    init(wallClock: @escaping () -> Date = { .now }) {
        self.wallClock = wallClock
    }

    func load(from file: URL?) {
        guard self.file != file else { return }
        finish()
        self.file = file
        totals = Totals()
        day = nil
        cachedStreak = nil
        blocked = false
        warning = nil
        dirty = false
        lastSave = ProcessInfo.processInfo.systemUptime
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let values = try JSONDecoder().decode(Totals.self, from: Data(contentsOf: file))
            guard values.lifetime.valid, values.days.count <= 32, values.days.values.allSatisfy(\.valid),
                  values.earlier?.valid != false, (1...600).contains(values.goalMinutes ?? 10),
                  (0..<Int64.max).contains(values.goalUpdatedAt ?? 0)
            else { throw CocoaError(.fileReadCorruptFile) }
            totals = values
        } catch {
            blocked = true
            warning = "Saved video statistics couldn’t be read. The original file has been preserved."
        }
    }

    func recent(days: Int, now: Date = .now) -> VideoStudyCounts {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        guard let start = calendar.date(byAdding: .day, value: 1 - days, to: today) else { return .init() }
        return totals.days.reduce(into: VideoStudyCounts()) { result, item in
            if item.key >= start && item.key <= today { result.add(item.value) }
        }
    }

    /// Share reading's calendar-day and dated-goal rules, but never touch reading
    /// preferences, sync queues or account data. Paused study earns no listening time.
    func streak() -> ReadingStreakProgress {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: wallClock())
        if let cachedStreak, cachedStreak.today == today, cachedStreak.zone == calendar.timeZone {
            return cachedStreak.progress
        }
        let days = StatisticsMath.combine(totals.days.map {
            DailyReading(date: calendar.startOfDay(for: $0.key), seconds: $0.value.watched)
        })
        let progress = ReadingStreakRules.run(days, minimumSeconds: Double(goalMinutes * 60), through: today,
            today: today, calendar: calendar, history: totals.goalHistory ?? "", state: totals.earlier?.state).progress
        cachedStreak = (today, calendar.timeZone, progress)
        return progress
    }

    func setGoalMinutes(_ minutes: Int) {
        let next = ReadingDay.normalizedGoal(minutes)
        guard canEditGoal, next != goalMinutes else { return }
        let now = wallClock()
        let previous = totals.goalUpdatedAt ?? 0
        guard previous < Int64.max - 1 else { return }
        let stamp = max(Int64(now.timeIntervalSince1970 * 1000), previous + 1)
        guard let history = try? HoshiCore.call("streak.edit-goal", payload: [
            "history": totals.goalHistory ?? "", "day": ReadingDay.key(now, calendar: .current),
            "old": goalMinutes, "new": next, "stamp": stamp
        ]) as? String else {
            warning = "The daily listening goal couldn’t be changed."
            return
        }
        totals.goalMinutes = next
        totals.goalHistory = history
        totals.goalUpdatedAt = stamp
        cachedStreak = nil
        dirty = true
        save()
    }

    private func add(_ delta: VideoStudyCounts, now: TimeInterval) {
        guard delta != VideoStudyCounts() else { return }
        let date = wallClock()
        if day?.contains(date) != true || day?.end == date {
            day = Calendar.current.dateInterval(of: .day, for: date)
        }
        let key = day?.start ?? Calendar.current.startOfDay(for: date)
        totals.lifetime.add(delta)
        // A poll landing just after midnight may have earned the last fraction
        // of yesterday's goal. Split that real playback interval at the boundary.
        let elapsedToday = max(0, date.timeIntervalSince(key))
        if delta.watched > elapsedToday {
            let prior = delta.watched - elapsedToday
            let yesterday = Calendar.current.startOfDay(for: key.addingTimeInterval(-1))
            record(VideoStudyCounts(watched: prior, studied: prior), on: yesterday)
            if elapsedToday > 0 { record(VideoStudyCounts(watched: elapsedToday, studied: elapsedToday), on: key) }
        } else {
            record(delta, on: key)
        }
        if delta.watched > 0 { cachedStreak = nil }
        dirty = true
        if now - lastSave >= 30 { save() }
    }

    private func record(_ delta: VideoStudyCounts, on key: Date) {
        totals.days[key, default: VideoStudyCounts()].add(delta)
        if totals.days.count > 32, let oldest = totals.days.keys.min(),
           let expired = totals.days.removeValue(forKey: oldest) {
            let record = DailyReading(date: oldest, seconds: expired.watched)
            let result = ReadingStreakRules.run([record], minimumSeconds: Double(goalMinutes * 60), through: oldest,
                calendar: .current, history: totals.goalHistory ?? "", state: totals.earlier?.state)
            totals.earlier = EarlierDays(result.state)
            cachedStreak = nil
        }
    }

    private func settle(at now: TimeInterval) {
        guard let lastTick, now > lastTick else { return }
        let seconds = wasPlaying ? min(1, now - lastTick) : max(0, min(now, lastActive + 15) - lastTick)
        add(VideoStudyCounts(watched: wasPlaying ? seconds : 0, studied: seconds), now: now)
    }

    func sample(playing: Bool, cues: [SubtitleCue], time: Double,
                now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        settle(at: now)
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
            add(VideoStudyCounts(cues: active.subtracting(counted).count), now: now)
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
        add(VideoStudyCounts(lookups: lookup ? 1 : 0, translations: translation ? 1 : 0), now: now)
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
                        self.warning = "Video statistics couldn’t be saved. Seiun will try again."
                    }
                }
            }
        }
        if flush { writer.sync {} }
    }
}

struct VideoStudyView: View {
    let playback: VideoPlaybackController
    var library: VideoLibraryStore = .shared
    @Environment(\.dismiss) private var dismiss
    @State private var showingOverview = false
    @State private var ready = false
    @State private var range = 1

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Video statistics", selection: $showingOverview) {
                    Text("Episodes").tag(false)
                    Text("Overview").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal).padding(.top, 8)
                if ready {
                    if showingOverview {
                        overview(playback.videoStudy)
                    } else {
                        VideoEpisodeStatisticsView(study: playback.videoStudy, currentID: playback.movie?.id) {
                            dismiss()
                        }
                    }
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Video statistics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("video-statistics-done")
                }
            }
        }
        // Observe the whole presentation so navigating into a session or back
        // to the episode list never resumes a paused study clock.
        .onAppear {
            playback.setViewingVideoStatistics(true)
            playback.prepareVideoStatistics(in: library)
            ready = true
        }
        .onDisappear { playback.setViewingVideoStatistics(false) }
    }

    private func overview(_ study: VideoStudy) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let counts = range == 0 ? study.lifetime : study.recent(days: range)
            Form {
                Picker("Time period", selection: $range) {
                    Text("Today").tag(1)
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("All time").tag(0)
                }.pickerStyle(.segmented)
                Section {
                    LabeledContent("Watching", value: duration(counts.watched))
                    LabeledContent("Study time", value: duration(counts.studied))
                    LabeledContent("Subtitles heard", value: counts.cues.formatted())
                    LabeledContent("Word taps", value: counts.lookups.formatted())
                    LabeledContent("Translation actions", value: counts.translations.formatted())
                } footer: {
                    Text("Study time includes watching and up to 15 seconds after each interaction while paused. Totals stay on this device.")
                }
                listeningStreak(study)
                if let warning = study.warning { Text(warning).foregroundStyle(.secondary) }
            }
        }
    }

    private func listeningStreak(_ study: VideoStudy) -> some View {
        let streak = study.streak()
        let reached = streak.todaySeconds >= streak.todayGoal
        return Section {
            LabeledContent("Current streak", value: days(streak.current))
                .accessibilityIdentifier("video-streak-current")
            LabeledContent("Longest streak", value: days(streak.longest))
                .accessibilityIdentifier("video-streak-longest")
            VStack(alignment: .leading, spacing: 8) {
                ProgressView(value: min(streak.todaySeconds, streak.todayGoal), total: streak.todayGoal)
                    .tint(reached ? .orange : .accentColor)
                    .accessibilityLabel("Today's listening goal")
                    .accessibilityValue("\(duration(streak.todaySeconds)) of \(duration(streak.todayGoal))")
                    .accessibilityIdentifier("video-streak-progress")
                Label(reached ? "Today's goal reached" : "\(duration(ceil(streak.todayGoal - streak.todaySeconds))) left today",
                      systemImage: reached ? "checkmark.circle.fill" : "play.circle")
                    .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            Picker("Daily goal", selection: Binding(get: { study.goalMinutes }, set: { study.setGoalMinutes($0) })) {
                ForEach(1...600, id: \.self) { minutes in Text("\(minutes) min").tag(minutes) }
            }
            .pickerStyle(.navigationLink)
            .accessibilityIdentifier("video-streak-goal")
            .disabled(!study.canEditGoal)
        } header: {
            Text("Daily listening streak")
        } footer: {
            Text("Only playback counts. Reach your goal by local midnight to keep your streak. A new goal applies starting today. Earlier days keep their original goals.")
        }
    }

    private func days(_ count: Int) -> String { count == 1 ? "1 day" : "\(count) days" }

    private func duration(_ seconds: Double) -> String {
        Duration.seconds(seconds.rounded(.down)).formatted(.time(pattern: .hourMinuteSecond))
    }
}
