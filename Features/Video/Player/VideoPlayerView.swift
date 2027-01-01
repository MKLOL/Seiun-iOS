//
//  VideoPlayerView.swift
//  Hoshi Reader
//
//  Brought over from Hoshi Video's player, with the reader's own dictionary popup.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import Textual
import UniformTypeIdentifiers
import ViewerCore

private enum VideoPlayerOptions: String, Identifiable {
    case picture = "Picture & Zoom", subtitles = "Subtitle Settings"
    var id: String { rawValue }
}

private enum VideoStudySheet: String, Identifiable {
    case history, statistics, prepare, frame, saved
    var id: String { rawValue }
}

/// The dictionary, translation and subtitle list share the same resume behavior.
@MainActor struct VideoPopupResume {
    private let session: UUID
    private let surface: UUID
    private let pauseRevision: Int

    init?(pausing playback: VideoPlaybackController, source: String = "study") {
        // Capture intent before pausing, even when the decoder is still opening.
        let wasPlaying = playback.intendsToPlay
        playback.pauseForStudy(source: source)
        guard wasPlaying else { return nil }
        session = playback.playbackSessionID
        surface = playback.videoSurfaceID
        pauseRevision = playback.pauseRevision
    }

    func resume(_ playback: VideoPlaybackController) {
        // A different player may have acquired audio while AnkiMobile was open.
        guard session == playback.playbackSessionID, surface == playback.videoSurfaceID,
              pauseRevision == playback.pauseRevision, playback.canResumeFromPopup, !playback.intendsToPlay else { return }
        playback.play()
    }
}

struct VideoPlayerView: View {
    let movie: LocalMovie
    let library: VideoLibraryStore
    let playback: VideoPlaybackController
    @Environment(UserConfig.self) private var config
    @Environment(\.closeVideoPlayer) private var closePlayer
    @Environment(\.scenePhase) private var scenePhase
    #if SEIUN_MAC_BUILD
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    #endif
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var heightClass
    @State private var lookup: PodcastTranscriptLookup
    @State private var lookupTask: Task<Void, Never>?
    /// The cue whose word is being looked up. Set at the tap, before the dictionary answers.
    @State private var selectedCueID: String?
    @State private var lookupID = UUID()
    @State private var popupResume: VideoPopupResume?
    @State private var importingSubtitle = false
    @State private var pendingSubtitleImport = false
    @State private var showingOptions: VideoPlayerOptions?
    @State private var showingTranscript = false
    @State private var studySheet: VideoStudySheet?
    #if SEIUN_MAC_BUILD
    private var canOpenTranslationWindow: Bool {
        ProcessInfo.processInfo.isiOSAppOnMac && supportsMultipleWindows
    }
    #endif
    @State private var translatedLines: [String: String] = [:]
    @State private var loadedTranslationTrack: String?
    @State private var translationError: String?
    @State private var translationPage: VideoTranslationPage?
    @State private var controlsVisible = true
    @State private var scrubbing = false
    @State private var subtitleHeight: CGFloat = 90
    @State private var seekFeedback: Int?
    @State private var seekFeedbackID = UUID()
    @State private var playbackStateVisible = true
    /// Frames, within the subtitle panel, of the text boxes on screen.
    @State private var subtitleHitRegions: [CGRect] = []
    @State private var captionFrame = CGRect.zero
    @State private var previousTranslationOffset: CGFloat?
    @AppStorage(VideoDefaults.doubleTapSeekKey) private var doubleTapSeekSeconds = 5
    @AppStorage(VideoDefaults.detectBarsKey) private var detectBarsAutomatically = true

    nonisolated private static let coordinateSpace = "player"

    init(movie: LocalMovie, library: VideoLibraryStore = .shared, playback: VideoPlaybackController = .shared,
         lookup: PodcastTranscriptLookup = PodcastTranscriptLookup()) {
        self.movie = movie; self.library = library; self.playback = playback
        _lookup = State(initialValue: lookup)
    }

    private var lookupActive: Bool { selectedCueID != nil }

    var body: some View {
        player
            .onChange(of: library.movies.first(where: { $0.id == movie.id })?.subtitleFile) { _, _ in
                if playback.movie?.id == movie.id { playback.reloadSubtitles() }
            }
            .task(id: translationKey) {
                guard studySheet != .prepare else { return }
                await loadTranslations()
            }
            .background {
                MediaStudyInputMonitor { playback.recordVideoInput($0) }.frame(width: 0, height: 0)
            }
            .sheet(item: $studySheet, onDismiss: resumeFromPopup) { sheet in
                switch sheet {
                case .history:
                    VideoTranslationHistory(library: library, movie: movie) { row in
                        // List prefetching isn't a reading action. Count a chosen translation
                        // by its cue ID, even when multiple lines share the same timestamp.
                        if let track = playback.track, track.fingerprint == row.subtitleHash,
                           let cue = track.cues.first(where: { $0.id == row.cueID }) {
                            playback.recordVideoEvent(.translationView, cue: cue, source: "archive")
                            playback.recordVideoEvent(.subtitleJump, cue: cue, source: "archive")
                        }
                        playback.seek(row.start + playback.delay + 0.02)
                    }
                case .statistics: VideoStudyView(playback: playback, library: library)
                case .saved: SavedStudyView(library: library, playback: playback, config: config)
                case .frame: VideoFrameTranslation(playback: playback)
                case .prepare:
                    if let track = playback.track {
                        VideoPrepareTranslations(library: library, movie: movie, track: track, playback: playback)
                    } else {
                        ContentUnavailableView("No subtitles", systemImage: "captions.bubble")
                            .seiunScreen()
                    }
                }
            }
            // The modal backdrop consumes taps. Keep UIKit's underlying video and web
            // views attached and interactive across dismissal, including full screen.
            .accessibilityHidden(translationPage != nil)
            .overlay {
                if let page = translationPage {
                    VideoTranslationPanel(page: page, playback: playback, library: library, movie: movie,
                        captionFrame: captionFrame,
                        close: { finishTranslation(page) },
                        play: { finishTranslation(page, replay: $0) }, config: config)
                        #if !SEIUN_MAC_BUILD
                        .modifier(VideoStudyActions(playback: playback, library: library, config: config))
                        #endif
                        .id(page.id)
                        .transaction { $0.disablesAnimations = true }
                        .transition(.identity)
                }
            }
            // Keep the picture, progress line, dictionary and translation panel
            // in one coordinate space when iPad keyboard focus changes. Applying
            // this inside an overlay leaves its siblings sized to the keyboard.
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .onChange(of: playback.track?.fingerprint) { _, track in
                if let page = translationPage, page.fingerprint != track {
                    popupResume = nil
                    translationPage = nil
                }
            }
            .onChange(of: studySheet) { previous, current in
                if let previous { playback.recordVideoEvent(.panel, source: previous.rawValue, value: 0) }
                if let current { playback.recordVideoEvent(.panel, source: current.rawValue, value: 1) }
            }
            .onChange(of: showingTranscript) { _, visible in
                playback.recordVideoEvent(.subtitleList, source: visible ? "open" : "close")
            }
            #if SEIUN_MAC_BUILD
            .onChange(of: canOpenTranslationWindow && keyboardControlsEnabled && !lookupActive, initial: true) { _, enabled in
                if canOpenTranslationWindow { playback.translationWindowCommandsEnabled = enabled }
            }
            #endif
    }

