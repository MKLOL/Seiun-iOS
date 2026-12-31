// SPDX-License-Identifier: GPL-3.0-or-later

#if SEIUN_MAC_BUILD
import SwiftUI
import ViewerCore

extension VideoPlaybackController {
    func liveTranslationPage(movieID: String) -> VideoTranslationPage? {
        guard let track, let subtitleTranslations else { return nil }
        let frame = studyFrame
        return VideoTranslationPage(movieID: movieID, track: track, visible: frame.cues,
                                    translations: subtitleTranslations, pausedAt: frame.time, delay: frame.delay)
    }
}

/// The Mac window hosts the same study panel as the paused player. Only the main
/// window owns the video surface, subtitle loader and playback clock.
struct VideoTranslationWindow: View {
    nonisolated enum Destination: String, Codable, Hashable { case live }

    let playback: VideoPlaybackController
    let library: VideoLibraryStore

    var body: some View {
        ZStack {
            if let movie = playback.movie, let track = playback.track {
                StudyWindowContent(playback: playback, library: library, movie: movie, track: track)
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
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(Color.seiunAccent)
        .onAppear { playback.translationWindowOpen = true }
        .onDisappear { playback.translationWindowOpen = false }
    }
}

private struct StudyWindowContent: View {
    let playback: VideoPlaybackController
    let library: VideoLibraryStore
    let movie: LocalMovie
    let track: SubtitleTrack
    @Environment(\.dismissWindow) private var dismissWindow
    // The panel indexes a fixed 36-line history. Never slide that history out
    // from under a selection or an open lesson while the movie continues.
    @State private var pinned: VideoTranslationPage?
    @AppStorage(VideoDefaults.doubleTapSeekKey) private var seekSeconds = 5

    var body: some View {
        if let error = playback.subtitleTranslationError {
            ContentUnavailableView("Couldn’t load translations", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
        } else if playback.subtitleTranslations == nil {
            ProgressView("Loading translations…")
        } else if let page = pinned ?? playback.liveTranslationPage(movieID: movie.id) {
            VideoTranslationPanel(page: page, playback: playback, library: library, movie: movie,
                captionFrame: .zero,
                close: { dismissWindow(value: VideoTranslationWindow.Destination.live) },
                play: { cue in
                    guard playback.allowsTranslationWindowControls, playback.movie?.id == movie.id,
                          playback.track?.fingerprint == page.fingerprint else { return }
                    pinned = nil
                    playback.recordVideoEvent(.translationReplay, cue: cue)
                    playback.playSubtitle(cue)
                },
                pin: { pinned = $0 })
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
                .disabled(!playback.allowsTranslationWindowControls)
            }
            .background {
                VideoPlayerKeyCommands(enabled: playback.allowsTranslationWindowControls, seek: { direction in
                    playback.seek(playback.time + Double(direction * min(60, max(1, seekSeconds))))
                }, previousSubtitle: playback.playPreviousSubtitle)
                    .frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}
#endif
