// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import ViewerCore

/// The list, bulk checkbox and export confirmation must agree about the result set.
/// Search only stored text. Rendering dictionary definitions stays lazy.
nonisolated struct SavedStudyResults {
    let query: String
    let rows: [StudyMark]
    let lessonCount: Int
    let wordCount: Int
    let eligible: Set<UUID>
    let selected: Set<UUID>
    let hiddenChecks: Int

    init(items: [StudyMark], search: String, showWords: Bool, eligible: Set<UUID>, checked: Set<UUID>) {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = term.isEmpty ? items : items.filter { item in
            let line = item.subtitle
            func contains(_ field: String) -> Bool { field.localizedCaseInsensitiveContains(term) }
            if let word = item.word, contains(word.expression) || contains(word.reading) || contains(word.matched) {
                return true
            }
            return contains(line.title) || contains(line.cue.text)
                || line.cue.readings?.contains(where: { contains($0.reading) }) == true
                || line.markdown.map(contains) == true
                || ((line.cue.text.contains("(") || line.cue.text.contains("（")) && contains(Furigana.stripInlineReadings(line.cue.text)))
        }
        query = term
        rows = matches.filter { ($0.word != nil) == showWords }
        wordCount = showWords ? rows.count : matches.count - rows.count
        lessonCount = matches.count - wordCount
        self.eligible = showWords ? eligible.intersection(rows.map(\.id)) : []
        selected = checked.intersection(self.eligible)
        hiddenChecks = checked.intersection(eligible).count - selected.count
    }

    func togglingAll(in checked: Set<UUID>) -> Set<UUID> {
        eligible.isSubset(of: checked) ? checked.subtracting(eligible) : checked.union(eligible)
    }
}

extension SubtitleCue {
    /// A saved or pinned subtitle can move completely off the timeline when
    /// the viewer changes the offset. Never offer a replay of unrelated frames.
    nonisolated func studyReplayTime(delay: Double, duration: Double) -> Double? {
        let target = start + delay
        guard target.isFinite, end + delay > 0, duration <= 0 || target < duration else { return nil }
        return duration > 0 ? PlaybackSeek.clamp(target, duration: duration) : max(0, target)
    }
}

extension StudySubtitle {
    /// Use the loaded cue and the player's current subtitle delay, even when
    /// the bookmark was made with a different offset.
    nonisolated func replayCue(movie: String?, track: SubtitleTrack?, delay: Double, duration: Double) -> SubtitleCue? {
        guard movie == movieID, let track, track.fingerprint == fingerprint,
              let current = track.cues.first(where: { $0.id == cue.id }),
              current.studyReplayTime(delay: delay, duration: duration) != nil else { return nil }
        return current
    }

    /// Keep the original snapshot unless an older build saved unusable timing.
    /// Only the open movie and exact subtitle track can supply a correction.
    nonisolated func repairingTiming(movie: String?, track: SubtitleTrack?, delay: Double, duration: Double) -> Self {
        var original = self
        if original.duration == nil, duration.isFinite, duration > 0 { original.duration = duration }
        guard original.exportTiming == nil,
              let current = replayCue(movie: movie, track: track, delay: delay, duration: duration) else { return self }
        return Self(movieID: movieID, title: title, fingerprint: fingerprint, cue: current,
                    markdown: markdown, delay: delay, duration: duration > 0 ? duration : self.duration,
                    audioTrack: audioTrack, geometry: geometry, crop: crop)
    }
}

/// Available with the movie closed as well as in Live Translation.
struct SavedStudyView: View {
    let library: VideoLibraryStore
    let playback: VideoPlaybackController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let config: UserConfig
    @State private var showWords = false
    @State private var search = ""
    @State private var retry: StudyMark?
    @State private var removing: StudyMark?
    @State private var batch: Batch?
    @State private var checked: Set<UUID> = []
    @State private var ownsExport = false
    private struct Batch: Equatable {
        let ids: Set<UUID>
        let destination: AnkiManager.PopupSettings
        let tags: String
        let lookup: StudyWordLookup.Settings
    }

    private func results(eligible: Set<UUID>) -> SavedStudyResults {
        SavedStudyResults(items: marks.items, search: search, showWords: showWords,
                          eligible: eligible, checked: checked)
    }

    private var currentBatch: Batch {
        Batch(ids: results(eligible: marks.readyIDs).selected,
              destination: anki.popupSettings, tags: anki.tags, lookup: StudyWordLookup.Settings(config))
    }
    private var marks: StudyMarks { library.studyMarks }
    private var anki: AnkiManager { .shared }