    private var player: some View {
        VStack(spacing: 0) {
            if controlsVisible { header }
            GeometryReader { geometry in
                // The whole frame is drawn so that only the chosen picture region is visible; bars
                // encoded into the video fall outside the clipped container. Text overlays follow
                // the visible picture horizontally and never participate in its sizing.
                let space = VideoCaptionSpace(in: geometry, expanded: !controlsVisible)
                let fit = PictureLayout.fit(frame: playback.videoSize, crop: playback.crop,
                                            zoom: playback.zoom, in: geometry.size)
                let layout = space.place(fit, reserveCaptionSpace: playback.track != nil)
                let fitted = layout.visible.size
                // Use the whole lower letterbox, including the side margins of narrow footage.
                let hasTranslation = !playback.displayedCues.isEmpty && loadedTranslationTrack == playback.track?.fingerprint
                #if SEIUN_MAC_BUILD
                let canBrowse = hasTranslation && !playback.translationWindowOpen
                #else
                let canBrowse = hasTranslation
                #endif
                let subtitleBounds = layout.subtitleBounds(in: geometry.size, includeBottomMargin: true,
                    minimumWidth: geometry.size.width)
                let requested = space.inset(playback.subtitleInset, adjusted: playback.subtitleInsetAdjusted)
                let inset = min(requested, max(0, subtitleBounds.height - 160))
                ZStack(alignment: .topTrailing) {
                    Color.black
                    PictureViewport(layout: layout) {
                        if playback.movie == nil || playback.movie?.id == movie.id {
                            VideoSurface(playback: playback, surfaceID: playback.videoSurfaceID, movieID: movie.id)
                                .id(playback.videoSurfaceID)
                                .accessibilityIdentifier("video-surface")
                                .accessibilityValue(Text(verbatim: playback.hasVideo ? "Video rendered, picture \(Int(fitted.width.rounded()))x\(Int(fitted.height.rounded()))\(playback.videoTestStatus)" : "Waiting for video"))
                        }
                    }
                    .allowsHitTesting(false)
                    if lookupActive {
                        // Background taps dismiss the lookup, while subtitles and transport remain
                        // interactive above and outside this picture-only target.
                        Color.clear.contentShape(Rectangle())
                            .accessibilityIdentifier("video-dismiss-popup").accessibilityLabel("Close dictionary")
                            .onTapGesture { closeDictionary() }
                    } else {
                        // A tap on the picture pauses or resumes. Subtitles, the popup, and the
                        // controls sit above this layer and keep their own taps.
                        Color.clear.contentShape(Rectangle())
                            .accessibilityIdentifier("video-tap-toggle")
                            .accessibilityLabel(playback.intendsToPlay ? "Pause video" : "Play video")
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAction {
                                playback.recordVideoEvent(.gesture, source: "accessibilityToggle")
                                playback.toggle()
                            }
                            .gesture(pictureTapGesture(halfWidth: geometry.size.width / 2))
                    }
                    if let offset = seekFeedback {
                        Label("\(abs(offset)) seconds", systemImage: offset < 0 ? "backward.fill" : "forward.fill")
                            .font(.headline).padding(18)
                            .background(.black.opacity(0.7), in: Capsule())
                            .position(x: geometry.size.width * (offset < 0 ? 0.25 : 0.75), y: geometry.size.height * 0.4)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    Color.clear
                        .frame(width: subtitleBounds.width, height: subtitleBounds.height)
                        .allowsHitTesting(false)
                        // Subtitles can use the lower letterbox without resizing the video.
                        .overlay(alignment: .bottom) {
                            captionViewport(bounds: subtitleBounds, inset: inset, halfWidth: geometry.size.width / 2,
                                            canBrowse: canBrowse)
                                .padding(.bottom, inset)
                        }
                        .position(x: subtitleBounds.midX, y: subtitleBounds.midY)
                    if playback.isOpening { ProgressView("Opening video…").frame(maxWidth: .infinity, maxHeight: .infinity) }
                    // Keep the 44pt target just inside the safe corner in full screen.
                    expandButton
                        .padding(.top, controlsVisible ? 12 : VideoPlayerChrome.expandedControlTop)
                        .padding(.trailing, 12)
                    if let notice = playback.pictureNotice {
                        autoCropNotice(notice)
                            .padding(.top, 12)
                            .padding(.leading, sizeClass == .compact ? 12 : 64)
                            .padding(.trailing, 64)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if keyboardControlsEnabled, !lookupActive,
                       scenePhase == .active, playback.movie?.id == movie.id {
                        // This overlay owns only its button. Leave the entire caption
                        // and its translation target tappable even in narrow windows.
                        let below = max(0, geometry.size.height - subtitleBounds.maxY) + inset
                        // Only a single music marker can occur during the opening.
                        // Keep its space reserved through empty cues, play/pause and
                        // WebKit remeasurement so the button never jumps under a tap.
                        let markerHeight = max(76, ceil(CGFloat(playback.fontSize) * 2 + 14))
                        let clearance = below >= 76 ? 16 : below + markerHeight + 12
                        if geometry.size.height >= clearance + 104 {
                            VideoIntroButton(playback: playback, clearance: clearance)
                        }
                    }
                }
                .overlay(alignment: .topLeading) {
                    if playbackStateVisible {
                        // This shows the current state, rather than the transport button's action.
                        // Briefly confirm each change, including while expanded; let taps pass through.
                        Image(systemName: playback.isPlaying ? "play.fill" : "pause.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.7))
                            .frame(width: 28, height: 28)
                            .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                            .accessibilityLabel("Playback state")
                            .accessibilityValue(playback.isPlaying ? "Playing" : "Paused")
                            .accessibilityIdentifier("video-playback-state")
                            .transition(.opacity)
                            .padding(12)
                            .allowsHitTesting(false)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black).clipped()
            if controlsVisible { transport }
        }
        // Everything around the picture, including the safe areas, is black: on OLED a lit grey
        // strip under the video costs power and shows as a bar.
        .background(Color.black).preferredColorScheme(.dark)
        .background { playerKeys }
        .overlay(alignment: .bottom) {
            if !controlsVisible {
                GeometryReader { geometry in
                    VideoBottomProgressBar(playback: playback)
                        .padding(.horizontal, VideoProgressLayout.sideInset(in: geometry))
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                .ignoresSafeArea(.all, edges: .bottom)
                .allowsHitTesting(false)
            }
        }
        .statusBarHidden(!controlsVisible)
        // A phone on its side has no room for the picture between the title and the transport.
        // The picture takes the screen; the corner button brings the controls back.
        .onChange(of: heightClass, initial: true) { _, height in controlsVisible = height != .compact }
        .onChange(of: controlsVisible) { _, _ in
            if lookupActive { discardDictionarySelection() }
        }
        .onChange(of: selectedCueID) { _, _ in playback.cancelPendingAnkiSwitch() }
        .onChange(of: playback.displayedCues) { _, cues in
            // The last decoder tick can still change cues while a pause settles.
            if let selectedCueID, !cues.contains(where: { $0.id == selectedCueID }) {
                discardDictionarySelection()
            }
        }
        .onChange(of: showingOptions) { previous, options in
            if let panel = options ?? previous {
                playback.recordVideoEvent(.panel, source: panel == .picture ? "picture" : "subtitles",
                                          value: options == nil ? 0 : 1)
            }
            // Zoom, text size and timing adjustments can all move the selected word.
            if options != nil && lookupActive { discardDictionarySelection() }
        }
        .videoPlayerSession(id: movie.id, currentID: { playback.movie?.id },
                            open: {
                                // LongFormAudioCoordinator pauses any active podcast or audiobook when video opens.
                                playback.open(movie, store: library)
                            },
                            close: { playback.close() })
        .task(id: playback.isPlaying) {
            // A new state cancels the previous delay. Clock ticks do not restart this task.
            withAnimation(nil) { playbackStateVisible = true }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) { playbackStateVisible = false }
        }
        .task(id: seekFeedbackID) {
            guard seekFeedback != nil else { return }
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            seekFeedback = nil
        }
        .coordinateSpace(name: Self.coordinateSpace)
        .onChange(of: BugReportPresenter.shared.presented) { _, reporting in
            if reporting && playback.intendsToPlay { playback.pauseForStudy() }
        }
        .overlay {
            GeometryReader { geometry in
                let source = selectedMiningContext
                ZStack {
                    NativeDictionaryPopupStack(userConfig: config, popups: $lookup.popups,
                        screenSize: geometry.size, documentTitle: source?.sourceTitle(movie.title) ?? movie.title,
                        sentenceAudio: source?.sentenceAudio(root: library.root),
                        bottomInset: captionFrame.isEmpty ? 0 : max(0, geometry.size.height - captionFrame.minY),
                        onTextSelected: { selection in
                            source?.record(.dictionaryTap, source: "definition")
                            return await lookup.show(selection, config: config)
                        },
                        onDismiss: closeDictionary, onCloseChildren: lookup.closeChildren)
                        .environment(\.videoMiningContext, source)
                }
                .onChange(of: geometry.size) { oldSize, newSize in
                    if oldSize != .zero && oldSize != newSize && lookupActive {
                        discardDictionarySelection()
                    }
                }
            }
        }
        // The player waits for a card that is being made. The dictionary itself still scrolls.
        .consumesOutsideLookupTouches(isActive: CardInProgress.shared.holdsLookup, dismiss: {})
        .onChange(of: scenePhase, initial: true) { _, phase in
            playback.setVideoStudyActive(phase == .active)
            // The controller distinguishes a paused Anki handoff from an ordinary suspension.
            if phase == .active { playback.restoreAfterBackground() }
            else if phase == .background { playback.suspendForBackground(); Diagnostics.flush() }
        }
        .onDisappear { lookupTask?.cancel(); lookup.dismiss() }
        .sheet(item: $showingOptions, onDismiss: {
            if pendingSubtitleImport {
                pendingSubtitleImport = false
                importingSubtitle = true
            }
        }) { options($0) }
        .sheet(isPresented: $showingTranscript, onDismiss: resumeFromPopup) { transcript }
        .fileImporter(isPresented: $importingSubtitle, allowedContentTypes: [.data, .plainText], allowsMultipleSelection: false) { result in
            Task {
                do { if let url = try result.get().first { try await library.attachSubtitle(url, to: movie.id) } }
                catch { playback.error = error.localizedDescription }
            }
        }
        .alert("Playback", isPresented: Binding(get: { playback.error != nil }, set: { if !$0 { playback.error = nil } })) {
            Button("OK") { playback.error = nil }
        } message: { Text(playback.error ?? "") }
    }

    private var keyboardControlsEnabled: Bool {
        Self.allowsPlayerCommands(
            scrubbing: scrubbing, pendingSubtitleImport: pendingSubtitleImport, importingSubtitle: importingSubtitle,
            panelPresented: BugReportPresenter.shared.presented || CardInProgress.shared.holdsLookup ||
                playback.error != nil || showingOptions != nil || showingTranscript || studySheet != nil || translationPage != nil
        )
    }

    // The slider owns the pending seek until release. The subtitle picker also owns input
    // between dismissing its options sheet and the file importer becoming visible.
    static func allowsPlayerCommands(scrubbing: Bool, pendingSubtitleImport: Bool, importingSubtitle: Bool,
                                     panelPresented: Bool) -> Bool {
        !scrubbing && !pendingSubtitleImport && !importingSubtitle && !panelPresented
    }

    // MARK: Translations

    private var translationKey: VideoTranslationKey {
        var key = VideoTranslationKey(track: playback.track?.fingerprint,
                                      revision: studySheet == .prepare ? -1 : library.translationRevision)
        #if SEIUN_MAC_BUILD
        key.session = playback.playbackSessionID
        #endif
        return key
    }

    private func loadTranslations() async {
        loadedTranslationTrack = nil
        translatedLines = [:]
        translationError = nil
        guard let track = playback.track, playback.movie?.id == movie.id else { return }
        do {
            let lines = try await library.displayTranslations(for: movie, track: track)
            guard !Task.isCancelled, playback.track?.fingerprint == track.fingerprint else { return }
            translatedLines = lines
            loadedTranslationTrack = track.fingerprint
        } catch {
            if !Task.isCancelled { translationError = error.localizedDescription }
        }
        guard !Task.isCancelled, playback.movie?.id == movie.id, playback.track?.fingerprint == track.fingerprint else { return }
        #if SEIUN_MAC_BUILD
        playback.subtitleTranslations = translationError == nil ? translatedLines : nil
        playback.subtitleTranslationError = translationError
        #endif
        if translationError == nil {
            library.studyMarks.fillTranslations(movieID: movie.id, fingerprint: track.fingerprint, lines: translatedLines)
        }
    }

    #if SEIUN_MAC_BUILD
    private func showLiveTranslation() {
        guard canOpenTranslationWindow, playback.movie?.id == movie.id else { return }
        openWindow(value: VideoTranslationWindow.Destination.live)
    }
    #endif

    private func openTranslation(source: String, buttonOffset: CGFloat? = nil) {
        // Snapshot before pausing. The decoder may finish a frame on the cue boundary.
        guard keyboardControlsEnabled, playback.movie?.id == movie.id, let track = playback.track,
              track.fingerprint == loadedTranslationTrack else { return }
        let active = playback.displayedCues
        let visible = active.isEmpty
            ? track.active(at: playback.time, delay: playback.delay, keepLast: true,
                           limit: VideoPlaybackController.maximumDisplayedCues)
            : active
        guard let page = VideoTranslationPage(movieID: movie.id, track: track, visible: visible,
                                              translations: translatedLines, pausedAt: playback.time,
                                              delay: playback.delay, buttonOffset: buttonOffset) else { return }
        pauseForPanel()
        translationPage = page
        playback.recordVideoEvent(.translationOpen, cue: page.opened.last?.cue, source: source, value: Double(page.opened.count))
        for line in page.opened where line.markdown != nil {
            playback.recordVideoEvent(.translationView, cue: line.cue, source: "opening")
        }
    }

    private func finishTranslation(_ page: VideoTranslationPage, replay cue: SubtitleCue? = nil) {
        guard translationPage?.id == page.id else { return }
        translationPage = nil
        guard playback.movie?.id == page.movieID, playback.track?.fingerprint == page.fingerprint,
              scenePhase == .active, playback.error == nil else { popupResume = nil; return }
        playback.recordVideoEvent(.popupDismiss, source: "translation")
        if let cue {
            popupResume = nil
            playback.recordVideoEvent(.translationReplay, cue: cue)
            playback.playSubtitle(cue)
        } else {
            resumeFromPopup()
        }
    }

    private func translationButton(offset: CGFloat) -> some View {
        let saved = playback.displayedCues.contains { translatedLines[$0.id] != nil }
        return Button { openTranslation(source: "button", buttonOffset: offset) } label: {
            Image(systemName: "character.bubble").font(.title3)
                .frame(width: VideoCaptionLayout.buttonSize, height: VideoCaptionLayout.buttonSize)
                .videoOverlayControl()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(saved ? "Show translation" : "Translate subtitle")
        .accessibilityIdentifier(saved ? "video-translation" : "video-translate-unsaved")
    }

    // MARK: Lookup

    private var selectedMiningContext: VideoMiningContext? {
        guard let selectedCueID, let cue = playback.displayedCues.first(where: { $0.id == selectedCueID }) else { return nil }
        let request = lookupID
        return VideoMiningContext(cue: cue, playback: playback, translation: translatedLines[cue.id]) {
            lookupID == request && self.selectedCueID == cue.id
        }
    }

    private func lookUp(_ selected: SubtitleWordSelection, in cue: SubtitleCue) {
        guard !CardInProgress.shared.holdsLookup, playback.displayedCues.contains(where: { $0.id == cue.id }) else { return }
        // Record the actual tap before asynchronous lookup. A rapid second tap may
        // cancel this lookup but should never erase the original interaction.
        playback.recordVideoEvent(.wordTap, cue: cue, source: "subtitle", value: Double(selected.tap.offset))
        // Pause before dispatching the lookup task so the clock cannot advance to another
        // cue while waiting for it to start. Switching words keeps the original intent.
        if !lookupActive { popupResume = VideoPopupResume(pausing: playback) }
        lookupID = UUID()
        Diagnostics.record("study.lookup_pressed", ["movie": .id(movie.id)])
        selectedCueID = cue.id
        let anchor = VideoCaptionLayout.lookupAnchor(word: selected.rect, line: selected.line, viewport: captionFrame)
        let selection = SelectionData(text: selected.tap.query, sentence: Furigana.stripInlineReadings(cue.text),
                                      rect: anchor, precedingText: selected.tap.precedingText)
        lookupTask?.cancel()
        lookupTask = Task {
            guard !Task.isCancelled, selectedCueID == cue.id else { return }
            let found = await lookup.select(selection, line: 0, config: config, pause: {})
            guard !Task.isCancelled, selectedCueID == cue.id else { return }
            playback.recordVideoEvent(.lookupResult, cue: cue, source: "subtitle", value: found == nil ? 0 : 1)
            let word = found == nil ? nil : lookup.popups.first?.lookupResults.first.map(JapaneseTap.matched)
            _ = await selected.highlight(selected.tap.endOffset(matched: word))
        }
    }

    private func closeDictionary() {
        guard !CardInProgress.shared.holdsLookup else { return }
        if lookupActive { playback.recordVideoEvent(.popupDismiss, source: "dictionary") }
        lookupTask?.cancel(); lookup.dismiss()
        selectedCueID = nil
        resumeFromPopup()
    }

    /// The word or its screen location is gone. Invalidate pending requests and keep
    /// the player paused until the viewer explicitly chooses to play again.
    private func discardDictionarySelection() {
        if lookupActive { playback.recordVideoEvent(.popupDismiss, source: "invalidated") }
        lookupTask?.cancel(); lookup.dismiss()
        selectedCueID = nil
        popupResume = nil
    }

    /// A transport action supersedes the card's resume intent even when the seek stays in
    /// the same long cue. An ordinary seek with no card leaves playback intent untouched.
    private func prepareForTransportAction() {
        if lookupActive { discardDictionarySelection() }
    }

    private func pauseForPanel(source: String = "study") {
        if lookupActive {
            // The dictionary already paused playback. Carry that pause over to the panel.
            playback.recordVideoEvent(.popupDismiss, source: "panel")
            lookupTask?.cancel(); lookup.dismiss(); selectedCueID = nil
        } else {
            popupResume = VideoPopupResume(pausing: playback, source: source)
        }
    }

    private func resumeFromPopup() {
        popupResume?.resume(playback)
        popupResume = nil
    }

    // MARK: Picture

    /// A single tap pauses or resumes; a double tap seeks by the configured interval, backward
    /// from the left half of the picture and forward from the right. Locations are read in the
    /// player space so the same gesture serves layers whose local origins differ.
    private func pictureTapGesture(halfWidth: CGFloat) -> some Gesture {
        SpatialTapGesture(count: 2, coordinateSpace: .named(Self.coordinateSpace))
            .exclusively(before: SpatialTapGesture(count: 1))
            .onEnded { gesture in
                switch gesture {
                case .first(let tap):
                    let seconds = min(60, max(1, doubleTapSeekSeconds))
                    let offset = tap.location.x < halfWidth ? -seconds : seconds
                    playback.recordVideoEvent(.gesture, source: "doubleTap", value: Double(offset))
                    playback.seek(playback.time + Double(offset))
                    seekFeedback = offset; seekFeedbackID = UUID()
                case .second:
                    playback.recordVideoEvent(.gesture, source: "pictureTap")
                    playback.toggle()
                }
            }
    }

    /// Until WebKit measures the text the whole row owns its taps. Waiting also prevents
    /// Translate from flashing at the edge of the picture before the text appears.
    private var captionsMeasured: Bool {
        !subtitleHitRegions.isEmpty && subtitleHitRegions.count == playback.displayedCues.count
            && subtitleHitRegions.allSatisfy { !$0.isEmpty }
    }

    /// The subtitle row's web view and its scroll container span the whole picture width, so a
    /// tap beside the text box would otherwise stop at them instead of reaching the picture's
    /// tap layer. This target sits over the subtitle panel with the text boxes cut out, so those
    /// keep their own taps while everything else beside them behaves like the picture.
    @ViewBuilder private func subtitleGutterTapTarget(halfWidth: CGFloat) -> some View {
        if !lookupActive && playback.track != nil && captionsMeasured {
            Color.clear
                .contentShape(PunchedRectangle(holes: subtitleHitRegions), eoFill: true)
                .gesture(pictureTapGesture(halfWidth: halfWidth))
                .accessibilityHidden(true)
        }
    }

    /// First-play detection changed the picture: say so where the viewer is looking, with the way
    /// back. Undo keeps the encoded frame as their choice, so the video is never scanned again.
    private func autoCropNotice(_ crop: PictureCrop) -> some View {
        let message = "Black bars removed on first play: picture cropped to \(Int((crop.width * 100).rounded()))% of the width, \(Int((crop.height * 100).rounded()))% of the height."
        return Group {
            if sizeClass == .compact {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "rectangle.dashed").foregroundStyle(.tint)
                        Text(message).font(.footnote).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        Button("Undo") { playback.setCrop(.full); playback.pictureNotice = nil }
                        Button("Adjust…") { playback.pictureNotice = nil; showingOptions = .picture }
                        Spacer(minLength: 0)
                        Button { playback.pictureNotice = nil } label: { Image(systemName: "xmark").frame(width: 20, height: 20) }
                            .accessibilityLabel("Dismiss")
                    }
                }
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "rectangle.dashed").foregroundStyle(.tint)
                    Text(message)
                        .font(.footnote).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    Button("Undo") { playback.setCrop(.full); playback.pictureNotice = nil }
                    Button("Adjust…") { playback.pictureNotice = nil; showingOptions = .picture }
                    Button { playback.pictureNotice = nil } label: { Image(systemName: "xmark").frame(width: 20, height: 20) }
                        .accessibilityLabel("Dismiss")
                }
            }
        }
        .buttonStyle(.bordered).controlSize(.small)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.18)))
        .frame(maxWidth: 720)
        .accessibilityElement(children: .contain).accessibilityIdentifier("video-auto-crop-notice")
        // Long enough to read; the Picture panel keeps the same information afterwards.
        .task { try? await Task.sleep(for: .seconds(20)); if !Task.isCancelled { playback.pictureNotice = nil } }
    }

    private var expandButton: some View {
        Button {
            controlsVisible.toggle()
            playback.recordVideoEvent(.gesture, source: "fullScreen", value: controlsVisible ? 0 : 1)
        } label: {
            Image(systemName: controlsVisible ? "arrow.up.left.and.arrow.down.right" : "chevron.down")
                .frame(width: VideoPlayerChrome.iconSize, height: VideoPlayerChrome.iconSize).videoOverlayControl()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(controlsVisible ? "Expand video" : "Show controls")
        .accessibilityIdentifier("video-toggle-controls")
    }

    // MARK: Chrome

    private func openStudySheet(_ sheet: VideoStudySheet) {
        guard studySheet == nil, translationPage == nil else { return }
        pauseForPanel(source: sheet == .statistics ? "statistics" : "study")
        if sheet == .history { playback.recordVideoEvent(.translationHistory, source: "archive") }
        studySheet = sheet
    }

    private var header: some View {
        HStack(spacing: sizeClass == .compact ? 6 : 18) {
            Button { closePlayer() } label: { Label("Videos", systemImage: "chevron.left").videoTouchTarget() }
                .accessibilityIdentifier("video-back")
            Text(movie.title).font(.subheadline.weight(.semibold)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Button { pauseForPanel(); showingTranscript = true } label: {
                Image(systemName: "list.bullet.rectangle").frame(width: VideoPlayerChrome.iconSize, height: VideoPlayerChrome.iconSize).videoTouchTarget()
            }
            .accessibilityLabel("Subtitle list").accessibilityIdentifier("video-subtitle-list").disabled(playback.track == nil)
            if sizeClass == .regular {
                #if SEIUN_MAC_BUILD
                if canOpenTranslationWindow {
                    Button(action: showLiveTranslation) {
                        Label("Live Translation", systemImage: "rectangle.on.rectangle")
                            .labelStyle(.titleAndIcon).font(.subheadline.weight(.medium)).fixedSize().videoTouchTarget()
                    }
                    .accessibilityIdentifier("video-live-translation")
                    .help("Open live translations in a separate window")
                }
                #endif
                Button { openStudySheet(.history) } label: {
                    Image(systemName: "clock.arrow.circlepath").videoTouchTarget()
                }
                .accessibilityLabel("Translation history").accessibilityIdentifier("player-history")
                Button { openStudySheet(.prepare) } label: {
                    Image(systemName: "sparkles").videoTouchTarget()
                }
                .accessibilityLabel("Prepare translations").accessibilityIdentifier("prepare-translations")
                .disabled(playback.track == nil)
            }
            VideoPlayerOptionsMenu(hasSubtitles: playback.track != nil,
                recentEnabled: playback.canBrowseRecentSubtitles(loadedTrack: loadedTranslationTrack),
                audio: playback.audioChoices) { action in
                    switch action {
                    case .picture: showingOptions = .picture
                    case .subtitles: showingOptions = .subtitles
                    case .audio(let index):
                        prepareForTransportAction()
                        playback.setAudioTrack(index)
                    case .recent: openTranslation(source: "menu")
                    #if SEIUN_MAC_BUILD
                    case .live: showLiveTranslation()
                    #endif
                    case .study(let sheet): openStudySheet(sheet)
                    }
                }.equatable()
        }
        .padding(.horizontal, sizeClass == .compact ? 8 : 20).frame(height: VideoPlayerChrome.iconSize + 14)
    }

    /// Keep the translation button outside both the scrolling text and the picture gesture
    /// overlay. A long cue or multiple overlapping speakers still have one reachable button.
    private func captionViewport(bounds: CGRect, inset: CGFloat, halfWidth: CGFloat,
                                 canBrowse: Bool) -> some View {
        let width = max(0, bounds.width - (sizeClass == .compact ? 12 : 20))
        // Leave room for a dictionary card above even a many-line caption in landscape.
        let maxHeight = max(80, min(bounds.height - inset - 58, bounds.maxY - inset - 128))
        let height = min(subtitleHeight, maxHeight)
        let visibleBoxes = subtitleHitRegions.filter { $0.minY < height && $0.maxY > 0 }
        let layout = VideoCaptionLayout(width: width, boxes: visibleBoxes, translated: canBrowse)
        // Measure relative to the bottom center. A new cue can briefly report a placeholder
        // height while WebKit loads. Keep the button tappable there until the new box is ready.
        let offset = captionsMeasured && canBrowse && height >= VideoCaptionLayout.buttonSize
            ? layout.buttonOffset : nil
        return ScrollView {
            subtitlePanel.fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .background {
                    if lookupActive {
                        Color.clear.contentShape(Rectangle()).onTapGesture { closeDictionary() }
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { subtitleHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: layout.viewportWidth, height: height)
        .allowsHitTesting(playback.track == nil || !playback.displayedCues.isEmpty)
        .coordinateSpace(name: SubtitleHitRegionsKey.coordinateSpace)
        .onPreferenceChange(SubtitleHitRegionsKey.self) { subtitleHitRegions = $0 }
        .overlay { subtitleGutterTapTarget(halfWidth: halfWidth) }
        .offset(x: layout.captionOffset)
        .frame(width: width)
        .overlay(alignment: .bottom) {
            // WebKit can finish sizing the cue while the modal is open. Restore
            // the button at the measured position with a fresh hit target on
            // dismissal. Keep the subtitle view and the decoder attached.
            if translationPage == nil, canBrowse, let measured = offset ?? previousTranslationOffset {
                let x = min(measured, max(0, (width - VideoCaptionLayout.buttonSize) / 2))
                translationButton(offset: x).offset(x: x)
            }
        }
        .onChange(of: offset) { _, value in
            if let value { previousTranslationOffset = value }
        }
        .onChange(of: canBrowse) { _, available in
            if !available { previousTranslationOffset = nil }
        }
        // A failed lookup must not push the line or its button away from the next tap.
        .overlay(alignment: .top) {
            if lookup.missingWord {
                Text(DictionaryManager.shared.noMatchMessage)
                    .font(.caption).padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.82), in: Capsule())
                    .fixedSize(horizontal: false, vertical: true)
                    .alignmentGuide(.top) { $0[.bottom] + 8 }
                    .accessibilityIdentifier("video-no-match")
                    .allowsHitTesting(false)
            }
        }
        // Full-width and nested cards normally anchor to the bottom of the screen.
        // Protect all visible lines and readings, including the other speaker's cue.
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.coordinateSpace)) } action: { captionFrame = $0 }
    }

    private var subtitlePanel: some View {
        VStack(alignment: .center, spacing: 8) {
            if playback.track == nil {
                if library.movies.first(where: { $0.id == movie.id })?.subtitleFile == nil {
                    VideoSubtitleOffer(movie: movie, library: library, controlsVisible: controlsVisible) { importingSubtitle = true }
                        .id(movie.id)
                } else if !playback.isOpening {
                    Button("Add subtitles…") { importingSubtitle = true }
                        .buttonStyle(.bordered).accessibilityIdentifier("video-add-subtitles")
                }
            } else {
                ForEach(playback.displayedCues) { cue in
                    TappableSubtitle(text: cue.text, fontSize: playback.fontSize, showFurigana: playback.showFurigana,
                                     readings: cue.readings ?? [], tokens: { playback.subtitleTokens(for: cue) },
                                     scanLength: config.scanLength,
                                     isLookupActive: lookupActive, isSelectedCue: selectedCueID == cue.id,
                                     boxOpacity: playback.subtitleOpacity,
                                     onBackgroundTap: closeDictionary,
                                     onTap: { lookUp($0, in: cue) })
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .opacity(playback.track != nil && playback.displayedCues.isEmpty ? 0 : 1)
        .allowsHitTesting(playback.track == nil || !playback.displayedCues.isEmpty)
    }

    private var transport: some View {
        VStack(spacing: 8) {
            VideoElapsedScrubber(playback: playback, onScrub: prepareForTransportAction, scrubbing: $scrubbing)
                .onDisappear { scrubbing = false }
            HStack(spacing: sizeClass == .compact ? 2 : 26) {
                Button { showingOptions = .subtitles } label: {
                    HStack(spacing: 6) { Text(String(format: "%+.1fs", playback.delay)).monospacedDigit(); Image(systemName: "captions.bubble") }.videoTouchTarget()
                }
                .font(.caption).accessibilityLabel("Subtitle delay").accessibilityIdentifier("video-subtitle-delay")
                Spacer(minLength: 0)
                Button { prepareForTransportAction(); playback.adjacentCue(-1) } label: { Image(systemName: "backward.end").videoTouchTarget() }.accessibilityLabel("Previous subtitle")
                Button { skip(seconds: -10) } label: { Image(systemName: "gobackward.10").videoTouchTarget() }.accessibilityLabel("Back 10 seconds")
                Button {
                    prepareForTransportAction()
                    playback.recordVideoEvent(.gesture, source: "transportToggle")
                    playback.toggle()
                } label: { Image(systemName: playback.intendsToPlay ? "pause.fill" : "play.fill").font(.title).frame(width: 46, height: 42).videoTouchTarget() }
                    .accessibilityLabel(playback.intendsToPlay ? "Pause" : "Play").accessibilityIdentifier("video-play-pause")
                Button { skip(seconds: 10) } label: { Image(systemName: "goforward.10").videoTouchTarget() }.accessibilityLabel("Forward 10 seconds")
                Button { prepareForTransportAction(); playback.adjacentCue(1) } label: { Image(systemName: "forward.end").videoTouchTarget() }.accessibilityLabel("Next subtitle")
                Spacer(minLength: 0)
                VideoSpeedMenu(speed: playback.speed, select: playback.setSpeed).equatable()
            }.font(.title3)
        }
        .padding(.horizontal, sizeClass == .compact ? 10 : 24).padding(.top, 10).padding(.bottom, 14)
    }

    private func skip(seconds: Double) {
        prepareForTransportAction()
        playback.recordVideoEvent(.gesture, source: "transportSeek", value: seconds)
        playback.seek(playback.time + seconds)
    }

    // Route all bare keys through the same priority responder, including while
    // the controls are hidden. A word lookup still allows X, Space and Escape.
    private var playerKeys: some View {
        VideoPlayerKeyCommands(enabled: keyboardControlsEnabled, seek: { direction in
            let offset = Double(direction * min(60, max(1, doubleTapSeekSeconds)))
            playback.recordVideoEvent(.gesture, source: "keyboardSeek", value: offset)
            playback.seek(playback.time + offset)
        }, previousSubtitle: playback.playPreviousSubtitle, player: .init(
            toggle: {
                prepareForTransportAction()
                playback.recordVideoEvent(.gesture, source: "keyboardToggle")
                playback.toggle()
            },
            translate: { openTranslation(source: "keyboard") },
            step: playback.adjacentCue,
            dismissLookup: lookupActive ? { closeDictionary() } : nil
        ))
        .frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
    }

    // MARK: Panels

    private func options(_ panel: VideoPlayerOptions) -> some View {
        NavigationStack {
            Form {
                if panel == .picture { pictureOptions } else { subtitleOptions }
            }
            .seiunSettingsScreen()
            .navigationTitle(panel.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showingOptions = nil } } }
        }
        .preferredColorScheme(.dark)
        .onDisappear { playback.sliderEditingChanged(false) }
    }

    @ViewBuilder private var subtitleOptions: some View {
        Section("Playback") {
            Stepper("Double-tap seek: \(doubleTapSeekSeconds) seconds", value: $doubleTapSeekSeconds, in: 1...60)
                .accessibilityIdentifier("video-seek-interval")
                .onChange(of: doubleTapSeekSeconds) { _, seconds in
                    playback.recordVideoEvent(.gesture, source: "seekInterval", value: Double(seconds))
                }
            NavigationLink("Popup Cards") { PopupCardsView(userConfig: config, videoPreview: true) }
            if let track = playback.track { VideoSubtitleTemplateButton(track: track) }
        }
        if library.movies.first(where: { $0.id == movie.id })?.subtitleFile == nil,
           LocalPodcastTranscriptions.shared.isSupported {
            Section {
                if LocalPodcastTranscriptions.shared.isBusy(VideoSpeechJob.key(movie.id)) {
                    Button("Cancel transcription") {
                        playback.recordVideoEvent(.gesture, source: "transcribe", value: 0)
                        LocalPodcastTranscriptions.shared.cancelVideo(movie.id)
                    }
                } else {
                    Button("Generate Japanese subtitles") {
                        playback.recordVideoEvent(.gesture, source: "transcribe", value: 1)
                        LocalPodcastTranscriptions.shared.startVideo(movie, store: library)
                        showingOptions = nil
                    }
                    .accessibilityIdentifier("video-settings-generate-subtitles")
                }
            } footer: {
                Text("Apple recognizes speech on this device. The first use may download a Japanese language model.")
            }
        }
        Section {
            HStack {
                Button("Earlier −0.1s") { playback.setDelay(playback.delay - 0.1) }.accessibilityIdentifier("video-delay-earlier")
                Spacer()
                Text(String(format: "%+.1f s", playback.delay)).monospacedDigit().accessibilityIdentifier("video-delay-value")
                Spacer()
                Button("Later +0.1s") { playback.setDelay(playback.delay + 0.1) }.accessibilityIdentifier("video-delay-later")
            }.buttonStyle(.bordered)
            HStack {
                Text("Offset in seconds")
                Spacer()
                TextField("Seconds", value: Binding(get: { playback.delay }, set: { playback.setDelay($0) }), format: .number)
                    .labelsHidden().frame(width: 100).multilineTextAlignment(.trailing)
                    .keyboardType(.numbersAndPunctuation)
            }
            Button("Reset subtitle delay") { playback.setDelay(0) }
        } header: { Text("Subtitle timing") } footer: { Text("Positive values show subtitles later. Negative values show them earlier. Saved for this video.") }
        Section {
            Toggle("Keep subtitle until the next line", isOn: Binding(get: { playback.keepLastSubtitle }, set: { playback.setKeepLastSubtitle($0) }))
        } header: { Text("Study") } footer: {
            Text("Keep the last subtitle visible and tappable during gaps, until the next subtitle starts. Applies to every video.")
        }
        VideoTranslationImportSection(movie: movie, library: library, hasTrack: playback.track != nil,
                                      count: translatedLines.count, loadError: translationError)
        Section("Subtitle appearance") {
            Toggle("Furigana", isOn: Binding(get: { playback.showFurigana }, set: { playback.setFurigana($0) }))
                .accessibilityIdentifier("video-furigana")
            LabeledContent("Text size", value: "\(Int(playback.fontSize)) pt")
            Slider(value: Binding(get: { playback.fontSize }, set: { playback.setFontSize($0) }), in: VideoSubtitleSize.range, step: 1,
                   onEditingChanged: playback.sliderEditingChanged)
                .accessibilityLabel("Text size").accessibilityValue("\(Int(playback.fontSize)) points")
            LabeledContent("Height above bottom", value: "\(Int(playback.subtitleInset)) pt")
            Slider(value: Binding(get: { playback.subtitleInset }, set: { playback.setSubtitleInset($0) }), in: 0...160, step: 1,
                   onEditingChanged: playback.sliderEditingChanged)
                .accessibilityLabel("Height above bottom").accessibilityValue("\(Int(playback.subtitleInset)) points")
            LabeledContent("Background opacity", value: "\(Int((playback.subtitleOpacity * 100).rounded()))%")
            Slider(value: Binding(get: { playback.subtitleOpacity }, set: { playback.setSubtitleOpacity($0) }), in: 0...1, step: 0.05,
                   onEditingChanged: playback.sliderEditingChanged)
                .accessibilityLabel("Background opacity").accessibilityValue("\(Int((playback.subtitleOpacity * 100).rounded()))%")
            Button("Reset subtitle appearance") { playback.resetSubtitleAppearance() }
        }
        Section {
            Button("Add or replace Japanese subtitles…") {
                pendingSubtitleImport = true
                showingOptions = nil
            }
        }
    }

    @ViewBuilder private var pictureOptions: some View {
        Section {
            let presets: [(String, PictureCrop, String)] = [
                ("As encoded", .full, "video-crop-original"),
                ("4:3", .aspect(4.0 / 3.0, frame: playback.videoSize), "video-crop-4-3"),
                ("16:9", .aspect(16.0 / 9.0, frame: playback.videoSize), "video-crop-16-9")
            ]
            HStack {
                ForEach(presets, id: \.2) { title, crop, identifier in
                    let selected = playback.crop == crop && (crop != .full || identifier == "video-crop-original")
                    Button { playback.setCrop(crop) } label: {
                        HStack(spacing: 5) {
                            Text(title)
                            Image(systemName: "checkmark").opacity(selected ? 1 : 0).accessibilityHidden(true)
                        }
                    }
                    .buttonStyle(.bordered).tint(selected ? Color.seiunAccent : nil)
                    .accessibilityValue(selected ? "Selected" : "")
                    .accessibilityIdentifier(identifier)
                }
            }.disabled(!playback.hasVideo)
            Button("Detect Black Bars", systemImage: "viewfinder") {
                playback.recordVideoEvent(.gesture, source: "detectBars")
                playback.detectPictureCrop()
            }.buttonStyle(.bordered).disabled(!playback.hasVideo)
            if let status = playback.pictureStatus { Text(status).font(.footnote).foregroundStyle(.secondary) }
            Toggle("Detect black bars on first play", isOn: $detectBarsAutomatically)
                .onChange(of: detectBarsAutomatically) { _, enabled in
                    playback.recordVideoEvent(.gesture, source: "autoDetectBars", value: enabled ? 1 : 0)
                }
            LabeledContent("Zoom", value: "\(Int((playback.zoom * 100).rounded()))%")
            Slider(value: Binding(get: { playback.zoom }, set: { playback.setZoom($0) }), in: 1...1.5, step: 0.01,
                   onEditingChanged: playback.sliderEditingChanged)
                .accessibilityLabel("Zoom").accessibilityValue("\(Int((playback.zoom * 100).rounded()))%")
            Button("Reset picture") { playback.setCrop(.full); playback.setZoom(1); playback.pictureStatus = nil }
        } header: { Text("Picture") } footer: {
            Text("Crop removes bars encoded into the video. Detect Black Bars uses the current frame. On first play the app samples a few frames from across the video by itself and saves the result here; it never replaces a choice you made.")
        }
    }

    private var transcript: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List(playback.track?.cues ?? []) { cue in
                    Button {
                        // Dismissal restores the playback state from before the list opened.
                        playback.recordVideoEvent(.subtitleJump, cue: cue, source: "list")
                        playback.seek(cue.start + playback.delay + 0.02); showingTranscript = false
                    } label: {
                        HStack(alignment: .top, spacing: 18) {
                            Text(TimeLabel.format(cue.start + playback.delay)).font(.caption.monospacedDigit()).foregroundStyle(.tint).frame(width: 52)
                            Text(Furigana.stripInlineReadings(cue.text)).foregroundStyle(.primary)
                        }.padding(.vertical, 6)
                    }.id(cue.id)
                }.onAppear { if let cue = playback.displayedCues.first { proxy.scrollTo(cue.id, anchor: .center) } }
            }
            .seiunGroupedScreen()
            .navigationTitle("Subtitles")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showingTranscript = false } } }
        }
        .preferredColorScheme(.dark)
    }
}

