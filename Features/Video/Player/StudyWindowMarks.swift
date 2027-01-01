// SPDX-License-Identifier: GPL-3.0-or-later
#if SEIUN_MAC_BUILD
import SwiftUI
import ViewerCore

extension EnvironmentValues {
    @Entry var studySavedSheet: Binding<Bool> = .constant(false)
    @Entry var studyWordReview: StudyWordReview? = nil
    @Entry var studyWordAction: StudyWordAction? = nil
}

/// Attached only to a Japanese line in the separate window or a bookmarked lesson.
struct StudyWordAction {
    let highlights: [NSRange]
    let select: @MainActor (Int) -> Void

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

struct StudyWordReviewPresenter: ViewModifier {
    let playback: VideoPlaybackController
    let marks: StudyMarks
    var blocked = false
    @State private var review = StudyWordReview()

    func body(content: Content) -> some View {
        content
            .environment(\.studyWordReview, review)
            .alert(review.candidate?.repairID == nil ? "Queue this word for Anki?" : "Update the saved clip for this word?", isPresented: Binding(
                get: { review.candidate != nil },
                set: { if !$0 { review.cancel() } }
            ), presenting: review.candidate) { choice in
                Button("Cancel", role: .cancel) { MacStudyLog.action("word.cancel") }
                    .keyboardShortcut(.defaultAction)
                Button(choice.repairID == nil ? "Queue for Anki" : "Update clip") {
                    var line = choice.subtitle
                    if line.markdown == nil, playback.movie?.id == line.movieID,
                       playback.track?.fingerprint == line.fingerprint {
                        line.markdown = playback.subtitleTranslations?[line.cue.id]
                    }
                    MacStudyLog.action("word.confirm")
                    marks.enqueue(choice.word, for: line, repairID: choice.repairID)
                }
                .accessibilityIdentifier("study-word-confirm")
            } message: { choice in
                let word = choice.word
                let reading = word.reading.isEmpty || word.reading == word.expression ? "" : " (\(word.reading))"
                let line = choice.subtitle
                let meaning = choice.meaning ?? "No definition available"
                let action = choice.repairID == nil ? "Queue locally and send later from Saved study."
                    : "Use this time for the audio and screenshot. The word will stay in Saved study."
                Text(verbatim: "\(word.expression)\(reading)\n\(meaning)\n\n\(TimeLabel.format(line.start)) · \(line.text)\n\n\(action)")
            }
            .studyRemoval(Binding(get: { review.removing }, set: { review.removing = $0 }), marks: marks)
            .onChange(of: blocked) { _, value in if value { review.cancel() } }
            .onDisappear { review.cancel() }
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
                Text("Click a word to review it for Anki").font(.caption).foregroundStyle(.secondary).fixedSize()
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
            .help(bookmarked ? "Remove bookmark" : "Save this lesson without pausing")
        }
        StudyWordLine(config: config, tokens: playback.subtitleTokens(for: line.cue), fontSize: fontSize,
                      showFurigana: playback.showFurigana, marks: marks, saved: saved, snapshot: snapshot)
    }
}

struct StudyWordLine: View {
    let config: UserConfig
    let tokens: [RubyToken]
    let fontSize: Double
    let showFurigana: Bool
    let marks: StudyMarks
    let saved: [StudyMark]
    let snapshot: () -> StudySubtitle?
    @Environment(\.studyWordReview) private var review

    var body: some View {
        let text = tokens.map(\.surface).joined()
        let highlights = saved.compactMap { $0.word?.displayRange(in: text) }
        VideoFuriganaText(tokens: tokens, fontSize: fontSize, showFurigana: showFurigana)
            .environment(\.studyWordAction, StudyWordAction(highlights: highlights) { offset in
                guard let review, let subtitle = snapshot() else { return }
                review.cancel()
                guard subtitle.audioTrack != nil else {
                    marks.notify("Open this video and select an audio track to queue words")
                    return
                }
                // A new cue can replace this view during lookup. The tap still belongs
                // to the captured subtitle and must not interrupt the movie.
                review.begin(subtitle, marks: marks) { [config, tokens] in
                    await StudyWordLookup.choice(in: text, at: offset, config: config, tokens: tokens)
                }
            })
            .accessibilityLabel(text)
            .accessibilityIdentifier("translation-japanese")
            .help("Click a Japanese word to review it before queueing")
    }
}
#endif
