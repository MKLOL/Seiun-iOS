// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

struct VideoStudyView: View {
    let playback: VideoPlaybackController
    let library: VideoLibraryStore
    @State private var ready = false

    var body: some View {
        Group {
            if ready {
                MediaStatisticsView(study: playback.videoStudy, currentID: playback.movie?.id)
            } else {
                ProgressView()
            }
        }
        .onAppear {
            playback.setViewingVideoStatistics(true)
            playback.prepareVideoStatistics(in: library)
            ready = true
        }
        .onDisappear { playback.setViewingVideoStatistics(false) }
    }
}

struct PodcastStatisticsToolbar: ToolbarContent {
    @State private var presented = false
    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Podcast statistics", systemImage: "chart.bar") { presented = true }
                .accessibilityIdentifier("podcast-library-statistics")
                .sheet(isPresented: $presented) { PodcastStatisticsView() }
        }
    }
}

struct PodcastStatisticsView: View {
    private let tracker = PodcastStudy.shared
    var body: some View {
        MediaStatisticsView(study: tracker.study, currentID: tracker.currentID)
            .onAppear { tracker.setViewingStatistics(true) }
            .onDisappear { tracker.setViewingStatistics(false) }
    }
}

/// Use the reading dashboard's components and chart math. The media clocks and goals
/// stay independent of the reading day, book statistics and iCloud preferences.
private struct MediaStatisticsView: View {
    let study: MediaStudy
    let currentID: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var tab = 0
    @State private var days = 30
    @State private var snapshot = Date.now
    @State private var spans: [UsageSpan] = []
    @State private var timelineFailure: String?
    @State private var reload = 0
    private var kind: MediaStudyKind { study.kind }
    private var activity: String { kind.action }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                StatisticsTabPicker(selection: $tab, labels: ["Overview", "Trends", "Episodes"])
                    .frame(maxWidth: 680)
                    .padding(.horizontal, 20).padding(.vertical, 8)
                if tab == 2 {
                    MediaEpisodeStatisticsView(study: study, currentID: currentID) { dismiss() }
                } else {
                    List {
                        if let warning = study.warning { Text(warning).foregroundStyle(.secondary) }
                        if tab == 0 { syncSection; overview }
                        else { trends }
                    }
                    .refreshable {
                        if let task = study.cloud.synchronize() { await task.value }
                        reload += 1
                    }
                    .modifier(StatisticsReadableWidth())
                    .id(tab)
                }
            }
            .seiunGroupedScreen()
            .navigationTitle("\(kind.name) statistics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("\(kind.rawValue)-statistics-done")
                }
            }
        }
        .onChange(of: phase, initial: true) { _, value in
            if value == .active { study.cloud.synchronize() }
        }
        .task(id: [tab, reload]) {
            if tab != 0 { spans = []; timelineFailure = nil }
            guard tab != 2 else { return }
            var previous: MediaStudyCounts?
            repeat {
                // Podcasts can keep playing in this sheet. While idle, avoid
                // redrawing the charts or reading the journal every 30 seconds.
                let totals = study.lifetime
                if previous != totals || !Calendar.current.isDateInToday(snapshot) {
                    previous = totals
                    snapshot = .now
                    if tab == 0 {
                        do {
                            let result = try await study.episodes.playbackSpans(on: snapshot)
                            guard !Task.isCancelled else { return }
                            spans = result
                            timelineFailure = nil
                        } catch {
                            guard !Task.isCancelled else { return }
                            timelineFailure = (error as? LocalizedError)?.errorDescription ?? "Couldn’t load the timeline."
                            return
                        }
                    }
                }
                guard kind == .podcast else { return }
                do { try await Task.sleep(for: .seconds(30), tolerance: .seconds(3)) } catch { return }
            } while !Task.isCancelled
        }
    }

    private var syncSection: some View {
        let cloud = study.cloud
        return Section {
            Toggle("Sync \(kind.rawValue) statistics with iCloud",
                   isOn: Binding(get: { cloud.enabled }, set: cloud.setEnabled))
                .accessibilityIdentifier("\(kind.rawValue)-statistics-icloud")
                .disabled(!study.canEditGoal && !cloud.enabled)
            if cloud.enabled && !cloud.working {
                Button("Sync now") { cloud.synchronize() }
            }
            if cloud.working { ProgressView("Syncing statistics…") }
            else if !cloud.message.isEmpty { Text(cloud.message).font(.footnote).foregroundStyle(.secondary) }
        } footer: {
            Text("Enable on each device using the same Apple Account to combine daily totals, goals and streaks. Episode details and the timeline stay on this device.")
        }
    }

    @ViewBuilder private var overview: some View {
        let counts = study.dailyCounts
        let today = Calendar.current.startOfDay(for: snapshot)
        let recent = counts[today] ?? MediaStudyCounts()
        let history = counts.map { DailyReading(date: $0.key, seconds: $0.value.watched) }.sorted { $0.date < $1.date }
        Section("Today") {
            StatisticsTodaySummary(date: today, title: "\(activity) time", seconds: recent.watched,
                detail: "\(StatisticsMath.readingTime(recent.studied)) focused study")
            StatisticsMetricGrid(tiles: [
                ("Word taps", recent.lookups), ("Translation views", recent.translations), (kind.lines, recent.cues)
            ])
            if let timelineFailure {
                Text(timelineFailure).foregroundStyle(.secondary)
                Button("Retry") { reload += 1 }
            } else {
                StatisticsTimelineRows(spans: spans, resetHour: 0, label: "\(activity) timeline",
                                       other: "Other episodes", showSessions: false)
            }
        }
        StatisticsStreakSection(title: "\(activity) streak", streak: study.streak(), goalMinutes: study.goalMinutes,
            verb: kind == .video ? "Watch" : "Listen",
            footer: "Only playback counts toward the daily goal. The day resets at local midnight.",
            identifierPrefix: kind.rawValue, canEdit: study.canEditGoal, exactGoalLimit: 600) { minutes in
                study.setGoalMinutes(minutes)
                snapshot = .now
            }
        totals(study.lifetime, title: "All time")
        Section("Last 16 weeks") {
            ReadingHeatmap(days: history, activity: activity, verb: kind == .video ? "Watched" : "Listened",
                           resetHourOverride: 0, calendar: .current)
        }
        Section("Time by weekday") { WeekdayReadingChart(days: history, calendar: .current) }
    }

    private func totals(_ counts: MediaStudyCounts, title: String) -> some View {
        Section {
            LabeledContent("\(activity) time", value: StatisticsMath.readingTime(counts.watched))
            LabeledContent("Focused study", value: StatisticsMath.readingTime(counts.studied))
            LabeledContent("Word taps", value: counts.lookups.formatted())
            LabeledContent("Translation views", value: counts.translations.formatted())
            LabeledContent(kind.lines, value: counts.cues.formatted())
        } header: {
            Text(title)
        } footer: {
            Text("Focused study includes playback and up to 15 seconds after each interaction while paused. Episodes shows the full time spent paused.")
        }
    }

    @ViewBuilder private var trends: some View {
        let values = study.dailyCounts
        StatisticsPeriodPicker(days: $days, periods: [7, 14, 30, 90])
        StatisticsDurationTrend(title: "Daily \(activity.lowercased()) time",
            points: series(values.mapValues(\.watched)), empty: "No playback in the last \(days) days.")
        StatisticsDurationTrend(title: "Focused study", points: series(values.mapValues(\.studied)),
            empty: "No study time in the last \(days) days.")
        StatisticsTrendChart(title: "Word taps", points: series(values.mapValues { Double($0.lookups) }))
        StatisticsTrendChart(title: "Translation views", points: series(values.mapValues { Double($0.translations) }))
        StatisticsTrendChart(title: kind.lines, points: series(values.mapValues { Double($0.cues) }))
        totals(study.recent(days: days, now: snapshot), title: "Last \(days) days")
    }

    private func series(_ values: [Date: Double]) -> [ReadingTrendPoint] {
        ReadingTrends.series(values: values, days: days, now: snapshot, resetHour: 0,
                            calendar: .current, historyCalendar: .current)
    }
}
