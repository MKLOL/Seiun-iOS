// SPDX-License-Identifier: GPL-3.0-or-later
#if SEIUN_MAC_BUILD
import SwiftUI
import ViewerCore

/// Available with the movie closed as well as in Live Translation.
struct SavedStudyView: View {
    let library: VideoLibraryStore
    let playback: VideoPlaybackController
    @Environment(\.dismiss) private var dismiss
    @Environment(UserConfig.self) private var config
    @State private var showWords = false
    @State private var retry: StudyMark?
    private var marks: StudyMarks { library.studyMarks }
    private var anki: AnkiManager { .shared }

    var body: some View {
        let count = marks.items.filter { $0.word != nil }.count
        let rows = marks.items.filter { ($0.word != nil) == showWords }
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Saved items", selection: $showWords) {
                    Text("Lessons (\(marks.items.count - count))").tag(false)
                    Text("Anki (\(count))").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal).padding(.vertical, 8)
                if let error = marks.storageError {
                    Text(verbatim: error).foregroundStyle(.orange).font(.callout).padding()
                }
                if rows.isEmpty {
                    if showWords {
                        ContentUnavailableView("No queued words", systemImage: "rectangle.stack",
                            description: Text("Click a word in the Japanese subtitle in Live Translation or a saved lesson."))
                    } else {
                        ContentUnavailableView("No bookmarks", systemImage: "bookmark",
                            description: Text("Click the bookmark beside a subtitle in Live Translation to keep its lesson here."))
                    }
                } else {
                    List(rows) { item in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 6) {
                                NavigationLink {
                                    SavedStudyLesson(library: library, playback: playback, item: item)
                                } label: {
                                    label(item)
                                }
                                if let message = marks.problems[item.id] {
                                    Text(verbatim: message).foregroundStyle(.orange).font(.callout)
                                }
                                if item.needsReview && !marks.running {
                                    Button("Check before retrying…") { retry = item }.buttonStyle(.borderless)
                                }
                            }
                            Button { marks.remove(item) } label: {
                                Image(systemName: "xmark.circle").videoTouchTarget()
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(item.word == nil ? "Remove bookmark" : "Remove queued word")
                            .disabled(marks.running && item.word != nil)
                        }
                    }
                    .listStyle(.plain)
                    .accessibilityIdentifier("study-saved-list")
                }
                if showWords {
                    Divider()
                    exportBar
                }
            }
            .navigationTitle("Saved study")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let index = MacLessonReader.index {
                    ToolbarItem(placement: .topBarLeading) {
                        NavigationLink {
                            MacLessonReader(page: index)
                        } label: {
                            Label("Migaku", systemImage: "books.vertical").labelStyle(.titleAndIcon)
                        }
                        .accessibilityIdentifier("study-migaku-library")
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onAppear { if count > 0 && count == marks.items.count { showWords = true } }
        }
        .overlay(alignment: .bottom) { StudyMarkNotice(marks: marks) }
        .tint(.seiunAccent)
        .preferredColorScheme(.dark)
        .onChange(of: StudyAnkiExport.canExport(playback)) { _, allowed in
            if !allowed { marks.stop() }
        }
        .alert("Check Anki first", isPresented: Binding(get: { retry != nil }, set: { if !$0 { retry = nil } }),
               presenting: retry) { item in
            Button("Queue again") { marks.allowRetry(item) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("Anki may already have saved \(item.word?.expression ?? "this word"). Queue it again only if it’s missing from your deck.")
        }
    }

    private func label(_ item: StudyMark) -> some View {
        let line = item.subtitle
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(TimeLabel.format(line.start)).monospacedDigit().foregroundStyle(.tint)
                Text(verbatim: line.title).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }.font(.caption)
            if let word = item.word {
                HStack {
                    Text(verbatim: word.expression).font(.title3.bold())
                    if word.reading != word.expression { Text(verbatim: word.reading).foregroundStyle(.secondary) }
                }
            }
            Text(verbatim: Furigana.stripInlineReadings(line.cue.text))
                .font(item.word == nil ? .headline : .callout).lineLimit(3)
        }
        .padding(.vertical, 6)
    }

    private var exportBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let progress = marks.progress {
                HStack {
                    ProgressView()
                    Text(verbatim: progress)
                    Spacer()
                    Button(marks.stopping ? "Stopping…" : "Stop") { marks.stop() }.disabled(marks.stopping)
                }
            } else {
                if let summary = marks.summary { Text(verbatim: summary).font(.callout.bold()) }
                if marks.readyCount > 0 {
                    if !StudyAnkiExport.canExport(playback) {
                        Text("Pause or close the movie to add cards.").foregroundStyle(.secondary)
                    } else if let setup = StudyAnkiExport.setupMessage(anki) {
                        Text(verbatim: setup)
                        if anki.canReconnectFromPopup {
                            Button("Reconnect to Anki") { Task { await anki.reconnectFromPopup() } }
                        }
                    } else {
                        Text(verbatim: "\(anki.selectedDeck ?? "") · \(anki.selectedNoteType ?? "")")
                            .font(.caption).foregroundStyle(.secondary)
                        Button {
                            Task { await StudyAnkiExport.run(library: library, playback: playback, config: config) }
                        } label: {
                            Label("Add all to Anki (\(marks.readyCount))", systemImage: "plus.rectangle.on.rectangle")
                                .frame(maxWidth: .infinity)
                        }
                        .seiunProminentButton()
                        .accessibilityIdentifier("study-add-all-anki")
                        Text("Each card includes the sentence audio and a frame from that subtitle.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
    }
}

private struct SavedStudyLesson: View {
    let library: VideoLibraryStore
    let playback: VideoPlaybackController
    let item: StudyMark
    @Environment(UserConfig.self) private var config
    @State private var lesson: VideoGrammarNotes.Match?
    private var options = StudyWindowReadingOptions()

    var body: some View {
        let line = item.subtitle
        let scale = options.windowTextPercent == 0 ? (config.translationCard.normalized.fontScale ?? 1)
            : Double(options.windowTextPercent) / 100
        let saved = library.studyMarks.marks(movieID: line.movieID, fingerprint: line.fingerprint, cueID: line.cue.id)
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                Text(verbatim: line.title).foregroundStyle(.secondary)
                StudyWordLine(tokens: line.tokens, fontSize: 22 * scale,
                              showFurigana: library.states[line.movieID]?.furigana?.value ?? true,
                              marks: library.studyMarks, saved: saved) {
                    var copy = line
                    if copy.audioTrack == nil, playback.movie?.id == line.movieID {
                        copy.audioTrack = playback.studyAudioTrack
                    }
                    return copy
                }
                Divider()
                if let text = line.markdown {
                    VideoStudyNotes(markdown: text).modifier(CardFont(style: .body))
                    VideoGrammarLinks(cache: library.grammar,
                        subject: library.grammarSubject(movieID: line.movieID, fingerprint: line.fingerprint),
                        source: Furigana.stripInlineReadings(line.cue.text), translation: text,
                        refresh: false, selected: $lesson)
                } else {
                    Text("No translation was saved with this subtitle.").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .navigationTitle(TimeLabel.format(line.start))
        .sheet(item: $lesson) { VideoGrammarLesson(match: $0) }
        .onChange(of: HttpSyncSettingsStore.shared.currentConfig().generation) { _, _ in lesson = nil }
        .environment(\.cardFontScale, scale)
        .environment(\.studyWindowGrammarScale, scale)
    }
}
#endif
