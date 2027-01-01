// SPDX-License-Identifier: GPL-3.0-or-later

#if SEIUN_MAC_BUILD
import SwiftUI
import ViewerCore

/// Only the window height and the reader's preference determine the split.
/// Clamping for a small window must not change the saved position on a larger display.
nonisolated struct StudySplitLayout {
    static let defaultFraction = 0.64
    let divider: CGFloat
    let available: CGFloat
    let lesson: CGFloat
    private let limits: ClosedRange<CGFloat>

    init(height: CGFloat, fraction: Double) {
        let height = max(0, height)
        divider = min(24, height / 5)
        available = height - divider
        let ratio = fraction.isFinite && fraction > 0 && fraction < 1 ? fraction : Self.defaultFraction
        let minimum = min(100, available / 4)
        limits = minimum...(available - minimum)
        lesson = min(limits.upperBound, max(limits.lowerBound, available * ratio))
    }

    func moved(by delta: CGFloat) -> CGFloat {
        return min(limits.upperBound, max(limits.lowerBound, lesson + delta))
    }
}

/// Keep gesture state outside the lesson's cue-specific scroll view. Both scroll
/// views can then change content while the reader is dragging the divider.
struct StudyLessonSplit<Lesson: View, History: View>: View {
    @ViewBuilder let lesson: () -> Lesson
    @ViewBuilder let history: () -> History
    @AppStorage("videoStudyWindowLessonFraction") private var fraction = StudySplitLayout.defaultFraction
    @GestureState private var drag: CGFloat?
    @State private var hovering = false
    @Namespace private var splitSpace

    var body: some View {
        GeometryReader { area in
            let layout = StudySplitLayout(height: area.size.height, fraction: fraction)
            let top = layout.moved(by: drag ?? 0)
            VStack(spacing: 0) {
                lesson().frame(height: top)
                divider(layout)
                history().frame(height: layout.available - top)
            }
            .coordinateSpace(name: splitSpace)
        }
    }

    private func resize(_ layout: StudySplitLayout, by delta: CGFloat) {
        guard layout.available > 0 else { return }
        fraction = layout.moved(by: delta) / layout.available
    }

    private func divider(_ layout: StudySplitLayout) -> some View {
        let active = hovering || drag != nil
        return ZStack {
            Rectangle()
                .fill(active ? Color.seiunAccent : Color.secondary.opacity(0.4))
                .frame(height: active ? 2 : 1)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(active ? Color.seiunAccent : Color.secondary)
                .frame(width: 44, height: 20)
                .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
        }
        .frame(maxWidth: .infinity)
        .frame(height: layout.divider)
        .clipped()
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        // Measure in the stationary parent, including when the card is scaled.
        // Persist once on release rather than writing preferences on every pixel.
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(splitSpace))
            .updating($drag) { value, state, _ in state = value.translation.height }
            .onEnded { resize(layout, by: $0.translation.height) })
        .onTapGesture(count: 2) { fraction = StudySplitLayout.defaultFraction }
        .help("Drag to resize the lesson and previous translations. Double-click to reset.")
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("study-window-divider")
        .accessibilityLabel("Lesson height")
        .accessibilityValue(Text(Double(layout.lesson / max(1, layout.available)), format: .percent.precision(.fractionLength(0))))
        .accessibilityAdjustableAction { direction in
            resize(layout, by: layout.available * (direction == .increment ? 0.05 : -0.05))
        }
        .accessibilityAction(named: "Reset split") { fraction = StudySplitLayout.defaultFraction }
    }
}

/// Keep the same controls and persisted preferences available before the first cue.
@MainActor struct StudyWindowReadingOptions: DynamicProperty {
    @AppStorage("videoStudyWindowTextPercent") var windowTextPercent = 0
    @AppStorage("videoStudyWindowSidebarTranslations") var showSidebarTranslations = false
    @AppStorage("videoStudyWindowPreviousTranslations") var showPreviousTranslations = false