    var body: some View {
        let count = marks.items.filter { $0.word != nil }.count
        let eligible = marks.selectionIDs
        NavigationStack {
            list(results(eligible: eligible))
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Video, subtitle, translation or word")
            .navigationTitle("Saved study")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                #if SEIUN_MAC_BUILD
                if let index = MacLessonReader.index {
                    ToolbarItem(placement: .topBarLeading) {
                        NavigationLink {
                            MacLessonReader(page: index)
                        } label: {
                            Label("Migaku", systemImage: "books.vertical").labelStyle(.titleAndIcon)
                        }
                        .disabled(marks.running)
                        .accessibilityIdentifier("study-migaku-library")
                    }
                }
                #endif
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(marks.running)
                }
            }
            .onAppear {
                MacStudyLog.action("saved.visible")
                #if SEIUN_MAC_BUILD
                if marks.running || (count > 0 && count == marks.items.count) { showWords = true }
                #else
                if marks.running || count > 0 { showWords = true }
                #endif
            }
        }
        .onChange(of: playback.duration, initial: true) { _, length in
            marks.fillMissingDurations { id in
                if id == playback.movie?.id, length > 0 { return length }
                return library.states[id]?.duration.value
            }
        }
        .interactiveDismissDisabled(marks.running)
        .onChange(of: eligible) { _, ids in checked.formIntersection(ids) }
        .onChange(of: StudyWordLookup.Settings(config)) { _, _ in
            if ownsExport { marks.stop() }
            guard !checked.isEmpty || batch != nil else { return }
            checked.removeAll()
            batch = nil
            marks.notify("Dictionary or audio settings changed. Review the words again.")
        }
        .onDisappear { if ownsExport { marks.stop() } }
        #if !SEIUN_MAC_BUILD
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                batch = nil
                if ownsExport { marks.stop() }
            }
        }
        #endif
        .studyRemoval($removing, marks: marks)
        .alert("Add cards to Anki?", isPresented: Binding(
            get: { batch != nil }, set: { if !$0 { batch = nil } }
        ), presenting: batch) { confirmed in
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button("Add to Anki") {
                Task { @MainActor in
                    #if !SEIUN_MAC_BUILD
                    guard scenePhase == .active else { return }
                    #endif
                    guard !marks.running, !confirmed.ids.isEmpty, currentBatch == confirmed,
                          StudyAnkiExport.canExport(playback), StudyAnkiExport.setupMessage(anki) == nil else {
                        marks.notify("Playback, settings or queued words changed. Review the queue again.")
                        return
                    }
                    ownsExport = true
                    defer { ownsExport = false }
                    MacStudyLog.action("anki.batch.confirm")
                    await StudyAnkiExport.run(library: library, playback: playback, config: config,
                                              selected: confirmed.ids, lookup: confirmed.lookup)
                }
            }
        } message: { confirmed in
            let count = confirmed.ids.count
            let deck = confirmed.destination.deck ?? ""
            let type = confirmed.destination.noteType ?? ""
            let pronunciation = confirmed.destination.flags["needsAudio"] == true
            let audio = pronunciation ? "word and sentence audio" : "sentence audio"
            let sources = pronunciation && !confirmed.lookup.audioSources.isEmpty
                ? "\nEnabled pronunciation sources receive the selected words and readings." : ""
            Text(verbatim: "\(count) \(count == 1 ? "card" : "cards") → \(deck)\n\(type)\nIncludes \(audio) and a screenshot.\(sources)")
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
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { item in
            Text("Anki may already have saved \(item.word?.expression ?? "this word"). Queue it again only if it’s missing from your deck.")
        }
    }

    private func list(_ results: SavedStudyResults) -> some View {
        let rows = results.rows, eligible = results.eligible, selected = results.selected
        let filtering = !results.query.isEmpty
        return VStack(spacing: 0) {
            Picker("Saved items", selection: $showWords) {
                Text("Lessons (\(results.lessonCount))").tag(false)
                Text("Anki (\(results.wordCount))").tag(true)
            }
            .pickerStyle(.segmented)
            .disabled(marks.running)
            .padding(.horizontal).padding(.vertical, 8)
            if let error = marks.storageError {
                Text(verbatim: error).foregroundStyle(.orange).font(.callout).padding()
            }
            if showWords, !eligible.isEmpty, !marks.running {
                HStack {
                    Text("\(selected.count) of \(eligible.count) selected").monospacedDigit()
                    Spacer()
                    let select = filtering ? "Select matches" : "Select all"
                    let deselect = filtering ? "Deselect matches" : "Deselect all"
                    Button(selected == eligible ? deselect : select) {
                        checked = results.togglingAll(in: checked)
                        MacStudyLog.action("anki.selection.all")
                    }
                    .accessibilityIdentifier("study-select-all")
                }
                .padding(.horizontal)
                .padding(.bottom, 6)
            }
            if showWords, results.hiddenChecks > 0, !marks.running {
                Text("\(results.hiddenChecks) checked outside this search. Only matching words will be sent.")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal).padding(.bottom, 6)
                    .accessibilityIdentifier("study-excluded-checks")
            }
            if rows.isEmpty {
                if filtering {
                    ContentUnavailableView.search(text: results.query)
                } else if showWords {
                    ContentUnavailableView("No queued words", systemImage: "rectangle.stack",
                        description: Text("Select a word in the subtitle or vocabulary table in Translation or a saved lesson."))
                } else {
                    ContentUnavailableView("No bookmarks", systemImage: "bookmark",
                        description: Text("Use the bookmark beside a subtitle in Translation to keep its lesson here."))
                }
            } else {
                List(rows) { item in
                    row(item, selected: selected.contains(item.id))
                }
                .listStyle(.plain)
                .accessibilityIdentifier("study-saved-list")
            }
            if showWords || marks.running {
                Divider()
                exportBar(count: selected.count)
            }
        }
    }

    private func row(_ item: StudyMark, selected: Bool) -> some View {
        HStack(alignment: .top) {
            if let word = item.word {
                checkBox(for: item, word: word, selected: selected)
            }
            VStack(alignment: .leading, spacing: 6) {
                NavigationLink {
                    SavedStudyLesson(library: library, playback: playback, item: item, config: config)
                } label: {
                    label(item)
                }
                .disabled(marks.running)
                if let message = item.timingIssue ?? marks.problems[item.id] {
                    Text(verbatim: message).foregroundStyle(.orange).font(.callout)
                }
                if item.needsReview && !marks.running {
                    Button("Check before retrying…") { retry = item }.buttonStyle(.borderless)
                }
            }
            Button { removing = item } label: {
                Image(systemName: "xmark.circle").videoTouchTarget()
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(item.word == nil ? "Remove bookmark" : "Remove queued word")
            .disabled(marks.running && item.word != nil)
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
                SavedWordMeaning(word: word, subtitle: line, config: config)
                    .id(item.id)
            }
            Text(verbatim: line.text)
                .font(item.word == nil ? .headline : .callout).lineLimit(3)
        }
        .padding(.vertical, 6)
    }

    private func checkBox(for item: StudyMark, word: StudyWordMatch, selected: Bool) -> some View {
        let issue = item.timingIssue
        return Button {
            guard !marks.running, !item.needsReview, issue == nil else { return }
            if selected { checked.remove(item.id) } else { checked.insert(item.id) }
            MacStudyLog.action(selected ? "anki.selection.off" : "anki.selection.on")
        } label: {
            Image(systemName: selected ? "checkmark.square.fill" : "square")
                .font(.title3)
                .videoTouchTarget()
        }
        .buttonStyle(.borderless)
        .disabled(marks.running || item.needsReview || issue != nil)
        .accessibilityLabel("Include \(word.expression) at \(TimeLabel.format(item.subtitle.start)) in export")
        .accessibilityValue(issue ?? (marks.sendingID == item.id ? "Sending" :
                            (item.needsReview ? "Check Anki first" : (selected ? "Checked" : "Unchecked"))))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("study-export-check-\(item.id)")
        .help(issue ?? (marks.sendingID == item.id ? "Sending" :
              (item.needsReview ? "Check Anki before retrying this word" : "Include this word in the next export")))
    }

    private func exportBar(count: Int) -> some View {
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
                            MacStudyLog.action("anki.batch.review")
                            batch = currentBatch
                        } label: {
                            Label("Add selected to Anki (\(count))", systemImage: "plus.rectangle.on.rectangle")
                                .frame(maxWidth: .infinity)
                        }
                        .seiunProminentButton()
                        .disabled(count == 0)
                        .accessibilityIdentifier("study-add-selected-anki")
                        Text(anki.needsAudio ? "Each card includes pronunciation, sentence audio and a video frame."
                             : "Each card includes the sentence audio and a frame from that subtitle.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
    }
}

