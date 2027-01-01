// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import ViewerCore

extension EnvironmentValues {
    @Entry var studySavedSheet: Binding<Bool> = .constant(false)
    @Entry var studyWordReview: StudyWordReview? = nil
    @Entry var studyTableAction: StudyTableAction? = nil
    @Entry var studyWordAction: StudyWordAction? = nil
}

/// Attached only to a Japanese line in Translation or a bookmarked lesson.
struct StudyWordAction {
    let highlights: [NSRange]
    var tableRange: NSRange?
    var hoverRange: (@MainActor (Int) async -> NSRange?)?
    let select: @MainActor (Int) -> Void

    static func paintHover(in view: UITextView, from old: NSRange?, to new: NSRange?, saved: [NSRange]) {
        let storage = view.textStorage
        let bounds = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        defer { storage.endEditing() }
        if let old, NSIntersectionRange(old, bounds) == old {
            storage.removeAttribute(.backgroundColor, range: old)
            for mark in saved {
                let overlap = NSIntersectionRange(mark, old)
                if overlap.length > 0 {
                    storage.addAttribute(.backgroundColor, value: UIColor.systemYellow.withAlphaComponent(0.26), range: overlap)
                }
            }
        }
        if let new, new.length > 0, NSIntersectionRange(new, bounds) == new {
            storage.addAttribute(.backgroundColor, value: UIColor.systemBlue.withAlphaComponent(0.46), range: new)
        }
    }

    /// TextKit 2 reports UTF-16 offsets into the displayed string, excluding ruby.
    /// A click can map to the insertion point on either side of a character,
    /// especially at ruby and line boundaries. Only accept a visible glyph.
    static func offset(in view: UITextView, at point: CGPoint) -> Int? {
        guard view.bounds.contains(point), let caret = view.closestPosition(to: point) else { return nil }
        let origin = view.beginningOfDocument
        let index = view.offset(from: origin, to: caret)
        let text = view.attributedText.string as NSString
        for candidate in [index, index - 1] where candidate >= 0 && candidate < text.length {
            let glyph = text.rangeOfComposedCharacterSequence(at: candidate)
            guard !text.substring(with: glyph).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let start = view.position(from: origin, offset: glyph.location),
                  let end = view.position(from: start, offset: glyph.length),
                  let range = view.textRange(from: start, to: end),
                  view.firstRect(for: range).contains(point) else { continue }
            return glyph.location
        }
        return nil
    }
}

struct StudySavedButton: View {
    let marks: StudyMarks
    @Binding var presented: Bool
    var fromLibrary = false

    var body: some View {
        let count = marks.items.count
        Button {
            MacStudyLog.action(fromLibrary ? "saved.open.library" : "saved.open.live")
            presented = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: count == 0 ? "books.vertical" : "books.vertical.fill")
                if count > 0 { Text("\(count)").monospacedDigit().font(.subheadline) }
            }
            .fixedSize().videoTouchTarget()
        }
        .accessibilityLabel("Saved study — lessons and Anki words")
        .accessibilityValue("\(count) saved")
        .accessibilityIdentifier("study-saved")
        .help("Saved study — lessons and Anki words")
    }
}

struct StudyMarkNotice: View {
    let marks: StudyMarks

    var body: some View {
        if let notice = marks.notice {
            Text(verbatim: notice).font(.callout.weight(.medium))
                .padding(.horizontal, 16).padding(.vertical, 9)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
                .padding(.bottom, 64)
                .allowsHitTesting(false)
                .accessibilityIdentifier("study-saved-notice")
        }
    }
}

#if !SEIUN_MAC_BUILD
/// Keep the reviewed queue available in the paused translation panel and after closing the movie.
struct VideoStudyActions: ViewModifier {
    let playback: VideoPlaybackController
    let library: VideoLibraryStore
    let config: UserConfig
    @State private var showingSaved = false

    func body(content: Content) -> some View {
        content
            .modifier(StudyWordReviewPresenter(playback: playback, marks: library.studyMarks, blocked: showingSaved))
            .environment(\.studySavedSheet, $showingSaved)
            .overlay(alignment: .bottom) { StudyMarkNotice(marks: library.studyMarks) }
            .sheet(isPresented: $showingSaved) {
                SavedStudyView(library: library, playback: playback, config: config)
            }
    }
}
#endif

