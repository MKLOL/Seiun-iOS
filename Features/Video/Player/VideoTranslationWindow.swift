// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import ViewerCore

extension VideoPlaybackController {
    /// Use VLC's existing visible cue set, including delays, simultaneous speakers
    /// and the viewer's preference for keeping the last line between captions.
    var liveTranslationLines: [VideoTranslationPage.Line] {
        displayedCues.map { .init(cue: $0, markdown: subtitleTranslations?[$0.id]) }
    }
}

/// A second scene has no decoder, clock or file access of its own. Closing or moving
/// it leaves the player's session and the library's progress tracking untouched.
struct VideoTranslationWindow: View {
    nonisolated enum Destination: String, Codable, Hashable { case live }

    let playback: VideoPlaybackController
    @AppStorage("videoLiveTranslationStudyNotes") private var showNotes = false
    @AppStorage("videoLiveTranslationTextScale") private var scale = 1.0
    @AppStorage(VideoDefaults.doubleTapSeekKey) private var seekSeconds = 5

    private var controlsEnabled: Bool { playback.movie != nil && playback.allowsTranslationWindowControls }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(Color.seiunAccent)
        .background {
            VideoPlayerKeyCommands(enabled: controlsEnabled, seek: { direction in
                playback.seek(playback.time + Double(direction * min(60, max(1, seekSeconds))))
            }, previousSubtitle: playback.playPreviousSubtitle)
                .frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Button(action: playback.toggle) {
                Image(systemName: playback.intendsToPlay ? "pause.fill" : "play.fill").videoTouchTarget()
            }
            .keyboardShortcut(.space, modifiers: [])
            .accessibilityLabel(playback.intendsToPlay ? "Pause video" : "Play video")
            .disabled(!controlsEnabled)
            ViewThatFits(in: .horizontal) {
                Text(verbatim: playback.movie?.title ?? "Live Translation")
                    .font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                EmptyView()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Picker("Display", selection: $showNotes) {
                Text("Translation").tag(false)
                Text("Study notes").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 242)
            Button { scale = max(0.6, scale - 0.1) } label: {
                Image(systemName: "textformat.size.smaller").videoTouchTarget()
            }
            .accessibilityLabel("Smaller text").disabled(scale <= 0.6)
            Button { scale = min(2, scale + 0.1) } label: {
                Image(systemName: "textformat.size.larger").videoTouchTarget()
            }
            .accessibilityLabel("Larger text").disabled(scale >= 2)
        }
        .padding(.horizontal, 16).padding(.vertical, 5)
        .background(.white.opacity(0.055))
    }

    @ViewBuilder private var content: some View {
        if playback.movie == nil {
            ContentUnavailableView("Waiting for a video", systemImage: "play.rectangle",
                                   description: Text("Open a video in Seiun to follow its translations here."))
        } else if playback.track == nil {
            ContentUnavailableView("No subtitles", systemImage: "captions.bubble",
                                   description: Text("Add Japanese subtitles in the video’s Subtitle Settings."))
        } else if let error = playback.subtitleTranslationError {
            ContentUnavailableView("Couldn’t load translations", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
        } else if let translations = playback.subtitleTranslations {
            if translations.isEmpty {
                ContentUnavailableView("No saved translations", systemImage: "character.bubble",
                    description: Text("In the player, choose Prepare translations or import a translated SRT in Subtitle Settings."))
            } else {
                subtitles(playback.liveTranslationLines)
            }
        } else {
            ProgressView("Loading translations…")
        }
    }

    private func subtitles(_ lines: [VideoTranslationPage.Line]) -> some View {
        ScrollView {
            VStack(spacing: 32) {
                ForEach(lines) { line in
                    VStack(alignment: showNotes ? .leading : .center, spacing: 14) {
                        if showNotes || line.markdown == nil {
                            VideoFuriganaText(tokens: playback.subtitleTokens(for: line.cue),
                                              fontSize: 26 * scale, showFurigana: playback.showFurigana)
                                .accessibilityLabel(Furigana.stripInlineReadings(line.cue.text))
                        }
                        if let markdown = line.markdown {
                            if !showNotes, let text = Self.caption(from: markdown) {
                                Text(text).font(.system(size: 44 * scale, weight: .medium))
                                    .multilineTextAlignment(.center).lineSpacing(6)
                                    .accessibilityIdentifier("video-live-caption")
                            } else {
                                VideoStudyNotes(markdown: markdown).font(.system(size: 21 * scale))
                            }
                        } else {
                            Text("No translation for this line").foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: showNotes ? .leading : .center)
                }
            }
            .textSelection(.enabled)
            .padding(28).frame(maxWidth: showNotes ? 1080 : .infinity)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(showNotes ? .top : .center, for: .alignment)
        .id(lines.map(\.id))
    }

    /// Use the same sanitized, parsed Markdown as the study card. The opening
    /// paragraph may have multiple speakers. Tables and grammar stay in Study notes.
    static func caption(from markdown: String) -> AttributedString? {
        guard let parsed = try? VideoStudyNotesParser().attributedString(for: markdown) else { return nil }
        for (intent, range) in parsed.runs[\.presentationIntent] {
            guard let block = intent?.components.last else { continue }
            switch block.kind {
            case .paragraph, .header:
                return AttributedString(parsed[range])
            default:
                return nil
            }
        }
        return nil
    }
}
