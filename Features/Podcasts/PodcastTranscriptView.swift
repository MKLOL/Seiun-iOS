import SwiftUI

struct PodcastTranscriptView: View {
    let episode: PodcastEpisode
    var store: any PodcastMediaLibrary = PodcastStore.shared
    var playback: PodcastPlayback = .shared
    @Environment(UserConfig.self) private var config
    @Environment(\.dismiss) private var dismiss
    @State private var transcript: PodcastTranscript?
    @State private var loaded = false
    @State private var recordingMissing = false
    @State private var hasEnglish = false
    @State private var showEnglish = false
    @State private var following = true
    @State private var showAppearance = false
    @State private var showingStatistics = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectionRevision = 0
    @State private var transcriptFrame = CGRect.zero
    @State private var lookup = PodcastTranscriptLookup()
    init(episode: PodcastEpisode, store: any PodcastMediaLibrary = PodcastStore.shared, playback: PodcastPlayback = .shared,
         lookup: PodcastTranscriptLookup = PodcastTranscriptLookup()) {
        self.episode = episode; self.store = store; self.playback = playback
        _lookup = State(initialValue: lookup)
    }

    nonisolated private static let coordinateSpace = "podcast-transcript"

    private struct TranscriptIdentity: Equatable {
        let account: String?
        let episode: String
        let revision: Int
    }

    private var ownsPlayback: Bool {
        !recordingMissing && playback.isCurrent(episode, account: store.account, original: true)
    }

