// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import ViewerCore

private func mediaElapsed(_ seconds: Double) -> String {
    Duration.seconds(seconds.rounded(.down)).formatted(.time(pattern: .hourMinuteSecond))
}

private extension MediaEpisodeSummary {
    /// The database returns newest first. Accumulate in playback order so the
    /// first finish still stops at the first completion, even after a rewatch.
    init?(newestFirst sessions: [MediaSessionSummary]) {
        guard let first = sessions.last else { return nil }
        self.init(first)
        for session in sessions.reversed() { include(session) }
    }

    var episodeLabel: String {
        let label = VideoEpisode(show: show, season: season, episode: episode).label
        return [show, label].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// Podcast playback can continue while viewing statistics.
struct MediaEpisodeStatisticsView: View {
    let study: MediaStudy
    let currentID: String?
    let close: () -> Void
    @State private var rows: [MediaEpisodeSummary]?
    @State private var failure: String?
    @State private var partialHistory = false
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
                            ? "Play an episode to compare playing time, pauses and lookups. Earlier totals are in Overview."
                            : "Use History Options to record episodes. Overview still shows your playback totals."))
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
                    MediaHistoryOptions(study: study, recording: $recording, close: close) {
                        search = ""
                        partialHistory = false
                        rows = []
                    }
                } label: {
                    Label("History Options", systemImage: "slider.horizontal.3")
                }
                .accessibilityIdentifier("\(study.kind.rawValue)-episode-history-options")
                .disabled(rows == nil && failure == nil)
            }
        }
        .safeAreaInset(edge: .top) {
            if partialHistory, rows != nil {
                Label("Some damaged sessions were skipped. Totals may be incomplete.", systemImage: "exclamationmark.triangle")
                    .font(.callout).padding(.horizontal).padding(.vertical, 6)
            }
        }
        .task(id: retry) {
            recording = study.episodes.enabled
            failure = nil
            do {
                if rows == nil {
                    let result = try await study.episodes.summaryReport()
                    if !Task.isCancelled {
                        rows = result.rows
                        partialHistory = result.skipped > 0
                    }
                } else if let currentID {
                    // Returning from a detail or History Options only requires
                    // a refresh of the current episode. Keep the list in place.
                    let sessions = try await study.episodes.sessions(for: currentID)
                    guard !Task.isCancelled, let current = MediaEpisodeSummary(newestFirst: sessions) else { return }
                    if let index = rows?.firstIndex(where: { $0.id == currentID }) {
                        rows?[index] = current
                    } else {
                        rows?.insert(current, at: 0)
                    }
                }
            } catch {
                if !Task.isCancelled {
                    rows = nil
                    failure = (error as? LocalizedError)?.errorDescription
                        ?? "Your playback totals are still available in Overview."
                }
            }
        }
    }

    private func episodes(_ all: [MediaEpisodeSummary]) -> some View {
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
                    link(current, identifier: "\(study.kind.rawValue)-current-episode")
                }
            }
            if !others.isEmpty {
                Section("Recent episodes") {
                    ForEach(others) { row in
                        link(row, identifier: row.id == others.first?.id ? "\(study.kind.rawValue)-recent-episode" : "\(study.kind.rawValue)-history-\(row.id)")
                    }
                }
            }
            if !matches.isEmpty {
                Text(study.kind == .podcast
                     ? "Total time includes background listening. Pauses count only while the player is visible. Use History Options to export or clear the history on this device."
                     : "Total time includes playback and pauses while the player is open in the foreground. Use History Options to export or clear the history on this device.")
                    .font(.footnote).foregroundStyle(.secondary).listRowBackground(Color.clear)
            }
        }
        .modifier(StatisticsReadableWidth())
        .overlay {
            if matches.isEmpty { ContentUnavailableView.search(text: search) }
        }
        .searchable(text: $search, prompt: "Find an episode")
    }

    private func link(_ row: MediaEpisodeSummary, identifier: String) -> some View {
        let metrics = row.metrics
        return NavigationLink {
            MediaEpisodeDetail(study: study, selection: row, close: close)
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                if !row.episodeLabel.isEmpty {
                    Text(row.episodeLabel).font(.subheadline).foregroundStyle(.secondary)
                }
                Text(row.title).font(.headline).lineLimit(2)
                HStack {
                    Text(mediaElapsed(metrics.elapsed)).font(.title3.bold()).monospacedDigit()
                    Text("total").font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    Text(row.lastViewed, format: .dateTime.month(.abbreviated).day())
                        .font(.caption).foregroundStyle(.secondary)
                }
                MediaTimeBar(metrics: metrics)
                StatisticsFlowLayout(spacing: 12) {
                    Label { Text(mediaElapsed(metrics.watched)) } icon: {
                        Image(systemName: "play.fill").foregroundStyle(.tint)
                    }
                    .accessibilityLabel("Playing \(mediaElapsed(metrics.watched))")
                    Label { Text(mediaElapsed(metrics.paused)) } icon: {
                        Image(systemName: "pause.fill").foregroundStyle(.orange)
                    }
                    .accessibilityLabel("Paused \(mediaElapsed(metrics.paused))")
                }
                .font(.subheadline.weight(.medium)).monospacedDigit()
                Text("\(StatisticsFormat.count(metrics.wordTaps, "word tap", "word taps")) · \(StatisticsFormat.count(metrics.translations, "translation view", "translation views"))")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
        }
        .accessibilityIdentifier(identifier)
    }
}

