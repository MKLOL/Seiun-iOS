// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from JP Video Viewer's TranslationViews and TextKit subtitle header.

import SwiftUI
import ViewerCore

/// A bounded snapshot of the subtitle track. Navigation never moves the playback clock
/// or advances the end of the list, even if the decoder completes another frame.
struct VideoTranslationPage: Identifiable {
    struct Line: Identifiable {
        let cue: SubtitleCue
        let markdown: String?
        var id: String { cue.id }
    }

    let id = UUID()
    let movieID: String
    let fingerprint: String
    let pausedAt: Double
    /// Freeze the tapped offset while browsing, even if the last decoder tick changes the cue.
    private let buttonOffset: CGFloat?
    private var delay: Double
    private(set) var recent: [Line]
    private(set) var opened: [Line]

    /// When a sign outlasts later dialogue, the paused picture is a separate
    /// navigation stop after the latest spoken line, not a duplicate sidebar row.
    let openingIndex: Int

    init?(movieID: String, track: SubtitleTrack, visible: [SubtitleCue],
          translations: [String: String], pausedAt: Double, delay: Double = 0, buttonOffset: CGFloat? = nil) {
        let subtitleTime = SubtitleTrack.subtitleTime(at: pausedAt, delay: delay)
        guard subtitleTime.isFinite, let anchor = visible.last, anchor.start <= subtitleTime,
              var end = track.cues.firstIndex(where: { $0.id == anchor.id }) else { return nil }
        // The last still-visible cue need not be the last one that started.
        // Include every intervening cue, even in a gap with lingering captions.
        while end + 1 < track.cues.count && track.cues[end + 1].start <= subtitleTime { end += 1 }
        self.movieID = movieID
        self.fingerprint = track.fingerprint
        self.pausedAt = pausedAt
        self.buttonOffset = buttonOffset
        self.delay = delay
        func line(_ cue: SubtitleCue) -> Line { Line(cue: cue, markdown: translations[cue.id]) }
        recent = track.cues[max(0, end - 35)...end].map(line)
        opened = visible.map(line)
        openingIndex = recent.last?.id == anchor.id ? recent.count - 1 : recent.count
    }

    #if SEIUN_MAC_BUILD
    /// Hold the chosen cues and history still, but display any changes made
    /// to their translations or subtitle offset in the movie window.
    func refreshing(translations: [String: String], delay: Double) -> Self {
        func refresh(_ line: Line) -> Line {
            Line(cue: line.cue, markdown: translations[line.id])
        }
        var copy = self
        copy.delay = delay
        copy.recent = recent.map(refresh)
        copy.opened = opened.map(refresh)
        return copy
    }
    #endif

    func currentLine(at index: Int) -> Line {
        // The initializer requires at least one visible line.
        index == openingIndex ? opened[opened.count - 1] : recent[index]
    }

    func videoTime(for cue: SubtitleCue) -> Double {
        max(0, cue.start + delay)
    }

    func stepped(from index: Int, by direction: Int) -> Int {
        min(openingIndex, max(0, index + direction.signum()))
    }

    func closeButton(in caption: CGRect) -> CGRect? {
        guard let buttonOffset, caption.width > 0 else { return nil }
        let side = VideoCaptionLayout.buttonSize
        let x = min(caption.midX + buttonOffset - side / 2, caption.maxX - side)
        return CGRect(x: x, y: caption.maxY - side, width: side, height: side)
    }

    private static func margin(for available: CGSize) -> CGFloat {
        min(available.width, available.height) < 520 ? 8 : 18
    }

    static func cardSize(available: CGSize, style: PopupCardStyle) -> CGSize {
        let margin = margin(for: available)
        let defaults = CGSize(width: min(1600, max(1000, available.width * 0.94)), height: available.height * 0.94)
        let desired = style.size(defaults: defaults, available: available, margin: margin)
        // Leave space for dismissal, browsing and play even with very small saved settings.
        return CGSize(width: min(available.width, max(320, desired.width)),
                      height: min(available.height, max(260, desired.height)))
    }