/// Load only visible rows. Existing saved words have no stored dictionary text.
private struct SavedWordMeaning: View {
    let word: StudyWordMatch
    let subtitle: StudySubtitle
    let config: UserConfig
    @State private var preview: (lookup: StudyWordLookup.Settings, meaning: String)?

    var body: some View {
        let lookup = StudyWordLookup.Settings(config)
        let meaning = preview?.lookup == lookup ? preview?.meaning : nil
        Text(verbatim: meaning ?? "Looking up meaning…")
            .font(.body).lineLimit(3)
            .foregroundStyle(meaning == nil ? Color.secondary : Color.primary)
            .task(id: lookup) {
                guard meaning == nil else { return }
                let result = await StudyWordLookup.meaning(for: word, in: subtitle.text, config: config)
                guard !Task.isCancelled, lookup == StudyWordLookup.Settings(config) else { return }
                preview = (lookup, result ?? "Definition unavailable. Check your dictionaries.")
            }
    }
}

extension View {
    func studyRemoval(_ item: Binding<StudyMark?>, marks: StudyMarks) -> some View {
        alert(item.wrappedValue?.word == nil ? "Remove bookmark?" : "Remove queued word?", isPresented: Binding(
            get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } }
        ), presenting: item.wrappedValue) { entry in
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button("Remove", role: .destructive) {
                MacStudyLog.action("saved.remove")
                if marks.remove(entry) {
                    marks.notify(entry.word == nil ? "Bookmark removed" : "Word removed from queue")
                }
            }
        } message: { entry in
            let value = entry.word?.expression ?? entry.subtitle.text
            Text(verbatim: "\(value)\n\(TimeLabel.format(entry.subtitle.start)) · \(entry.subtitle.title)")
        }
    }
}