private struct MediaTimeBar: View {
    let metrics: MediaEpisodeMetrics

    var body: some View {
        GeometryReader { geometry in
            let fraction = metrics.elapsed > 0 ? max(0, min(1, metrics.watched / metrics.elapsed)) : 0
            Color.orange
                .opacity(metrics.elapsed > 0 ? 1 : 0)
                .overlay(alignment: .leading) {
                    Color.seiunAccent.frame(width: geometry.size.width * fraction)
                }
                .background(Color(.tertiarySystemFill))
                .clipShape(Capsule())
        }
        .frame(height: 7)
        .accessibilityHidden(true)
    }
}

private struct MediaEpisodeDetail: View {
    let study: MediaStudy
    let selection: MediaEpisodeSummary
    let close: () -> Void
    @State private var refreshed: MediaEpisodeSummary?
    @State private var sessions: [MediaSessionSummary]?
    @State private var failed = false
    private var episode: MediaEpisodeSummary { refreshed ?? selection }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 5) {
                    if !episode.episodeLabel.isEmpty {
                        Text(episode.episodeLabel).foregroundStyle(.secondary)
                    }
                    Text(episode.title).font(.title3.bold())
                    if episode.duration > 0 {
                        let position = min(episode.position, episode.duration)
                        let count = StatisticsFormat.count(episode.sessionCount, "session", "sessions")
                        StatisticsProgressRow(
                            label: "\(mediaElapsed(position)) of \(mediaElapsed(episode.duration)) · \(count)",
                            position: position, total: episode.duration)
                    }
                }
                if let first = episode.firstCompletionElapsed {
                    metric(study.kind, "Time to first finish", mediaElapsed(first), "first-finish")
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Total time").font(.subheadline).foregroundStyle(.secondary)
                    Text(mediaElapsed(episode.metrics.elapsed)).font(.largeTitle.bold()).monospacedDigit()
                    MediaTimeBar(metrics: episode.metrics)
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Total time")
                .accessibilityValue(mediaElapsed(episode.metrics.elapsed))
                .accessibilityIdentifier("\(study.kind.rawValue)-episode-elapsed")
                metric(study.kind, "Playing", mediaElapsed(episode.metrics.watched), "playing", icon: "play.fill")
                metric(study.kind, "Paused", mediaElapsed(episode.metrics.paused), "paused", icon: "pause.fill")
                metric(study.kind, "Focused study", mediaElapsed(episode.metrics.focused), "focused")
                metric(study.kind, "Pauses", episode.metrics.pauses.formatted(), "pauses")
            } footer: {
                Text("Total time includes long pauses and rewatches. Focused study counts playback and up to 15 seconds after each interaction while paused.")
            }
            MediaInteractionCounts(study: study, metrics: episode.metrics)
            Section("Sessions") {
                if let sessions {
                    ForEach(sessions) { session in
                        DisclosureGroup {
                            metric(study.kind, "Playing", mediaElapsed(session.metrics.watched), "session-playing")
                            metric(study.kind, "Paused", mediaElapsed(session.metrics.paused), "session-paused")
                            metric(study.kind, "Pauses", session.metrics.pauses.formatted(), "session-pauses")
                            metric(study.kind, "Word taps", session.metrics.wordTaps.formatted(), "session-taps")
                            metric(study.kind, "Successful lookups", session.metrics.lookups.formatted(), "session-lookups")
                            metric(study.kind, "Translation views", session.metrics.translations.formatted(), "session-translations")
                        } label: {
                            StatisticsSummaryRow(
                                title: session.started.formatted(date: .abbreviated, time: .shortened),
                                subtitle: "\(TimeLabel.format(session.startPosition)) → \(TimeLabel.format(session.position))",
                                value: mediaElapsed(session.metrics.elapsed))
                        }
                    }
                } else if failed {
                    Text("Couldn’t load sessions.").foregroundStyle(.secondary)
                } else {
                    ProgressView("Loading sessions…")
                }
            }
        }
        .accessibilityIdentifier("\(study.kind.rawValue)-episode-details")
        .modifier(StatisticsReadableWidth())
        .seiunGroupedScreen()
        .navigationTitle("Episode statistics")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", action: close).accessibilityIdentifier("\(study.kind.rawValue)-statistics-done")
            }
        }
        .task(id: selection.id) {
            do {
                let result = try await study.episodes.sessions(for: selection.id)
                guard !Task.isCancelled else { return }
                // Use one snapshot for the totals, progress and session rows.
                // Audio may have continued since the list was first opened.
                refreshed = MediaEpisodeSummary(newestFirst: result)
                sessions = result
                failed = false
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

@MainActor private func metric(_ kind: MediaStudyKind, _ label: String, _ value: String, _ id: String, icon: String? = nil) -> some View {
    StatisticsValueRow(label: label, value: value, icon: icon,
                       color: icon == "play.fill" ? .seiunAccent : .orange)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(label)
    .accessibilityValue(value)
    .accessibilityIdentifier("\(kind.rawValue)-episode-\(id)")
}

private struct MediaInteractionCounts: View {
    let study: MediaStudy
    let metrics: MediaEpisodeMetrics

    var body: some View {
        Section {
            metric(study.kind, "Word taps", metrics.wordTaps.formatted(), "word-taps")
            metric(study.kind, "Successful lookups", metrics.lookups.formatted(), "lookups")
            metric(study.kind, "Translation views", metrics.translations.formatted(), "translations")
            if study.kind == .video {
                metric(study.kind, "Subtitle translation requests", metrics.translationRequests.formatted(), "translation-requests")
                metric(study.kind, "Translated lines saved", metrics.linesSaved.formatted(), "lines-saved")
                metric(study.kind, "Frame translation requests", metrics.frameRequests.formatted(), "frame-requests")
            }
            metric(study.kind, study.kind.lines, metrics.cues.formatted(), "cues")
            metric(study.kind, study.kind == .video ? "Subtitle replays" : "Line replays", metrics.replays.formatted(), "replays")
            metric(study.kind, "Seeks", metrics.seeks.formatted(), "seeks")
            metric(study.kind, "Reached the end", metrics.completions.formatted(), "completions")
            metric(study.kind, "Sent to Anki", metrics.cards.formatted(), "cards")
            metric(study.kind, study.kind == .video ? "Touches and key presses" : "Transcript touches and key presses",
                   metrics.inputs.formatted(), "inputs")
        } header: {
            Text("Interactions")
        } footer: {
            Text("Word taps include attempts without a match. Each translated line opened counts as a view, even on repeat. Anki includes drafts sent to AnkiMobile for confirmation.")
        }
    }
}

private struct MediaHistoryOptions: View {
    let study: MediaStudy
    @Binding var recording: Bool
    let close: () -> Void
    let cleared: () -> Void
    @State private var confirming = false
    @State private var clearing = false
    @State private var preparing = false
    @State private var exportURL: URL?
    @State private var partialExport = false
    @State private var storedBytes: Int64?
    @State private var status: String?

    var body: some View {
        Form {
            Section {
                Toggle("Record episode activity", isOn: $recording)
                    .accessibilityIdentifier("\(study.kind.rawValue)-episode-tracking")
                    .onChange(of: recording) { _, enabled in study.episodes.enabled = enabled }
                if let storedBytes {
                    LabeledContent("Episode history", value: ByteCountFormatter.string(fromByteCount: storedBytes, countStyle: .file))
                        .accessibilityIdentifier("\(study.kind.rawValue)-episode-storage")
                }
            } footer: {
                Text("Seiun stores \(study.kind.rawValue) episode titles, timestamps, playback positions and study actions on this device. Turning recording off preserves existing history and stops any staff uploads. Overview totals and streaks continue separately.")
            }
            Section {
                if let exportURL {
                    ShareLink(item: exportURL, preview: SharePreview("Seiun episode history")) {
                        Label("Share episode history", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("\(study.kind.rawValue)-episode-share")
                } else if preparing {
                    ProgressView("Preparing export…")
                } else {
                    Button("Prepare export", systemImage: "square.and.arrow.up") {
                        status = nil
                        preparing = true
                    }
                    .accessibilityIdentifier("\(study.kind.rawValue)-episode-export")
                }
            } footer: {
                if partialExport, exportURL != nil {
                    Text("Partial export. Some damaged sessions or event blocks were skipped. Your original history is unchanged.")
                } else {
                    Text("The JSON Lines file includes recorded sessions and individual events. You choose where to share it.")
                }
            }
            .disabled(clearing)
            Section {
                Button("Clear episode history", role: .destructive) { confirming = true }
                    .accessibilityIdentifier("\(study.kind.rawValue)-episode-clear")
                    .disabled(preparing || clearing)
                    .confirmationDialog("Clear all \(study.kind.rawValue) episode history on this device?", isPresented: $confirming,
                                        titleVisibility: .visible) {
                        Button("Clear history", role: .destructive) {
                            status = nil
                            clearing = true
                        }
                    } message: {
                        Text("This permanently deletes \(study.kind.rawValue) sessions and interactions. Playback positions, Overview totals and streaks are kept.")
                    }
                if let status { Text(status).foregroundStyle(.secondary) }
            }
        }
        .seiunSettingsScreen()
        .navigationTitle("History Options")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", action: close).accessibilityIdentifier("\(study.kind.rawValue)-statistics-done")
            }
        }
        .task(id: preparing) {
            guard preparing else { return }
            defer { preparing = false }
            do {
                let result = try await study.episodes.exportReport()
                if Task.isCancelled { try? FileManager.default.removeItem(at: result.url) }
                else {
                    exportURL = result.url
                    partialExport = result.skipped > 0
                }
            } catch {
                status = "Couldn’t export episode history. Please try again."
            }
        }
        .task(id: clearing) {
            guard clearing else {
                let size = try? await study.episodes.storageBytes()
                if !Task.isCancelled { storedBytes = size }
                return
            }
            defer { clearing = false }
            do {
                try await study.episodes.clear()
                removeExport()
                storedBytes = nil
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
