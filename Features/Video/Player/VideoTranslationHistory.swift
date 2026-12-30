// SPDX-License-Identifier: GPL-3.0-or-later

import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
import ViewerCore

/// A history is built only while the sheet is open. Include the active Japanese
/// track's imports and saved responses, never bookmarks, file paths or player state.
nonisolated struct VideoTranslationArchive: Transferable {
    nonisolated struct Row: Codable, Identifiable, Sendable {
        var id: String { savedID ?? movieID + ":" + cueID }
        let movieID: String
        let title: String
        let subtitleHash: String
        let cueID: String
        let start: Double
        let japanese: String
        let translation: String
        let model: String
        let savedID: String?
        let createdAt: Date?
    }

    var rows: [Row] = []
    var unavailable = 0

    // Sidecars have no per-cue import date. Browse recent videos first and keep
    // each episode's lines in playback order, including simultaneous subtitles.
    @MainActor static func load(library: VideoLibraryStore, movieID: String?) async throws -> Self {
        var archive = Self()
        let videos = library.movies.filter { $0.subtitleFile != nil && (movieID == nil || $0.id == movieID) }
        let cache = try await VideoTranslationCache.load(library.translations, movieID: movieID)
        for movie in videos.sorted(by: { $0.addedAt > $1.addedAt }) {
            try Task.checkCancellation()
            do {
                guard let track = try await library.loadTrack(for: movie) else { continue }
                let lines = try await library.translatedLines(for: movie, track: track)
                let local = try await library.localTranslations(for: movie, track: track)
                guard !lines.isEmpty || !cache.isEmpty || !local.isEmpty else { continue }
                let loaded = try await Self.entries(movie: movie, track: track, translations: lines, cache: cache, local: local)
                archive.rows.append(contentsOf: loaded)
            } catch {
                try Task.checkCancellation()
                archive.unavailable += 1
            }
        }
        return archive
    }

    @concurrent static func entries(movie: LocalMovie, track: SubtitleTrack,
                                   translations: [String: String],
                                   cache: VideoTranslationCache = .init(),
                                   local: [String: TranslationEntry] = [:]) async throws -> [Row] {
        var rows: [Row] = []
        for cue in track.cues {
            try Task.checkCancellation()
            let saved = cache.responses(movieID: movie.id, track: track, cue: cue, local: local[cue.id])
            guard translations[cue.id] != nil || !saved.isEmpty else { continue }
            let japanese = Furigana.stripInlineReadings(cue.text)
            func row(_ text: String, saved entry: TranslationEntry? = nil) -> Row {
                Row(movieID: movie.id, title: movie.title, subtitleHash: track.fingerprint, cueID: cue.id,
                    start: cue.start, japanese: japanese, translation: text, model: entry?.model ?? PretranslatedSRT.model,
                    savedID: entry?.id, createdAt: entry?.createdAt)
            }
            // Display prefers the imported line. History keeps earlier model and prompt variants too.
            if let imported = translations[cue.id] { rows.append(row(imported)) }
            for entry in saved { rows.append(row(entry.translation, saved: entry)) }
        }
        return rows
    }

    @concurrent func matching(_ query: String) async throws -> [Row] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return rows }
        return try rows.filter { row in
            try Task.checkCancellation()
            return row.japanese.localizedCaseInsensitiveContains(term)
                || row.translation.localizedCaseInsensitiveContains(term)
                || row.model.localizedCaseInsensitiveContains(term)
                || row.title.localizedCaseInsensitiveContains(term)
        }
    }

    // Encode the full scope only on an explicit export. Searching never changes it.
    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(rows)
    }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { (archive: Self) in try archive.json() }
            .suggestedFileName("Seiun-Translations.json")
    }
}