private struct SavedStudyLesson: View {
    let library: VideoLibraryStore
    let playback: VideoPlaybackController
    let item: StudyMark
    let config: UserConfig
    @State private var lesson: VideoGrammarNotes.Match?
    #if SEIUN_MAC_BUILD
    private var options = StudyWindowReadingOptions()

    private var replayCue: SubtitleCue? {
        item.subtitle.replayCue(movie: playback.movie?.id, track: playback.track,
                                delay: playback.delay, duration: playback.duration)
    }
    private var canReplay: Bool {
        playback.canReplayStudySubtitle && !library.studyMarks.running && lesson == nil
    }
    #endif

    var body: some View {
        let line = item.subtitle
        #if SEIUN_MAC_BUILD
        let scale = options.windowTextPercent == 0 ? (config.translationCard.normalized.fontScale ?? 1)
            : Double(options.windowTextPercent) / 100
        #else
        let scale = config.translationCard.normalized.fontScale ?? 1
        #endif
        let saved = library.studyMarks.marks(movieID: line.movieID, fingerprint: line.fingerprint, cueID: line.cue.id)
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                Text(verbatim: line.title).foregroundStyle(.secondary)
                #if SEIUN_MAC_BUILD
                if let cue = replayCue,
                   let target = cue.studyReplayTime(delay: playback.delay, duration: playback.duration) {
                    HStack {
                        Button {
                            guard canReplay, let target = replayCue else { return }
                            MacStudyLog.action("saved.lesson.replay")
                            playback.recordVideoEvent(.translationReplay, cue: target)
                            playback.playSubtitle(target)
                        } label: {
                            Label("Play from \(TimeLabel.format(target))", systemImage: "play.fill")
                                .monospacedDigit()
                        }
                        .accessibilityIdentifier("study-replay-saved")
                        if playback.intendsToPlay {
                            Button("Pause") {
                                guard canReplay, replayCue != nil else { return }
                                playback.pauseSavedLesson()
                            }
                            .accessibilityIdentifier("study-pause-saved")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!canReplay)
                }
                #endif
                StudyWordLesson(config: config, markdown: line.markdown, tokens: line.tokens, fontSize: 22 * scale,
                              showFurigana: library.states[line.movieID]?.furigana?.value ?? true,
                              marks: library.studyMarks, saved: saved) {
                    var copy = line.repairingTiming(movie: playback.movie?.id, track: playback.track,
                                                    delay: playback.delay, duration: playback.duration)
                    if copy.audioTrack == nil, playback.movie?.id == line.movieID {
                        copy.audioTrack = playback.studyAudioTrack
                    }
                    return copy
                }
                if let text = line.markdown {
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
        .modifier(StudyWordReviewPresenter(playback: playback, marks: library.studyMarks, blocked: lesson != nil))
        .onAppear { MacStudyLog.action("saved.lesson.visible") }
        .navigationTitle(TimeLabel.format(line.start))
        .sheet(item: $lesson) { VideoGrammarLesson(match: $0) }
        .onChange(of: HttpSyncSettingsStore.shared.currentConfig().generation) { _, _ in lesson = nil }
        .environment(\.cardFontScale, scale)
        .environment(\.studyWindowGrammarScale, scale)
    }
}
