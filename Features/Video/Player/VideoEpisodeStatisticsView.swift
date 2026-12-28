// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import ViewerCore

private func videoElapsed(_ seconds: Double) -> String {
    Duration.seconds(seconds.rounded(.down)).formatted(.time(pattern: .hourMinuteSecond))
}

private extension VideoEpisodeSummary {
    var episodeLabel: String {
        let label = VideoEpisode(show: show, season: season, episode: episode).label
        return [show, label].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// Read a snapshot once per visit. Looking at statistics pauses the episode
/// clock, so the list and the drill-down describe the same point in time.
struct VideoEpisodeStatisticsView: View {
    let study: VideoStudy
    let currentID: String?
    let close: () -> Void
    @State private var rows: [VideoEpisodeSummary]?
    @State private var failure: String?
    @State private var retry = 0
    @State private var search = ""
    @State private var recording = true

    var body: some View {
        Group {
            if let rows {
                if rows.isEmpty {
                    ContentUnavailableView(
                        recording ? "No episode history yet" : "Episode history is off",
                        systemImage: "chart.bar",
                        description: Text(recording
                            ? "Watch a video to compare playing time, pauses and lookups. Earlier totals are in Overview."
                            : "Use History Options to record episodes. Overview still shows your listening totals."))
                } else {
                    episodes(rows)
                }
            } else if let failure {
                ContentUnavailableView {
                    Label("Couldn’t load episode history", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Retry") { retry += 1 }
                }
            } else {
                ProgressView("Loading episodes…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                NavigationLink {
                    VideoHistoryOptions(study: study, recording: $recording, close: close) {
                        search = ""
                        rows = []
                    }
                } label: {
                    Label("History Options", systemImage: "slider.horizontal.3")
                }
                .accessibilityIdentifier("video-episode-history-options")
                .disabled(rows == nil && failure == nil)
            }
        }
        .task(id: retry) {
            recording = study.episodes.enabled
            guard rows == nil else { return }
            failure = nil
            do {
                let result = try await study.episodes.summaries()
                if !Task.isCancelled { rows = result }
            } catch {
                if !Task.isCancelled {
                    failure = (error as? LocalizedError)?.errorDescription
                        ?? "Your listening totals are still available in Overview."
                }
            }
        }
    }

    private func episodes(_ all: [VideoEpisodeSummary]) -> some View {
        let matches = search.isEmpty ? all : all.filter {
            $0.title.localizedCaseInsensitiveContains(search) || $0.episodeLabel.localizedCaseInsensitiveContains(search)
        }
        let current = matches.first { $0.id == currentID }
        let others = current == nil ? matches : matches.filter { $0.id != currentID }
        return List {
            if !recording {
                Label("Recording is off", systemImage: "pause.circle").foregroundStyle(.secondary)
            }
            if let current {
                Section("This episode") {
                    link(current, identifier: "video-current-episode")
                }
            }
            if !others.isEmpty {
                Section("Recently watched") {
                    ForEach(others) { row in
                        link(row, identifier: row.id == others.first?.id ? "video-recent-episode" : "video-history-\(row.id)")
                    }
                }
            }
            if !matches.isEmpty {
                Text("Total time includes all pauses while the player is open in the foreground. Episode history stays on this device. Use History Options to export or clear it.")
                    .font(.footnote).foregroundStyle(.secondary).listRowBackground(Color.clear)
            }
        }
        .modifier(StatisticsReadableWidth())
        .overlay {
            if matches.isEmpty { ContentUnavailableView.search(text: search) }
        }
        .searchable(text: $search, prompt: "Find an episode")
    }

    private func link(_ row: VideoEpisodeSummary, identifier: String) -> some View {
        let metrics = row.metrics
        return NavigationLink {
            VideoEpisodeDetail(study: study, episode: row, close: close)
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                if !row.episodeLabel.isEmpty {
                    Text(row.episodeLabel).font(.subheadline).foregroundStyle(.secondary)
                }
                Text(row.title).font(.headline).lineLimit(2)
                HStack {
                    Text(videoElapsed(metrics.elapsed)).font(.title3.bold()).monospacedDigit()
                    Text("total").font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    Text(row.lastViewed, format: .dateTime.month(.abbreviated).day())
                        .font(.caption).foregroundStyle(.secondary)
                }
                VideoTimeBar(metrics: metrics)
                StatisticsFlowLayout(spacing: 12) {
                    Label { Text(videoElapsed(metrics.watched)) } icon: {
                        Image(systemName: "play.fill").foregroundStyle(.tint)
                    }
                    .accessibilityLabel("Playing \(videoElapsed(metrics.watched))")
                    Label { Text(videoElapsed(metrics.paused)) } icon: {
                        Image(systemName: "pause.fill").foregroundStyle(.orange)
                    }
                    .accessibilityLabel("Paused \(videoElapsed(metrics.paused))")
                }
                .font(.subheadline.weight(.medium)).monospacedDigit()
                Text("\(StatisticsFormat.count(metrics.wordTaps, "word tap", "word taps")) · \(StatisticsFormat.count(metrics.translations, "translation", "translations"))")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
        }
        .accessibilityIdentifier(identifier)
    }
}

private struct VideoTimeBar: View {
    let metrics: VideoEpisodeMetrics

    var body: some View {
        GeometryReader { geometry in
            let fraction = metrics.elapsed > 0 ? max(0, min(1, metrics.watched / metrics.elapsed)) : 0
            Color.orange
                .opacity(metrics.elapsed > 0 ? 1 : 0)
                .overlay(alignment: .leading) {
                    Color.accentColor.frame(width: geometry.size.width * fraction)
                }
                .background(Color(.tertiarySystemFill))
                .clipShape(Capsule())
        }
        .frame(height: 7)
        .accessibilityHidden(true)
    }
}

private struct VideoEpisodeDetail: View {
    let study: VideoStudy
    let episode: VideoEpisodeSummary
    let close: () -> Void
    @State private var sessions: [VideoSessionSummary]?
    @State private var failed = false

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 5) {
                    if !episode.episodeLabel.isEmpty {
                        Text(episode.episodeLabel).foregroundStyle(.secondary)
                    }
                    Text(episode.title).font(.title3.bold())
                    if episode.duration > 0 {
                        Text("Runtime \(videoElapsed(episode.duration)) · \(StatisticsFormat.count(episode.sessionCount, "session", "sessions"))")
                            .foregroundStyle(.secondary).font(.subheadline)
                    }
                }
                if let first = episode.firstCompletionElapsed {
                    metric("Time to first finish", videoElapsed(first), "first-finish")
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Total time").font(.subheadline).foregroundStyle(.secondary)
                    Text(videoElapsed(episode.metrics.elapsed)).font(.largeTitle.bold()).monospacedDigit()
                    VideoTimeBar(metrics: episode.metrics)
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Total time")
                .accessibilityValue(videoElapsed(episode.metrics.elapsed))
                .accessibilityIdentifier("video-episode-elapsed")
                metric("Playing", videoElapsed(episode.metrics.watched), "playing", icon: "play.fill")
                metric("Paused", videoElapsed(episode.metrics.paused), "paused", icon: "pause.fill")
                metric("Focused study", videoElapsed(episode.metrics.focused), "focused")
                metric("Pauses", episode.metrics.pauses.formatted(), "pauses")
            } footer: {
                Text("Total time includes long pauses and rewatches. Focused study counts playback and up to 15 seconds after each interaction while paused.")
            }
            VideoInteractionCounts(metrics: episode.metrics)
            Section("Sessions") {
                if let sessions {
                    ForEach(sessions) { session in
                        DisclosureGroup {
                            metric("Playing", videoElapsed(session.metrics.watched), "session-playing")
                            metric("Paused", videoElapsed(session.metrics.paused), "session-paused")
                            metric("Pauses", session.metrics.pauses.formatted(), "session-pauses")
                            metric("Word taps", session.metrics.wordTaps.formatted(), "session-taps")
                            metric("Successful lookups", session.metrics.lookups.formatted(), "session-lookups")
                            metric("Translation views", session.metrics.translations.formatted(), "session-translations")
                        } label: {
                            StatisticsSummaryRow(
                                title: session.started.formatted(date: .abbreviated, time: .shortened),
                                subtitle: "\(TimeLabel.format(session.startPosition)) → \(TimeLabel.format(session.position))",
                                value: videoElapsed(session.metrics.elapsed))
                        }
                    }
                } else if failed {
                    Text("Couldn’t load sessions.").foregroundStyle(.secondary)
                } else {
                    ProgressView("Loading sessions…")
                }
            }
        }
        .accessibilityIdentifier("video-episode-details")
        .modifier(StatisticsReadableWidth())
        .navigationTitle("Episode statistics")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", action: close).accessibilityIdentifier("video-statistics-done")
            }
        }
        .task(id: episode.id) {
            do {
                let result = try await study.episodes.sessions(for: episode.id)
                if !Task.isCancelled { sessions = result }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

@MainActor private func metric(_ label: String, _ value: String, _ id: String, icon: String? = nil) -> some View {
    LabeledContent {
        Text(value).monospacedDigit()
    } label: {
        if let icon {
            Label {
                Text(label)
            } icon: {
                Image(systemName: icon).foregroundStyle(icon == "play.fill" ? Color.accentColor : .orange)
            }
        } else {
            Text(label)
        }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(label)
    .accessibilityValue(value)
    .accessibilityIdentifier("video-episode-\(id)")
}

private struct VideoInteractionCounts: View {
    let metrics: VideoEpisodeMetrics

    var body: some View {
        Section {
            metric("Word taps", metrics.wordTaps.formatted(), "word-taps")
            metric("Successful lookups", metrics.lookups.formatted(), "lookups")
            metric("Translation views", metrics.translations.formatted(), "translations")
            metric("Subtitle translation requests", metrics.translationRequests.formatted(), "translation-requests")
            metric("Translated lines saved", metrics.linesSaved.formatted(), "lines-saved")
            metric("Frame translation requests", metrics.frameRequests.formatted(), "frame-requests")
            metric("Subtitles heard", metrics.cues.formatted(), "cues")
            metric("Subtitle replays", metrics.replays.formatted(), "replays")
            metric("Seeks", metrics.seeks.formatted(), "seeks")
            metric("Reached the end", metrics.completions.formatted(), "completions")
            metric("Sent to Anki", metrics.cards.formatted(), "cards")
            metric("Touches and key presses", metrics.inputs.formatted(), "inputs")
        } header: {
            Text("Interactions")
        } footer: {
            Text("Word taps include attempts without a match. Each translated line opened counts as a view, even on repeat. One translation request can save several lines. Anki includes drafts sent to AnkiMobile for confirmation.")
        }
    }
}

private struct VideoHistoryOptions: View {
    let study: VideoStudy
    @Binding var recording: Bool
    let close: () -> Void
    let cleared: () -> Void
    @State private var confirming = false
    @State private var clearing = false
    @State private var preparing = false
    @State private var exportURL: URL?
    @State private var status: String?

    var body: some View {
        Form {
            Section {
                Toggle("Record episode activity", isOn: $recording)
                    .accessibilityIdentifier("video-episode-tracking")
                    .onChange(of: recording) { _, enabled in study.episodes.enabled = enabled }
            } footer: {
                Text("Seiun stores episode titles, timestamps, playback positions and study actions on this device. Turning recording off preserves existing history. Overview totals and listening streaks continue separately.")
            }
            Section {
                if let exportURL {
                    ShareLink(item: exportURL, preview: SharePreview("Seiun episode history")) {
                        Label("Share episode history", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("video-episode-share")
                } else if preparing {
                    ProgressView("Preparing export…")
                } else {
                    Button("Prepare export", systemImage: "square.and.arrow.up") {
                        status = nil
                        preparing = true
                    }
                    .accessibilityIdentifier("video-episode-export")
                }
            } footer: {
                Text("The JSON Lines file includes all recorded sessions and individual events. You choose where to share it.")
            }
            .disabled(clearing)
            Section {
                Button("Clear episode history", role: .destructive) { confirming = true }
                    .accessibilityIdentifier("video-episode-clear")
                    .disabled(preparing || clearing)
                    .confirmationDialog("Clear all episode history on this device?", isPresented: $confirming,
                                        titleVisibility: .visible) {
                        Button("Clear history", role: .destructive) {
                            status = nil
                            clearing = true
                        }
                    } message: {
                        Text("This permanently deletes all recorded sessions and interactions. Your watch positions, Overview totals and listening streaks are kept.")
                    }
                if let status { Text(status).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("History Options")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", action: close).accessibilityIdentifier("video-statistics-done")
            }
        }
        .task(id: preparing) {
            guard preparing else { return }
            defer { preparing = false }
            do {
                let url = try await study.episodes.export()
                if Task.isCancelled { try? FileManager.default.removeItem(at: url) }
                else { exportURL = url }
            } catch {
                status = "Couldn’t export episode history. Please try again."
            }
        }
        .task(id: clearing) {
            guard clearing else { return }
            defer { clearing = false }
            do {
                try await study.episodes.clear()
                removeExport()
                cleared()
                status = "Episode history cleared."
            } catch {
                status = "Couldn’t clear episode history. Please try again."
            }
        }
        .onDisappear { removeExport() }
    }

    private func removeExport() {
        if let exportURL { try? FileManager.default.removeItem(at: exportURL) }
        exportURL = nil
    }
}
