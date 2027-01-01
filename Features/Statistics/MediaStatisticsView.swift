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
                        let bookTask = study.book.synchronize()
                        if let task = study.cloud.synchronize() { await task.value }
                        await bookTask?.value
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
            if value == .active {
                study.cloud.synchronize()
                study.book.synchronize()
            }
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

    @ViewBuilder private var syncSection: some View {
        let cloud = study.cloud
        let book = study.book
        let connected = HttpSyncSettingsStore.shared.isConfigured
        Section {
            Toggle("Sync \(kind.rawValue) statistics with iCloud",
                   isOn: Binding(get: { cloud.enabled }, set: cloud.setEnabled))
                .accessibilityIdentifier("\(kind.rawValue)-statistics-icloud")
                .disabled(!study.canEditGoal && !cloud.enabled)
            if connected || book.enabled {
                Toggle("Sync \(kind.rawValue) statistics with Book Sync",
                       isOn: Binding(get: { book.enabled }, set: book.setEnabled))
                    .accessibilityIdentifier("\(kind.rawValue)-statistics-book-sync")
                    .disabled(!study.canEditGoal && !book.enabled)
            }
            if cloud.working || book.working {
                ProgressView("Syncing statistics…")
            } else if cloud.enabled || book.enabled || book.sharing {
                Button("Sync now") { cloud.synchronize(); book.synchronize() }
            }
            if !cloud.message.isEmpty { Text("iCloud · " + cloud.message).font(.footnote).foregroundStyle(.secondary) }
            if !book.message.isEmpty { Text(book.message).font(.footnote).foregroundStyle(.secondary) }
        } footer: {
            Text("Choose the same service on each device to combine existing and new totals, goals and streaks. Book Sync shares these with your connected library. Both services count each device once. Episode details stay out of these totals.")
        }
        .task(id: HttpSyncSettingsStore.shared.currentConfig().generation) {
            if connected { await book.checkAccess() }
        }
        if book.staffAvailable || book.sharing {
            Section {
                Toggle("Share new \(kind.rawValue) interactions",
                       isOn: Binding(get: { book.sharing || book.enrolling }, set: { book.setSharing($0) }))
                    .disabled(!book.sharing && !book.enrolling && (book.working || !study.episodes.enabled || !book.staffAvailable))
                    .accessibilityIdentifier("\(kind.rawValue)-staff-interactions")
                if !study.episodes.enabled { Text("Episode recording is off.").font(.footnote) }
                if !book.staffMessage.isEmpty { Text(book.staffMessage).font(.footnote) }
            } header: { Text("Staff and QA") } footer: {
                Text("Send new playback, timing and study events to Book Sync for quality testing. Includes session and episode identifiers, pauses, seeks, taps and translation actions. Excludes titles, words, subtitle text and media. Stored for up to 365 days. Turning this off stops future uploads. Other devices don’t download these events.")
            }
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
                StatisticsTimelineRows(spans: spans, resetHour: 0, label: study.cloud.enabled || study.book.enabled ? "\(activity) timeline on this device" : "\(activity) timeline",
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