    static func cardFrame(available: CGSize, style: PopupCardStyle, avoiding button: CGRect?) -> CGRect {
        let size = cardSize(available: available, style: style)
        let centered = CGRect(x: (available.width - size.width) / 2, y: (available.height - size.height) / 2,
                              width: size.width, height: size.height)
        let gap = VideoCaptionLayout.gap
        guard let button, centered.intersects(button.insetBy(dx: -gap, dy: -gap)) else { return centered }
        let margin = margin(for: available)
        let above = max(0, button.minY - gap - margin)
        // A phone held sideways with raised captions may have too little space above
        // the button for history, text and playback. Use the space beside it instead.
        let beside = button.minX - gap - margin
        if above < 240, beside >= 280 {
            return CGRect(x: margin, y: centered.minY, width: min(size.width, beside), height: size.height)
        }
        let below = available.height - button.maxY - gap - margin
        if above < 240, below > above {
            return CGRect(x: centered.minX, y: button.maxY + gap, width: size.width, height: min(size.height, below))
        }
        let height = min(size.height, above)
        return CGRect(x: centered.minX, y: max(margin, button.minY - gap - height),
                      width: size.width, height: height)
    }
}

/// Reuse the study parser's first prose block for both history views. Keep
/// tables and grammar notes in the full lesson. Keys follow the saved text,
/// so edits and newly generated translations are immediately reflected.
@MainActor final class StudyWindowPreviews {
    private let cache = NSCache<NSString, NSString>()

    init() {
        cache.countLimit = 72 // Allow some overlap when scrolling back through 36 cues.
    }

    func text(for line: VideoTranslationPage.Line, saved: [String: String]) -> String? {
        guard let markdown = line.markdown ?? saved[line.id] else { return nil }
        let key = markdown as NSString
        if let cached = cache.object(forKey: key) { return cached.length == 0 ? nil : cached as String }
        let text = firstParagraph(markdown)
        cache.setObject((text ?? "") as NSString, forKey: key)
        return text
    }

    private func firstParagraph(_ markdown: String) -> String? {
        guard let parsed = try? VideoStudyNotesParser().attributedString(for: markdown) else { return nil }
        for (intent, range) in parsed.runs[\.presentationIntent] {
            guard let block = intent?.components.first else { continue }
            if case .tableCell = block.kind { break }
            guard case .paragraph = block.kind else { continue }
            // Some sidecars put the notes on the very next line, with no
            // blank paragraph or table separating them from the dialogue.
            let lines = String(parsed[range].characters).components(separatedBy: .newlines)
            let dialogue = lines.prefix { !$0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("grammar:") }
            let text = dialogue.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty || dialogue.count != lines.count { return text.isEmpty ? nil : text }
        }
        return nil
    }
}

struct VideoTranslationPanel: View {
    let page: VideoTranslationPage
    let playback: VideoPlaybackController
    let library: VideoLibraryStore
    let movie: LocalMovie
    let captionFrame: CGRect
    let close: () -> Void
    let play: (SubtitleCue) -> Void
    #if SEIUN_MAC_BUILD
    /// The window can hold this exact snapshot while playback continues.
    /// The in-player popup is already paused and needs no such callback.
    var pin: Binding<StudyWindowPin?>? = nil
    var holdLesson: ((VideoTranslationPage?) -> Void)? = nil
    @AppStorage(VideoDefaults.doubleTapSeekKey) private var seekSeconds = 5
    var readingOptions = StudyWindowReadingOptions()
    @Environment(\.studySavedSheet) private var saved
    @Environment(\.studyWordReview) private var review
    private var windowModal: Bool { saved.wrappedValue || review?.isPresenting == true || lesson != nil }
    #endif
    let config: UserConfig
    #if SEIUN_MAC_BUILD
    @State private var popupSelection: Int?
    private var selection: Int? {
        guard let pin else { return popupSelection }
        return pin.wrappedValue?.selection(on: page)
    }
    #else
    @State private var selection: Int?
    #endif
    @State private var lesson: VideoGrammarNotes.Match?
    @State private var previews = StudyWindowPreviews()
    @State private var newTranslations: [String: String] = [:]
    #if SEIUN_MAC_BUILD
    private var inWindow: Bool { pin != nil }
    private var transportEnabled: Bool { !inWindow || playback.allowsTranslationWindowControls }
    private var replayEnabled: Bool {
        !inWindow || (playback.canReplayStudySubtitle && !windowModal &&
            current.cue.studyReplayTime(delay: playback.delay, duration: playback.duration) != nil)
    }
    #endif
    private var index: Int { selection ?? page.openingIndex }
    private var current: VideoTranslationPage.Line { page.currentLine(at: index) }
    private var style: PopupCardStyle {
        #if SEIUN_MAC_BUILD
        if inWindow, readingOptions.windowTextPercent > 0 {
            var adjusted = config.translationCard
            adjusted.fontScale = Double(readingOptions.windowTextPercent) / 100
            return adjusted.normalized
        }
        #endif
        return config.translationCard.normalized
    }
    private var lines: [VideoTranslationPage.Line] { selection == nil ? page.opened : [current] }