private struct VideoTranslationKey: Equatable {
    #if SEIUN_MAC_BUILD
    var session: UUID?
    #endif
    let track: String?
    let revision: Int
}

/// Each original line in a study SRT is meaningful. Keep the Markdown library’s
/// tables and styles while preserving breaks between vocabulary notes.
struct VideoStudyNotesParser: MarkupParser {
    func attributedString(for input: String) throws -> AttributedString {
        // Foundation replaces a soft break with a literal space during parsing.
        // Request Markdown hard breaks up front so Textual receives real newlines.
        try TranslationMarkdownParser().attributedString(for: input.replacingOccurrences(of: "\n", with: "  \n"))
    }
}

private struct VideoTranslationImportSection: View {
    let movie: LocalMovie
    let library: VideoLibraryStore
    let hasTrack: Bool
    let count: Int
    let loadError: String?
    @State private var choosingFile = false
    @State private var importing = false
    @State private var status: String?

    var body: some View {
        Section {
            Button("Import translated SRT…", systemImage: "square.and.arrow.down") { choosingFile = true }
                .disabled(!hasTrack || importing)
                .accessibilityIdentifier("video-import-translation")
            if importing {
                ProgressView("Importing translations…")
            } else if let message = status ?? loadError {
                Text(message).font(.subheadline)
            } else if count > 0 {
                LabeledContent("Translated lines", value: count.formatted())
            }
        } header: {
            Text("Translations")
        } footer: {
            Text(hasTrack
                 ? "Choose a translated SRT with the same timestamps as the Japanese subtitles. Tap the translation button beside a subtitle to read its translation."
                 : "Add Japanese subtitles before importing translations.")
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.data, .plainText]) { result in
            Task {
                importing = true
                defer { importing = false }
                do {
                    let imported = try await library.importTranslations(result.get(), for: movie)
                    status = imported == 1 ? "Imported one translated line." : "Imported \(imported) translated lines."
                } catch {
                    status = error.localizedDescription
                }
            }
        }
    }
}