struct VideoTranslationHistory: View {
    let library: VideoLibraryStore
    let movie: LocalMovie?
    let onSeek: ((VideoTranslationArchive.Row) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var archive: VideoTranslationArchive?
    @State private var matches: [VideoTranslationArchive.Row] = []
    @State private var searchRevision = 0
    @State private var lesson: VideoGrammarNotes.Match?

    init(library: VideoLibraryStore, movie: LocalMovie? = nil, onSeek: ((VideoTranslationArchive.Row) -> Void)? = nil) {
        self.library = library
        self.movie = movie
        self.onSeek = onSeek
    }

    private struct Search: Equatable {
        let revision: Int
        let query: String
    }

    var body: some View {
        NavigationStack {
            Group {
                if let archive {
                    if archive.rows.isEmpty {
                        ContentUnavailableView("No saved translations", systemImage: "character.bubble",
                            description: Text(archive.unavailable > 0 ? "Some subtitle files couldn’t be read."
                                : "Use Subtitle Settings to import a translated SRT."))
                    } else if matches.isEmpty {
                        ContentUnavailableView.search(text: search)
                    } else {
                        List {
                            Section {
                                ForEach(matches) { row in
                                    historyRow(row)
                                }
                            } header: {
                                Text(movie == nil ? "Imported and saved translations in your library" : "Imported and saved translations in this video")
                            } footer: {
                                if archive.unavailable > 0 {
                                    Text("Some subtitle files couldn’t be read. Export includes only the available translations.")
                                }
                            }
                        }
                    }
                } else {
                    ProgressView("Loading saved translations…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .seiunGroupedScreen()
            .navigationTitle("Translation history")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, prompt: "Search Japanese or translations")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if let archive, !archive.rows.isEmpty {
                        ShareLink(item: archive, preview: SharePreview("Seiun translations")) {
                            Label("Export all translations", systemImage: "square.and.arrow.up")
                        }
                        .accessibilityIdentifier("video-history-export")
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .sheet(item: $lesson) { VideoGrammarLesson(match: $0) }
        .onChange(of: HttpSyncSettingsStore.shared.currentConfig().generation) { _, _ in lesson = nil }
        .task(id: library.translationRevision) {
            archive = nil
            guard let loaded = try? await VideoTranslationArchive.load(library: library, movieID: movie?.id),
                  !Task.isCancelled else { return }
            matches = search.isEmpty ? loaded.rows : []
            archive = loaded
            searchRevision += 1
        }
        .task(id: Search(revision: searchRevision, query: search)) {
            guard let archive, let result = try? await archive.matching(search), !Task.isCancelled else { return }
            matches = result
        }
    }

    private func historyRow(_ row: VideoTranslationArchive.Row) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(TimeLabel.format(row.start)).monospacedDigit().foregroundStyle(.tint)
                Text(verbatim: row.title).lineLimit(1).foregroundStyle(.secondary)
            }.font(.caption)
            Text(verbatim: row.model).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: row.japanese).font(.headline).textSelection(.enabled)
            VideoStudyNotes(markdown: row.translation)
            VideoGrammarLinks(cache: library.grammar,
                              subject: library.grammarSubject(movieID: row.movieID, fingerprint: row.subtitleHash),
                              source: row.japanese, translation: row.translation, refresh: false, selected: $lesson)
            if let onSeek, movie?.id == row.movieID {
                Button("Jump to subtitle", systemImage: "play.circle") {
                    onSeek(row)
                    dismiss()
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("video-history-jump-\(row.savedID ?? row.cueID)")
            }
        }
        .padding(.vertical, 8)
    }
}

/// Use the same cue numbering and timestamps as the translated SRT importer.
nonisolated struct VideoSubtitleTemplate: Transferable {
    let track: SubtitleTrack

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: UTType(filenameExtension: "srt") ?? .plainText) { (file: Self) in
            Data(PretranslatedSRT.render(source: file.track).utf8)
        }
        .suggestedFileName("Seiun-Japanese.srt")
    }
}

struct VideoSubtitleTemplateButton: View {
    let track: SubtitleTrack

    var body: some View {
        ShareLink(item: VideoSubtitleTemplate(track: track), preview: SharePreview("Japanese SRT template")) {
            Label("Export Japanese SRT template", systemImage: "square.and.arrow.up")
        }
        .accessibilityIdentifier("video-export-subtitle-template")
    }
}