    var menu: some View {
        Menu {
            Picker("Text size", selection: $windowTextPercent) {
                Text("Match translation popup").tag(0)
                ForEach([100, 125, 150, 175, 200, 250, 300], id: \.self) { percent in
                    Text(verbatim: "\(percent)%").tag(percent)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("study-window-text-size")
            Divider()
            Toggle("Translations in recent subtitles", isOn: $showSidebarTranslations)
                .accessibilityIdentifier("study-window-sidebar-translations")
            Toggle("Previous translations below lesson", isOn: $showPreviousTranslations)
                .accessibilityIdentifier("study-window-previous-translations")
        } label: {
            Image(systemName: "textformat.size").videoTouchTarget()
        }
        .fixedSize()
        .layoutPriority(1)
        .menuActionDismissBehavior(.disabled)
        .accessibilityLabel("Reading options")
        .accessibilityIdentifier("study-window-reading-options")
        .help("Text size and translation history")
    }
}

/// Reuse the study parser's first prose block for both history views. Keep
/// tables and grammar notes in the full lesson. Keys follow the saved text,
/// so edits and newly generated translations are immediately reflected.
@MainActor final class StudyWindowPreviews {
    struct Row: Identifiable {
        let index: Int
        let line: VideoTranslationPage.Line
        let text: String
        var id: String { line.id }
    }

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
            let text = String(parsed[range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return nil
    }

    /// Keep the nearest translation at the top. A lingering sign can remain
    /// visible after newer dialogue has finished, so exclude by cue identity.
    func previous(in page: VideoTranslationPage, selection: Int?, saved: [String: String]) -> [Row] {
        let visible = selection.map { [page.currentLine(at: $0)] } ?? page.opened
        let excluded = Set(visible.map(\.id))
        var rows: [Row] = []
        for i in page.recent.indices.prefix(selection ?? page.recent.count).reversed() {
            let line = page.recent[i]
            guard !excluded.contains(line.id), let text = self.text(for: line, saved: saved) else { continue }
            rows.append(Row(index: i, line: line, text: text))
            if rows.count == 6 { break }
        }
        return rows
    }
}

/// Publish only changes that affect the study panel. A jump can cross a
/// whole sentence while the same long sign stays visible on both sides.
struct StudyWindowFrame {
    private(set) var time = 0.0
    private(set) var delay = 0.0
    private(set) var cues: [SubtitleCue] = []
    private(set) var started = 0
    private(set) var fingerprint: String?

    func updated(track: SubtitleTrack?, time: Double, delay: Double, cues: [SubtitleCue]) -> Self? {
        let started = track?.startedCueCount(at: time, delay: delay) ?? 0
        guard self.started != started || self.delay != delay || self.cues != cues ||
              fingerprint != track?.fingerprint else { return nil }
        return Self(time: time, delay: delay, cues: cues, started: started, fingerprint: track?.fingerprint)
    }
}

extension VideoPlaybackController {
    func liveTranslationPage(movieID: String) -> VideoTranslationPage? {
        guard let track, let subtitleTranslations else { return nil }
        let frame = studyFrame
        return VideoTranslationPage(movieID: movieID, track: track, visible: frame.cues,
                                    translations: subtitleTranslations, pausedAt: frame.time, delay: frame.delay)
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

/// A chosen row belongs to its fixed history snapshot. A decoder replacement
/// temporarily unloads the track, but must not move the reader to a newer line.
struct StudyWindowPin {
    let page: VideoTranslationPage
    private let index: Int

    init?(page: VideoTranslationPage, index: Int) {
        guard (0...page.openingIndex).contains(index) else { return nil }
        self.page = page
        self.index = index
    }

    func keep(movieID: String?, fingerprint: String?, isOpening: Bool) -> Bool {
        guard movieID == page.movieID else { return false }
        return fingerprint == page.fingerprint || (fingerprint == nil && isOpening)
    }

    func selection(on displayed: VideoTranslationPage) -> Int? {
        displayed.id == page.id ? index : nil
    }
}

/// The Mac window hosts the same study panel as the paused player. Only the main
/// window owns the video surface, subtitle loader and playback clock.
struct VideoTranslationWindow: View {
    nonisolated enum Destination: String, Codable, Hashable { case live }

    let playback: VideoPlaybackController
    let library: VideoLibraryStore
    let config: UserConfig
    @State private var showingSaved = false
    @State private var pinned: StudyWindowPin?

    private var keepPin: Bool {
        pinned?.keep(movieID: playback.movie?.id, fingerprint: playback.track?.fingerprint,
                     isOpening: playback.isOpening) ?? true
    }

    var body: some View {
        ZStack {
            if let movie = playback.movie, let track = playback.track {
                StudyWindowContent(playback: playback, library: library, movie: movie, track: track, config: config,
                                   pinned: $pinned)
                    .modifier(StudyWordReviewPresenter(playback: playback, marks: library.studyMarks, blocked: showingSaved))
                    .id(track.fingerprint)
                    .id(playback.playbackSessionID)
            } else if playback.movie != nil {
                ContentUnavailableView("No subtitles", systemImage: "captions.bubble",
                    description: Text("Add Japanese subtitles in the video’s Subtitle Settings."))
            } else {
                ContentUnavailableView("Waiting for a video", systemImage: "play.rectangle",
                    description: Text("Open a video in Seiun to follow its translations here."))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            if playback.movie == nil || playback.track == nil || playback.subtitleTranslations == nil {
                StudySavedButton(marks: library.studyMarks, presented: $showingSaved)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 18)
            }
            if playback.movie != nil && playback.isBackgroundSuspended {
                Label("Show the movie window to play. For full screen, move Live Translation to the other display first.",
                      systemImage: "rectangle.on.rectangle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.bar)
                    .accessibilityIdentifier("study-window-movie-hidden")
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(Color.seiunAccent)
        .environment(\.studySavedSheet, $showingSaved)
        .overlay(alignment: .bottom) { StudyMarkNotice(marks: library.studyMarks) }
        .sheet(isPresented: $showingSaved) {
            SavedStudyView(library: library, playback: playback, config: config)
        }
        .onAppear { playback.translationWindowOpen = true }
        .onChange(of: keepPin) { _, keep in
            if !keep { pinned = nil }
        }
        .onDisappear {
            pinned = nil
            playback.translationWindowOpen = false
        }
    }
}

private struct StudyWindowContent: View {
    let playback: VideoPlaybackController
    let library: VideoLibraryStore
    let movie: LocalMovie
    let track: SubtitleTrack
    let config: UserConfig
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.studySavedSheet) private var saved
    @Environment(\.studyWordReview) private var review
    @Binding var pinned: StudyWindowPin?
    // Only an explicit selection outlives this session. The grammar sheet
    // freezes its own page until dismissal and never changes the chosen row.
    @State private var lessonPage: VideoTranslationPage?
    var readingOptions = StudyWindowReadingOptions()
    @AppStorage(VideoDefaults.doubleTapSeekKey) private var seekSeconds = 5

    var body: some View {
        if let error = playback.subtitleTranslationError {
            ContentUnavailableView("Couldn’t load translations", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
                .onAppear { lessonPage = nil }
        } else if let translations = playback.subtitleTranslations {
            panel(translations)
        } else {
            ProgressView("Loading translations…").onAppear { lessonPage = nil }
        }
    }

    @ViewBuilder private func panel(_ translations: [String: String]) -> some View {
        // Check identity on this render too, before the window's onChange runs.
        let chosen = pinned.flatMap { $0.keep(movieID: movie.id, fingerprint: track.fingerprint, isOpening: false) ? $0.page : nil }
        if let page = (chosen ?? lessonPage)?.refreshing(translations: translations, delay: playback.delay)
            ?? playback.liveTranslationPage(movieID: movie.id) {
            VideoTranslationPanel(page: page, playback: playback, library: library, movie: movie,
                captionFrame: .zero,
                close: { dismissWindow(value: VideoTranslationWindow.Destination.live) },
                play: { cue in
                    guard playback.canReplayStudySubtitle, playback.movie?.id == movie.id,
                          playback.track?.fingerprint == page.fingerprint,
                          cue.studyReplayTime(delay: playback.delay, duration: playback.duration) != nil else { return }
                    pinned = nil
                    playback.recordVideoEvent(.translationReplay, cue: cue)
                    playback.playSubtitle(cue)
                },
                pin: $pinned, holdLesson: { lessonPage = $0 }, config: config)
        } else {
            ContentUnavailableView {
                Label("Waiting for subtitles", systemImage: "captions.bubble")
            } description: {
                if let first = track.cues.first {
                    Text("First subtitle at \(TimeLabel.format(max(0, first.start + playback.delay)))")
                }
            } actions: {
                Button(action: playback.toggle) {
                    Label(playback.intendsToPlay ? "Pause" : "Play",
                          systemImage: playback.intendsToPlay ? "pause.fill" : "play.fill")
                }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(saved.wrappedValue || review?.isPresenting == true || !playback.allowsTranslationWindowControls)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                HStack {
                    StudySavedButton(marks: library.studyMarks, presented: saved)
                    readingOptions.menu
                }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 18).padding(.vertical, 4)
            }
            .background {
                VideoPlayerKeyCommands(enabled: !saved.wrappedValue && review?.isPresenting != true && playback.allowsTranslationWindowControls, seek: { direction in
                    playback.seek(playback.time + Double(direction * min(60, max(1, seekSeconds))))
                }, previousSubtitle: playback.playPreviousSubtitle)
                    .frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}
#endif