/// A rectangle with rectangular holes. Hit-test it with the even-odd rule so points inside a hole
/// fall through to whatever lies beneath.
nonisolated private struct PunchedRectangle: Shape {
    var holes: [CGRect]
    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        for hole in Self.disjoint(holes, within: rect) { path.addRect(hole) }
        return path
    }

    /// Under the even-odd rule two overlapping holes would cancel back into a tap target, and a
    /// hole reaching past the band would turn its outside part into one. Clip to the band and
    /// merge holes that overlap into their bounding rectangle until none do.
    static func disjoint(_ holes: [CGRect], within rect: CGRect) -> [CGRect] {
        var merged: [CGRect] = []
        for hole in holes {
            var next = hole.intersection(rect)
            guard !next.isNull && !next.isEmpty else { continue }
            while let index = merged.firstIndex(where: { $0.intersects(next) }) {
                next = next.union(merged.remove(at: index))
            }
            merged.append(next)
        }
        return merged
    }
}

private enum VideoPlayerMenuAction {
    case picture, subtitles, audio(Int), recent, study(VideoStudySheet)
    #if SEIUN_MAC_BUILD
    case live
    #endif
}

/// A running VLC clock invalidates the player view frequently. Rebuilding an open UIKit menu
/// can restart its animation and move its hit targets. Only actual menu data should update it.
private struct VideoPlayerOptionsMenu: View, Equatable {
    #if SEIUN_MAC_BUILD
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    #endif
    let hasSubtitles: Bool
    let recentEnabled: Bool
    let audio: [VideoAudioChoice]
    let action: (VideoPlayerMenuAction) -> Void
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        // The player subtree is replaced per video; its captured State bindings stay current.
        // Closure identity must not invalidate an open menu.
        lhs.hasSubtitles == rhs.hasSubtitles && lhs.recentEnabled == rhs.recentEnabled && lhs.audio == rhs.audio
    }
    var body: some View {
        Menu {
            Button("Picture & Zoom…", systemImage: "crop") { action(.picture) }
                .accessibilityIdentifier("video-picture-options")
            Button("Subtitle Settings…", systemImage: "captions.bubble") { action(.subtitles) }
                .accessibilityIdentifier("video-subtitle-options")
            #if SEIUN_MAC_BUILD
            if supportsMultipleWindows {
                Button("Live Translation Window", systemImage: "rectangle.on.rectangle") { action(.live) }
                    .accessibilityIdentifier("video-live-translation-menu")
            }
            #endif
            if hasSubtitles {
                Button("Recent subtitles", systemImage: "text.line.first.and.arrowtriangle.forward") { action(.recent) }
                    .accessibilityIdentifier("video-recent")
                    .disabled(!recentEnabled)
                Button("Prepare translations", systemImage: "sparkles") { action(.study(.prepare)) }
                    .accessibilityIdentifier("video-prepare")
                Button("Translation history", systemImage: "clock.arrow.circlepath") { action(.study(.history)) }
                    .accessibilityIdentifier("video-history")
            }
            Button("Translate video frame", systemImage: "text.viewfinder") { action(.study(.frame)) }
                .accessibilityIdentifier("video-translate-frame")
            #if !SEIUN_MAC_BUILD
            Button("Saved study & Anki", systemImage: "books.vertical") { action(.study(.saved)) }
                .accessibilityIdentifier("video-saved-study")
            #endif
            Button("Video statistics", systemImage: "chart.bar") { action(.study(.statistics)) }
                .accessibilityIdentifier("video-study")
            Menu("Audio Track", systemImage: "speaker.wave.2") {
                Picker("Audio Track", selection: Binding(get: { audio.first(where: \.selected)?.id ?? -1 }, set: { action(.audio($0)) })) {
                    ForEach(audio) { track in Text(track.title).tag(track.id) }
                }
            }.disabled(audio.isEmpty)
            BugReportMenuButton(area: .video)
        } label: {
            Image(systemName: "ellipsis.circle").font(.title3)
                .frame(width: VideoPlayerChrome.iconSize, height: VideoPlayerChrome.iconSize).videoTouchTarget()
        }
        .accessibilityLabel("Player options").accessibilityIdentifier("video-player-options")
    }
}