struct StudyWordReviewPresenter: ViewModifier {
    let playback: VideoPlaybackController
    let marks: StudyMarks
    var blocked = false
    @State private var review = StudyWordReview()

    func body(content: Content) -> some View {
        content
            .environment(\.studyWordReview, review)
            // The presenter outlives the row when playback advances to another cue.
            .popover(isPresented: Binding(
                get: { review.showingWord },
                set: { if !$0, review.showingWord { review.cancel() } }
            ), attachmentAnchor: .point(.center)) {
                StudyWordCard(review: review) { choice in
                    #if SEIUN_MAC_BUILD
                    var line = choice.subtitle
                    if line.markdown == nil, playback.movie?.id == line.movieID,
                       playback.track?.fingerprint == line.fingerprint {
                        line.markdown = playback.subtitleTranslations?[line.cue.id]
                    }
                    #else
                    let line = choice.subtitle
                    #endif
                    MacStudyLog.action("word.confirm")
                    review.cancel()
                    marks.enqueue(choice.word, for: line, repairID: choice.repairID)
                }
                #if SEIUN_MAC_BUILD
                .presentationCompactAdaptation(.popover)
                #else
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.medium, .large])
                #endif
            }
            .studyRemoval(Binding(get: { review.removing }, set: { review.removing = $0 }), marks: marks)
            .onChange(of: blocked) { _, value in if value { review.cancel() } }
            .onDisappear { review.cancel() }
    }
}

private struct StudyWordCard: View {
    let review: StudyWordReview
    let confirm: (StudyWordReview.Candidate) -> Void

    private func cancel() {
        MacStudyLog.action("word.cancel")
        review.cancel()
    }

    var body: some View {
        let choice = review.candidate
        let expression = choice?.word.expression ?? review.preview?.row.surface ?? ""
        let reading = choice?.word.reading ?? review.preview?.row.reading ?? ""
        let meaning = choice?.meaning ?? review.preview?.row.meaning ?? "No definition available"
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: expression).font(.title2.bold())
                        .accessibilityIdentifier("study-word-expression")
                    if !reading.isEmpty && reading != expression {
                        Text(verbatim: reading).font(.callout).foregroundStyle(.secondary)
                    }
                    Text(verbatim: meaning).font(.body).textSelection(.enabled)
                        .accessibilityIdentifier("study-word-meaning")
                    Divider()
                    if let choice {
                        Text(verbatim: TimeLabel.format(choice.subtitle.start))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(sentence(choice))
                        Text(choice.repairID == nil ? "Send later from Saved study."
                             : "Replace the saved audio and screenshot timing.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if let preview = review.preview {
                        Text(verbatim: preview.reason)
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }.scrollBounceBehavior(.basedOnSize)
            HStack {
                Button(choice == nil ? "Done" : "Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("study-word-cancel")
                Spacer()
                if let choice {
                    Button(choice.repairID == nil ? "Queue for Anki" : "Update clip") { confirm(choice) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("study-word-confirm")
                }
            }
        }
        .padding(18)
        .frame(idealWidth: 346, maxWidth: 346, idealHeight: 284, maxHeight: 284)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("study-word-card")
        .accessibilityAction(.escape, cancel)
    }

    private func sentence(_ choice: StudyWordReview.Candidate) -> AttributedString {
        let text = choice.subtitle.text
        var result = AttributedString(text)
        if let range = choice.word.displayRange(in: text), let span = Range(range, in: text),
           let part = Range(span, in: result) {
            result[part].backgroundColor = Color.accentColor.opacity(0.32)
        }
        return result
    }
}

struct StudyLineHeader: View {
    let config: UserConfig
    let movie: LocalMovie
    let fingerprint: String
    let line: VideoTranslationPage.Line
    let markdown: String?
    let playback: VideoPlaybackController
    let marks: StudyMarks
    let fontSize: Double

    @Environment(\.studyWordReview) private var review

    /// Capture the exact clicked line and audio choice before any lookup suspends.
    /// This may be an overlapping sign or a selected history row.
    private func snapshot() -> StudySubtitle? {
        guard playback.movie?.id == movie.id, playback.track?.fingerprint == fingerprint else { return nil }
        return StudySubtitle(movieID: movie.id, title: movie.title, fingerprint: fingerprint,
            cue: line.cue, markdown: markdown, delay: playback.delay,
            duration: playback.duration > 0 ? playback.duration : nil,
            audioTrack: playback.studyAudioTrack,
            geometry: StudyFrameGeometry(playback.geometry), crop: playback.crop)
    }