    private var current: Int? { ownsPlayback ? transcript?.line(at: playback.position) : nil }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                MediaStudyInputMonitor { source in
                    if !showingStatistics && !showAppearance { record(.input, source: source) }
                }.frame(width: 0, height: 0)
                if let transcript {
                    VStack(spacing: 0) {
                        lines(transcript)
                        if lookup.missingWord {
                            Text(DictionaryManager.shared.noMatchMessage)
                                .font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                        }
                        if recordingMissing {
                            Text(store.missingMediaMessage(original: true)).foregroundStyle(.red).font(.caption).padding()
                        } else if ownsPlayback {
                            if let error = playback.error { Text(error).foregroundStyle(.red).font(.caption).padding(.horizontal) }
                            PodcastPlaybackControls(playback: playback)
                                .padding(.horizontal).padding(.vertical, 10).background(.bar)
                        }
                    }
                } else if loaded {
                    ContentUnavailableView("Transcript unavailable", systemImage: "text.alignleft", description: Text("Download the transcript and original recording again from Podcasts."))
                        .seiunScreen()
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .seiunScreen()
                }
                // The transcript and popup share this stack's coordinate space.
                // Keep transport controls and recording errors outside the card.
                NativeDictionaryPopupStack(userConfig: config, popups: $lookup.popups,
                    screenSize: geometry.size, documentTitle: episode.title,
                    sentenceAudio: selectedSentenceAudio,
                    bottomInset: transcriptFrame.isEmpty ? 0 : max(0, geometry.size.height - transcriptFrame.maxY),
                    onTextSelected: {
                        record(.dictionaryTap, source: "definition", line: lookup.line)
                        return await lookup.show($0, config: config)
                    },
                    onDismiss: dismissLookup, onCloseChildren: lookup.closeChildren)
                    .environment(\.podcastStudyEvent, selectedStudyEvent)
            }
            .coordinateSpace(name: Self.coordinateSpace)
            .onChange(of: geometry.size.width) { oldWidth, newWidth in
                if oldWidth > 0 && abs(oldWidth - newWidth) > 1 {
                    dismissLookup()
                }
            }
        }
        .consumesOutsideLookupTouches(isActive: CardInProgress.shared.holdsLookup, dismiss: {})
        .navigationTitle(PodcastRules.display(episode.title) ?? "Transcript")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Podcast statistics", systemImage: "chart.bar") {
                    dismissLookup()
                    showingStatistics = true
                }
                .accessibilityIdentifier("podcast-statistics")
                Button { dismissLookup(); showAppearance = true } label: { Image(systemName: "textformat.size") }
                    .accessibilityLabel("Appearance")
                    .accessibilityIdentifier("podcast-appearance")
                if transcript != nil && hasEnglish {
                    Button {
                        dismissLookup()
                        showEnglish.toggle()
                        record(showEnglish ? .translationOpen : .popupDismiss, source: "english", line: current)
                        recordEnglishLine()
                    } label: { Image(systemName: "translate") }
                        .accessibilityLabel(showEnglish ? "Hide English" : "Show English")
                        .accessibilityIdentifier("podcast-toggle-english")
                }
            }
        }
        .sheet(isPresented: $showingStatistics) { PodcastStatisticsView() }
        .onChange(of: current) { _, _ in
            if following && lookup.line == nil { recordEnglishLine() }
        }
        .sheet(isPresented: $showAppearance) {
            AppearanceView(userConfig: config, showDismiss: true, textOnly: true)
                .presentationDetents([.medium, .large])
        }
        .task(id: TranscriptIdentity(account: store.account, episode: episode.id,
                                     revision: store.transcriptRevision(episode.id))) {
            lookup.dismiss()
            selectionRevision += 1
            guard store.enabled else { transcript = nil; loaded = true; return }
            // Bind the player to the exact copy we just decoded. The @State
            // captured by this task can still describe the previous render.
            let decoded = store.transcript(episode.id)
            transcript = decoded
            // Imported JSON can include English. Recheck only when the document changes.
            hasEnglish = decoded?.lines.contains {
                $0.english?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            } == true
            if !hasEnglish { showEnglish = false }
            loaded = true
            if let decoded { preparePlayback(decoded, refresh: true) }
        }
        .onChange(of: store.enabled) { _, enabled in if !enabled { lookup.dismiss(); transcript = nil; dismiss() } }
        .onDisappear { dismissLookup() }
    }

    private func preparePlayback(_ transcript: PodcastTranscript, refresh: Bool = false) {
        // A local transcript can outlive its recording. Keep the error on this
        // screen, without setting an error on another episode's player.
        recordingMissing = !store.hasMedia(episode.id, original: true)
        guard !recordingMissing else { return }
        playback.prepareOriginal(episode, transcriptDuration: transcript.duration)
        if ownsPlayback {
            playback.setStudyTranscript(transcript, refresh: refresh)
        }
    }

    private func record(_ event: MediaEpisodeEvent, source: String, line: Int? = nil, value: Double? = nil) {
        guard ownsPlayback else { return }
        playback.recordStudyEvent(event, cue: line.flatMap { transcript?.studyCue($0) }, source: source, value: value)
    }

    /// Count one displayed English line rather than every line preloaded by the web view.
    private func recordEnglishLine() {
        guard showEnglish, !showAppearance, !showingStatistics, scenePhase == .active, let index = current,
              let line = transcript?.lines[index], line.english?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        else { return }
        record(.translationView, source: "english", line: index)
    }

    private var selectedStudyEvent: PodcastPopupStudy? {
        guard ownsPlayback, let line = lookup.line, let cue = transcript?.studyCue(line) else { return nil }
        return PodcastPopupStudy(playback: playback, cue: cue)
    }

    /// The recording used to time a transcript can differ from the lesson.
    private var selectedSentenceAudio: (@MainActor () async -> Data?)? {
        guard let index = lookup.line, let transcript, transcript.lines.indices.contains(index) else { return nil }
        let line = transcript.lines[index]
        let account = store.account
        return { [store, episode] in
            guard let account, store.enabled, store.account == account,
                  let url = store.audioURL(account: account, id: episode.id, original: true),
                  let clip = SentenceAudioClip(start: line.start, end: line.end) else { return nil }
            let result = await clip.record(recording: url)
            return store.enabled && store.account == account ? result : nil
        }
    }

    private func dismissLookup() {
        guard !CardInProgress.shared.holdsLookup else { return }
        if let line = lookup.line { record(.popupDismiss, source: "dictionary", line: line) }
        lookup.dismiss()
        selectionRevision += 1
    }

    private func lines(_ transcript: PodcastTranscript) -> some View {
        PodcastTranscriptWebView(transcript: transcript, config: config, current: current,
            showEnglish: showEnglish, following: following && lookup.line == nil,
            selectionRevision: selectionRevision,
            onPlay: { index in
                dismissLookup(); following = true
                // The audio owner may have changed while the transcript remained onscreen.
                preparePlayback(transcript)
                guard ownsPlayback else { return }
                let replay = transcript.lines[index].start < playback.position
                record(.subtitleJump, source: replay ? "transcriptReplay" : "transcript", line: index)
                playback.playOriginal(episode, from: transcript.lines[index].start)
            }, onWordTap: { index, offset in
                record(.wordTap, source: "transcript", line: index, value: offset.map(Double.init))
            }, onSelect: { index, selection in
                let positioned = SelectionData(text: selection.text, sentence: selection.sentence,
                    rect: selection.rect.offsetBy(dx: transcriptFrame.minX, dy: transcriptFrame.minY),
                    precedingText: selection.precedingText)
                let result = await lookup.select(positioned, line: index, config: config) {
                    if ownsPlayback { playback.pauseForTranscript() }
                }
                if !Task.isCancelled && (result != nil || lookup.missingWord) {
                    record(.lookupResult, source: "transcript", line: index, value: result == nil ? 0 : 1)
                }
                return result
            }, onScroll: {
                if following { record(.gesture, source: "unfollow") }
                following = false
                dismissLookup()
            }, onTapOutside: dismissLookup)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.coordinateSpace)) } action: { transcriptFrame = $0 }
            .overlay(alignment: .bottomTrailing) {
                if !following && ownsPlayback {
                    Button {
                        dismissLookup()
                        following = true
                        record(.gesture, source: "follow")
                        recordEnglishLine()
                    } label: {
                        Label("Follow playback", systemImage: "location.fill")
                    }.seiunProminentButton().padding()
                }
            }
    }
}