/// The open speed menu must not restart its animation on each playback-clock update.
private struct VideoSpeedMenu: View, Equatable {
    let speed: Double
    let select: (Double) -> Void
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.speed == rhs.speed }
    var body: some View {
        Menu {
            Picker("Playback speed", selection: Binding(get: { speed }, set: { select($0) })) {
                ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                    Text("\(rate.formatted())×").tag(rate)
                }
            }
        } label: {
            Text("\(speed.formatted())×").font(.subheadline.monospacedDigit()).videoTouchTarget()
        }
        .accessibilityLabel("Playback speed").accessibilityIdentifier("video-playback-speed")
    }
}

/// Isolated so 10 Hz clock ticks only redraw the scrubber and time labels rather than the entire player tree.
private struct VideoElapsedScrubber: View {
    let playback: VideoPlaybackController
    let onScrub: () -> Void
    @Binding var scrubbing: Bool
    @State private var scrubTime = 0.0

    var body: some View {
        let ceiling = max(1, playback.duration)
        HStack(spacing: 12) {
            Text(TimeLabel.format(scrubbing ? scrubTime : playback.time)).monospacedDigit().frame(width: 56, alignment: .trailing)
                .accessibilityIdentifier("video-time")
            Slider(value: Binding(get: {
                let raw = scrubbing ? scrubTime : playback.time
                return min(ceiling, max(0, raw.isFinite ? raw : 0))
            }, set: { value in
                if scrubbing { scrubTime = value }
                else {
                    // Accessibility adjustments can change the value without beginning a drag.
                    onScrub()
                    playback.recordVideoEvent(.gesture, source: "scrub", value: value)
                    playback.seek(value)
                }
            }), in: 0...ceiling) { editing in
                if editing { onScrub(); scrubTime = playback.time; scrubbing = true }
                else {
                    playback.recordVideoEvent(.gesture, source: "scrub", value: scrubTime)
                    playback.seek(scrubTime); scrubbing = false
                }
            }.accessibilityLabel("Video position")
            Text(TimeLabel.format(playback.duration)).monospacedDigit().frame(width: 56, alignment: .leading)
        }.font(.caption).foregroundStyle(.secondary)
    }
}

