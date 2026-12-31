// SPDX-License-Identifier: GPL-3.0-or-later
#if SEIUN_MAC_BUILD
import SwiftUI
import ViewerCore

extension EnvironmentValues {
    @Entry var studySavedSheet: Binding<Bool> = .constant(false)
    @Entry var studyWordAction: StudyWordAction? = nil
}

/// Attached only to a Japanese line in the separate window or a bookmarked lesson.
struct StudyWordAction {
    let highlights: [NSRange]
    let select: @MainActor (Int) -> Void

    /// TextKit 2 reports UTF-16 offsets into the displayed string, excluding ruby.
    /// characterRange(at:) can return the nearest glyph outside the actual line.
    static func offset(in view: UITextView, at point: CGPoint) -> Int? {
        guard let range = view.characterRange(at: point), !range.isEmpty,
              view.firstRect(for: range).contains(point) else { return nil }
        return view.offset(from: view.beginningOfDocument, to: range.start)
    }
}

struct StudySavedButton: View {
    let marks: StudyMarks
    @Binding var presented: Bool

    var body: some View {
        let count = marks.items.count
        Button { presented = true } label: {
            HStack(spacing: 5) {
                Image(systemName: count == 0 ? "books.vertical" : "books.vertical.fill")
                if count > 0 { Text("\(count)").monospacedDigit().font(.subheadline) }
            }
            .fixedSize().videoTouchTarget()
        }
        .accessibilityLabel("Saved lessons and Anki words")
        .accessibilityValue("\(count) saved")
        .accessibilityIdentifier("study-saved")
        .help("Saved lessons and Anki words")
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

struct StudyLineHeader: View {
    let movie: LocalMovie
    let fingerprint: String
    let line: VideoTranslationPage.Line
    let markdown: String?
    let playback: VideoPlaybackController
    let marks: StudyMarks
    let fontSize: Double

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
        let bookmarked = saved.contains { $0.word == nil }
        HStack(spacing: 8) {
            Label(TimeLabel.format(max(0, line.cue.start + playback.delay)), systemImage: "captions.bubble")
                .modifier(CardFont(style: .caption)).monospacedDigit().foregroundStyle(.secondary)
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                Text("Click a word to queue it for Anki").font(.caption).foregroundStyle(.secondary).fixedSize()
                EmptyView()
            }
            Button {
                if let subtitle = snapshot() { marks.toggleLesson(subtitle) }
            } label: {
                Image(systemName: bookmarked ? "bookmark.fill" : "bookmark").videoTouchTarget()
            }
            .accessibilityLabel(bookmarked ? "Remove bookmark" : "Bookmark lesson")
            .accessibilityIdentifier("study-bookmark-\(line.id)")
            .help(bookmarked ? "Remove bookmark" : "Save this lesson without pausing")
        }
        StudyWordLine(tokens: playback.subtitleTokens(for: line.cue), fontSize: fontSize,
                      showFurigana: playback.showFurigana, marks: marks, saved: saved, snapshot: snapshot)
    }
}

struct StudyWordLine: View {
    let tokens: [RubyToken]
    let fontSize: Double
    let showFurigana: Bool
    let marks: StudyMarks
    let saved: [StudyMark]
    let snapshot: () -> StudySubtitle?
    @Environment(UserConfig.self) private var config

    var body: some View {
        let text = tokens.map(\.surface).joined()
        let highlights = saved.compactMap { item -> NSRange? in
            guard let word = item.word, word.offset >= 0, word.offset <= text.utf16.count,
                  word.matched.utf16.count <= text.utf16.count - word.offset else { return nil }
            return NSRange(location: word.offset, length: word.matched.utf16.count)
        }
        VideoFuriganaText(tokens: tokens, fontSize: fontSize, showFurigana: showFurigana)
            .environment(\.studyWordAction, StudyWordAction(highlights: highlights) { offset in
                guard let subtitle = snapshot() else { return }
                guard subtitle.audioTrack != nil else {
                    marks.notify("Open this video and select an audio track to queue words")
                    return
                }
                // A new cue can replace this view during lookup. The tap still belongs
                // to the captured subtitle and must not interrupt the movie.
                Task { [config, marks] in
                    if let word = await StudyWordLookup.word(in: text, at: offset, config: config, tokens: tokens) {
                        marks.enqueue(word, for: subtitle)
                    } else {
                        marks.notify("No matching dictionary entry")
                    }
                }
            })
            .accessibilityLabel(text)
            .accessibilityIdentifier("translation-japanese")
            .help("Click a Japanese word to queue it for Anki")
    }
}
#endif