    var body: some View {
        let saved = marks.marks(movieID: movie.id, fingerprint: fingerprint, cueID: line.id)
        let bookmark = saved.first { $0.word == nil }
        let bookmarked = bookmark != nil
        HStack(spacing: 8) {
            Label(TimeLabel.format(max(0, line.cue.start + playback.delay)), systemImage: "captions.bubble")
                .modifier(CardFont(style: .caption)).monospacedDigit().foregroundStyle(.secondary)
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                Text("Select a word to queue for Anki").font(.caption).foregroundStyle(.secondary).fixedSize()
                EmptyView()
            }
            Button {
                if let bookmark {
                    review?.cancel()
                    review?.removing = bookmark
                } else if let subtitle = snapshot() {
                    MacStudyLog.action("bookmark.save")
                    marks.toggleLesson(subtitle)
                }
            } label: {
                Image(systemName: bookmarked ? "bookmark.fill" : "bookmark").videoTouchTarget()
            }
            .accessibilityLabel(bookmarked ? "Remove bookmark" : "Bookmark lesson")
            .accessibilityIdentifier("study-bookmark-\(line.id)")
            .help(bookmarked ? "Remove bookmark" : "Save this lesson")
        }
        StudyWordLesson(config: config, markdown: markdown, tokens: playback.subtitleTokens(for: line.cue), fontSize: fontSize,
                      showFurigana: playback.showFurigana, marks: marks, saved: saved, snapshot: snapshot)
    }
}

struct StudyTableAction {
    let rows: [Int: StudyVocabulary.Row]
    let hover: @MainActor (StudyVocabulary.Row, Bool) -> Void
    let select: @MainActor (StudyVocabulary.Row) -> Void
}

/// Live and saved lessons use the same cue snapshot and review flow.
struct StudyWordLesson: View {
    let config: UserConfig
    let markdown: String?
    let tokens: [RubyToken]
    let fontSize: Double
    let showFurigana: Bool
    let marks: StudyMarks
    let saved: [StudyMark]
    let snapshot: () -> StudySubtitle?
    @Environment(\.studyWordReview) private var review
    @State private var vocabulary = StudyVocabulary.Cache()
    @State private var hoveredRow: StudyVocabulary.Row?

    private func choose(row: StudyVocabulary.Row? = nil,
                        resolve: @escaping @MainActor () async -> (word: StudyWordMatch, meaning: String?)?) {
        guard let review, let subtitle = snapshot() else { return }
        review.cancel()
        guard subtitle.audioTrack != nil else {
            let reason = "Open this video and select an audio track to queue words."
            if let row { review.show(row, reason: reason) }
            else { marks.notify(reason) }
            return
        }
        review.begin(subtitle, marks: marks, row: row, resolve: resolve)
    }

    var body: some View {
        let text = tokens.map(\.surface).joined()
        let highlights = saved.compactMap { $0.word?.displayRange(in: text) }
        VideoFuriganaText(tokens: tokens, fontSize: fontSize, showFurigana: showFurigana)
            .environment(\.studyWordAction, StudyWordAction(highlights: highlights, tableRange: hoveredRow?.range,
                hoverRange: { [config, tokens] offset in
                    await StudyWordLookup.hoverRange(in: text, at: offset, config: config, tokens: tokens)
                }, select: { offset in
                    choose { [config, tokens] in
                        await StudyWordLookup.choice(in: text, at: offset, config: config, tokens: tokens)
                    }
                }))
            .accessibilityLabel(text)
            .accessibilityIdentifier("translation-japanese")
            .help("Select a Japanese word to review it before queueing")
        Divider()
        if let markdown {
            VideoStudyNotes(markdown: markdown)
                .modifier(CardFont(style: .body))
                .environment(\.studyTableAction, StudyTableAction(
                    rows: vocabulary.rows(markdown: markdown, text: text),
                    hover: { row, inside in
                        if inside { hoveredRow = row }
                        else if hoveredRow == row { hoveredRow = nil }
                    }, select: { row in
                        choose(row: row) { [config, tokens] in
                            await StudyWordLookup.choice(in: text, row: row, config: config, tokens: tokens)
                        }
                    }))
                .onChange(of: markdown) { hoveredRow = nil }
        }
    }
}