/// Keep clock observation local. Showing or hiding the offer must not move
/// the video, change the subtitle viewport or cause the whole player to redraw.
private struct VideoIntroButton: View {
    let playback: VideoPlaybackController
    let clearance: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let offer = playback.introOffer
        ZStack(alignment: .bottomTrailing) {
            if let offer {
                Button {
                    playback.skipIntro(offer)
                } label: {
                    Label("Skip Intro", systemImage: "forward.end.fill")
                        .font(.headline)
                        .foregroundStyle(.black)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 48)
                        .background(.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
                .accessibilityIdentifier("video-skip-intro")
                .padding(.trailing, 20)
                .padding(.bottom, clearance)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.22), value: offer != nil)
    }
}

/// Keep the full range of the timeline on the straight part of the bottom edge.
/// Measure the player container, so rotation and resizable windows get their own insets.
enum VideoProgressLayout {
    @MainActor static func sideInset(in geometry: GeometryProxy) -> CGFloat {
        guard UIDevice.current.userInterfaceIdiom == .pad, !ProcessInfo.processInfo.isiOSAppOnMac else { return 0 }
        var corner: CGFloat = 0
        if #available(iOS 27.0, *), let radii = geometry.concentricCornerRadii {
            corner = max(radii.bottomLeading, radii.bottomTrailing)
        }
        if #available(iOS 26.0, *) {
            let insets = geometry.containerCornerInsets
            corner = max(corner, insets.bottomLeading.width, insets.bottomTrailing.width)
        }
        return sideInset(size: geometry.size, corner: corner)
    }

    static func sideInset(size: CGSize, corner: CGFloat) -> CGFloat {
        // Older systems can report zero for a full-screen container. Keep a
        // conservative margin there while leaving room in compact windows.
        let fallback = min(32, max(24, min(size.width, size.height) * 0.04))
        let inset = ceil(max(corner + 2, fallback))
        return min(inset, max(0, size.width * 0.1))
    }
}

/// Isolated bottom 2pt progress strip shown while controls are collapsed.
private struct VideoBottomProgressBar: View {
    let playback: VideoPlaybackController

    private var episodeProgress: Double {
        guard playback.duration > 0 else { return 0 }
        return min(1, max(0, playback.time / playback.duration))
    }

    var body: some View {
        Color.white.opacity(0.12)
            .frame(height: 2)
            .overlay(alignment: .leading) {
                GeometryReader { geometry in
                    Color.white.opacity(0.55)
                        .frame(width: geometry.size.width * episodeProgress)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("video-bottom-progress")
            .accessibilityLabel("Video progress")
            .accessibilityValue("\(Int((episodeProgress * 100).rounded())) percent")
            .allowsHitTesting(false)
    }
}