    @ViewBuilder private var presentation: some View {
        #if SEIUN_MAC_BUILD
        if inWindow {
            content
                .background(Color(uiColor: .secondarySystemBackground).ignoresSafeArea())
                .accessibilityAction(.escape, escape)
        } else {
            popup
        }
        #else
        popup
        #endif
    }

    var body: some View {
        presentation
        .tint(Color.seiunAccent)
        .preferredColorScheme(.dark)
        .sheet(item: $lesson) { VideoGrammarLesson(match: $0) }
        .onChange(of: HttpSyncSettingsStore.shared.currentConfig().generation) { _, _ in lesson = nil }
        #if SEIUN_MAC_BUILD
        .environment(\.studyWindowGrammarScale, inWindow ? (style.fontScale ?? 1) : 1)
        .onChange(of: lesson?.id) { _, id in
            if id != nil { review?.cancel() }
            if selection == nil { holdLesson?(id == nil ? nil : page) }
        }
        #endif
    }

    private var content: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScaledCardContent(scale: style.scale ?? 1) {
                GeometryReader { area in
                    if area.size.width >= 520 {
                        HStack(spacing: 0) {
                            sidebar.frame(width: sidebarWidth(in: area.size.width))
                            Divider()
                            detail()
                        }
                    } else if area.size.height < 132 {
                        // In a very short floating window keep the history menu
                        // scrollable with the text instead of covering it.
                        detail(includingHistory: true)
                    } else {
                        VStack(spacing: 0) {
                            compactHistory
                            Divider()
                            detail()
                        }
                    }
                }
            }
            .environment(\.cardFontScale, style.fontScale ?? 1)
            Divider()
            footer
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("video-translation-card")
        .background {
            keys.frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private var keys: VideoPlayerKeyCommands {
        let enabled = lesson == nil && !BugReportPresenter.shared.presented
        #if SEIUN_MAC_BUILD
        if inWindow {
            // Keep history navigation and Escape available when the movie is hidden.
            return VideoPlayerKeyCommands(enabled: enabled && !windowModal && playback.translationWindowCommandsEnabled,
                seek: seek, previousSubtitle: { if transportEnabled { playback.playPreviousSubtitle() } },
                translationClose: escape, translationPlay: replay, windowStep: step,
                windowTransport: transportEnabled)
        }
        #endif
        return VideoPlayerKeyCommands(enabled: enabled, seek: step, previousSubtitle: {},
                                      translationClose: close, translationPlay: { play(current.cue) })
    }

    private var popup: some View {
        GeometryReader { geometry in
            let button = page.closeButton(in: captionFrame)
            let card = VideoTranslationPage.cardFrame(available: geometry.size, style: style, avoiding: button)
            ZStack {
                Color.black.opacity(0.53).ignoresSafeArea()
                    .contentShape(Rectangle()).onTapGesture(perform: close).accessibilityHidden(true)
                content
                    .frame(width: card.width, height: card.height)
                    .background(Color(uiColor: .secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.12)))
                    .shadow(color: .black.opacity(0.3), radius: 20, y: 6)
                    .position(x: card.midX, y: card.midY)
                if let button {
                    Button(action: close) {
                        Image(systemName: "xmark").font(.title3)
                            .frame(width: button.width, height: button.height)
                            .background(.black.opacity(0.65), in: Circle())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close translation")
                    .accessibilityIdentifier("video-translation-close-in-place")
                    .position(x: button.midX, y: button.midY)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape, close)
        }
    }

    #if SEIUN_MAC_BUILD
    private func returnToLive() {
        pin?.wrappedValue = nil
    }

    private func escape() {
        if inWindow, selection != nil { returnToLive() }
        else { close() }
    }

    private func seek(_ direction: Int) {
        guard transportEnabled else { return }
        playback.seek(playback.time + Double(direction * min(60, max(1, seekSeconds))))
    }

    private func replay() {
        guard replayEnabled else { return }
        play(current.cue)
    }

    private var previousTranslations: some View {
        let rows = previews.previous(in: page, selection: selection, saved: newTranslations)
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Label("Previous translations", systemImage: "clock.arrow.circlepath")
                    .modifier(CardFont(style: .headline))
                    .accessibilityAddTraits(.isHeader)
                if rows.isEmpty {
                    Text("No earlier translations yet.")
                        .modifier(CardFont(style: .body)).foregroundStyle(.secondary)
                }
                ForEach(rows) { row in
                    Button { select(row.index) } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(TimeLabel.format(page.videoTime(for: row.line.cue)))
                                .modifier(CardFont(style: .caption)).monospacedDigit().foregroundStyle(.secondary)
                            Text(verbatim: row.text)
                                .modifier(CardFont(style: .body))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(12)
                        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("previous-translation-\(row.id)")
                    .help("Open this lesson without seeking")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18).padding(.bottom, 18)
        }
        .accessibilityIdentifier("study-window-previous")
    }
    #endif

    private var header: some View {
        let time = TimeLabel.format(page.pausedAt)
        // Keep at least 44 points after the centered panel is pixel-aligned.
        let target: CGFloat = 46
        return HStack {
            #if SEIUN_MAC_BUILD
            if inWindow {
                Button(action: playback.toggle) {
                    Image(systemName: playback.intendsToPlay ? "pause.fill" : "play.fill").videoTouchTarget()
                }
                .accessibilityLabel(playback.intendsToPlay ? "Pause video" : "Play video")
                .keyboardShortcut(.space, modifiers: [])
                .disabled(windowModal || !transportEnabled)
            }
            #endif
            Text("Translation").font(.headline).lineLimit(1)
            Spacer()
            #if SEIUN_MAC_BUILD
            if inWindow, selection != nil {
                Button { returnToLive() } label: {
                    ViewThatFits(in: .horizontal) {
                        Label("Back to live", systemImage: "arrow.uturn.backward").fixedSize()
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .font(.subheadline).frame(minWidth: target, minHeight: target).contentShape(Rectangle())
                }
                .accessibilityLabel("Back to live")
                .accessibilityIdentifier("translation-return-to-live")
                .help("Follow the current subtitle without seeking")
            } else if inWindow {
                Text(movie.title).font(.subheadline).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary)
            } else {
                pausedStatus(time: time, target: target)
            }
            #else
            pausedStatus(time: time, target: target)
            #endif
            Spacer()
            #if SEIUN_MAC_BUILD
            if inWindow {
                StudySavedButton(marks: library.studyMarks, presented: saved)
                readingOptions.menu
            }
            #endif
            Button(action: close) {
                #if SEIUN_MAC_BUILD
                let title = inWindow ? "Close window" : "Done"
                #else
                let title = "Done"
                #endif
                Text(title).fontWeight(.semibold)
                    .frame(minWidth: target, minHeight: target).contentShape(Rectangle())
            }
            .accessibilityIdentifier("video-translation-done")
        }
        .padding(.horizontal, 18).padding(.vertical, 4)
    }

    @ViewBuilder private func pausedStatus(time: String, target: CGFloat) -> some View {
        if selection != nil {
            Button { select(page.openingIndex) } label: {
                ViewThatFits(in: .horizontal) {
                    Label("Back to \(time)", systemImage: "arrow.uturn.backward").fixedSize()
                    Label(time, systemImage: "arrow.uturn.backward").fixedSize()
                    Image(systemName: "arrow.uturn.backward")
                }
                .font(.subheadline.monospacedDigit())
                .frame(minWidth: target, minHeight: target).contentShape(Rectangle())
            }
            .accessibilityIdentifier("translation-return-to-pause")
            .accessibilityLabel("Return to subtitles at \(time)")
            .accessibilityHint("Keeps the video paused")
            .help("Return to the paused subtitles without seeking")
        } else {
            ViewThatFits(in: .horizontal) {
                Label("Paused at \(time)", systemImage: "pause.circle").fixedSize()
                Text(time).fixedSize()
                EmptyView()
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            .accessibilityIdentifier("popup-playback-time")
        }
    }

    /// Reading the history must never trigger translation. Only look at the
    /// imported or saved lesson and responses already completed in this popup.
    private func preview(for line: VideoTranslationPage.Line) -> String? {
        #if SEIUN_MAC_BUILD
        guard inWindow && readingOptions.showSidebarTranslations else { return nil }
        #endif
        return previews.text(for: line, saved: newTranslations)
    }

    private func sidebarWidth(in width: CGFloat) -> CGFloat {
        #if SEIUN_MAC_BUILD
        if inWindow, readingOptions.showSidebarTranslations || readingOptions.windowTextPercent >= 175 {
            return min(460, max(184, width * 0.34))
        }
        return min(270, max(142, width * 0.26))
        #else
        // A second language needs some room, but keep the study table wide.
        return min(360, max(164, width * 0.30))
        #endif
    }

    private var subtitleLineLimit: Int? {
        #if SEIUN_MAC_BUILD
        if inWindow { return nil }
        #endif
        return 4
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recent subtitles").modifier(CardFont(style: .caption)).fontWeight(.semibold)
                .foregroundStyle(.secondary).padding(.horizontal, 14)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(Array(page.recent.enumerated()), id: \.element.id) { i, line in
                            let translation = preview(for: line)
                            Button { select(i) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(TimeLabel.format(page.videoTime(for: line.cue))).modifier(CardFont(style: .caption))
                                        .monospacedDigit().foregroundStyle(.secondary)
                                    Text(verbatim: Furigana.stripInlineReadings(line.cue.text))
                                        .modifier(CardFont(style: .callout)).lineLimit(subtitleLineLimit)
                                        .fixedSize(horizontal: false, vertical: true)
                                    if let translation {
                                        Text(verbatim: translation)
                                            .modifier(CardFont(style: .subheadline)).foregroundStyle(.secondary)
                                            .multilineTextAlignment(.leading)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(9)
                                .background(index == i ? Color.seiunAccent.opacity(0.24) : .clear,
                                            in: RoundedRectangle(cornerRadius: 10))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).id(line.id)
                            .accessibilityValue(Text(verbatim: translation ?? ""))
                            .accessibilityIdentifier("recent-subtitle-\(line.id)")
                            .accessibilityAddTraits(index == i ? .isSelected : [])
                        }
                    }.padding(.horizontal, 6)
                }
                #if SEIUN_MAC_BUILD
                // A bottom origin can move a short history below the visible area when
                // the Mac window regains its full height after Saved Study dismisses.
                .defaultScrollAnchor(inWindow ? nil : .bottom)
                #else
                // Start near the latest cue, without pinning short histories
                // to the bottom when the panel regains height after a resize.
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                #endif
                .accessibilityIdentifier("recent-subtitles")
                .onChange(of: page.recent[min(index, page.recent.count - 1)].id, initial: true) { _, target in
                    #if SEIUN_MAC_BUILD
                    // Reveal the selected row with the smallest necessary scroll.
                    proxy.scrollTo(target, anchor: inWindow ? nil : .center)
                    #else
                    proxy.scrollTo(target, anchor: .center)
                    #endif
                }
            }
        }
        .padding(.top, 12)
        .background(.black.opacity(0.15))
    }

    private var compactHistory: some View {
        Menu {
            ForEach(page.recent.indices.reversed(), id: \.self) { i in
                let cue = page.recent[i].cue
                Button { select(i) } label: {
                    let title = "\(TimeLabel.format(page.videoTime(for: cue))) · \(Furigana.stripInlineReadings(cue.text))"
                    if i == index { Label(title, systemImage: "checkmark") } else { Text(verbatim: title) }
                    if let translation = preview(for: page.recent[i]) {
                        Text(verbatim: translation)
                    }
                }
            }
        } label: {
            Label("Recent subtitles", systemImage: "list.bullet")
                .font(.subheadline).frame(maxWidth: .infinity, minHeight: 44)
        }
        .accessibilityIdentifier("recent-subtitles-menu")
    }

    @ViewBuilder private func subtitleHeader(_ line: VideoTranslationPage.Line) -> some View {
        Label(TimeLabel.format(page.videoTime(for: line.cue)), systemImage: "captions.bubble")
            .modifier(CardFont(style: .caption)).monospacedDigit().foregroundStyle(.secondary)
        VideoFuriganaText(tokens: playback.subtitleTokens(for: line.cue),
                          fontSize: 22 * (style.fontScale ?? 1), showFurigana: playback.showFurigana)
            .accessibilityLabel(Furigana.stripInlineReadings(line.cue.text))
            .accessibilityIdentifier("translation-japanese")
    }

    @ViewBuilder private func detail(includingHistory: Bool = false) -> some View {
        #if SEIUN_MAC_BUILD
        if inWindow, readingOptions.showPreviousTranslations {
            StudyLessonSplit {
                lessonScroll(includingHistory: includingHistory)
            } history: {
                previousTranslations
            }
        } else {
            lessonScroll(includingHistory: includingHistory)
        }
        #else
        lessonScroll(includingHistory: includingHistory)
        #endif
    }

    private func lessonScroll(includingHistory: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if includingHistory { compactHistory }
                ForEach(lines) { line in
                    VStack(alignment: .leading, spacing: 10) {
                        #if SEIUN_MAC_BUILD
                        if inWindow {
                            StudyLineHeader(config: config, movie: movie, fingerprint: page.fingerprint, line: line,
                                markdown: line.markdown ?? newTranslations[line.id], playback: playback,
                                marks: library.studyMarks, fontSize: 22 * (style.fontScale ?? 1))
                        } else {
                            subtitleHeader(line)
                        }
                        #else
                        subtitleHeader(line)
                        #endif
                        #if SEIUN_MAC_BUILD
                        if !inWindow { Divider() }
                        #else
                        Divider()
                        #endif
                        if let markdown = line.markdown ?? newTranslations[line.id] {
                            #if SEIUN_MAC_BUILD
                            if !inWindow { VideoStudyNotes(markdown: markdown).modifier(CardFont(style: .body)) }
                            #else
                            VideoStudyNotes(markdown: markdown).modifier(CardFont(style: .body))
                            #endif
                            VideoGrammarLinks(cache: library.grammar,
                                              subject: library.grammarSubject(movieID: page.movieID, fingerprint: page.fingerprint),
                                              source: Furigana.stripInlineReadings(line.cue.text), translation: markdown,
                                              refresh: true, selected: $lesson)
                        } else {
                            Text("No translation saved for this subtitle.").foregroundStyle(.secondary)
                            if let track = playback.track, track.fingerprint == page.fingerprint {
                                VideoTranslateLineButton(library: library, movie: movie, track: track,
                                                         cue: line.cue, playback: playback) { text in
                                    newTranslations[line.id] = text
                                    playback.recordVideoEvent(.translationView, cue: line.cue, source: "generated")
                                }
                                #if SEIUN_MAC_BUILD
                                .environment(\.translatingLiveSubtitle, inWindow && selection == nil)
                                .disabled(inWindow && selection == nil && !transportEnabled)
                                #endif
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(lines.map(\.id))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("translation-detail")
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button { step(-1) } label: { Image(systemName: "chevron.up").videoTouchTarget() }
                .accessibilityLabel("Earlier subtitle").accessibilityIdentifier("translation-previous")
                .disabled(index == 0)
            Button { step(1) } label: { Image(systemName: "chevron.down").videoTouchTarget() }
                .accessibilityLabel("Later subtitle").accessibilityIdentifier("translation-next")
                .disabled(index == page.openingIndex)
            Spacer(minLength: 0)
            Button {
                #if SEIUN_MAC_BUILD
                replay()
                #else
                play(current.cue)
                #endif
            } label: {
                Label("Play from here", systemImage: "play.fill")
                    .lineLimit(1).minimumScaleFactor(0.75).frame(minHeight: 30)
            }
            .seiunProminentButton()
            #if SEIUN_MAC_BUILD
            .disabled(!replayEnabled)
            #endif
            .accessibilityIdentifier("play-translation-subtitle")
            .help("Play the selected subtitle (Return)")
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
    }

    private func step(_ direction: Int) {
        let target = page.stepped(from: index, by: direction)
        if target != index { select(target) }
    }

    private func select(_ target: Int) {
        guard (0...page.openingIndex).contains(target) else { return }
        let delta = target - index
        #if SEIUN_MAC_BUILD
        if let pin {
            // Each row, including the newest, can be studied. Only the explicit
            // Back to live action releases a selection as the clock moves on.
            guard selection != target else { return }
            pin.wrappedValue = StudyWindowPin(page: page, index: target)
        } else {
            guard target != index else { return }
            popupSelection = target == page.openingIndex ? nil : target
        }
        #else
        guard target != index else { return }
        selection = target == page.openingIndex ? nil : target
        #endif
        let line = page.currentLine(at: target)
        let source = selection == nil ? "return" : "history"
        playback.recordVideoEvent(.translationHistory, cue: line.cue, source: source, value: Double(delta))
        // Returning to the paused picture restores every overlapping subtitle.
        // Count readable translations once per selection, never on SwiftUI redraws.
        let visible = selection == nil ? page.opened : [line]
        let readable = visible.filter { $0.markdown != nil || newTranslations[$0.id] != nil }
        if readable.isEmpty { playback.noteVideoStudyActivity() }
        for item in readable {
            playback.recordVideoEvent(.translationView, cue: item.cue, source: source)
        }
    }
}

/// The translation header uses native TextKit 2 ruby: base text and readings are laid out
/// synchronously in the same frame, without creating/loading a WebView when the sheet opens.
struct VideoFuriganaText: View {
    let tokens: [RubyToken]
    let fontSize: Double
    var showFurigana = true
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        SubtitleRubyView(source: SubtitleRubyContent(tokens: tokens, fontSize: fontSize, showFurigana: showFurigana, light: scheme == .light))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Annotation ranges belong to the displayed surfaces. Source offsets can include inline
/// readings that have been folded away, so do not use them as attributed-string ranges.
struct SubtitleRubyContent: Equatable {
    let tokens: [RubyToken]
    let fontSize: Double
    let showFurigana: Bool
    var light = false
    var rubyInset: CGFloat { showFurigana ? fontSize * 0.65 : 2 }
    func attributedString() -> NSAttributedString {
        let font = UIFont.systemFont(ofSize: fontSize)
        let color = light ? UIColor.black : UIColor.white
        let rubyColor = light ? UIColor.darkGray.cgColor : UIColor(red: 197.0 / 255, green: 202.0 / 255, blue: 213.0 / 255, alpha: 1).cgColor
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = fontSize * (showFurigana ? 0.55 : 0.4)
        let result = NSMutableAttributedString(string: "")
        for token in tokens.flatMap({ Furigana.displaySegments(for: $0) }) {
            let part = NSMutableAttributedString(string: token.surface, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph])
            if showFurigana, let reading = token.reading, !reading.isEmpty, part.length > 0 {
                // Japanese TextKit can compress the punctuation before a ruby run
                // while leaving the reading behind. Disable kerning on the annotated
                // base only. At a line boundary TextKit can also shift a long
                // reading to the left of its base. Fit the annotation to its
                // own glyphs, keeping normal readings at the usual half size.
                part.addAttribute(.kern, value: 0, range: NSRange(location: 0, length: part.length))
                let ruby = CTRubyAnnotationCreateWithAttributes(.center, .auto, .before, reading as CFString,
                    [kCTRubyAnnotationSizeFactorAttributeName: 0.5, kCTRubyAnnotationScaleToFitAttributeName: true,
                     kCTForegroundColorAttributeName: rubyColor] as CFDictionary)
                part.addAttribute(NSAttributedString.Key(kCTRubyAnnotationAttributeName as String), value: ruby,
                                  range: NSRange(location: 0, length: part.length))
            }
            result.append(part)
        }
        return result
    }
}

// CTRubyAnnotation has identity-based equality, so rebuilding/comparing attributed strings
// would replace text storage on unrelated updates and discard the user's selection.
@MainActor private final class SubtitleRubyCoordinator: NSObject {
    var source: SubtitleRubyContent?
    #if SEIUN_MAC_BUILD
    var action: StudyWordAction?
    private var hoverTask: Task<Void, Never>?
    private var hoverOffset: Int?
    private var hoverRange: NSRange?

    // Only change the temporary background. Never rebuild the ruby text, move
    // the user's selection, or lose the yellow marks beneath the pointer.
    func preview(_ range: NSRange?, in view: UITextView) {
        guard hoverRange != range else { return }
        StudyWordAction.paintHover(in: view, from: hoverRange, to: range, saved: action?.highlights ?? [])
        hoverRange = range
    }

    func resetHover(in view: UITextView) {
        hoverTask?.cancel()
        hoverTask = nil
        hoverOffset = nil
        preview(nil, in: view)
    }

    @objc func hovered(_ gesture: UIHoverGestureRecognizer) {
        guard let view = gesture.view as? UITextView else { return }
        guard gesture.state == .began || gesture.state == .changed,
              let offset = StudyWordAction.offset(in: view, at: gesture.location(in: view)),
              let resolve = action?.hoverRange else {
            resetHover(in: view)
            return
        }
        guard offset != hoverOffset else { return }
        hoverTask?.cancel()
        hoverOffset = offset
        if let range = hoverRange, !NSLocationInRange(offset, range) { preview(nil, in: view) }
        hoverTask = Task { [weak self, weak view] in
            // Coalesce pointer movement. No formatter, network or Anki work on hover.
            try? await Task.sleep(for: .milliseconds(45))
            guard !Task.isCancelled else { return }
            let range = await resolve(offset)
            guard !Task.isCancelled, let view, self?.hoverOffset == offset else { return }
            self?.preview(range, in: view)
        }
    }

    @objc func clicked(_ gesture: UITapGestureRecognizer) {
        guard let view = gesture.view as? UITextView,
              let offset = StudyWordAction.offset(in: view, at: gesture.location(in: view)) else { return }
        action?.select(offset)
    }
    #endif
}

#if SEIUN_MAC_BUILD
extension SubtitleRubyCoordinator: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        otherGestureRecognizer is UITapGestureRecognizer
    }
}
#endif

private struct SubtitleRubyView: UIViewRepresentable {
    let source: SubtitleRubyContent
    #if SEIUN_MAC_BUILD
    @Environment(\.studyWordAction) private var action
    #endif
    func makeCoordinator() -> SubtitleRubyCoordinator { SubtitleRubyCoordinator() }
    func makeUIView(context: Context) -> UITextView {
        // TextKit 1 silently ignores ruby on iOS. Keep TextKit 2 and never access layoutManager,
        // which would switch this view back to the compatibility renderer.
        let view = UITextView(usingTextLayoutManager: true)
        view.isEditable = false; view.isSelectable = true; view.isScrollEnabled = false
        view.backgroundColor = .clear; view.dataDetectorTypes = []
        view.textContainer.lineFragmentPadding = 0
        #if SEIUN_MAC_BUILD
        if action != nil {
            let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(SubtitleRubyCoordinator.clicked))
            tap.delegate = context.coordinator
            tap.cancelsTouchesInView = false
            view.addGestureRecognizer(tap)
            view.addGestureRecognizer(UIHoverGestureRecognizer(target: context.coordinator,
                action: #selector(SubtitleRubyCoordinator.hovered)))
        }
        #endif
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        var changed = context.coordinator.source != source
        #if SEIUN_MAC_BUILD
        changed = changed || context.coordinator.action?.highlights != action?.highlights
        let tableChanged = context.coordinator.action?.tableRange != action?.tableRange
        if changed || tableChanged { context.coordinator.resetHover(in: view) }
        context.coordinator.action = action
        #endif
        if changed {
            context.coordinator.source = source
            view.attributedText = source.attributedString()
            #if SEIUN_MAC_BUILD
            for range in action?.highlights ?? [] {
                view.textStorage.addAttribute(.backgroundColor, value: UIColor.systemYellow.withAlphaComponent(0.26), range: range)
            }
            #endif
        }
        #if SEIUN_MAC_BUILD
        if changed || tableChanged { context.coordinator.preview(action?.tableRange, in: view) }
        #endif
        view.textContainerInset = UIEdgeInsets(top: source.rubyInset, left: 0, bottom: 2, right: 0)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: UITextView, context: Context) -> CGSize? {
        let width = max(1, proposal.width ?? 544)
        return CGSize(width: width, height: ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height))
    }
}
